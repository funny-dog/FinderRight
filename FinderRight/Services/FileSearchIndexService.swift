import AppKit
import Combine
import CoreServices
import Darwin
import FinderRightKit

/// 轻量化读写锁，保障并发搜索不阻塞且增量写入互斥。
private final class RWLock {
    private var lock = pthread_rwlock_t()

    init() {
        pthread_rwlock_init(&lock, nil)
    }

    deinit {
        pthread_rwlock_destroy(&lock)
    }

    func read<T>(_ body: () -> T) -> T {
        pthread_rwlock_rdlock(&lock)
        defer { pthread_rwlock_unlock(&lock) }
        return body()
    }

    func write<T>(_ body: () -> T) -> T {
        pthread_rwlock_wrlock(&lock)
        defer { pthread_rwlock_unlock(&lock) }
        return body()
    }
}

/// 主程序后台文件索引服务：冷扫（`getattrlistbulk` 并发）、`FSEvents` 实时增量、`FRIDX003` 快照持久化。
///
/// `init` 不触发扫盘与监听（保证单元测试无副作用），仅在 `start()` 或用户主动切换时运行。
final class FileSearchIndexService: ObservableObject {
    static let shared = FileSearchIndexService()

    enum State: Equatable {
        case disabled
        case loadingCache
        case indexing(scanned: Int)
        case ready(count: Int, lastUpdated: Date)
        case watchFailed(count: Int, lastUpdated: Date)

        var isBusy: Bool {
            switch self {
            case .loadingCache, .indexing: return true
            case .disabled, .ready, .watchFailed: return false
            }
        }

        var isWatchFailed: Bool {
            if case .watchFailed = self { return true }
            return false
        }

        var statusText: String {
            switch self {
            case .disabled:
                return NSLocalizedString("索引已关闭", comment: "")
            case .loadingCache:
                return NSLocalizedString("正在加载索引…", comment: "")
            case .indexing(let count):
                return String(format: NSLocalizedString("正在索引 %d 项…", comment: ""), count)
            case .ready(let count, _):
                return String(format: NSLocalizedString("已索引 %d 项", comment: ""), count)
            case .watchFailed(let count, _):
                return String(format: NSLocalizedString("已索引 %d 项（实时监听失败）", comment: ""), count)
            }
        }
    }

    @Published private(set) var isEnabled: Bool
    @Published private(set) var includeHiddenDirectories: Bool
    @Published private(set) var state: State
    @Published private(set) var indexedCount: Int = 0
    @Published private(set) var indexRevision: UInt64 = 0
    @Published private(set) var snapshotByteCount: Int64 = 0
    @Published private(set) var estimatedMemoryBytes: Int64 = 0
    @Published private(set) var hasFullDiskAccess: Bool = false

    private let config: SharedConfig
    private let snapshotURL: URL
    private let homePath: String
    private let roots: [String]
    private let visiblePathMatcher: FileSearchIndexPolicy.PathMatcher
    private let hiddenPathMatcher: FileSearchIndexPolicy.PathMatcher
    private let eventDebounceInterval: TimeInterval
    private let fullRebuildDebounceInterval: TimeInterval
    private let eventStreamStarter: ((_ since: UInt64) -> Bool)?

    private let rwLock = RWLock()
    private var index: FileSearchIndex?
    private var lastEventId: UInt64 = UInt64(kFSEventStreamEventIdSinceNow)
    private var isDirty = false
    private var needsFullRebuildPending = false
    private var lastSnapshotSaveDate = Date.distantPast

    private let generationLock = NSLock()
    private var buildGeneration: UInt64 = 0
    private var started = false
    private var enabledSetting: Bool
    private var includeHiddenSetting: Bool

    private let workQueue = DispatchQueue(label: "com.finderright.app.fileSearchIndex.work", qos: .utility)
    private let fsEventQueue = DispatchQueue(label: "com.finderright.app.fileSearchIndex.fsevents", qos: .utility)
    private var eventStream: FSEventStreamRef?
    private var streamGeneration: UInt64 = 0
    private var pendingEventPaths: [String: Bool] = [:]
    private var pendingMaxEventId: UInt64 = 0
    private var pendingDrainWork: DispatchWorkItem?
    private var pendingDrainIsIdleOnly = false
    private var pendingFullRebuildWork: DispatchWorkItem?

    init(
        config: SharedConfig = .shared,
        snapshotURL: URL? = nil,
        homePath: String? = nil,
        roots: [String]? = nil,
        eventDebounceInterval: TimeInterval = 0.25,
        fullRebuildDebounceInterval: TimeInterval = 2.0,
        eventStreamStarter: ((_ since: UInt64) -> Bool)? = nil
    ) {
        self.config = config
        self.snapshotURL = snapshotURL ?? IPCBridge.rootDirectory.appendingPathComponent("file-search-index.bin")
        let home = homePath ?? IPCBridge.realUserHomeDirectory.path
        self.homePath = FileSearchIndexPolicy.normalizePath(home)
        self.roots = (roots ?? FileSearchIndexPolicy.defaultRoots(home: self.homePath)).map(FileSearchIndexPolicy.normalizePath)
        self.visiblePathMatcher = FileSearchIndexPolicy.PathMatcher(
            roots: self.roots,
            home: self.homePath,
            includeHiddenDirectories: false
        )
        self.hiddenPathMatcher = FileSearchIndexPolicy.PathMatcher(
            roots: self.roots,
            home: self.homePath,
            includeHiddenDirectories: true
        )
        self.eventDebounceInterval = max(0, eventDebounceInterval)
        self.fullRebuildDebounceInterval = max(0, fullRebuildDebounceInterval)
        self.eventStreamStarter = eventStreamStarter
        let enabled = config.fileSearchIndexEnabled
        let includeHidden = config.fileSearchIncludeHiddenDirs
        self.isEnabled = enabled
        self.includeHiddenDirectories = includeHidden
        self.enabledSetting = enabled
        self.includeHiddenSetting = includeHidden
        self.state = enabled ? .loadingCache : .disabled
        self.snapshotByteCount = Self.diskSnapshotSize(at: self.snapshotURL)
    }

    var currentLastEventId: UInt64 {
        rwLock.read { lastEventId }
    }

    var hasPendingFullRebuild: Bool {
        rwLock.read { needsFullRebuildPending }
    }

    deinit {
        stopEventStreamSync()
    }

    // MARK: - 生命周期与开关

    func start() {
        refreshPermissionStatus()
        config.reload()
        let enabled = config.fileSearchIndexEnabled
        let includeHidden = config.fileSearchIncludeHiddenDirs
        generationLock.lock()
        enabledSetting = enabled
        includeHiddenSetting = includeHidden
        generationLock.unlock()

        DispatchQueue.main.async {
            self.isEnabled = enabled
            self.includeHiddenDirectories = includeHidden
        }
        guard enabled else {
            stopAndClear(removeSnapshot: false)
            return
        }
        workQueue.async { [weak self] in
            self?.bootIndexIfNeeded()
        }
    }

    func setEnabled(_ enabled: Bool) {
        config.fileSearchIndexEnabled = enabled
        generationLock.lock()
        enabledSetting = enabled
        generationLock.unlock()
        DispatchQueue.main.async {
            self.isEnabled = enabled
        }
        if enabled {
            refreshPermissionStatus()
            workQueue.async { [weak self] in
                self?.bootIndexIfNeeded(forceReload: true)
            }
        } else {
            stopAndClear(removeSnapshot: true)
        }
    }

    func setIncludeHiddenDirectories(_ enabled: Bool) {
        config.fileSearchIncludeHiddenDirs = enabled
        generationLock.lock()
        includeHiddenSetting = enabled
        generationLock.unlock()
        DispatchQueue.main.async {
            self.includeHiddenDirectories = enabled
        }
        if config.fileSearchIndexEnabled {
            rebuildIndex()
        }
    }

    func clearIndex() {
        setEnabled(false)
    }

    private static func diskSnapshotSize(at url: URL) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else {
            return 0
        }
        return size.int64Value
    }

    func rebuildIndex() {
        refreshPermissionStatus()
        guard config.fileSearchIndexEnabled else { return }
        let generation = bumpGeneration()
        DispatchQueue.main.async {
            self.state = .indexing(scanned: 0)
        }
        workQueue.async { [weak self] in
            self?.performFullRebuild(generation: generation)
        }
    }

    func refreshPermissionStatus() {
        let granted = FullDiskAccessChecker.check()
        DispatchQueue.main.async {
            if self.hasFullDiskAccess != granted {
                self.hasFullDiskAccess = granted
            }
        }
    }

    func prepareForTermination() {
        _ = bumpGeneration()
        stopEventStreamSync()
        workQueue.sync {
            self.pendingFullRebuildWork?.cancel()
            self.pendingFullRebuildWork = nil
            if self.isFullRebuildRequired() {
                // 等待全量重建或重建被取消时，磁盘快照已不再可信；必须作废以便下次启动执行全量补齐
                self.invalidateDiskSnapshot()
            } else {
                self.persistSnapshotIfDirty(force: true)
            }
        }
    }

    // MARK: - 查询

    func search(query: String, limit: Int = 60, isCancelled: @escaping () -> Bool = { false }) -> [FileSearchMatch] {
        rwLock.read {
            guard let index else { return [] }
            return index.search(query: query, limit: limit, isCancelled: isCancelled)
        }
    }

    // MARK: - 启动与重建

    private func currentGeneration() -> UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        return buildGeneration
    }

    private func currentEnabled() -> Bool {
        generationLock.lock()
        defer { generationLock.unlock() }
        return enabledSetting
    }

    private func currentIncludeHidden() -> Bool {
        generationLock.lock()
        defer { generationLock.unlock() }
        return includeHiddenSetting
    }

    private func bumpGeneration() -> UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        buildGeneration &+= 1
        return buildGeneration
    }

    private func bootIndexIfNeeded(forceReload: Bool = false) {
        if started && !forceReload {
            let hasIndex = rwLock.read { index != nil }
            if hasIndex { return }
        }
        started = true
        let generation = bumpGeneration()
        let includeHidden = currentIncludeHidden()
        DispatchQueue.main.async {
            self.state = .loadingCache
        }

        if let data = try? Data(contentsOf: snapshotURL, options: .mappedIfSafe),
           let restored = FileSearchIndex.deserialize(
               data: data,
               expectedRoots: roots,
               home: homePath,
               includeHiddenDirectories: includeHidden
           ) {
            guard currentGeneration() == generation else { return }
            rwLock.write {
                self.index = restored.index
                self.lastEventId = restored.lastEventId
                self.isDirty = false
                self.needsFullRebuildPending = false
                self.lastSnapshotSaveDate = Date()
            }
            let watching = startEventStreamSync(since: restored.lastEventId, generation: generation)
            guard currentGeneration() == generation else {
                stopEventStreamSync()
                return
            }
            publishReadyState(index: restored.index, watching: watching, generation: generation)
            return
        }

        performFullRebuild(generation: generation)
    }

    private func performFullRebuild(generation: UInt64) {
        pendingFullRebuildWork?.cancel()
        pendingFullRebuildWork = nil
        guard currentGeneration() == generation else { return }
        stopEventStreamSync()
        let includeHidden = currentIncludeHidden()

        DispatchQueue.main.async {
            self.state = .indexing(scanned: 0)
        }

        let startEventId = UInt64(FSEventsGetCurrentEventId())
        var lastProgressUpdate = Date.distantPast
        let built = FileSearchIndex.build(
            roots: roots,
            home: homePath,
            includeHiddenDirectories: includeHidden,
            concurrency: 4,
            isCancelled: { [weak self] in
                guard let self else { return true }
                return self.currentGeneration() != generation
            },
            onProgress: { [weak self] count in
                let now = Date()
                guard now.timeIntervalSince(lastProgressUpdate) >= 0.12 else { return }
                lastProgressUpdate = now
                DispatchQueue.main.async {
                    guard let self, self.currentGeneration() == generation else { return }
                    self.state = .indexing(scanned: count)
                }
            }
        )

        guard let built else { return }

        let committed = rwLock.write { () -> Bool in
            guard self.currentGeneration() == generation else { return false }
            self.index = built
            self.lastEventId = startEventId
            self.isDirty = true
            self.needsFullRebuildPending = false
            return true
        }
        guard committed else { return }
        persistSnapshotIfDirty(force: true)

        let watching = startEventStreamSync(since: startEventId, generation: generation)
        guard currentGeneration() == generation else {
            stopEventStreamSync()
            return
        }
        publishReadyState(index: built, watching: watching, generation: generation)
    }

    private func publishReadyState(index: FileSearchIndex, watching: Bool, generation: UInt64) {
        let count = index.activeCount
        let memBytes = index.estimatedMemoryBytes
        let diskBytes = Self.diskSnapshotSize(at: snapshotURL)
        DispatchQueue.main.async {
            guard self.currentGeneration() == generation else { return }
            self.indexedCount = count
            self.snapshotByteCount = diskBytes
            self.estimatedMemoryBytes = memBytes
            self.indexRevision &+= 1
            let now = Date()
            self.state = watching ? .ready(count: count, lastUpdated: now) : .watchFailed(count: count, lastUpdated: now)
        }
    }

    private func stopAndClear(removeSnapshot: Bool) {
        _ = bumpGeneration()
        started = false
        stopEventStreamSync()
        workQueue.async { [weak self] in
            guard let self else { return }
            self.pendingFullRebuildWork?.cancel()
            self.pendingFullRebuildWork = nil
            self.rwLock.write {
                self.index = nil
                self.isDirty = false
                self.needsFullRebuildPending = false
                self.lastEventId = UInt64(kFSEventStreamEventIdSinceNow)
            }
            if removeSnapshot {
                try? FileManager.default.removeItem(at: self.snapshotURL)
            }
            let diskBytes = Self.diskSnapshotSize(at: self.snapshotURL)
            DispatchQueue.main.async {
                self.indexedCount = 0
                self.snapshotByteCount = diskBytes
                self.estimatedMemoryBytes = 0
                self.state = .disabled
            }
        }
    }

    // MARK: - FSEvents 增量同步

    private func startEventStreamSync(since eventId: UInt64, generation: UInt64) -> Bool {
        fsEventQueue.sync {
            self.installEventStreamOnQueue(since: eventId, generation: generation)
        }
    }

    private func stopEventStreamSync() {
        fsEventQueue.sync {
            self.teardownEventStreamOnQueue()
        }
    }

    private func clearPendingEventsOnQueue() {
        pendingDrainWork?.cancel()
        pendingDrainWork = nil
        pendingDrainIsIdleOnly = false
        pendingEventPaths.removeAll()
        pendingMaxEventId = 0
    }

    private func teardownEventStreamOnQueue() {
        if let stream = eventStream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            eventStream = nil
        }
        clearPendingEventsOnQueue()
    }

    private func installEventStreamOnQueue(since eventId: UInt64, generation: UInt64) -> Bool {
        teardownEventStreamOnQueue()
        streamGeneration = generation

        if let starter = eventStreamStarter {
            return starter(eventId)
        }

        guard !roots.isEmpty else { return false }

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, eventIds in
            guard let info else { return }
            let owner = Unmanaged<FileSearchIndexService>.fromOpaque(info).takeUnretainedValue()
            let eventPaths = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            let eventFlags = Array(UnsafeBufferPointer(start: flags, count: count))
            let ids = Array(UnsafeBufferPointer(start: eventIds, count: count))
            owner.handleFSEvents(paths: eventPaths, flags: eventFlags, ids: ids)
        }

        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)
        let sinceWhen = FSEventStreamEventId(eventId)
        guard let stream = FSEventStreamCreate(
            nil,
            callback,
            &context,
            roots as CFArray,
            sinceWhen,
            0.4,
            flags
        ) else {
            NSLog("[FileSearchIndexService] 无法创建 FSEvents 监听")
            return false
        }
        FSEventStreamSetDispatchQueue(stream, fsEventQueue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            NSLog("[FileSearchIndexService] 启动 FSEvents 监听失败")
            return false
        }
        self.eventStream = stream
        return true
    }

    /// 供测试在 fsEventQueue 上直接注入 FSEvents 事件批次。
    func enqueueFSEventsForTesting(paths: [String], flags: [FSEventStreamEventFlags], ids: [FSEventStreamEventId]) {
        fsEventQueue.sync {
            self.handleFSEvents(paths: paths, flags: flags, ids: ids)
        }
    }

    private func handleFSEvents(paths: [String], flags: [FSEventStreamEventFlags], ids: [FSEventStreamEventId]) {
        guard currentEnabled(), currentGeneration() == streamGeneration else { return }
        let pathMatcher = currentIncludeHidden() ? hiddenPathMatcher : visiblePathMatcher

        let rebuildFlags = FSEventStreamEventFlags(
            kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped
                | kFSEventStreamEventFlagRootChanged
                | kFSEventStreamEventFlagEventIdsWrapped
        )
        let mustScanSubDirsFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)
        let historyDoneFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone)

        var needsFullRebuild = false
        var maxEventId: UInt64 = 0
        for (idx, path) in paths.enumerated() {
            let flag = idx < flags.count ? flags[idx] : 0
            if (flag & historyDoneFlag) != 0 {
                continue
            }
            let eventId = idx < ids.count ? UInt64(ids[idx]) : 0
            if eventId > maxEventId && eventId != UInt64(kFSEventStreamEventIdSinceNow) {
                maxEventId = eventId
            }
            if (flag & rebuildFlags) != 0 {
                needsFullRebuild = true
                continue
            }
            if pathMatcher.shouldProcessEventPath(path) {
                let normalized = FileSearchIndexPolicy.normalizePath(path)
                let recursive = (flag & mustScanSubDirsFlag) != 0
                pendingEventPaths[normalized] = (pendingEventPaths[normalized] ?? false) || recursive
            }
        }

        // 不在 FSEvents 回调中提前推进 lastEventId，必须等 workQueue 实际应用完成后再推进，
        // 避免快照落盘时的 lastEventId 超前于内存索引状态导致重启漏事件。
        if needsFullRebuild {
            markFullRebuildRequired()
            clearPendingEventsOnQueue()
            scheduleDebouncedFullRebuild(generation: streamGeneration)
            return
        }

        // 等待全量重建期间不再接收增量事件，也不允许后续正常事件推进 lastEventId 或覆盖快照
        if isFullRebuildRequired() {
            clearPendingEventsOnQueue()
            return
        }

        if maxEventId > pendingMaxEventId {
            pendingMaxEventId = maxEventId
        }

        let hasPaths = !pendingEventPaths.isEmpty
        guard hasPaths || pendingMaxEventId > 0 else { return }

        // 已有同级或更快的刷新计划时直接复用；若此前仅安排了忽略路径的慢速 eventId 推进，
        // 收到有效目录事件后立即切换为常规防抖窗口。
        if pendingDrainWork != nil {
            if !hasPaths || !pendingDrainIsIdleOnly {
                return
            }
            pendingDrainWork?.cancel()
            pendingDrainWork = nil
        }

        let expectedGeneration = streamGeneration
        let isIdleOnly = !hasPaths
        pendingDrainIsIdleOnly = isIdleOnly
        let delay: TimeInterval
        if eventDebounceInterval <= 0 {
            delay = 0
        } else if isIdleOnly {
            // 仅被剪枝目录（如 Caches/.git）触发的事件不涉及磁盘扫描，放宽合并窗口以降低后台唤醒频次
            delay = max(eventDebounceInterval, 2.0)
        } else {
            delay = eventDebounceInterval
        }

        let work = DispatchWorkItem { [weak self] in
            self?.flushPendingEvents(expectedGeneration: expectedGeneration)
        }
        pendingDrainWork = work
        if delay <= 0 {
            fsEventQueue.async(execute: work)
        } else {
            fsEventQueue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func flushPendingEvents(expectedGeneration: UInt64) {
        pendingDrainWork = nil
        pendingDrainIsIdleOnly = false
        let batch = pendingEventPaths
        let batchMaxEventId = pendingMaxEventId
        pendingEventPaths.removeAll()
        pendingMaxEventId = 0
        guard streamGeneration == expectedGeneration, !isFullRebuildRequired() else { return }
        guard !batch.isEmpty || batchMaxEventId > 0 else { return }

        workQueue.async { [weak self] in
            self?.applyDirectoryUpdates(paths: batch, maxEventId: batchMaxEventId, generation: expectedGeneration)
        }
    }

    private func applyDirectoryUpdates(paths: [String: Bool], maxEventId: UInt64, generation: UInt64) {
        guard currentEnabled(), currentGeneration() == generation, !isFullRebuildRequired() else { return }
        if paths.isEmpty {
            if maxEventId > 0 {
                rwLock.write {
                    guard self.currentGeneration() == generation, !self.needsFullRebuildPending else { return }
                    if maxEventId > self.lastEventId || self.lastEventId == UInt64(kFSEventStreamEventIdSinceNow) {
                        self.lastEventId = maxEventId
                    }
                }
            }
            return
        }

        let includeHidden = currentIncludeHidden()
        let sorted = paths.sorted { lhs, rhs in
            if lhs.key.count != rhs.key.count { return lhs.key.count < rhs.key.count }
            return lhs.key < rhs.key
        }
        var changed = false
        var coveredRecursivePrefixes: [String] = []

        for (rawPath, rawRecursive) in sorted {
            guard currentGeneration() == generation, !isFullRebuildRequired() else { return }
            if coveredRecursivePrefixes.contains(where: { rawPath.hasPrefix($0) }) {
                continue
            }

            let initialLookup: (indexed: Bool, existingChildren: Set<String>, rootDevs: [dev_t]) = rwLock.read {
                guard let current = index else { return (false, [], []) }
                if let nodeIdx = current.nodeIndex(forPath: rawPath) {
                    return (true, current.existingChildDirectoryNames(atNodeIndex: nodeIdx), current.rootDevices)
                }
                return (false, [], current.rootDevices)
            }

            let targetPath: String
            let recursive: Bool
            let existingChildren: Set<String>
            let rootDevs: [dev_t]

            if initialLookup.indexed {
                targetPath = rawPath
                recursive = rawRecursive
                existingChildren = initialLookup.existingChildren
                rootDevs = initialLookup.rootDevs
            } else {
                // 在读写锁外做 lstat，避免持锁期间阻塞并发写/检索
                var st = stat()
                if lstat(rawPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR {
                    let ancestorLookup: (String, Bool, Set<String>, [dev_t]) = rwLock.read {
                        guard let current = index else { return (rawPath, rawRecursive, [], []) }
                        if let ancestor = current.nearestIndexedNode(forPath: rawPath) {
                            return (
                                ancestor.path,
                                true,
                                current.existingChildDirectoryNames(atNodeIndex: ancestor.index),
                                current.rootDevices
                            )
                        }
                        return (rawPath, rawRecursive, [], current.rootDevices)
                    }
                    (targetPath, recursive, existingChildren, rootDevs) = ancestorLookup
                } else {
                    targetPath = rawPath
                    recursive = rawRecursive
                    existingChildren = []
                    rootDevs = initialLookup.rootDevs
                }
            }

            if coveredRecursivePrefixes.contains(where: { targetPath.hasPrefix($0) }) {
                continue
            }

            guard let snapshot = FileSearchIndex.scanDirectoryUpdate(
                atPath: targetPath,
                roots: roots,
                rootDevices: rootDevs,
                home: homePath,
                includeHiddenDirectories: includeHidden,
                existingChildDirNames: existingChildren,
                recursive: recursive
            ) else {
                continue
            }

            if case .needsFullRebuild = snapshot {
                markFullRebuildRequired()
                invalidateDiskSnapshot()
                scheduleDebouncedFullRebuildOnWorkQueue(generation: generation)
                return
            }

            let updated = rwLock.write { () -> Bool in
                guard self.currentGeneration() == generation,
                      !self.needsFullRebuildPending,
                      let current = self.index else { return false }
                let didUpdate = current.applyDirectoryUpdate(snapshot)
                if didUpdate { self.isDirty = true }
                return didUpdate
            }
            if updated { changed = true }
            if recursive {
                coveredRecursivePrefixes.append(FileSearchIndexPolicy.pathPrefix(for: targetPath))
            }
        }

        let shouldPublishAndPersist = rwLock.write { () -> Bool in
            guard self.currentGeneration() == generation, !self.needsFullRebuildPending else { return false }
            if maxEventId > 0,
               (maxEventId > self.lastEventId || self.lastEventId == UInt64(kFSEventStreamEventIdSinceNow)) {
                self.lastEventId = maxEventId
            }
            return changed
        }

        if shouldPublishAndPersist {
            let (count, memBytes) = rwLock.read {
                (index?.activeCount ?? 0, index?.estimatedMemoryBytes ?? 0)
            }
            DispatchQueue.main.async {
                guard self.currentGeneration() == generation else { return }
                self.indexedCount = count
                self.estimatedMemoryBytes = memBytes
                self.indexRevision &+= 1
                switch self.state {
                case .ready:
                    self.state = .ready(count: count, lastUpdated: Date())
                case .watchFailed:
                    self.state = .watchFailed(count: count, lastUpdated: Date())
                case .disabled, .loadingCache, .indexing:
                    break
                }
            }
            persistSnapshotIfDirty(force: false)
        }
    }

    private func isFullRebuildRequired() -> Bool {
        rwLock.read { needsFullRebuildPending }
    }

    private func markFullRebuildRequired() {
        rwLock.write {
            needsFullRebuildPending = true
        }
    }

    private func invalidateDiskSnapshot() {
        try? FileManager.default.removeItem(at: snapshotURL)
        let diskBytes = Self.diskSnapshotSize(at: snapshotURL)
        DispatchQueue.main.async {
            self.snapshotByteCount = diskBytes
        }
    }

    private func scheduleDebouncedFullRebuild(generation: UInt64) {
        workQueue.async { [weak self] in
            guard let self, self.currentEnabled(), self.currentGeneration() == generation else { return }
            self.invalidateDiskSnapshot()
            self.scheduleDebouncedFullRebuildOnWorkQueue(generation: generation)
        }
    }

    private func scheduleDebouncedFullRebuildOnWorkQueue(generation: UInt64) {
        pendingFullRebuildWork?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.currentEnabled(), self.currentGeneration() == generation else { return }
            self.rebuildIndex()
        }
        pendingFullRebuildWork = item
        workQueue.asyncAfter(deadline: .now() + fullRebuildDebounceInterval, execute: item)
    }

    private func persistSnapshotIfDirty(force: Bool) {
        let snapshotData: Data? = rwLock.read {
            guard isDirty, !needsFullRebuildPending, let index else { return nil }
            if !force && Date().timeIntervalSince(lastSnapshotSaveDate) < 60 {
                return nil
            }
            return index.serialize(lastEventId: lastEventId)
        }
        guard let data = snapshotData else { return }
        do {
            try PrivateStorage.ensurePrivateDirectory(snapshotURL.deletingLastPathComponent())
            try data.write(to: snapshotURL, options: .atomic)
            PrivateStorage.restrictFile(snapshotURL)
            if isFullRebuildRequired() {
                invalidateDiskSnapshot()
                return
            }
            rwLock.write {
                self.isDirty = false
                self.lastSnapshotSaveDate = Date()
            }
            let diskBytes = Int64(data.count)
            DispatchQueue.main.async {
                self.snapshotByteCount = diskBytes
            }
        } catch {
            NSLog("[FileSearchIndexService] 写入索引快照失败: %@", error.localizedDescription)
        }
    }
}
