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
        partialReportInterval: TimeInterval = 0.14,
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
        let customResolver = directoryBytesResolver

        let lock = NSLock()
        var dirCount = 0
        var fileCount = 0
        var completedBytes: Int64 = 0
        var activePendingBytes: [String: Int64] = [:]
        var activePendingBytesTotal: Int64 = 0
        var maxReportedAccumulatedBytes: Int64 = 0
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
        var bufferedPendingBytes: [String: Int64] = [:]

        func removeActivePendingLocked(_ path: String) {
            if let prevBytes = activePendingBytes.removeValue(forKey: path) {
                activePendingBytesTotal -= prevBytes
            }
            bufferedPendingBytes.removeValue(forKey: path)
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
                let pendingBytes = bufferedPendingBytes
                bufferedPendingBytes.removeAll(keepingCapacity: true)
                let pendingSnapshot = activePending.count <= inlinePendingSnapshotLimit ? activePending : []
                let liveTotal = max(maxReportedAccumulatedBytes, completedBytes + activePendingBytesTotal)
                maxReportedAccumulatedBytes = liveTotal
                sequence &+= 1
                let payload = DiskUsageProgress(
                    directoryURL: directoryURL,
                    completedItems: completed,
                    pendingDirectories: pendingSnapshot,
                    accumulatedBytes: liveTotal,
                    discoveredDirectoryCount: dirCount,
                    discoveredFileCount: fileCount,
                    isDirectoryEnumerationFinished: enumerationFinished,
                    sequence: sequence,
                    addedPendingDirectories: added,
                    finishedDirectoryPaths: finished,
                    usesIncrementalPending: true,
                    pendingDirectoryBytes: pendingBytes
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

        func reportPartialDirectoryBytes(for path: String, partialBytes: Int64) {
            guard onProgress != nil, partialBytes > 0, !shouldStop() else { return }
            var shouldDrain = false
            lock.lock()
            if let idx = activePendingIndex[path] {
                let prev = activePendingBytes[path] ?? 0
                if partialBytes > prev {
                    activePendingBytes[path] = partialBytes
                    activePendingBytesTotal += (partialBytes - prev)
                    bufferedPendingBytes[path] = partialBytes
                    let existing = activePending[idx]
                    activePending[idx] = DiskUsageProgress.PendingDirectory(
                        name: existing.name,
                        path: existing.path,
                        partialBytes: partialBytes
                    )
                    hasPendingEmission = true
                    shouldDrain = true
                }
            }
            lock.unlock()
            if shouldDrain {
                drainProgressEmissions()
            }
        }

        func completeDirectChildDirectory(name: String, path: String, bytes: Int64?) {
            lock.lock()
            removeActivePendingLocked(path)
            if onProgress != nil {
                bufferedFinishedDirPaths.append(path)
                hasPendingEmission = true
            }
            if let bytes, !shouldStop() {
                rawItems.append((name: name, path: path, isDirectory: true, bytes: bytes))
                completedBytes += bytes
                if onProgress != nil {
                    bufferedCompletedItems.append(DiskUsageItem(
                        name: name,
                        path: path,
                        isDirectory: true,
                        bytes: bytes,
                        totalBytes: 0
                    ))
                }
            }
            lock.unlock()

            drainProgressEmissions()
        }

        // 生产路径：使用全局共享工作窃取池，所有一级子目录与任意深层子树共享 workerLimit 个线程，
        // 避免只剩最后一个大文件夹或单个深层子树时退化为单/双线程长尾串行。
        let sharedPool: SharedDirectoryScanPool? = customResolver == nil
            ? SharedDirectoryScanPool(
                workerLimit: workerLimit,
                partialReportInterval: partialReportInterval,
                shouldStop: shouldStop,
                onTreePartialBytes: onProgress != nil ? { tree, partial in
                    reportPartialDirectoryBytes(for: tree.path, partialBytes: partial)
                } : nil,
                onTreeFinished: { tree, bytes in
                    completeDirectChildDirectory(name: tree.name, path: tree.path, bytes: bytes)
                }
            )
            : nil

        // 测试注入路径：保留自定义 directoryBytesResolver 的有界 worker 池调度
        let customCondition = NSCondition()
        var customQueue: [(name: String, path: String)] = []
        var customQueueHead = 0
        var customEnumerationComplete = false
        var customSpawnedWorkers = 0
        let customGroup = DispatchGroup()

        func runCustomResolverWorkerLoop() {
            defer { customGroup.leave() }
            let childConcurrency = max(1, workerLimit / 2)
            while true {
                customCondition.lock()
                while customQueueHead >= customQueue.count && !customEnumerationComplete && !shouldStop() {
                    customCondition.wait(until: Date(timeIntervalSinceNow: 0.05))
                }
                if shouldStop() || customQueueHead >= customQueue.count {
                    customCondition.unlock()
                    return
                }
                let task = customQueue[customQueueHead]
                customQueueHead += 1
                if customQueueHead >= 256 && customQueueHead * 2 >= customQueue.count {
                    customQueue.removeFirst(customQueueHead)
                    customQueueHead = 0
                }
                customCondition.unlock()

                let subURL = URL(fileURLWithPath: task.path)
                let bytes = customResolver?(subURL, deadline, childConcurrency, shouldStop)
                completeDirectChildDirectory(name: task.name, path: task.path, bytes: bytes)
            }
        }

        func enqueueSubdirectories(_ dirs: [(name: String, path: String)]) {
            guard !dirs.isEmpty else { return }
            if let sharedPool {
                sharedPool.enqueueRoots(dirs)
                return
            }
            var workersToSpawn = 0
            customCondition.lock()
            customQueue.append(contentsOf: dirs)
            let queuedCount = customQueue.count - customQueueHead
            let desired = min(workerLimit, customSpawnedWorkers + queuedCount)
            if desired > customSpawnedWorkers {
                workersToSpawn = desired - customSpawnedWorkers
                customSpawnedWorkers = desired
            }
            customCondition.broadcast()
            customCondition.unlock()

            for _ in 0..<workersToSpawn {
                customGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    runCustomResolverWorkerLoop()
                }
            }
        }

        func finishWorkerQueue() {
            if let sharedPool {
                sharedPool.finishInput()
                return
            }
            customCondition.lock()
            customEnumerationComplete = true
            customCondition.broadcast()
            customCondition.unlock()
        }

        func waitAllWorkers() {
            if let sharedPool {
                sharedPool.waitAll()
            } else {
                customGroup.wait()
            }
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
                        completedBytes += entry.allocatedSize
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
            waitAllWorkers()
            return nil
        }

        if shouldStop() {
            finishWorkerQueue()
            waitAllWorkers()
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

        waitAllWorkers()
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

    // MARK: - FSEvents 噪声过滤（供详情窗与右键菜单缓存共享）

    /// `~/Library` 下由系统高频持续写入的易变目录；不应用于把 `~/Library` 整树缓存反复清零。
    private static let volatileLibrarySubdirectories: Set<String> = [
        "caches",
        "logs",
        "httpstorages",
        "saved application state",
        "cookies",
        "biome",
        "metadata",
    ]

    /// 规范化事件路径：解析已存在最长前缀的真实路径并拼回短命尾段，避免 `/var` 与 `/private/var` 不一致。
    public static func normalizedEventPath(_ path: String) -> String {
        let trimmed = URL(fileURLWithPath: path).standardizedFileURL.path
        if FileManager.default.fileExists(atPath: trimmed) {
            return canonicalPath(forPath: trimmed)
        }
        var current = URL(fileURLWithPath: trimmed)
        var tail: [String] = []
        while current.path != "/" && !FileManager.default.fileExists(atPath: current.path) {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            tail.append(current.lastPathComponent)
            current = parent
        }
        var resolved = URL(fileURLWithPath: canonicalPath(forPath: current.path))
        for part in tail.reversed() {
            resolved.appendPathComponent(part)
        }
        return resolved.path
    }

    /// SQLite 后台连接可能反复创建并移除空 WAL 和初始的 32 KiB 共享内存文件。
    /// 仅在同名主库存在时忽略这类事件，保留主库写入、非空 WAL 和共享内存增长提示。
    public static func isSQLiteBackgroundWrite(atPath path: String) -> Bool {
        guard path.hasSuffix("-shm") || path.hasSuffix("-wal") else { return false }
        let database = String(path.dropLast(4))
        guard ["sqlite", "sqlite3", "db", "db3"].contains((database as NSString).pathExtension.lowercased()),
              case .regularFile = probe(atPath: database) else { return false }
        switch probe(atPath: path) {
        case .regularFile(let bytes): return path.hasSuffix("-shm") ? bytes <= 32 * 1024 : bytes == 0
        case .directory: return false
        case nil: return true // 短命辅助文件可能在收到事件前就已消失。
        }
    }

    private static func isSameOrDescendant(_ path: String, of base: String) -> Bool {
        let lowerPath = path.lowercased()
        let lowerBase = base.lowercased()
        return lowerPath == lowerBase || lowerPath.hasPrefix(lowerBase == "/" ? "/" : lowerBase + "/")
    }

    /// 若 `event` 位于 `~/Library` 下的系统高频易变子目录内，返回该易变子目录的完整根路径。
    private static func volatileLibraryRoot(for event: String, homeLibrary: String) -> String? {
        guard isSameOrDescendant(event, of: homeLibrary) else { return nil }
        let prefixLen = homeLibrary == "/" ? 1 : homeLibrary.count + 1
        guard event.count > prefixLen,
              let first = event.dropFirst(prefixLen).split(separator: "/").first,
              volatileLibrarySubdirectories.contains(first.lowercased()) else {
            return nil
        }
        return (homeLibrary as NSString).appendingPathComponent(String(first))
    }

    /// 判断一条文件系统变更事件是否应影响被监听/缓存的 `rootPath`。
    /// - 浏览或缓存主目录（或其上级）时忽略 `~/Library` 后台写入；
    /// - 忽略子路径中的隐藏组件（如 `.DS_Store`、`.git`、`.Trash`），主动观察隐藏目录内部时除外；
    /// - 忽略多级子目录内的 SQLite 后台辅助文件活动；
    /// - `ignoreLibraryVolatileSubtrees` 为 true 时（右键缓存监听器），对 `~/Library` 同样忽略系统高频缓存/日志目录；
    /// - `alreadyNormalized` 为 true 时跳过重复 `realpath` 系统调用（供已归一化路径的高频过滤复用）。
    public static func isRelevantChange(
        eventPath: String,
        watching rootPath: String,
        homePath: String,
        ignoreLibraryVolatileSubtrees: Bool = false,
        alreadyNormalized: Bool = false
    ) -> Bool {
        let root = alreadyNormalized ? rootPath : normalizedEventPath(rootPath)
        let home = alreadyNormalized ? homePath : normalizedEventPath(homePath)
        let event = alreadyNormalized ? eventPath : normalizedEventPath(eventPath)
        let homeLibrary = home == "/" ? "/Library" : home + "/Library"

        if !isSameOrDescendant(root, of: homeLibrary) && isSameOrDescendant(event, of: homeLibrary) {
            return false
        }
        if ignoreLibraryVolatileSubtrees,
           let volatileRoot = volatileLibraryRoot(for: event, homeLibrary: homeLibrary),
           !isSameOrDescendant(root, of: volatileRoot) {
            return false
        }
        if event.lowercased() != root.lowercased() && isSameOrDescendant(event, of: root) {
            let prefixLength = root == "/" ? 1 : root.count + 1
            let relative = event.dropFirst(prefixLength)
            if relative.split(separator: "/").contains(where: { $0.hasPrefix(".") }) {
                return false
            }
            if relative.contains("/"), isSQLiteBackgroundWrite(atPath: event) {
                return false
            }
        }
        return true
    }

    /// 判断变更路径是否属于后台高频噪声（用于未命中任何已缓存路径时决定是否跳过 `recentInvalidations` 记录，
    /// 避免系统后台写入撑爆失效队列触发全量回退）。
    public static func isBackgroundCacheNoise(
        eventPath: String,
        homePath: String,
        alreadyNormalized: Bool = false
    ) -> Bool {
        let event = alreadyNormalized ? eventPath : normalizedEventPath(eventPath)
        let home = alreadyNormalized ? homePath : normalizedEventPath(homePath)
        let homeLibrary = home == "/" ? "/Library" : home + "/Library"

        if event.split(separator: "/").contains(where: { $0.hasPrefix(".") }) {
            return true
        }
        if isSQLiteBackgroundWrite(atPath: event) {
            return true
        }
        return volatileLibraryRoot(for: event, homeLibrary: homeLibrary) != nil
    }

    // MARK: - 单文件

    /// 普通文件的分配大小。符号链接、目录、读不到时返回 nil
    static func regularFileAllocatedSize(atPath path: String) -> Int64? {
        guard case .regularFile(let bytes) = probe(atPath: path) else { return nil }
        return bytes
    }

    // MARK: - 目录（全局共享工作窃取池）

    static func directoryAllocatedBytes(
        at rootPath: String,
        deadline: Date?,
        concurrency: Int,
        isCancelled: @escaping () -> Bool,
        partialReportInterval: TimeInterval = 0.14,
        onPartialBytes: ((Int64) -> Void)? = nil
    ) -> Int64? {
        func shouldStop() -> Bool {
            if isCancelled() { return true }
            if let deadline, Date() >= deadline { return true }
            return false
        }
        if shouldStop() { return nil }

        let resultLock = NSLock()
        var finalBytes: Int64?
        let pool = SharedDirectoryScanPool(
            workerLimit: max(1, concurrency),
            partialReportInterval: partialReportInterval,
            shouldStop: shouldStop,
            onTreePartialBytes: onPartialBytes != nil ? { _, partial in
                onPartialBytes?(partial)
            } : nil,
            onTreeFinished: { _, bytes in
                resultLock.lock()
                finalBytes = bytes
                resultLock.unlock()
            }
        )
        pool.enqueueRoots([(name: (rootPath as NSString).lastPathComponent, path: rootPath)])
        pool.finishInput()
        pool.waitAll()

        if shouldStop() { return nil }
        resultLock.lock()
        let result = finalBytes
        resultLock.unlock()
        return result
    }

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

    /// 全局共享有界工作窃取扫描池：
    /// - 所有一级子目录及其任意深度的子目录共享同一组 `workerLimit` 个工作线程；
    /// - worker 优先在本地 LIFO 栈无锁深度优先扫描，保持极低锁争用与 O(深度) 内存；
    /// - 当有空闲 worker 或共享队列任务偏少时，从本地栈底（较浅层的更大子树）切分子目录喂入共享队列，
    ///   使最后剩下的大文件夹或深层单链子树也能自动吃满全部并发度。
    private final class SharedDirectoryScanPool {
        final class TreeState {
            let name: String
            let path: String
            let hardLinks = HardLinkTracker()

            private let lock = NSLock()
            private var remainingTasks: Int = 1
            private var totalBytes: Int64 = 0
            private var failed: Bool = false
            private var lastReportTime: CFAbsoluteTime = 0

            init(name: String, path: String) {
                self.name = name
                self.path = path
            }

            func addSpawnedTasks(_ count: Int) {
                guard count > 0 else { return }
                lock.lock()
                remainingTasks += count
                lock.unlock()
            }

            func addPartialBytes(_ delta: Int64, reportInterval: TimeInterval, wantsReport: Bool) -> Int64? {
                guard delta > 0 else { return nil }
                lock.lock()
                defer { lock.unlock() }
                if failed { return nil }
                let (sum, overflow) = totalBytes.addingReportingOverflow(delta)
                if overflow {
                    failed = true
                    return nil
                }
                totalBytes = sum
                guard wantsReport else { return nil }
                let now = CFAbsoluteTimeGetCurrent()
                if reportInterval <= 0 || now - lastReportTime >= reportInterval {
                    lastReportTime = now
                    return totalBytes
                }
                return nil
            }

            func completeTask(remainingDelta: Int64, failedNow: Bool) -> (completed: Bool, finalBytes: Int64?) {
                lock.lock()
                defer { lock.unlock() }
                if failedNow {
                    failed = true
                } else if remainingDelta > 0 && !failed {
                    let (sum, overflow) = totalBytes.addingReportingOverflow(remainingDelta)
                    if overflow {
                        failed = true
                    } else {
                        totalBytes = sum
                    }
                }
                remainingTasks -= 1
                if remainingTasks == 0 {
                    return (true, failed ? nil : totalBytes)
                }
                return (false, nil)
            }
        }

        private struct WorkItem {
            let tree: TreeState
            let path: String
            let isTreeRoot: Bool
        }

        private let workerLimit: Int
        private let partialReportInterval: TimeInterval
        private let shouldStop: () -> Bool
        private let onTreePartialBytes: ((TreeState, Int64) -> Void)?
        private let onTreeFinished: (TreeState, Int64?) -> Void

        private let workCondition = NSCondition()
        private var sharedQueue: [WorkItem] = []
        private var queueHead = 0
        private var activeWorkItems = 0
        private var idleWorkers = 0
        private var spawnedWorkers = 0
        private var inputClosed = false
        private let group = DispatchGroup()

        init(
            workerLimit: Int,
            partialReportInterval: TimeInterval,
            shouldStop: @escaping () -> Bool,
            onTreePartialBytes: ((TreeState, Int64) -> Void)?,
            onTreeFinished: @escaping (TreeState, Int64?) -> Void
        ) {
            self.workerLimit = max(1, workerLimit)
            self.partialReportInterval = partialReportInterval
            self.shouldStop = shouldStop
            self.onTreePartialBytes = onTreePartialBytes
            self.onTreeFinished = onTreeFinished
        }

        func enqueueRoots(_ dirs: [(name: String, path: String)]) {
            guard !dirs.isEmpty else { return }
            let items = dirs.map {
                WorkItem(tree: TreeState(name: $0.name, path: $0.path), path: $0.path, isTreeRoot: true)
            }
            enqueueWorkItems(items)
        }

        func finishInput() {
            workCondition.lock()
            inputClosed = true
            workCondition.broadcast()
            workCondition.unlock()
        }

        func waitAll() {
            group.wait()
        }

        private func enqueueWorkItems(_ items: [WorkItem]) {
            guard !items.isEmpty else { return }
            var workersToSpawn = 0
            workCondition.lock()
            sharedQueue.append(contentsOf: items)
            activeWorkItems += items.count
            let queuedCount = sharedQueue.count - queueHead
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
                    self.runWorkerLoop()
                }
            }
        }

        private func shouldShareWork() -> Bool {
            guard workerLimit > 1 else { return false }
            workCondition.lock()
            let need = idleWorkers > 0
                || spawnedWorkers < workerLimit
                || (sharedQueue.count - queueHead) < workerLimit * 2
            workCondition.unlock()
            return need
        }

        private func finishWorkItem() {
            workCondition.lock()
            activeWorkItems -= 1
            if inputClosed && activeWorkItems == 0 {
                workCondition.broadcast()
            }
            workCondition.unlock()
        }

        private func runWorkerLoop() {
            defer { group.leave() }
            while true {
                workCondition.lock()
                while queueHead >= sharedQueue.count {
                    if shouldStop() || (inputClosed && activeWorkItems == 0) {
                        workCondition.unlock()
                        return
                    }
                    idleWorkers += 1
                    workCondition.wait(until: Date(timeIntervalSinceNow: 0.05))
                    idleWorkers -= 1
                }
                if shouldStop() {
                    workCondition.unlock()
                    return
                }
                let item = sharedQueue[queueHead]
                queueHead += 1
                if queueHead >= 256 && queueHead * 2 >= sharedQueue.count {
                    sharedQueue.removeFirst(queueHead)
                    queueHead = 0
                }
                workCondition.unlock()

                processWorkItem(item)
                finishWorkItem()
            }
        }

        private func shareSubdirectories(from localStack: inout [String], tree: TreeState) {
            let shareCount = max(1, min(localStack.count / 2, workerLimit * 2))
            let stolenPaths = Array(localStack.prefix(shareCount))
            localStack.removeFirst(shareCount)
            // 严格先增 tree.remainingTasks 并解锁，再入共享队列，杜绝嵌套锁与提前归零
            tree.addSpawnedTasks(shareCount)
            enqueueWorkItems(stolenPaths.map {
                WorkItem(tree: tree, path: $0, isTreeRoot: false)
            })
        }

        private func processWorkItem(_ item: WorkItem) {
            let tree = item.tree
            let wantsReport = onTreePartialBytes != nil
            var localStack: [String] = [item.path]
            var unreportedDelta: Int64 = 0
            var dirsSinceReportCheck = 0
            var shareCooldown = 0
            var lastLocalReportTime: CFAbsoluteTime = wantsReport ? CFAbsoluteTimeGetCurrent() : 0
            let byteFlushThreshold: Int64 = 16 * 1024 * 1024
            var failedNow = false
            var isFirstDir = true

            while let dir = localStack.popLast() {
                if shouldStop() { return }

                guard let entries = try? BulkDirectoryAttributes.entries(atPath: dir) else {
                    // 仅一级目录根本身不可读才判整棵树失败；内部个别无权子目录安全跳过
                    if isFirstDir && item.isTreeRoot {
                        failedNow = true
                        break
                    }
                    isFirstDir = false
                    continue
                }
                let wasFirstDir = isFirstDir
                isFirstDir = false

                var dirBytes: Int64 = 0
                for entry in entries {
                    if entry.isDirectory {
                        localStack.append(PathFormatter.joinPath(dir, entry.name))
                    } else if entry.isRegularFile {
                        if entry.linkCount > 1,
                           !tree.hardLinks.claim(device: entry.device, fileID: entry.fileID) {
                            continue
                        }
                        let (sum, overflow) = dirBytes.addingReportingOverflow(entry.allocatedSize)
                        if overflow {
                            failedNow = true
                            break
                        }
                        dirBytes = sum
                    }
                }
                if failedNow { break }

                if dirBytes > 0 {
                    let (nextDelta, overflow) = unreportedDelta.addingReportingOverflow(dirBytes)
                    if overflow {
                        failedNow = true
                        break
                    }
                    unreportedDelta = nextDelta
                    if wantsReport {
                        dirsSinceReportCheck += 1
                        if partialReportInterval <= 0 || dirsSinceReportCheck >= 16 || unreportedDelta >= byteFlushThreshold {
                            dirsSinceReportCheck = 0
                            let now = CFAbsoluteTimeGetCurrent()
                            if partialReportInterval <= 0 || now - lastLocalReportTime >= partialReportInterval {
                                lastLocalReportTime = now
                                let deltaToFlush = unreportedDelta
                                unreportedDelta = 0
                                if let snapshot = tree.addPartialBytes(
                                    deltaToFlush,
                                    reportInterval: partialReportInterval,
                                    wantsReport: true
                                ), !shouldStop() {
                                    onTreePartialBytes?(tree, snapshot)
                                }
                            }
                        }
                    }
                }

                // 本地栈有多个待扫子目录时，仅在有空闲 worker 或共享队列偏浅时从栈底（较浅大子树）切分出去；
                // 全核满载且队列充足时进入 8 目录冷却，避免无谓锁检查。
                if workerLimit > 1 && localStack.count >= 2 {
                    if !wasFirstDir && shareCooldown > 0 {
                        shareCooldown -= 1
                    } else if shouldShareWork() {
                        shareCooldown = 0
                        shareSubdirectories(from: &localStack, tree: tree)
                    } else {
                        shareCooldown = 8
                    }
                }
            }

            if shouldStop() { return }

            // 若有残余字节且未失败，先触发一次部分字节上报再收尾（当同树还有其他分片在跑时可及时更新进度）
            var remainingToCommit = unreportedDelta
            if !failedNow && wantsReport && remainingToCommit > 0 {
                if let snapshot = tree.addPartialBytes(
                    remainingToCommit,
                    reportInterval: partialReportInterval,
                    wantsReport: true
                ), !shouldStop() {
                    onTreePartialBytes?(tree, snapshot)
                }
                remainingToCommit = 0
            }

            let completion = tree.completeTask(remainingDelta: remainingToCommit, failedNow: failedNow)
            if completion.completed && !shouldStop() {
                onTreeFinished(tree, completion.finalBytes)
            }
        }
    }
}

// MARK: - 通用静态根工作窃取池（供代码行数统计、Git 仓库扫描复用）

/// 轻量有界工作窃取池：worker 优先本地无锁 DFS，仅在存在空闲线程或共享队列偏浅时，
/// 由 `tryShare` 从本地栈底（较浅层大子树）切分任务喂给其他线程。
final class WorkStealingPool<Item> {
    private let workerLimit: Int
    private let shouldStop: () -> Bool
    private let condition = NSCondition()
    private var queue: [Item] = []
    private var head = 0
    private var activeItems = 0
    private var idleWorkers = 0
    private var spawnedWorkers = 0
    private let group = DispatchGroup()

    init(workerLimit: Int, shouldStop: @escaping () -> Bool) {
        self.workerLimit = max(1, workerLimit)
        self.shouldStop = shouldStop
    }

    func run(
        initialItems: [Item],
        worker: @escaping (Item, _ shareIfNeeded: (_ stack: inout [Item], _ cooldown: inout Int, _ forceCheck: Bool) -> Void) -> Void
    ) {
        guard !initialItems.isEmpty, !shouldStop() else { return }
        enqueue(initialItems, worker: worker)
        group.wait()
    }

    private func enqueue(
        _ items: [Item],
        worker: @escaping (Item, _ shareIfNeeded: (_ stack: inout [Item], _ cooldown: inout Int, _ forceCheck: Bool) -> Void) -> Void
    ) {
        guard !items.isEmpty else { return }
        var toSpawn = 0
        condition.lock()
        queue.append(contentsOf: items)
        activeItems += items.count
        let queued = queue.count - head
        let desired = min(workerLimit, spawnedWorkers + queued)
        if desired > spawnedWorkers {
            toSpawn = desired - spawnedWorkers
            spawnedWorkers = desired
        }
        condition.broadcast()
        condition.unlock()

        for _ in 0..<toSpawn {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                self.runLoop(worker: worker)
            }
        }
    }

    private func needsMoreSharedWork() -> Bool {
        guard workerLimit > 1 else { return false }
        condition.lock()
        let need = idleWorkers > 0
            || spawnedWorkers < workerLimit
            || (queue.count - head) < workerLimit * 2
        condition.unlock()
        return need
    }

    private func runLoop(
        worker: @escaping (Item, _ shareIfNeeded: (_ stack: inout [Item], _ cooldown: inout Int, _ forceCheck: Bool) -> Void) -> Void
    ) {
        defer { group.leave() }
        let shareHelper: (_ stack: inout [Item], _ cooldown: inout Int, _ forceCheck: Bool) -> Void = { stack, cooldown, forceCheck in
            guard self.workerLimit > 1, stack.count >= 2 else { return }
            if !forceCheck && cooldown > 0 {
                cooldown -= 1
                return
            }
            if self.needsMoreSharedWork() {
                cooldown = 0
                let shareCount = max(1, min(stack.count / 2, self.workerLimit * 2))
                let stolen = Array(stack.prefix(shareCount))
                stack.removeFirst(shareCount)
                self.enqueue(stolen, worker: worker)
            } else {
                cooldown = 8
            }
        }

        while true {
            condition.lock()
            while head >= queue.count {
                if shouldStop() || activeItems == 0 {
                    condition.unlock()
                    return
                }
                idleWorkers += 1
                condition.wait(until: Date(timeIntervalSinceNow: 0.05))
                idleWorkers -= 1
            }
            if shouldStop() {
                condition.unlock()
                return
            }
            let item = queue[head]
            head += 1
            if head >= 256 && head * 2 >= queue.count {
                queue.removeFirst(head)
                head = 0
            }
            condition.unlock()

            worker(item, shareHelper)

            condition.lock()
            activeItems -= 1
            if activeItems == 0 {
                condition.broadcast()
            }
            condition.unlock()
        }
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
        let originalPath: String
        let lowercasedPath: String
        let includeDescendants: Bool
    }

    private let lock = NSLock()
    private var items: [String: Item] = [:]
    private let capacity: Int
    private let changeFilter: ((_ eventPath: String, _ cachedPath: String) -> Bool)?
    private let backgroundNoiseFilter: ((_ eventPath: String) -> Bool)?
    private var eventSeq: UInt64 = 0
    private var fullResetSeq: UInt64 = 0
    private var recentInvalidations: [InvalidationRecord] = []
    private static let invalidationHistoryLimit = 128

    public init(
        capacity: Int = 128,
        changeFilter: ((_ eventPath: String, _ cachedPath: String) -> Bool)? = nil,
        backgroundNoiseFilter: ((_ eventPath: String) -> Bool)? = nil
    ) {
        self.capacity = max(1, capacity)
        self.changeFilter = changeFilter
        self.backgroundNoiseFilter = backgroundNoiseFilter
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
                record.seq > startRevision
                    && Self.invalidationAffects(
                        cachedLowercased: lowerKey,
                        changedLowercased: record.lowercasedPath,
                        includeDescendants: record.includeDescendants
                    )
                    && (changeFilter?(record.originalPath, key) ?? true)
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
        let normalized = DiskUsage.trimTrailingSlash(DiskUsage.normalizedEventPath(changedPath))
        guard !normalized.isEmpty else { return 0 }
        let lowerChanged = normalized.lowercased()

        lock.lock()
        defer { lock.unlock() }

        let keysToRemove = items.keys.filter { key in
            Self.invalidationAffects(
                cachedLowercased: key.lowercased(),
                changedLowercased: lowerChanged,
                includeDescendants: includeDescendants
            ) && (changeFilter?(normalized, key) ?? true)
        }

        // 若该路径属于后台噪声且没有命中任何受影响的缓存条目，则不推进失效序号，
        // 避免系统高频后台写入挤爆 128 条历史队列触发误伤全量失效。
        if keysToRemove.isEmpty, backgroundNoiseFilter?(normalized) == true {
            return 0
        }

        eventSeq &+= 1
        recentInvalidations.append(InvalidationRecord(
            seq: eventSeq,
            originalPath: normalized,
            lowercasedPath: lowerChanged,
            includeDescendants: includeDescendants
        ))
        if recentInvalidations.count > Self.invalidationHistoryLimit {
            let evicted = recentInvalidations.removeFirst()
            fullResetSeq = max(fullResetSeq, evicted.seq)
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
    ///   - forceBreakdown: 为 true 时即使总字节缓存已命中也补算一次直接子项明细（仍复用在途任务）
    ///   - onStore: 结果成功写入缓存后的回调（例如同步 FSEvents 监听根目录）
    ///   - onBreakdown: 当调用方提供此回调时改走 `inspectDirectChildren`，一次扫描同时产出总大小与直接子项明细
    public static func run(
        url: URL,
        path: String,
        stamp: DiskUsageStamp? = nil,
        scanDeadline: Date?,
        waitTimeout: TimeInterval,
        cache: DiskUsageCache,
        cacheTTL: TimeInterval,
        queue: DispatchQueue = .global(qos: .userInitiated),
        forceBreakdown: Bool = false,
        onStore: (() -> Void)? = nil,
        onBreakdown: ((DiskUsageBreakdown, DiskUsageStamp?, UInt64) -> Void)? = nil
    ) -> Int64? {
        let key = DiskUsage.trimTrailingSlash(path)
        if !forceBreakdown,
           let cached = cache.value(for: key, ttl: cacheTTL, currentStamp: stamp) {
            return cached
        }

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
                let breakdown: DiskUsageBreakdown?
                let bytes: Int64?
                if onBreakdown != nil {
                    breakdown = DiskUsage.inspectDirectChildren(at: url, deadline: scanDeadline)
                    bytes = breakdown?.totalBytes
                } else {
                    breakdown = nil
                    bytes = DiskUsage.allocatedBytes(at: url, deadline: scanDeadline)
                }
                var stored = false
                if let bytes {
                    let finalStamp = DiskUsageStamp.captureDirectory(atPath: url.path) ?? scanStamp
                    stored = cache.store(
                        bytes,
                        for: key,
                        stamp: finalStamp,
                        ifNotInvalidatedSince: startRevision
                    )
                }
                // 先记录结果并摘掉在途登记，写入明细回调后再唤醒等待者，确保菜单刚拿到数字时详情窗缓存已就绪
                lock.lock()
                task.resultBytes = bytes
                let waiters = inFlight.removeValue(forKey: key)?.waiters ?? []
                lock.unlock()
                if let breakdown {
                    onBreakdown?(breakdown, scanStamp, startRevision)
                }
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
        /// 扫描进行中已累计的近似字节数（0 表示尚未有增量回报）
        public let partialBytes: Int64

        public init(name: String, path: String, partialBytes: Int64 = 0) {
            self.id = path
            self.name = name
            self.path = path
            self.partialBytes = partialBytes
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
    /// 本批次中扫描进行中子目录的最新累计字节映射（path -> partialBytes），单调递增。
    public let pendingDirectoryBytes: [String: Int64]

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
        usesIncrementalPending: Bool = false,
        pendingDirectoryBytes: [String: Int64] = [:]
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
        self.pendingDirectoryBytes = pendingDirectoryBytes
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
