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

        var isBusy: Bool {
            switch self {
            case .loadingCache, .indexing: return true
            case .disabled, .ready: return false
            }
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
            }
        }
    }

    @Published private(set) var isEnabled: Bool
    @Published private(set) var includeHiddenDirectories: Bool
    @Published private(set) var state: State
    @Published private(set) var indexedCount: Int = 0
    @Published private(set) var snapshotByteCount: Int64 = 0
    @Published private(set) var estimatedMemoryBytes: Int64 = 0
    @Published private(set) var hasFullDiskAccess: Bool = false

    private let config: SharedConfig
    private let snapshotURL: URL
    private let homePath: String
    private let roots: [String]

    private let rwLock = RWLock()
    private var index: FileSearchIndex?
    private var lastEventId: UInt64 = UInt64(kFSEventStreamEventIdSinceNow)
    private var isDirty = false
    private var lastSnapshotSaveDate = Date.distantPast

    private let generationLock = NSLock()
    private var buildGeneration: UInt64 = 0
    private var started = false
    private var enabledSetting: Bool
    private var includeHiddenSetting: Bool

    private let workQueue = DispatchQueue(label: "com.finderright.app.fileSearchIndex.work", qos: .utility)
    private let fsEventQueue = DispatchQueue(label: "com.finderright.app.fileSearchIndex.fsevents", qos: .utility)
    private var eventStream: FSEventStreamRef?
    private var pendingEventPaths = Set<String>()
    private var pendingDrainScheduled = false
    private var pendingFullRebuildWork: DispatchWorkItem?

    init(config: SharedConfig = .shared, snapshotURL: URL? = nil, homePath: String? = nil) {
        self.config = config
        self.snapshotURL = snapshotURL ?? IPCBridge.rootDirectory.appendingPathComponent("file-search-index.bin")
        let home = homePath ?? IPCBridge.realUserHomeDirectory.path
        self.homePath = FileSearchIndexPolicy.normalizePath(home)
        self.roots = FileSearchIndexPolicy.defaultRoots(home: self.homePath)
        let enabled = config.fileSearchIndexEnabled
        let includeHidden = config.fileSearchIncludeHiddenDirs
        self.isEnabled = enabled
        self.includeHiddenDirectories = includeHidden
        self.enabledSetting = enabled
        self.includeHiddenSetting = includeHidden
        self.state = enabled ? .loadingCache : .disabled
        self.snapshotByteCount = Self.diskSnapshotSize(at: self.snapshotURL)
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
            self.persistSnapshotIfDirty(force: true)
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

        if let data = try? Data(contentsOf: snapshotURL),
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
                self.lastSnapshotSaveDate = Date()
            }
            publishReadyState(index: restored.index, generation: generation)
            startEventStream(since: restored.lastEventId)
            return
        }

        performFullRebuild(generation: generation)
    }

    private func performFullRebuild(generation: UInt64) {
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

        guard let built, currentGeneration() == generation else { return }

        rwLock.write {
            self.index = built
            self.lastEventId = startEventId
            self.isDirty = true
        }
        persistSnapshotIfDirty(force: true)

        publishReadyState(index: built, generation: generation)
        startEventStream(since: startEventId)
    }

    private func publishReadyState(index: FileSearchIndex, generation: UInt64) {
        let count = index.activeCount
        let memBytes = index.estimatedMemoryBytes
        let diskBytes = Self.diskSnapshotSize(at: snapshotURL)
        DispatchQueue.main.async {
            guard self.currentGeneration() == generation else { return }
            self.indexedCount = count
            self.snapshotByteCount = diskBytes
            self.estimatedMemoryBytes = memBytes
            self.state = .ready(count: count, lastUpdated: Date())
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

    private func startEventStream(since eventId: UInt64) {
        fsEventQueue.async { [weak self] in
            self?.installEventStreamOnQueue(since: eventId)
        }
    }

    private func stopEventStreamSync() {
        fsEventQueue.sync {
            self.teardownEventStreamOnQueue()
        }
    }

    private func teardownEventStreamOnQueue() {
        if let stream = eventStream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            eventStream = nil
        }
        pendingEventPaths.removeAll()
        pendingDrainScheduled = false
    }

    private func installEventStreamOnQueue(since eventId: UInt64) {
        teardownEventStreamOnQueue()
        guard !roots.isEmpty else { return }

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
            return
        }
        FSEventStreamSetDispatchQueue(stream, fsEventQueue)
        FSEventStreamStart(stream)
        self.eventStream = stream
    }

    private func handleFSEvents(paths: [String], flags: [FSEventStreamEventFlags], ids: [FSEventStreamEventId]) {
        guard currentEnabled() else { return }
        let includeHidden = currentIncludeHidden()

        let rebuildFlags = FSEventStreamEventFlags(
            kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped
                | kFSEventStreamEventFlagRootChanged
        )

        var needsFullRebuild = false
        var maxEventId: UInt64 = 0
        for (idx, path) in paths.enumerated() {
            let flag = idx < flags.count ? flags[idx] : 0
            let eventId = idx < ids.count ? UInt64(ids[idx]) : 0
            if eventId > maxEventId && eventId != UInt64(kFSEventStreamEventIdSinceNow) {
                maxEventId = eventId
            }
            if (flag & rebuildFlags) != 0 {
                needsFullRebuild = true
                continue
            }
            if FileSearchIndexPolicy.shouldProcessEventPath(
                path,
                roots: roots,
                home: homePath,
                includeHiddenDirectories: includeHidden
            ) {
                pendingEventPaths.insert(FileSearchIndexPolicy.normalizePath(path))
            }
        }

        if maxEventId > 0 {
            rwLock.write {
                if maxEventId > self.lastEventId || self.lastEventId == UInt64(kFSEventStreamEventIdSinceNow) {
                    self.lastEventId = maxEventId
                }
            }
        }

        if needsFullRebuild {
            pendingEventPaths.removeAll()
            scheduleDebouncedFullRebuild()
            return
        }

        guard !pendingEventPaths.isEmpty, !pendingDrainScheduled else { return }
        pendingDrainScheduled = true
        fsEventQueue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.flushPendingEvents()
        }
    }

    private func flushPendingEvents() {
        let batch = pendingEventPaths
        pendingEventPaths.removeAll()
        pendingDrainScheduled = false
        guard !batch.isEmpty else { return }

        workQueue.async { [weak self] in
            self?.applyDirectoryUpdates(paths: batch)
        }
    }

    private func applyDirectoryUpdates(paths: Set<String>) {
        let includeHidden = currentIncludeHidden()
        let sorted = paths.sorted { $0.count < $1.count }
        var changed = false

        for path in sorted {
            let (existingChildren, rootDevs): (Set<String>, [dev_t]) = rwLock.read {
                (
                    index?.existingChildDirectoryNames(atPath: path) ?? [],
                    index?.rootDevices ?? []
                )
            }
            guard let snapshot = FileSearchIndex.scanDirectoryUpdate(
                atPath: path,
                roots: roots,
                rootDevices: rootDevs,
                home: homePath,
                includeHiddenDirectories: includeHidden,
                existingChildDirNames: existingChildren
            ) else {
                continue
            }
            let updated = rwLock.write { () -> Bool in
                guard let current = self.index else { return false }
                let didUpdate = current.applyDirectoryUpdate(snapshot)
                if didUpdate { self.isDirty = true }
                return didUpdate
            }
            if updated { changed = true }
        }

        if changed {
            let (count, memBytes) = rwLock.read {
                (index?.activeCount ?? 0, index?.estimatedMemoryBytes ?? 0)
            }
            DispatchQueue.main.async {
                self.indexedCount = count
                self.estimatedMemoryBytes = memBytes
                if case .ready = self.state {
                    self.state = .ready(count: count, lastUpdated: Date())
                }
            }
            persistSnapshotIfDirty(force: false)
        }
    }

    private func scheduleDebouncedFullRebuild() {
        workQueue.async { [weak self] in
            guard let self, self.currentEnabled() else { return }
            self.pendingFullRebuildWork?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.rebuildIndex()
            }
            self.pendingFullRebuildWork = item
            self.workQueue.asyncAfter(deadline: .now() + 2.0, execute: item)
        }
    }

    private func persistSnapshotIfDirty(force: Bool) {
        let snapshotData: Data? = rwLock.read {
            guard isDirty, let index else { return nil }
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
            rwLock.write {
                self.isDirty = false
                self.lastSnapshotSaveDate = Date()
            }
            let diskBytes = Self.diskSnapshotSize(at: snapshotURL)
            DispatchQueue.main.async {
                self.snapshotByteCount = diskBytes
            }
        } catch {
            NSLog("[FileSearchIndexService] 写入索引快照失败: %@", error.localizedDescription)
        }
    }
}
