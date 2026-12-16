import Foundation
import Darwin

/// 磁盘占用统计与展示（纯逻辑，可单测）。
///
/// 为什么不用 `FileManager.enumerator`：它每取一个文件的属性都要一次系统调用，
/// 实测 `~/Documents`（6 万文件）单线程约 360–470 ms；`getattrlistbulk` 一次调用
/// 批量返回一批目录项，配合 4 路并发可降到 ~140 ms，右键菜单才来得及同步显示。
///
/// 口径：用分配大小（`ATTR_FILE_ALLOCSIZE`）而不是逻辑大小，与访达「大小（磁盘上的）」
/// 一致——稀疏文件、压缩文件的实际占盘才是用户关心的数字。符号链接不跟随、不计数，
/// 与访达「显示简介」一致，避免链接环导致重复统计或无限递归。
public enum DiskUsage {

    /// 扫描并发度。实测 8 / 16 路反而更慢（APFS 元数据锁与 IO 争用），4 路最稳。
    public static let defaultConcurrency = 4

    // MARK: - 对外入口

    /// 计算文件或目录的磁盘占用（字节）。读不到、不是常规文件/目录、或统计过程中
    /// 出现无法判定完整性错误时返回 nil——调用方应显示「无法计算」而不是 0。
    ///
    /// - Parameters:
    ///   - url: 目标路径
    ///   - deadline: 超过该时刻立即放弃并返回 nil，保证调用方不会被大目录卡住
    ///   - isCancelled: 额外取消条件（例如菜单已关闭）
    public static func allocatedBytes(
        at url: URL,
        deadline: Date? = nil,
        concurrency: Int = defaultConcurrency,
        isCancelled: @escaping () -> Bool = { false }
    ) -> Int64? {
        guard url.isFileURL else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }

        if !isDir.boolValue {
            return regularFileAllocatedSize(atPath: url.path)
        }
        return directoryAllocatedBytes(
            at: url.path,
            deadline: deadline,
            concurrency: concurrency,
            isCancelled: isCancelled
        )
    }

    /// 菜单/提示里显示的大小文本（1.2 GB、459.2 MB……）。用十进制 + file 计数风格，与访达一致
    public static func formatted(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: - 菜单目标解析

    /// 解析右键菜单中应展示磁盘占用的目标 URL。
    /// - 空白处（.container）：目标为当前所在目录。
    /// - 选中项（.items）：单选文件夹或常规文件时作为目标；多选或非文件/目录（包括符号链接）返回 nil。
    /// - 其他位置（.sidebar 等）：返回 nil。
    public static func target(
        location: MenuTargetLocation,
        selected: [URL],
        directory: URL?,
        isRegularDirectory: (URL) -> Bool = { url in
            var statInfo = stat()
            guard lstat(url.path, &statInfo) == 0 else { return false }
            return (statInfo.st_mode & S_IFMT) == S_IFDIR
        },
        isRegularFile: (URL) -> Bool = { url in
            var statInfo = stat()
            guard lstat(url.path, &statInfo) == 0 else { return false }
            return (statInfo.st_mode & S_IFMT) == S_IFREG
        }
    ) -> URL? {
        switch location {
        case .container:
            guard let directory, isRegularDirectory(directory) else { return nil }
            return directory
        case .items:
            guard selected.count == 1, let url = selected.first else { return nil }
            if isRegularDirectory(url) { return url }
            if isRegularFile(url) { return url }
            return nil
        case .sidebar:
            return nil
        }
    }

    // MARK: - 目录直属项占用分析

    /// 扫描目录的直接子项占用并降序排列，支持在读取批次和子目录完成时增量回调。
    /// - 符号链接不跟随、不进入；
    /// - 并发扫描直接子目录，且不阻塞顶层平铺文件批次的即时产出；
    /// - 用户取消时立即中止并返回 nil；
    /// - 个别子目录若无权限读取则安全跳过，不让单项权限阻断整体统计；
    /// - 仅统计真实目录与常规文件，过滤套接字、管道等特殊文件。
    public static func inspectDirectChildren(
        at directoryURL: URL,
        deadline: Date? = nil,
        concurrency: Int = defaultConcurrency,
        isCancelled: @escaping () -> Bool = { false }
    ) -> DiskUsageBreakdown? {
        inspectDirectChildren(
            at: directoryURL,
            deadline: deadline,
            concurrency: concurrency,
            isCancelled: isCancelled,
            onProgress: nil
        )
    }

    /// 流式增量扫描入口：原有调用保持兼容，提供 `onProgress` 时按读取批次和子目录完成增量回调。
    /// - Parameters:
    ///   - batchBufferSize: `getattrlistbulk` 单批缓冲区字节数（默认 256 KiB；测试可传较小值触发多批枚举）。
    ///   - directoryBytesResolver: 可选子目录占用计算注入点（默认复用 `allocatedBytes`，供测试构建确定性同步点）。
    public static func inspectDirectChildren(
        at directoryURL: URL,
        deadline: Date? = nil,
        concurrency: Int = defaultConcurrency,
        batchBufferSize: Int = 256 * 1024,
        isCancelled: @escaping () -> Bool = { false },
        directoryBytesResolver: ((URL, Date?, Int, @escaping () -> Bool) -> Int64?)? = nil,
        onProgress: ((DiskUsageProgress) -> Void)?
    ) -> DiskUsageBreakdown? {
        guard directoryURL.isFileURL else { return nil }

        // 验证根路径是真实目录且不跟随符号链接
        var statInfo = stat()
        guard lstat(directoryURL.path, &statInfo) == 0,
              (statInfo.st_mode & S_IFMT) == S_IFDIR else {
            return nil
        }

        func shouldStop() -> Bool {
            if isCancelled() { return true }
            if let deadline, Date() >= deadline { return true }
            return false
        }

        if shouldStop() { return nil }

        let workerLimit = max(1, concurrency)
        let childConcurrency = max(1, workerLimit / 2)
        let resolver = directoryBytesResolver ?? { url, dl, conc, cancel in
            allocatedBytes(at: url, deadline: dl, concurrency: conc, isCancelled: cancel)
        }

        // 有界固定 worker 池：最多启动 workerLimit 个全局队列任务，避免海量同级子目录创建成千上万个阻塞工作项
        let workCondition = NSCondition()
        var pendingQueue: [(name: String, path: String)] = []
        var pendingQueueHead = 0
        var enumerationCompleteForWorkers = false
        var spawnedWorkers = 0
        let group = DispatchGroup()

        let lock = NSLock()
        var dirCount = 0
        var fileCount = 0
        var accumulatedBytes: Int64 = 0
        var rawItems: [(name: String, path: String, isDirectory: Bool, bytes: Int64)] = []
        // O(1) 维护活跃待处理目录（swap-with-last 删除），彻底消除对历史目录的 O(N^2) 全量遍历
        var activePending: [DiskUsageProgress.PendingDirectory] = []
        var activePendingIndex: [String: Int] = [:]
        var enumerationFinished = false

        // 生产端串行合并派发器：不持锁回调外部 onProgress，且严格按 sequence 单调顺序发出，高频完成自动合并
        let inlinePendingSnapshotLimit = 64
        var sequence: UInt64 = 0
        var isEmitting = false
        var hasPendingEmission = false
        var bufferedCompletedItems: [DiskUsageItem] = []
        var bufferedAddedPending: [DiskUsageProgress.PendingDirectory] = []
        var bufferedFinishedDirPaths: [String] = []

        func removeActivePendingLocked(_ path: String) {
            guard let idx = activePendingIndex.removeValue(forKey: path) else { return }
            let lastIdx = activePending.count - 1
            if idx != lastIdx {
                let moved = activePending[lastIdx]
                activePending[idx] = moved
                activePendingIndex[moved.path] = idx
            }
            activePending.removeLast()
        }

        // 绝不在持锁状态下调用外部回调；串行排空缓冲区，杜绝并发乱序与重复全量遍历
        func drainProgressEmissions() {
            guard let onProgress else { return }
            while true {
                lock.lock()
                if isEmitting || shouldStop() || !hasPendingEmission {
                    lock.unlock()
                    return
                }
                isEmitting = true
                hasPendingEmission = false
                let completed = bufferedCompletedItems
                bufferedCompletedItems.removeAll(keepingCapacity: true)
                let added = bufferedAddedPending
                bufferedAddedPending.removeAll(keepingCapacity: true)
                let finished = bufferedFinishedDirPaths
                bufferedFinishedDirPaths.removeAll(keepingCapacity: true)
                let pendingSnapshot = activePending.count <= inlinePendingSnapshotLimit ? activePending : []
                sequence &+= 1
                let payload = DiskUsageProgress(
                    directoryURL: directoryURL,
                    completedItems: completed,
                    pendingDirectories: pendingSnapshot,
                    accumulatedBytes: accumulatedBytes,
                    discoveredDirectoryCount: dirCount,
                    discoveredFileCount: fileCount,
                    isDirectoryEnumerationFinished: enumerationFinished,
                    sequence: sequence,
                    addedPendingDirectories: added,
                    finishedDirectoryPaths: finished,
                    usesIncrementalPending: true
                )
                lock.unlock()

                if !shouldStop() {
                    onProgress(payload)
                }

                lock.lock()
                isEmitting = false
                let hasMore = hasPendingEmission && !shouldStop()
                lock.unlock()
                if !hasMore { return }
            }
        }

        func runWorkerLoop() {
            defer { group.leave() }
            while true {
                workCondition.lock()
                while pendingQueueHead >= pendingQueue.count && !enumerationCompleteForWorkers && !shouldStop() {
                    workCondition.wait(until: Date(timeIntervalSinceNow: 0.05))
                }
                if shouldStop() {
                    workCondition.unlock()
                    return
                }
                if pendingQueueHead >= pendingQueue.count {
                    // 队列空且枚举已结束
                    workCondition.unlock()
                    return
                }
                let task = pendingQueue[pendingQueueHead]
                pendingQueueHead += 1
                if pendingQueueHead >= 256 && pendingQueueHead * 2 >= pendingQueue.count {
                    pendingQueue.removeFirst(pendingQueueHead)
                    pendingQueueHead = 0
                }
                workCondition.unlock()

                let subURL = URL(fileURLWithPath: task.path)
                let bytes = resolver(subURL, deadline, childConcurrency, shouldStop)

                lock.lock()
                removeActivePendingLocked(task.path)
                if onProgress != nil {
                    bufferedFinishedDirPaths.append(task.path)
                    hasPendingEmission = true
                }
                if let bytes, !shouldStop() {
                    rawItems.append((name: task.name, path: task.path, isDirectory: true, bytes: bytes))
                    accumulatedBytes += bytes
                    if onProgress != nil {
                        bufferedCompletedItems.append(DiskUsageItem(
                            name: task.name,
                            path: task.path,
                            isDirectory: true,
                            bytes: bytes,
                            totalBytes: 0
                        ))
                    }
                }
                lock.unlock()

                drainProgressEmissions()
            }
        }

        func enqueueSubdirectories(_ dirs: [(name: String, path: String)]) {
            guard !dirs.isEmpty else { return }
            var workersToSpawn = 0
            workCondition.lock()
            pendingQueue.append(contentsOf: dirs)
            let queuedCount = pendingQueue.count - pendingQueueHead
            let desired = min(workerLimit, spawnedWorkers + queuedCount)
            if desired > spawnedWorkers {
                workersToSpawn = desired - spawnedWorkers
                spawnedWorkers = desired
            }
            workCondition.broadcast()
            workCondition.unlock()

            for _ in 0..<workersToSpawn {
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    runWorkerLoop()
                }
            }
        }

        func finishWorkerQueue() {
            workCondition.lock()
            enumerationCompleteForWorkers = true
            workCondition.broadcast()
            workCondition.unlock()
        }

        do {
            try BulkDirectoryAttributes.enumerateBatches(
                atPath: directoryURL.path,
                batchBufferSize: batchBufferSize,
                isCancelled: shouldStop
            ) { batch in
                var newlyDiscoveredDirs: [(name: String, path: String)] = []

                lock.lock()
                for entry in batch {
                    if shouldStop() { break }
                    let itemPath = (directoryURL.path as NSString).appendingPathComponent(entry.name)
                    if entry.isDirectory {
                        dirCount += 1
                        let pending = DiskUsageProgress.PendingDirectory(name: entry.name, path: itemPath)
                        activePendingIndex[itemPath] = activePending.count
                        activePending.append(pending)
                        if onProgress != nil {
                            bufferedAddedPending.append(pending)
                            hasPendingEmission = true
                        }
                        newlyDiscoveredDirs.append((name: entry.name, path: itemPath))
                    } else if entry.isRegularFile {
                        fileCount += 1
                        rawItems.append((name: entry.name, path: itemPath, isDirectory: false, bytes: entry.allocatedSize))
                        accumulatedBytes += entry.allocatedSize
                        if onProgress != nil {
                            bufferedCompletedItems.append(DiskUsageItem(
                                name: entry.name,
                                path: itemPath,
                                isDirectory: false,
                                bytes: entry.allocatedSize,
                                totalBytes: 0
                            ))
                            hasPendingEmission = true
                        }
                    }
                    // 忽略符号链接、套接字、管道等非目录且非普通文件的子项
                }
                lock.unlock()

                if !shouldStop() {
                    enqueueSubdirectories(newlyDiscoveredDirs)
                    drainProgressEmissions()
                }
            }
        } catch {
            finishWorkerQueue()
            group.wait()
            return nil
        }

        if shouldStop() {
            finishWorkerQueue()
            group.wait()
            return nil
        }

        finishWorkerQueue()

        lock.lock()
        enumerationFinished = true
        let hasPendingAfterEnumeration = !activePending.isEmpty
        if onProgress != nil && hasPendingAfterEnumeration {
            hasPendingEmission = true
        }
        lock.unlock()

        if hasPendingAfterEnumeration {
            // 枚举结束后若仍有慢子目录在扫，立刻同步枚举完成标记与进行中子目录
            drainProgressEmissions()
        }

        group.wait()
        drainProgressEmissions()

        if shouldStop() { return nil }

        lock.lock()
        var finalRawItems = rawItems
        let finalDirCount = dirCount
        let finalFileCount = fileCount
        lock.unlock()

        finalRawItems.sort {
            if $0.bytes != $1.bytes { return $0.bytes > $1.bytes }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }

        let totalBytes = finalRawItems.reduce(0) { $0 + $1.bytes }
        let items = finalRawItems.map { raw in
            DiskUsageItem(
                name: raw.name,
                path: raw.path,
                isDirectory: raw.isDirectory,
                bytes: raw.bytes,
                totalBytes: totalBytes
            )
        }

        return DiskUsageBreakdown(
            directoryURL: directoryURL,
            totalBytes: totalBytes,
            items: items,
            directDirectoryCount: finalDirCount,
            directFileCount: finalFileCount
        )
    }

    // MARK: - 探测与路径规范化

    /// 一次 `lstat` 判定目标类型：
    /// - 常规文件直接返回分配大小（微秒级，无需进缓存，修改立即反映）；
    /// - 真实目录返回元数据快照供缓存校验；
    /// - 符号链接、不存在或特殊文件返回 nil。
    public static func probe(atPath path: String) -> DiskUsageProbe? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        switch info.st_mode & S_IFMT {
        case S_IFREG:
            return .regularFile(bytes: Int64(info.st_blocks) * 512)
        case S_IFDIR:
            return .directory(stamp: DiskUsageStamp(
                device: info.st_dev,
                fileID: info.st_ino,
                mtimeSeconds: info.st_mtimespec.tv_sec,
                mtimeNanoseconds: info.st_mtimespec.tv_nsec
            ))
        default:
            return nil
        }
    }

    /// 规范化路径键，解析祖先符号链接（如 `/tmp` → `/private/tmp`）并去除结尾斜杠，
    /// 使缓存键与 FSEvents 上报的真实路径一致；路径不存在时退回标准路径。
    public static func canonicalPath(for url: URL) -> String {
        canonicalPath(forPath: url.standardizedFileURL.path)
    }

    public static func canonicalPath(forPath path: String) -> String {
        let trimmed = trimTrailingSlash(path)
        guard let resolved = realpath(trimmed, nil) else { return trimmed }
        defer { free(resolved) }
        return trimTrailingSlash(String(cString: resolved))
    }

    static func trimTrailingSlash(_ path: String) -> String {
        PathFormatter.trimmingTrailingSlashes(path)
    }

    // MARK: - 单文件

    /// 普通文件的分配大小。符号链接、目录、读不到时返回 nil
    static func regularFileAllocatedSize(atPath path: String) -> Int64? {
        guard case .regularFile(let bytes) = probe(atPath: path) else { return nil }
        return bytes
    }

    // MARK: - 目录

    static func directoryAllocatedBytes(
        at rootPath: String,
        deadline: Date?,
        concurrency: Int,
        isCancelled: @escaping () -> Bool
    ) -> Int64? {
        // 顶层子目录分片给并发线程；根目录自身这一层在当前线程处理
        guard let subdirs = immediateSubdirectories(of: rootPath) else { return nil }

        let lock = NSLock()
        let hardLinks = HardLinkTracker()
        var total: Int64 = 0
        var failed = false
        var cancelled = false
        var timedOut = false

        func record(cancelledNow: Bool, failedNow: Bool, timedOutNow: Bool) {
            lock.lock()
            deferred: do {
                if cancelledNow { cancelled = true }
                if failedNow { failed = true }
                if timedOutNow { timedOut = true }
            }
            lock.unlock()
        }

        /// 每个工作线程的停止条件：菜单关闭、超时、或已有分片失败/取消
        func shouldStop() -> Bool {
            if isCancelled() { return true }
            if let deadline, Date() >= deadline { return true }
            lock.lock()
            let stop = cancelled || timedOut || failed
            lock.unlock()
            return stop
        }

        let group = DispatchGroup()
        let semaphore = DispatchSemaphore(value: max(1, concurrency))

        for sub in subdirs {
            if shouldStop() { break }
            group.enter()
            semaphore.wait()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { semaphore.signal(); group.leave() }
                var acc: Int64 = 0
                let outcome = accumulate(path: sub, into: &acc, hardLinks: hardLinks, shouldStop: shouldStop)
                if outcome == .stopped { record(cancelledNow: true, failedNow: false, timedOutNow: false); return }
                if outcome == .failed { record(cancelledNow: false, failedNow: true, timedOutNow: false); return }
                lock.lock()
                let (sum, overflow) = total.addingReportingOverflow(acc)
                if overflow { failed = true } else { total = sum }
                lock.unlock()
            }
        }

        // 根目录这一层（含根下的普通文件）
        if !shouldStop() {
            var acc: Int64 = 0
            let outcome = accumulate(path: rootPath, into: &acc, hardLinks: hardLinks, shouldStop: shouldStop, descend: false)
            if outcome == .stopped { record(cancelledNow: true, failedNow: false, timedOutNow: false) }
            if outcome == .failed { record(cancelledNow: false, failedNow: true, timedOutNow: false) }
            lock.lock()
            let (sum, overflow) = total.addingReportingOverflow(acc)
            if overflow { failed = true } else { total = sum }
            lock.unlock()
        }

        group.wait()

        lock.lock()
        let wasCancelled = cancelled, wasFailed = failed, wasTimedOut = timedOut
        lock.unlock()

        if wasCancelled || wasFailed || wasTimedOut { return nil }
        if let deadline, Date() >= deadline { return nil }
        if isCancelled() { return nil }
        return total
    }

    /// 根目录下的直接子目录（不递归）。读不到根目录时返回 nil
    static func immediateSubdirectories(of path: String) -> [String]? {
        var result: [String] = []
        guard let entries = try? BulkDirectoryAttributes.entries(atPath: path) else { return nil }
        for entry in entries where entry.isDirectory {
            result.append(PathFormatter.joinPath(path, entry.name))
        }
        return result
    }

    enum AccumulateOutcome { case ok, stopped, failed }

    private struct HardLinkKey: Hashable {
        let device: dev_t
        let fileID: UInt64
    }

    /// 同一硬链接文件在目录树内只计一次磁盘占用（仅对 linkCount > 1 的文件加锁判重，常规文件零开销）。
    final class HardLinkTracker {
        private let lock = NSLock()
        private var seen: Set<HardLinkKey> = []

        func claim(device: dev_t, fileID: UInt64) -> Bool {
            let key = HardLinkKey(device: device, fileID: fileID)
            lock.lock()
            defer { lock.unlock() }
            return seen.insert(key).inserted
        }
    }

    /// 递归累加 `path` 下的普通文件分配大小。
    ///
    /// - Parameter descend: false 时只看该目录这一层的文件，子目录交给并发分片处理
    static func accumulate(
        path: String,
        into total: inout Int64,
        hardLinks: HardLinkTracker? = nil,
        shouldStop: @escaping () -> Bool,
        descend: Bool = true
    ) -> AccumulateOutcome {
        var stack = [path]
        while let dir = stack.popLast() {
            if shouldStop() { return .stopped }
            guard let entries = try? BulkDirectoryAttributes.entries(atPath: dir) else {
                // 单个子目录读不到（权限、已删除）不应让整棵树失败：访达同样会跳过
                if dir == path { return .failed }
                continue
            }
            for entry in entries {
                if entry.isDirectory {
                    if descend { stack.append(PathFormatter.joinPath(dir, entry.name)) }
                } else if entry.isRegularFile {
                    if entry.linkCount > 1, let hardLinks,
                       !hardLinks.claim(device: entry.device, fileID: entry.fileID) {
                        continue
                    }
                    let (sum, overflow) = total.addingReportingOverflow(entry.allocatedSize)
                    if overflow { return .failed }
                    total = sum
                }
            }
        }
        return .ok
    }
}

// MARK: - getattrlistbulk 批量读取目录项

/// 用 `getattrlistbulk` 一次系统调用读回整批目录项的名称、类型与分配大小。
///
/// 相比 `FileManager.enumerator`（每项一次 stat），这是目录大小统计能进到百毫秒级的关键。
enum BulkDirectoryAttributes {

    struct Entry {
        let name: String
        let device: dev_t
        let fileID: UInt64
        let linkCount: UInt32
        /// 分配大小（磁盘实际占用）。目录项为 0
        let allocatedSize: Int64
        let isDirectory: Bool
        let isRegularFile: Bool
    }

    enum BulkError: Error {
        case openFailed(errno: Int32)
        case notDirectory
    }

    /// 读取目录的直接子项（不含 . 与 ..）
    static func entries(atPath path: String) throws -> [Entry] {
        var result: [Entry] = []
        try enumerateBatches(atPath: path) { batch in
            result.append(contentsOf: batch)
        }
        return result
    }

    /// 按 `getattrlistbulk` 读取批次逐批交付直接子项（不含 . 与 ..），避免大目录必须读完才输出。
    static func enumerateBatches(
        atPath path: String,
        batchBufferSize: Int = 256 * 1024,
        isCancelled: () -> Bool = { false },
        onBatch: ([Entry]) -> Void
    ) throws {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw BulkError.openFailed(errno: errno) }
        defer { close(fd) }

        var attrList = attrlist()
        attrList.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        attrList.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
            | attrgroup_t(ATTR_CMN_NAME)
            | attrgroup_t(ATTR_CMN_DEVID)
            | attrgroup_t(ATTR_CMN_OBJTYPE)
            | attrgroup_t(ATTR_CMN_FILEID)
        attrList.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT)
            | attrgroup_t(ATTR_FILE_ALLOCSIZE)

        // 256 KiB 一批：经验值，再大对小目录是浪费，再小会多几次调用；下限 4 KiB 保证至少能装下单条长文件名
        let bufferSize = max(4 * 1024, batchBufferSize)
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 8)
        defer { buffer.deallocate() }

        while !isCancelled() {
            let count = withUnsafeMutablePointer(to: &attrList) { listPtr in
                getattrlistbulk(fd, listPtr, buffer, bufferSize, 0)
            }
            if count == 0 { break }              // 读完
            if count < 0 {
                if errno == EINTR { continue }
                throw BulkError.openFailed(errno: errno)
            }
            var batch: [Entry] = []
            batch.reserveCapacity(Int(count))
            var cursor = buffer
            for _ in 0..<count {
                // 缓冲区不保证 4/8 字节对齐，必须用 loadUnaligned，否则 arm64 上直接崩溃
                let entryLength = Int(cursor.loadUnaligned(as: UInt32.self))
                guard entryLength > 0 else { break }
                var field = cursor.advanced(by: MemoryLayout<UInt32>.size)
                let returned = field.loadUnaligned(as: attribute_set_t.self)
                field = field.advanced(by: MemoryLayout<attribute_set_t>.size)

                var name = ""
                if returned.commonattr & attrgroup_t(ATTR_CMN_NAME) != 0 {
                    let reference = field.loadUnaligned(as: attrreference_t.self)
                    let namePtr = field.advanced(by: Int(reference.attr_dataoffset))
                        .assumingMemoryBound(to: CChar.self)
                    name = String(cString: namePtr)
                    field = field.advanced(by: MemoryLayout<attrreference_t>.size)
                }

                var device: dev_t = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_DEVID) != 0 {
                    device = field.loadUnaligned(as: dev_t.self)
                    field = field.advanced(by: MemoryLayout<dev_t>.size)
                }

                var objectType: UInt32 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 {
                    objectType = field.loadUnaligned(as: UInt32.self)
                    field = field.advanced(by: MemoryLayout<fsobj_type_t>.size)
                }

                var fileID: UInt64 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_FILEID) != 0 {
                    fileID = field.loadUnaligned(as: UInt64.self)
                    field = field.advanced(by: MemoryLayout<UInt64>.size)
                }

                var linkCount: UInt32 = 1
                if returned.fileattr & attrgroup_t(ATTR_FILE_LINKCOUNT) != 0 {
                    linkCount = field.loadUnaligned(as: UInt32.self)
                    field = field.advanced(by: MemoryLayout<UInt32>.size)
                }

                var allocated: Int64 = 0
                if returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE) != 0 {
                    allocated = Int64(field.loadUnaligned(as: off_t.self))
                    field = field.advanced(by: MemoryLayout<off_t>.size)
                }

                if !name.isEmpty, name != ".", name != ".." {
                    batch.append(Entry(
                        name: name,
                        device: device,
                        fileID: fileID,
                        linkCount: linkCount,
                        allocatedSize: allocated,
                        isDirectory: objectType == UInt32(VDIR.rawValue),
                        isRegularFile: objectType == UInt32(VREG.rawValue)
                    ))
                }
                cursor = cursor.advanced(by: entryLength)
            }
            if !batch.isEmpty && !isCancelled() {
                onBatch(batch)
            }
        }
    }
}

// MARK: - 目录快照与结果缓存

/// 目录的轻量元数据快照（单次 `lstat` 取得）。
/// 用于在命中缓存前以微秒级开销校验目录未被替换且直属项未变化。
public struct DiskUsageStamp: Equatable {
    public let device: dev_t
    public let fileID: UInt64
    public let mtimeSeconds: Int
    public let mtimeNanoseconds: Int

    public init(device: dev_t, fileID: UInt64, mtimeSeconds: Int, mtimeNanoseconds: Int) {
        self.device = device
        self.fileID = fileID
        self.mtimeSeconds = mtimeSeconds
        self.mtimeNanoseconds = mtimeNanoseconds
    }

    /// 采集真实目录的元数据快照；非真实目录（含符号链接或不存在）返回 nil。
    public static func captureDirectory(atPath path: String) -> DiskUsageStamp? {
        guard case .directory(let stamp) = DiskUsage.probe(atPath: path) else { return nil }
        return stamp
    }
}

/// 单次 `lstat` 探测结果：区分常规文件（直接拿字节数）与真实目录（拿元数据快照）。
public enum DiskUsageProbe: Equatable {
    case regularFile(bytes: Int64)
    case directory(stamp: DiskUsageStamp)
}

/// 目录占用结果的进程内缓存（带有效期、目录快照校验与被动路径失效）。
///
/// 大目录扫一次要几秒，而用户常会「关掉菜单、又点开」：命中缓存就能立刻给出数字。
/// 配合外部 FSEvents 被动失效：只移除受变更路径影响的缓存条目，不主动重扫，
/// 下次右键时再按需重新统计。
public final class DiskUsageCache {

    private struct Item {
        let bytes: Int64
        let storedAt: Date
        let stamp: DiskUsageStamp?
    }

    private struct InvalidationRecord {
        let seq: UInt64
        let lowercasedPath: String
        let includeDescendants: Bool
    }

    private let lock = NSLock()
    private var items: [String: Item] = [:]
    private let capacity: Int
    private var eventSeq: UInt64 = 0
    private var fullResetSeq: UInt64 = 0
    private var recentInvalidations: [InvalidationRecord] = []
    private static let invalidationHistoryLimit = 128

    public init(capacity: Int = 128) {
        self.capacity = max(1, capacity)
    }

    /// 返回当前失效版本号；扫描前记录、扫描后传给 `store(..., ifNotInvalidatedSince:)`，
    /// 可防止扫描进行期间发生的变更结果被旧扫描覆盖回缓存。
    public func currentRevision() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return eventSeq
    }

    public func value(
        for path: String,
        ttl: TimeInterval,
        currentStamp: DiskUsageStamp? = nil,
        now: Date = Date()
    ) -> Int64? {
        let key = DiskUsage.trimTrailingSlash(path)
        lock.lock()
        defer { lock.unlock() }
        guard let item = items[key] else { return nil }
        if now.timeIntervalSince(item.storedAt) > ttl {
            items.removeValue(forKey: key)
            return nil
        }
        if let currentStamp, let storedStamp = item.stamp, storedStamp != currentStamp {
            items.removeValue(forKey: key)
            return nil
        }
        return item.bytes
    }

    /// 写入缓存。若指定了 `ifNotInvalidatedSince` 且期间存在影响该路径的失效事件，
    /// 则放弃写入并返回 false，避免过期扫描结果污染缓存。
    @discardableResult
    public func store(
        _ bytes: Int64,
        for path: String,
        stamp: DiskUsageStamp? = nil,
        ifNotInvalidatedSince startRevision: UInt64? = nil,
        now: Date = Date()
    ) -> Bool {
        let key = DiskUsage.trimTrailingSlash(path)
        lock.lock()
        defer { lock.unlock() }
        if let startRevision {
            if fullResetSeq > startRevision { return false }
            let lowerKey = key.lowercased()
            let invalidated = recentInvalidations.contains { record in
                record.seq > startRevision && Self.invalidationAffects(
                    cachedLowercased: lowerKey,
                    changedLowercased: record.lowercasedPath,
                    includeDescendants: record.includeDescendants
                )
            }
            if invalidated { return false }
        }
        if items.count >= capacity, items[key] == nil {
            // 容量满：丢掉最早写入的一项，避免无限增长
            if let oldest = items.min(by: { $0.value.storedAt < $1.value.storedAt })?.key {
                items.removeValue(forKey: oldest)
            }
        }
        items[key] = Item(bytes: bytes, storedAt: now, stamp: stamp)
        return true
    }

    /// 根据文件系统变更路径失效受影响的缓存条目，返回移除数量。
    /// - 总是移除变更路径本身及所有已缓存祖先目录（子目录变化会改变祖先总大小）；
    /// - `includeDescendants` 为 true 时（如 FSEvents `MustScanSubDirs` / `RootChanged`），
    ///   一并移除变更路径下的所有已缓存子孙目录。
    @discardableResult
    public func invalidate(changedPath: String, includeDescendants: Bool = false) -> Int {
        let normalized = DiskUsage.trimTrailingSlash(changedPath)
        guard !normalized.isEmpty else { return 0 }
        let lowerChanged = normalized.lowercased()

        lock.lock()
        defer { lock.unlock() }
        eventSeq &+= 1
        recentInvalidations.append(InvalidationRecord(
            seq: eventSeq,
            lowercasedPath: lowerChanged,
            includeDescendants: includeDescendants
        ))
        if recentInvalidations.count > Self.invalidationHistoryLimit {
            let evicted = recentInvalidations.removeFirst()
            fullResetSeq = max(fullResetSeq, evicted.seq)
        }

        let keysToRemove = items.keys.filter { key in
            Self.invalidationAffects(
                cachedLowercased: key.lowercased(),
                changedLowercased: lowerChanged,
                includeDescendants: includeDescendants
            )
        }
        for key in keysToRemove {
            items.removeValue(forKey: key)
        }
        return keysToRemove.count
    }

    public func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        eventSeq &+= 1
        fullResetSeq = eventSeq
        recentInvalidations.removeAll()
        items.removeAll()
    }

    /// 返回当前有效缓存条目的最小覆盖根目录集合，供 FSEvents 监听复用，
    /// 避免同一目录树下几十个子目录各自重复注册监听路径。
    public func coveringRoots(ttl: TimeInterval? = nil, now: Date = Date()) -> Set<String> {
        lock.lock()
        if let ttl {
            items = items.filter { now.timeIntervalSince($0.value.storedAt) <= ttl }
        }
        let keys = Array(items.keys)
        lock.unlock()
        return Self.coveringRoots(of: keys)
    }

    /// 从一组路径中提炼最小覆盖根目录集合（去掉已被祖先覆盖的子路径）。
    public static func coveringRoots(of paths: [String]) -> Set<String> {
        let normalized = paths
            .map(DiskUsage.trimTrailingSlash)
            .filter { !$0.isEmpty }
            .sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count < rhs.count }
                return lhs < rhs
            }

        var roots: [(original: String, lowercased: String)] = []
        for path in normalized {
            let lower = path.lowercased()
            let covered = roots.contains { existing in
                existing.lowercased == lower || isAncestor(existing.lowercased, of: lower)
            }
            if !covered {
                roots.append((path, lower))
            }
        }
        return Set(roots.map(\.original))
    }

    private static func invalidationAffects(
        cachedLowercased: String,
        changedLowercased: String,
        includeDescendants: Bool
    ) -> Bool {
        if cachedLowercased == changedLowercased { return true }
        if isAncestor(cachedLowercased, of: changedLowercased) { return true }
        if includeDescendants && isAncestor(changedLowercased, of: cachedLowercased) { return true }
        return false
    }

    static func isAncestor(_ ancestor: String, of path: String) -> Bool {
        if ancestor == "/" { return path.hasPrefix("/") && path != "/" }
        return path.hasPrefix(ancestor + "/")
    }
}

// MARK: - 在途任务

/// 一次目录占用计算任务：同一路径同时只有一个在算，调用方可以只等一小会儿就放弃，
/// 而任务本身继续跑完并写入缓存。
///
/// 为什么需要它：大目录（几十万文件）要算几秒，而右键菜单只能等 250 ms。若任务随调用方一起
/// 放弃，就永远算不出结果、缓存也永远建不起来——表现为「大目录永远不显示大小」。这里让任务
/// 独立于等待方存活：第一次请求超时返回，后台算完后写入缓存，下一次右键立刻命中。
public final class DiskUsageJob {

    /// 同一路径的在途任务：所有等待者各自持有信号量，任务完成时全部唤醒
    private final class Task {
        var waiters: [DispatchSemaphore] = []
        var resultBytes: Int64?
    }

    private static let lock = NSLock()
    private static var inFlight: [String: Task] = [:]

    /// 执行（或复用）一次计算。返回 nil 表示在 waitTimeout 内没能拿到结果。
    ///
    /// - Parameters:
    ///   - url: 要统计的路径
    ///   - path: 归一化后的缓存键
    ///   - stamp: 扫描前采集的目录元数据快照，用于缓存校验
    ///   - scanDeadline: 任务自身的计算截止时间
    ///   - waitTimeout: 调用方愿意等待的时间
    ///   - onStore: 结果成功写入缓存后的回调（例如同步 FSEvents 监听根目录）
    public static func run(
        url: URL,
        path: String,
        stamp: DiskUsageStamp? = nil,
        scanDeadline: Date?,
        waitTimeout: TimeInterval,
        cache: DiskUsageCache,
        cacheTTL: TimeInterval,
        queue: DispatchQueue = .global(qos: .userInitiated),
        onStore: (() -> Void)? = nil
    ) -> Int64? {
        let key = DiskUsage.trimTrailingSlash(path)
        if let cached = cache.value(for: key, ttl: cacheTTL, currentStamp: stamp) { return cached }

        let mySignal = DispatchSemaphore(value: 0)
        var isNewTask = false
        let task: Task

        lock.lock()
        if let existing = inFlight[key] {
            // 已有同一路径的任务在算：登记为等待者，避免重复扫盘
            existing.waiters.append(mySignal)
            task = existing
        } else {
            let created = Task()
            created.waiters.append(mySignal)
            inFlight[key] = created
            task = created
            isNewTask = true
        }
        lock.unlock()

        if isNewTask {
            queue.async {
                let startRevision = cache.currentRevision()
                let scanStamp = stamp ?? DiskUsageStamp.captureDirectory(atPath: url.path)
                let bytes = DiskUsage.allocatedBytes(at: url, deadline: scanDeadline)
                var stored = false
                if let bytes {
                    stored = cache.store(
                        bytes,
                        for: key,
                        stamp: scanStamp,
                        ifNotInvalidatedSince: startRevision
                    )
                }
                // 先记录结果并摘掉在途登记，再唤醒全部等待者
                lock.lock()
                task.resultBytes = bytes
                let waiters = inFlight.removeValue(forKey: key)?.waiters ?? []
                lock.unlock()
                for waiter in waiters { waiter.signal() }
                if stored { onStore?() }
            }
        }

        if mySignal.wait(timeout: .now() + waitTimeout) != .success {
            // 超时离开：把自己从等待者里摘掉，任务本身继续跑完并写缓存
            lock.lock()
            inFlight[key]?.waiters.removeAll { $0 === mySignal }
            lock.unlock()
            return cache.value(for: key, ttl: cacheTTL, currentStamp: stamp)
        }
        if let cached = cache.value(for: key, ttl: cacheTTL, currentStamp: stamp) {
            return cached
        }
        lock.lock()
        let fallback = task.resultBytes
        lock.unlock()
        return fallback
    }

    /// 仅供测试：清空在途状态
    public static func resetForTesting() {
        lock.lock()
        inFlight.removeAll()
        lock.unlock()
    }
}

// MARK: - 占用详情数据模型

public struct DiskUsageItem: Identifiable, Equatable {
    public let id: String
    public let name: String
    public let path: String
    public let isDirectory: Bool
    public let bytes: Int64
    public let formattedSize: String
    public let percentage: Double

    public init(name: String, path: String, isDirectory: Bool, bytes: Int64, totalBytes: Int64) {
        self.id = path
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.bytes = bytes
        self.formattedSize = DiskUsage.formatted(bytes)
        self.percentage = totalBytes > 0 ? min(1.0, max(0.0, Double(bytes) / Double(totalBytes))) : 0.0
    }
}

public struct DiskUsageProgress: Equatable {
    public struct PendingDirectory: Identifiable, Equatable {
        public let id: String
        public let name: String
        public let path: String

        public init(name: String, path: String) {
            self.id = path
            self.name = name
            self.path = path
        }
    }

    public let directoryURL: URL
    public let completedItems: [DiskUsageItem]
    public let pendingDirectories: [PendingDirectory]
    public let accumulatedBytes: Int64
    public let discoveredDirectoryCount: Int
    public let discoveredFileCount: Int
    public let isDirectoryEnumerationFinished: Bool
    /// 同一轮扫描内严格单调递增的事件序号（0 表示手工构造的兼容快照）。
    public let sequence: UInt64
    /// 增量模式下本批次新发现的待处理子目录。
    public let addedPendingDirectories: [PendingDirectory]
    /// 增量模式下本批次已结束（完成或不可读跳过）的子目录路径。
    public let finishedDirectoryPaths: [String]
    /// 是否由消费端按增量维护待处理目录集合（避免海量同级子目录每次拷贝全表）。
    public let usesIncrementalPending: Bool

    public init(
        directoryURL: URL,
        completedItems: [DiskUsageItem],
        pendingDirectories: [PendingDirectory],
        accumulatedBytes: Int64,
        discoveredDirectoryCount: Int,
        discoveredFileCount: Int,
        isDirectoryEnumerationFinished: Bool,
        sequence: UInt64 = 0,
        addedPendingDirectories: [PendingDirectory] = [],
        finishedDirectoryPaths: [String] = [],
        usesIncrementalPending: Bool = false
    ) {
        self.directoryURL = directoryURL
        self.completedItems = completedItems
        self.pendingDirectories = pendingDirectories
        self.accumulatedBytes = accumulatedBytes
        self.discoveredDirectoryCount = discoveredDirectoryCount
        self.discoveredFileCount = discoveredFileCount
        self.isDirectoryEnumerationFinished = isDirectoryEnumerationFinished
        self.sequence = sequence
        self.addedPendingDirectories = addedPendingDirectories
        self.finishedDirectoryPaths = finishedDirectoryPaths
        self.usesIncrementalPending = usesIncrementalPending
    }
}

public struct DiskUsageBreakdown: Equatable {
    public let directoryURL: URL
    public let totalBytes: Int64
    public let formattedTotalSize: String
    public let items: [DiskUsageItem]
    public let directDirectoryCount: Int
    public let directFileCount: Int

    public init(
        directoryURL: URL,
        totalBytes: Int64,
        items: [DiskUsageItem],
        directDirectoryCount: Int,
        directFileCount: Int
    ) {
        self.directoryURL = directoryURL
        self.totalBytes = totalBytes
        self.formattedTotalSize = DiskUsage.formatted(totalBytes)
        self.items = items
        self.directDirectoryCount = directDirectoryCount
        self.directFileCount = directFileCount
    }
}
