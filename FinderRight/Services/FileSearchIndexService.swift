import AppKit
import Combine
import CoreServices
import Darwin
import FinderRightKit

/// 轻量化读写锁，保障并发搜索不阻塞且增量写入互斥。
private final class RWLock {
    private var lock = pthread_rwlock_t()
    init() { pthread_rwlock_init(&lock, nil) }
    deinit { pthread_rwlock_destroy(&lock) }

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

/// 主程序后台文件索引服务：冷扫（`getattrlistbulk` 并发）、`FSEvents` 实时增量、`FRIDX003` 快照持久化、自定义范围与外置卷生命周期管理。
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
            if case .loadingCache = self { return true }
            if case .indexing = self { return true }
            return false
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

    /// 不可变有效索引上下文，包装解析后的范围结果与预构造的 `PathMatcher`。
    private struct ActiveScope {
        let resolved: FileSearchResolvedScope
        let includeHidden: Bool
        let pathMatcher: FileSearchIndexPolicy.PathMatcher

        var roots: [String] { resolved.activeRoots }
        var rootDevices: [dev_t] { resolved.activeDevices }
        var customExcludedPaths: [String] { resolved.customExcludedPaths }
        var customExcludedDirectoryNames: Set<String> { resolved.customExcludedDirectoryNames }

        init(resolved: FileSearchResolvedScope, home: String, includeHidden: Bool) {
            self.resolved = resolved
            self.includeHidden = includeHidden
            self.pathMatcher = FileSearchIndexPolicy.PathMatcher(
                roots: resolved.activeRoots,
                home: home,
                includeHiddenDirectories: includeHidden,
                customExcludedPaths: resolved.customExcludedPaths,
                customExcludedDirectoryNames: resolved.customExcludedDirectoryNames,
                preCollapsedExcludedPaths: true
            )
        }

        func matches(resolved other: FileSearchResolvedScope, includeHidden: Bool) -> Bool {
            resolved.activeRoots == other.activeRoots
                && resolved.activeDevices == other.activeDevices
                && resolved.volumeFingerprints == other.volumeFingerprints
                && self.includeHidden == includeHidden
                && resolved.customExcludedPaths == other.customExcludedPaths
                && resolved.customExcludedDirectoryNames == other.customExcludedDirectoryNames
        }
    }

    private struct SettingsSnapshot {
        let enabled: Bool
        let includeHidden: Bool
        let config: FileSearchIndexConfiguration
    }

    enum VolumeEventKind {
        case didMount
        case willUnmount
        case didUnmount
    }

    @Published private(set) var isEnabled: Bool
    @Published private(set) var includeHiddenDirectories: Bool
    @Published private(set) var indexConfig: FileSearchIndexConfiguration
    @Published private(set) var rootStatuses: [String: FileSearchRootAvailability] = [:]
    @Published private(set) var state: State
    @Published private(set) var indexedCount: Int = 0
    @Published private(set) var indexRevision: UInt64 = 0
    @Published private(set) var snapshotByteCount: Int64 = 0
    @Published private(set) var estimatedMemoryBytes: Int64 = 0
    @Published private(set) var hasFullDiskAccess: Bool = false

    private let config: SharedConfig
    private let snapshotURL: URL
    let homePath: String
    /// 仅用于旧测试或显式固定范围的覆盖根；为 `nil` 时跟随 `indexConfig`。
    private let fixedRoots: [String]?
    private let volumeProbe: FileSearchScopeResolver.ProbeHandler
    private let eventDebounceInterval: TimeInterval
    private let fullRebuildDebounceInterval: TimeInterval
    private let configDebounceInterval: TimeInterval
    private let unmountRecoveryInterval: TimeInterval
    private let eventStreamStarter: ((_ since: UInt64) -> Bool)?
    private let eventStreamRootsObserver: (([String]) -> Void)?

    // 读写锁保护的已提交索引状态（`index` 与 `activeScope` 始终原子同步更新）
    private let rwLock = RWLock()
    private var index: FileSearchIndex?
    private var cachedStandardApps: [StandardAppEntry] = []
    private var activeScope: ActiveScope
    private var committedRevision: UInt64 = 0
    private var lastEventId: UInt64 = UInt64(kFSEventStreamEventIdSinceNow)
    private var lastPersistedEventId: UInt64 = UInt64(kFSEventStreamEventIdSinceNow)
    private var isDirty = false
    private var needsFullRebuildPending = false
    private var lastSnapshotSaveDate = Date.distantPast

    // 轻量叶锁保护的用户期望配置、任务代次与发布令牌（绝不在持锁期间获取其他锁或同步切队列）
    private let generationLock = NSLock()
    private let configPersistLock = NSLock()
    private var buildGeneration: UInt64 = 0
    private var scopeResetGeneration: UInt64 = 0
    private var configPublishToken: UInt64 = 0
    private var statusPublishToken: UInt64 = 0
    // 启用意图在调用入口生效，后台任务被替换不改变服务生命周期。
    private var started = false
    private var hasPublishedReadyState = false
    private var lastPublishedWatching = false
    private var enabledSetting: Bool
    private var includeHiddenSetting: Bool
    private var configSetting: FileSearchIndexConfiguration
    private var cachedStatuses: [String: FileSearchRootAvailability] = [:]
    private var fullRebuildCount: Int = 0
    private var scopeReconcileCount: Int = 0

    // 队列顺序：workQueue 可同步调用 fsEventQueue；fsEventQueue 只可异步派发回 workQueue
    private let workQueue = DispatchQueue(label: "com.finderright.app.fileSearchIndex.work", qos: .utility)
    private let probeQueue = DispatchQueue(label: "com.finderright.app.fileSearchIndex.probe", qos: .userInitiated)
    private let fsEventQueue = DispatchQueue(label: "com.finderright.app.fileSearchIndex.fsevents", qos: .utility)

    // 仅在 fsEventQueue 读写的监听流与待处理事件状态（流代次 streamEpoch 独立于任务代次 buildGeneration）
    private var eventStream: FSEventStreamRef?
    private var streamActive = false
    private var streamEpoch: UInt64 = 0
    private var streamScope: ActiveScope?
    private var pendingEventPaths: [String: Bool] = [:]
    private var pendingMaxEventId: UInt64 = 0
    private var pendingDrainWork: DispatchWorkItem?
    private var pendingDrainIsIdleOnly = false

    // 仅在 workQueue 读写的延迟调度状态
    private var pendingRebuildWork: DispatchWorkItem?
    private var standardAppWatcher: SubtreeWatcher?
    private var unmountingVolumes: Set<String> = []
    private var unmountRecoveryWorks: [String: DispatchWorkItem] = [:]

    private var volumeObservers: [NSObjectProtocol] = []
    private let observerLock = NSLock()

    init(
        config: SharedConfig = .shared,
        snapshotURL: URL? = nil,
        homePath: String? = nil,
        roots: [String]? = nil,
        volumeProbe: @escaping FileSearchScopeResolver.ProbeHandler = FileSearchScopeResolver.systemProbe,
        eventDebounceInterval: TimeInterval = 0.25,
        fullRebuildDebounceInterval: TimeInterval = 2.0,
        configDebounceInterval: TimeInterval = 0.35,
        unmountRecoveryInterval: TimeInterval = 5.0,
        eventStreamStarter: ((_ since: UInt64) -> Bool)? = nil,
        eventStreamRootsObserver: (([String]) -> Void)? = nil
    ) {
        self.config = config
        self.snapshotURL = snapshotURL ?? IPCBridge.rootDirectory.appendingPathComponent("file-search-index.bin")
        let home = homePath ?? IPCBridge.realUserHomeDirectory.path
        self.homePath = FileSearchIndexPolicy.normalizePath(home)
        self.fixedRoots = roots?.map(FileSearchIndexPolicy.normalizePath)
        self.volumeProbe = volumeProbe
        self.eventDebounceInterval = max(0, eventDebounceInterval)
        self.fullRebuildDebounceInterval = max(0, fullRebuildDebounceInterval)
        self.configDebounceInterval = max(0, configDebounceInterval)
        self.unmountRecoveryInterval = max(0.05, unmountRecoveryInterval)
        self.eventStreamStarter = eventStreamStarter
        self.eventStreamRootsObserver = eventStreamRootsObserver

        let enabled = config.fileSearchIndexEnabled
        let includeHidden = config.fileSearchIncludeHiddenDirs
        let storedConfig = config.fileSearchIndexConfig

        self.isEnabled = enabled
        self.includeHiddenDirectories = includeHidden
        self.indexConfig = storedConfig
        self.enabledSetting = enabled
        self.includeHiddenSetting = includeHidden
        self.configSetting = storedConfig
        let initialResolved = FileSearchResolvedScope(
            activeRoots: self.fixedRoots ?? [],
            activeDevices: [],
            volumeFingerprints: [],
            statuses: [:],
            customExcludedPaths: storedConfig.customExcludedPaths,
            customExcludedDirectoryNames: storedConfig.customExcludedDirectoryNames
        )
        self.activeScope = ActiveScope(resolved: initialResolved, home: self.homePath, includeHidden: includeHidden)
        self.state = enabled ? .loadingCache : .disabled
        self.snapshotByteCount = Self.diskSnapshotSize(at: self.snapshotURL)
    }

    var standardApps: [StandardAppEntry] { rwLock.read { cachedStandardApps } }
    var currentLastEventId: UInt64 { rwLock.read { lastEventId } }
    var currentCommittedRevision: UInt64 { rwLock.read { committedRevision } }
    var hasPendingFullRebuild: Bool { rwLock.read { needsFullRebuildPending } }
    var fullRebuildCountForTesting: Int { withGenerationLock { fullRebuildCount } }
    var scopeReconcileCountForTesting: Int { withGenerationLock { scopeReconcileCount } }
    var hasActiveEventStreamForTesting: Bool { fsEventQueue.sync { streamActive } }
    var configuredRoots: [FileSearchIndexRoot] { indexConfig.configuredRoots(home: homePath) }
    var isScopeEmpty: Bool { !indexConfig.isUsingDefaultRoots && (indexConfig.customRoots?.isEmpty ?? false) }

    var unavailableRootCount: Int {
        configuredRoots.reduce(0) { count, root in
            guard let status = rootStatuses[root.path] else { return count }
            return count + (status.isAvailable ? 0 : 1)
        }
    }

    deinit {
        removeVolumeObservers()
        stopEventStreamSync()
    }

    // MARK: - 生命周期与开关

    func start() {
        refreshPermissionStatus()
        config.reload()
        let enabled = config.fileSearchIndexEnabled
        let includeHidden = config.fileSearchIncludeHiddenDirs
        let storedConfig = config.fileSearchIndexConfig
        let (cfgToken, generation, alreadyRunning): (UInt64, UInt64, Bool) = withGenerationLock {
            let wasRunning = started && enabledSetting && enabled
            started = enabled
            enabledSetting = enabled
            includeHiddenSetting = includeHidden
            configSetting = storedConfig
            configPublishToken &+= 1
            if wasRunning {
                return (configPublishToken, buildGeneration, true)
            }
            buildGeneration &+= 1
            if !enabled {
                hasPublishedReadyState = false
                lastPublishedWatching = false
            }
            return (configPublishToken, buildGeneration, false)
        }

        DispatchQueue.main.async {
            self.isEnabled = enabled
            self.includeHiddenDirectories = includeHidden
            if self.withGenerationLock({ self.configPublishToken == cfgToken }) {
                self.indexConfig = storedConfig
            }
        }
        guard enabled else {
            stopAndClear(generation: generation, removeSnapshot: false)
            refreshRootStatuses()
            return
        }
        if alreadyRunning { return }
        installVolumeObserversIfNeeded()
        workQueue.async { [weak self] in
            self?.refreshStandardAppsOnWorkQueue(publishRevisionIfChanged: false)
            self?.bootIndex(generation: generation)
        }
    }

    func setEnabled(_ enabled: Bool) {
        config.fileSearchIndexEnabled = enabled
        let generation: UInt64 = withGenerationLock {
            enabledSetting = enabled
            buildGeneration &+= 1
            hasPublishedReadyState = false
            lastPublishedWatching = false
            started = enabled
            return buildGeneration
        }
        DispatchQueue.main.async {
            guard self.currentSettings().enabled == enabled else { return }
            self.isEnabled = enabled
        }
        if enabled {
            refreshPermissionStatus()
            installVolumeObserversIfNeeded()
            workQueue.async { [weak self] in
                self?.bootIndex(generation: generation)
            }
        } else {
            stopAndClear(generation: generation, removeSnapshot: true)
        }
    }

    func setIncludeHiddenDirectories(_ enabled: Bool) {
        config.fileSearchIncludeHiddenDirs = enabled
        let (wasIncluded, isIndexEnabled): (Bool, Bool) = withGenerationLock {
            let old = includeHiddenSetting
            includeHiddenSetting = enabled
            return (old, enabledSetting)
        }
        DispatchQueue.main.async { self.includeHiddenDirectories = enabled }
        if isIndexEnabled {
            // 关闭隐藏目录时立即清空旧内存索引，避免隐藏目录结果在重建完成前继续返回
            scheduleScopeReconcile(immediate: true, clearIndexImmediately: wasIncluded && !enabled)
        } else {
            workQueue.async { [weak self] in self?.invalidateDiskSnapshot() }
        }
    }

    func clearIndex() { setEnabled(false) }

    // MARK: - 索引范围与排除规则配置变更

    func updateIndexConfiguration(
        bumpResetGeneration: Bool = false,
        requiredResetGeneration: UInt64? = nil,
        _ mutate: (inout FileSearchIndexConfiguration) -> Void
    ) {
        generationLock.lock()
        if let requiredResetGeneration, scopeResetGeneration != requiredResetGeneration {
            generationLock.unlock()
            return
        }
        if bumpResetGeneration { scopeResetGeneration &+= 1 }
        var updated = configSetting
        mutate(&updated)
        let normalized = FileSearchIndexConfiguration(customRoots: updated.customRoots, excludeRules: updated.excludeRules)
        let changed = normalized != configSetting
        var publishToken: UInt64 = 0
        if changed {
            configSetting = normalized
            configPublishToken &+= 1
            publishToken = configPublishToken
        }
        let enabled = enabledSetting
        generationLock.unlock()

        guard changed else { return }
        configPersistLock.lock()
        if withGenerationLock({ configPublishToken == publishToken }) {
            config.fileSearchIndexConfig = normalized
        }
        configPersistLock.unlock()

        DispatchQueue.main.async {
            guard self.withGenerationLock({ self.configPublishToken == publishToken }) else { return }
            self.indexConfig = normalized
        }

        if enabled {
            scheduleScopeReconcile(immediate: false, clearIndexImmediately: false)
        } else {
            workQueue.async { [weak self] in
                self?.invalidateDiskSnapshot()
                self?.refreshRootStatusesOnWorkQueue()
            }
        }
    }

    /// 在后台探测所选目录的卷 UUID 与可访问性，避免外置卷或网络卷阻塞主线程。
    func addIndexDirectories(_ urls: [URL]) {
        let paths = urls.map(\.path)
        guard !paths.isEmpty else { return }
        let capturedResetGen = withGenerationLock { scopeResetGeneration }
        let probe = volumeProbe
        let home = homePath
        probeQueue.async { [weak self] in
            let entries = paths.map { FileSearchScopeResolver.makeRootEntry(for: $0, probe: probe) }
            guard let self, !entries.isEmpty else { return }
            self.updateIndexConfiguration(requiredResetGeneration: capturedResetGen) { $0.addRoots(entries, home: home) }
        }
    }

    func addIndexRoots(_ roots: [FileSearchIndexRoot]) {
        guard !roots.isEmpty else { return }
        let home = homePath
        updateIndexConfiguration { $0.addRoots(roots, home: home) }
    }

    func removeIndexRoot(path: String) {
        let home = homePath
        updateIndexConfiguration { $0.removeRoot(path: path, home: home) }
    }

    func restoreDefaultIndexRoots() {
        updateIndexConfiguration(bumpResetGeneration: true) { $0.restoreDefaultRoots() }
    }

    @discardableResult
    func addExcludeRule(_ rule: FileSearchExcludeRule) -> Bool {
        var added = false
        updateIndexConfiguration { added = $0.addExcludeRule(rule) }
        return added
    }

    func removeExcludeRule(id: String) {
        updateIndexConfiguration { $0.removeExcludeRule(id: id) }
    }

    func refreshRootStatuses() {
        workQueue.async { [weak self] in self?.refreshRootStatusesOnWorkQueue() }
    }

    private func refreshRootStatusesOnWorkQueue() {
        let generation = currentGeneration()
        let settings = currentSettings()
        let resolved = resolveScope(settings: settings)
        publishStatuses(resolved.statuses)

        guard settings.enabled, isStarted(), currentGeneration() == generation, pendingRebuildWork == nil else {
            recordScopeReconcile()
            return
        }

        let (hasIndex, pendingRebuild, currentScope) = rwLock.read { (index != nil, needsFullRebuildPending, activeScope) }
        let streamHealthy = resolved.activeRoots.isEmpty || hasActiveEventStream(matchingRoots: resolved.activeRoots)
        if hasIndex && !pendingRebuild
            && currentScope.matches(resolved: resolved, includeHidden: settings.includeHidden)
            && streamHealthy && hasPublishedHealthyState() {
            recordScopeReconcile()
            return
        }

        // 有效范围、监听流或发布状态与预期不一致时，仅在代次仍为最新时原子递增代次并同步恢复
        guard let newGeneration = bumpGeneration(expected: generation) else {
            recordScopeReconcile()
            return
        }
        reconcileScopeOnWorkQueue(generation: newGeneration, resolved: resolved, includeHidden: settings.includeHidden)
    }

    /// 配置变化触发的受控同步：递增任务代次以取消旧扫描，但不中断运行中的 FSEvents 流与已排队事件。
    private func scheduleScopeReconcile(immediate: Bool, clearIndexImmediately: Bool) {
        guard let generation = bumpGeneration(resetPublishedState: clearIndexImmediately) else { return }
        if clearIndexImmediately {
            stopEventStreamSync()
            _ = commitIndexState(
                scope: nil,
                index: nil,
                eventId: UInt64(kFSEventStreamEventIdSinceNow),
                persistedEventId: nil,
                dirty: false,
                needsRebuild: true,
                expectedGeneration: generation
            )
            publishClearedState(generation: generation, state: .indexing(scanned: 0), diskBytes: nil)
        }
        workQueue.async { [weak self] in
            guard let self, self.currentGeneration() == generation else { return }
            self.enqueueReconcileOnWorkQueue(generation: generation, delay: immediate ? 0 : self.configDebounceInterval)
        }
    }

    private func enqueueReconcileOnWorkQueue(generation: UInt64, delay: TimeInterval) {
        pendingRebuildWork?.cancel()
        pendingRebuildWork = nil
        guard currentSettings().enabled, currentGeneration() == generation else { return }
        if delay <= 0 {
            reconcileCurrentScopeOnWorkQueue(generation: generation)
            return
        }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingRebuildWork = nil
            self.reconcileCurrentScopeOnWorkQueue(generation: generation)
        }
        pendingRebuildWork = item
        workQueue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    // MARK: - 外置卷挂载 / 卸载通知（无常驻轮询定时器）

    private func installVolumeObserversIfNeeded() {
        observerLock.lock()
        defer { observerLock.unlock() }
        guard volumeObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        let mapping: [(NSNotification.Name, VolumeEventKind)] = [
            (NSWorkspace.didMountNotification, .didMount),
            (NSWorkspace.willUnmountNotification, .willUnmount),
            (NSWorkspace.didUnmountNotification, .didUnmount),
        ]
        volumeObservers = mapping.map { name, kind in
            center.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                guard let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
                self?.handleVolumeChange(volumePath: url.path, kind: kind)
            }
        }
    }

    private func removeVolumeObservers() {
        observerLock.lock()
        let observers = volumeObservers
        volumeObservers.removeAll()
        observerLock.unlock()
        let center = NSWorkspace.shared.notificationCenter
        for observer in observers { center.removeObserver(observer) }
    }

    /// 供自动化测试注入卷挂载/卸载事件。
    func handleVolumeEventForTesting(volumePath: String, kind: VolumeEventKind) {
        handleVolumeChange(volumePath: volumePath, kind: kind)
    }

    private func handleVolumeChange(volumePath: String, kind: VolumeEventKind) {
        let settings = currentSettings()
        guard settings.enabled, fixedRoots == nil else { return }
        let normalizedVolume = FileSearchIndexPolicy.normalizePath(volumePath)
        guard FileSearchScopeResolver.isVolumeEventRelevant(
            volumePath: normalizedVolume,
            configuration: settings.config,
            home: homePath
        ) else { return }

        guard let generation = bumpGeneration() else { return }
        workQueue.async { [weak self] in
            guard let self else { return }
            switch kind {
            case .willUnmount:
                guard self.currentGeneration() == generation else { return }
                self.handleWillUnmountOnWorkQueue(volumePath: normalizedVolume, generation: generation)
            case .didUnmount:
                self.clearUnmountRecovery(for: normalizedVolume)
                guard self.currentGeneration() == generation else { return }
                self.enqueueReconcileOnWorkQueue(generation: generation, delay: 0)
            case .didMount:
                self.clearUnmountRecovery(for: normalizedVolume)
                guard self.currentGeneration() == generation else { return }
                self.enqueueReconcileOnWorkQueue(generation: generation, delay: self.configDebounceInterval)
            }
        }
    }

    private func clearUnmountRecovery(for volumePath: String) {
        unmountRecoveryWorks[volumePath]?.cancel()
        unmountRecoveryWorks.removeValue(forKey: volumePath)
        unmountingVolumes.remove(volumePath)
    }

    private static func isRoot(_ rootPath: String, affectedByVolume volumePath: String, volumePrefix: String) -> Bool {
        FileSearchScopeResolver.isPath(rootPath, affectedByVolume: volumePath, volumePrefix: volumePrefix)
    }

    /// 即将卸载阶段：绝不重新打开或探测正在推出的磁盘，立即释放该卷的 FSEvents 监听并原地裁剪其节点，
    /// 同时安排一次性恢复检查，防止系统取消推出后永久丢失监听。
    private func handleWillUnmountOnWorkQueue(volumePath: String, generation: UInt64) {
        pendingRebuildWork?.cancel()
        pendingRebuildWork = nil
        unmountingVolumes.insert(volumePath)
        unmountRecoveryWorks[volumePath]?.cancel()

        let settings = currentSettings()
        guard settings.enabled, currentGeneration() == generation else { return }

        let volumePrefix = FileSearchIndexPolicy.pathPrefix(for: volumePath)
        let currentScope = rwLock.read { activeScope }
        var keptRoots: [String] = []
        var keptDevices: [dev_t] = []
        var keptRootSet = Set<String>()
        var removedAny = false

        for (idx, root) in currentScope.roots.enumerated() {
            if Self.isRoot(root, affectedByVolume: volumePath, volumePrefix: volumePrefix) {
                removedAny = true
            } else {
                keptRoots.append(root)
                keptDevices.append(idx < currentScope.rootDevices.count ? currentScope.rootDevices[idx] : 0)
                keptRootSet.insert(root)
            }
        }

        let configured = settings.config.configuredRoots(home: homePath)
        var keptFingerprints: [String] = []
        var updatedStatuses = withGenerationLock { cachedStatuses }
        for root in configured {
            if Self.isRoot(root.path, affectedByVolume: volumePath, volumePrefix: volumePrefix) {
                updatedStatuses[root.path] = .unmounted
            } else if keptRootSet.contains(root.path), let uuid = root.volumeUUID {
                keptFingerprints.append("\(root.path)=\(uuid)")
            }
        }

        let newResolved = FileSearchResolvedScope(
            activeRoots: keptRoots,
            activeDevices: keptDevices,
            volumeFingerprints: keptFingerprints,
            statuses: updatedStatuses,
            customExcludedPaths: currentScope.customExcludedPaths,
            customExcludedDirectoryNames: currentScope.customExcludedDirectoryNames
        )
        let newScope = ActiveScope(resolved: newResolved, home: homePath, includeHidden: settings.includeHidden)

        if removedAny {
            let (committed, eventIdForSurviving): (Bool, UInt64) = rwLock.write {
                guard self.currentGeneration() == generation else {
                    return (false, UInt64(kFSEventStreamEventIdSinceNow))
                }
                self.activeScope = newScope
                if let current = self.index,
                   current.pruneScope(
                       keepingRoots: keptRoots,
                       rootDevices: keptDevices,
                       volumeFingerprints: keptFingerprints,
                       customExcludedPaths: currentScope.customExcludedPaths,
                       customExcludedDirectoryNames: currentScope.customExcludedDirectoryNames
                   ) {
                    self.isDirty = true
                    self.committedRevision &+= 1
                }
                return (true, self.lastEventId)
            }
            guard committed else { return }

            let watching: Bool
            if keptRoots.isEmpty {
                stopEventStreamSync()
                invalidateDiskSnapshot()
                watching = true
            } else {
                drainAndApplyPendingEventsOnWorkQueue()
                let since = reliableSinceEventId(fallback: eventIdForSurviving)
                guard let startedWatch = startEventStreamForGeneration(generation, scope: newScope, since: since) else { return }
                watching = startedWatch
            }
            publishStatuses(updatedStatuses)
            if let current = rwLock.read({ index }) {
                publishReadyState(index: current, watching: watching, generation: generation)
            }
        } else {
            publishStatuses(updatedStatuses)
        }

        // 若推出被系统/用户取消（未收到 didUnmount），延迟后恢复核验范围，避免永久丢失监听
        let recoveryItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.unmountRecoveryWorks.removeValue(forKey: volumePath)
            guard self.unmountingVolumes.remove(volumePath) != nil, let generation = self.bumpGeneration() else { return }
            self.reconcileCurrentScopeOnWorkQueue(generation: generation)
        }
        unmountRecoveryWorks[volumePath] = recoveryItem
        workQueue.asyncAfter(deadline: .now() + unmountRecoveryInterval, execute: recoveryItem)
        recordScopeReconcile()
    }

    private static func diskSnapshotSize(at url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    func rebuildIndex() {
        refreshPermissionStatus()
        guard let generation = bumpGeneration(resetPublishedState: true) else { return }
        DispatchQueue.main.async {
            guard self.currentGeneration() == generation else { return }
            self.state = .indexing(scanned: 0)
        }
        workQueue.async { [weak self] in self?.performFullRebuild(generation: generation) }
    }

    func refreshPermissionStatus() {
        probeQueue.async { [weak self] in
            let granted = FullDiskAccessChecker.check()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.hasFullDiskAccess != granted else { return }
                self.hasFullDiskAccess = granted
            }
        }
    }

    func prepareForTermination() {
        let (generation, enabled) = withGenerationLock {
            buildGeneration &+= 1
            scopeResetGeneration &+= 1 // 使尚未返回的目录探测失效
            started = false
            hasPublishedReadyState = false
            lastPublishedWatching = false
            return (buildGeneration, enabledSetting)
        }
        removeVolumeObservers()
        stopEventStreamSync()
        workQueue.sync {
            self.standardAppWatcher = nil
            // 退出可能早于排队的关闭任务，必须在这里落实用户的清理请求。
            if !enabled {
                self.clearOnWorkQueue(generation: generation, removeSnapshot: true)
                return
            }
            self.cancelPendingWorkOnWorkQueue()
            if self.isFullRebuildRequired() {
                // 等待全量重建或重建被取消时，磁盘快照已不再可信；必须作废以便下次启动执行全量补齐
                self.invalidateDiskSnapshot()
            } else {
                self.persistSnapshotIfDirty(force: true, expectedGeneration: nil)
            }
        }
    }

    // MARK: - 查询

    // 索引关闭或未就绪时仅允许标准应用加权，不从历史补回普通文件。
    var recallScope: FileSearchIndexPolicy.PathMatcher {
        rwLock.read { index?.pathMatcher ?? FileSearchIndexPolicy.PathMatcher(roots: [], home: homePath) }
    }

    func searchWithRevision(
        query: String,
        limit: Int = 60,
        isCancelled: @escaping () -> Bool = { false }
    ) -> (matches: [FileSearchMatch], revision: UInt64) {
        rwLock.read {
            guard let index else { return ([], committedRevision) }
            return (index.search(query: query, limit: limit, isCancelled: isCancelled), committedRevision)
        }
    }

    func search(query: String, limit: Int = 60, isCancelled: @escaping () -> Bool = { false }) -> [FileSearchMatch] {
        searchWithRevision(query: query, limit: limit, isCancelled: isCancelled).matches
    }

    func refreshStandardAppsSyncForTesting() {
        workQueue.sync {
            self.refreshStandardAppsOnWorkQueue(publishRevisionIfChanged: false)
        }
    }

    /// 应用搜索独立于文件名索引。只补充监听索引未覆盖的标准目录，不扩大文件索引范围。
    private func watchUnindexedStandardApps(coveredBy matcher: FileSearchIndexPolicy.PathMatcher?) {
        guard eventStreamStarter == nil else { return }
        let allowed = fixedRoots.map { FileSearchIndexPolicy.PathMatcher(roots: $0, home: homePath) }
        let directories = FileSearchIndexPolicy.standardApplicationDirectories(home: homePath).filter { path in
            if let allowed, allowed.matchRoot(forNormalizedPath: path) == nil { return false }
            return matcher?.shouldProcessNormalizedEventPath(path) == nil
        }
        guard !directories.isEmpty else {
            standardAppWatcher = nil
            return
        }
        if standardAppWatcher == nil {
            standardAppWatcher = SubtreeWatcher(queue: workQueue) { [weak self] changes in
                // FSEvents 已合并同批目录变化，忽略应用包内部的文件写入。
                guard changes.contains(where: { $0.requiresFullReset || !$0.path.lowercased().contains(".app/") }) else { return }
                self?.refreshStandardAppsOnWorkQueue(publishRevisionIfChanged: true)
            }
        }
        standardAppWatcher?.watch(Set(directories))
    }

    private func refreshStandardAppsOnWorkQueue(publishRevisionIfChanged: Bool) {
        let scanned = StandardAppCatalog.scan(home: homePath, allowedRoots: fixedRoots)
        let didChange: Bool = rwLock.write {
            guard cachedStandardApps != scanned else { return false }
            cachedStandardApps = scanned
            if publishRevisionIfChanged {
                committedRevision &+= 1
            }
            return true
        }
        if didChange && publishRevisionIfChanged {
            DispatchQueue.main.async {
                self.indexRevision &+= 1
            }
        }
    }

    private func isStandardAppEventPath(_ normalizedPath: String) -> Bool {
        let dirs = FileSearchIndexPolicy.standardApplicationDirectories(home: homePath)
        for dir in dirs {
            let prefix = FileSearchIndexPolicy.pathPrefix(for: dir)
            if FileSearchIndexPolicy.isPath(normalizedPath, equalToOrUnder: dir, prefix: prefix) {
                return true
            }
        }
        return false
    }

    // MARK: - 内部状态读取与代次管理

    @inline(__always)
    private func withGenerationLock<T>(_ body: () -> T) -> T {
        generationLock.lock()
        defer { generationLock.unlock() }
        return body()
    }

    private func currentGeneration() -> UInt64 { withGenerationLock { buildGeneration } }
    private func isStarted() -> Bool { withGenerationLock { started } }
    private func hasPublishedHealthyState() -> Bool { withGenerationLock { hasPublishedReadyState && lastPublishedWatching } }
    private func recordFullRebuild() { withGenerationLock { fullRebuildCount += 1 } }
    private func recordScopeReconcile() { withGenerationLock { scopeReconcileCount += 1 } }

    private func currentSettings() -> SettingsSnapshot {
        withGenerationLock {
            SettingsSnapshot(enabled: enabledSetting, includeHidden: includeHiddenSetting, config: configSetting)
        }
    }

    private func bumpGeneration(
        expected: UInt64? = nil,
        resetPublishedState: Bool = false
    ) -> UInt64? {
        withGenerationLock {
            if let expected, buildGeneration != expected { return nil }
            guard started, enabledSetting else { return nil }
            buildGeneration &+= 1
            if resetPublishedState {
                hasPublishedReadyState = false
                lastPublishedWatching = false
            }
            return buildGeneration
        }
    }

    private func cancelPendingWorkOnWorkQueue() {
        pendingRebuildWork?.cancel()
        pendingRebuildWork = nil
        for work in unmountRecoveryWorks.values { work.cancel() }
        unmountRecoveryWorks.removeAll()
        unmountingVolumes.removeAll()
    }

    private func reliableSinceEventId(fallback: UInt64) -> UInt64 {
        let current = rwLock.read { lastEventId }
        return current == UInt64(kFSEventStreamEventIdSinceNow) ? fallback : current
    }

    private func commitIndexState(
        scope: ActiveScope?,
        index newIndex: FileSearchIndex?,
        eventId: UInt64,
        persistedEventId: UInt64?,
        dirty: Bool,
        needsRebuild: Bool,
        saveDate: Date? = nil,
        expectedGeneration: UInt64
    ) -> Bool {
        rwLock.write {
            guard self.currentGeneration() == expectedGeneration else { return false }
            if let scope { self.activeScope = scope }
            self.index = newIndex
            self.lastEventId = eventId
            if let persistedEventId { self.lastPersistedEventId = persistedEventId }
            self.isDirty = dirty
            self.needsFullRebuildPending = needsRebuild
            if let saveDate { self.lastSnapshotSaveDate = saveDate }
            self.committedRevision &+= 1
            return true
        }
    }

    private func publishClearedState(generation: UInt64, state newState: State, diskBytes: Int64?) {
        DispatchQueue.main.async {
            guard self.currentGeneration() == generation else { return }
            self.indexedCount = 0
            if let diskBytes { self.snapshotByteCount = diskBytes }
            self.estimatedMemoryBytes = 0
            self.indexRevision &+= 1
            self.state = newState
        }
    }

    private func resolveScope(settings: SettingsSnapshot) -> FileSearchResolvedScope {
        let effectiveConfig = fixedRoots.map {
            FileSearchIndexConfiguration(
                customRoots: $0.map { FileSearchIndexRoot(path: $0) },
                excludeRules: settings.config.excludeRules
            )
        } ?? settings.config

        let unmounting = unmountingVolumes
        let baseProbe = volumeProbe
        let probe: FileSearchScopeResolver.ProbeHandler = unmounting.isEmpty ? baseProbe : { path in
            for vol in unmounting {
                if FileSearchIndexPolicy.isPath(path, equalToOrUnder: vol, prefix: FileSearchIndexPolicy.pathPrefix(for: vol)) {
                    return FileSearchVolumeProbe(access: .missing, volumeUUID: nil, isRootVolume: false)
                }
            }
            return baseProbe(path)
        }
        return FileSearchScopeResolver.resolve(
            configuration: effectiveConfig,
            home: homePath,
            includeHiddenDirectories: settings.includeHidden,
            probe: probe
        )
    }

    private func publishStatuses(_ statuses: [String: FileSearchRootAvailability]) {
        let token: UInt64 = withGenerationLock {
            statusPublishToken &+= 1
            cachedStatuses = statuses
            return statusPublishToken
        }
        DispatchQueue.main.async {
            guard self.withGenerationLock({ self.statusPublishToken == token }) else { return }
            if self.rootStatuses != statuses { self.rootStatuses = statuses }
        }
    }

    // MARK: - 启动、范围同步与重建

    private func commitEmptyIndex(scope: ActiveScope, generation: UInt64) {
        let emptyIndex = FileSearchIndex(
            roots: [],
            rootDevices: [],
            home: homePath,
            includeHiddenDirectories: scope.includeHidden,
            customExcludedPaths: scope.customExcludedPaths,
            customExcludedDirectoryNames: scope.customExcludedDirectoryNames,
            volumeFingerprints: [],
            prebuiltMatcher: scope.pathMatcher
        )
        let sinceNow = UInt64(kFSEventStreamEventIdSinceNow)
        guard commitIndexState(
            scope: scope,
            index: emptyIndex,
            eventId: sinceNow,
            persistedEventId: sinceNow,
            dirty: false,
            needsRebuild: false,
            expectedGeneration: generation
        ) else { return }
        invalidateDiskSnapshot()
        stopEventStreamSync()
        publishReadyState(index: emptyIndex, watching: true, generation: generation)
    }

    /// 按调用方确定的代次启动索引（绝不在执行时擅自递增代次，确保过期的开启任务不能覆盖更新的关闭操作）。
    private func bootIndex(generation: UInt64) {
        let settings = currentSettings()
        guard settings.enabled, currentGeneration() == generation else { return }
        DispatchQueue.main.async {
            guard self.currentGeneration() == generation else { return }
            self.state = .loadingCache
        }

        let resolved = resolveScope(settings: settings)
        publishStatuses(resolved.statuses)
        guard currentGeneration() == generation else { return }

        let scope = ActiveScope(resolved: resolved, home: homePath, includeHidden: settings.includeHidden)
        if resolved.activeRoots.isEmpty {
            commitEmptyIndex(scope: scope, generation: generation)
            return
        }

        if let data = try? Data(contentsOf: snapshotURL, options: .mappedIfSafe),
           let restored = FileSearchIndex.deserialize(
               data: data,
               expectedRoots: resolved.activeRoots,
               expectedDevices: resolved.activeDevices,
               home: homePath,
               includeHiddenDirectories: settings.includeHidden,
               customExcludedPaths: resolved.customExcludedPaths,
               customExcludedDirectoryNames: resolved.customExcludedDirectoryNames,
               volumeFingerprints: resolved.volumeFingerprints
           ) {
            guard commitIndexState(
                scope: scope,
                index: restored.index,
                eventId: restored.lastEventId,
                persistedEventId: restored.lastEventId,
                dirty: false,
                needsRebuild: false,
                saveDate: Date(),
                expectedGeneration: generation
            ) else { return }
            guard let watching = startEventStreamForGeneration(generation, scope: scope, since: restored.lastEventId) else { return }
            publishReadyState(index: restored.index, watching: watching, generation: generation)
            return
        }

        performFullRebuild(generation: generation, preResolved: (resolved, settings.includeHidden))
    }

    private func reconcileCurrentScopeOnWorkQueue(generation: UInt64) {
        guard currentGeneration() == generation else { return }
        let settings = currentSettings()
        guard settings.enabled else { return }
        let resolved = resolveScope(settings: settings)
        publishStatuses(resolved.statuses)
        guard currentGeneration() == generation else { return }
        reconcileScopeOnWorkQueue(generation: generation, resolved: resolved, includeHidden: settings.includeHidden)
    }

    private func reconcileScopeOnWorkQueue(
        generation: UInt64,
        resolved: FileSearchResolvedScope,
        includeHidden: Bool
    ) {
        defer { recordScopeReconcile() }
        guard currentGeneration() == generation else { return }

        let scope = ActiveScope(resolved: resolved, home: homePath, includeHidden: includeHidden)
        if resolved.activeRoots.isEmpty {
            commitEmptyIndex(scope: scope, generation: generation)
            return
        }

        // 分别判断：已有内存索引是否有效、有效范围是否一致、实时监听是否存活、就绪状态是否已发布
        let (liveIndex, pendingRebuild, currentScope, currentEventId) = rwLock.read {
            (index, needsFullRebuildPending, activeScope, lastEventId)
        }
        if let liveIndex, !pendingRebuild, currentScope.matches(resolved: resolved, includeHidden: includeHidden) {
            if checkAndUpdateStreamIfHealthy(scope: scope, expectedGeneration: generation) {
                drainAndApplyPendingEventsOnWorkQueue()
                guard currentGeneration() == generation else { return }
                if !hasPublishedHealthyState() {
                    publishReadyState(index: liveIndex, watching: true, generation: generation)
                }
                return
            }
            // 有效范围未变但监听缺失（例如上次启动被取消或失败），复用现有索引并从可靠事件编号恢复监听
            guard let watching = startEventStreamForGeneration(generation, scope: scope, since: currentEventId) else { return }
            publishReadyState(index: liveIndex, watching: watching, generation: generation)
            return
        }

        // 优先尝试原地裁剪（移除目录、外置盘断开、仅新增排除规则）：零全量重建，本机搜索持续可用
        let pruneResult: (canPruneOnly: Bool, prunedAny: Bool, eventId: UInt64, liveIndex: FileSearchIndex?) = rwLock.write {
            guard self.currentGeneration() == generation, let current = self.index else {
                return (false, false, UInt64(kFSEventStreamEventIdSinceNow), nil)
            }
            let canPruneOnly = !self.needsFullRebuildPending
                && Self.canSatisfyByInPlacePrune(
                    currentIndex: current,
                    resolved: resolved,
                    includeHidden: includeHidden,
                    newMatcher: scope.pathMatcher
                )
            if canPruneOnly {
                let changed = current.pruneScope(
                    keepingRoots: resolved.activeRoots,
                    rootDevices: resolved.activeDevices,
                    volumeFingerprints: resolved.volumeFingerprints,
                    customExcludedPaths: resolved.customExcludedPaths,
                    customExcludedDirectoryNames: resolved.customExcludedDirectoryNames
                )
                self.activeScope = scope
                if changed {
                    self.isDirty = true
                    self.committedRevision &+= 1
                }
                return (true, changed, self.lastEventId, current)
            }

            // 需要后台全量重建（新增目录、外置盘重挂、移除排除规则）：
            // 先原地移除失效根与新增排除项并标记 needsFullRebuildPending，使后台重建期间有效本机搜索持续准确。
            self.needsFullRebuildPending = true
            let deviceByNewRoot = Dictionary(uniqueKeysWithValues: zip(resolved.activeRoots, resolved.activeDevices))
            var keepRoots: [String] = []
            var keepDevices: [dev_t] = []
            for (i, r) in current.roots.enumerated() {
                guard let newDev = deviceByNewRoot[r] else { continue }
                let oldDev = i < current.rootDevices.count ? current.rootDevices[i] : 0
                if newDev != 0 && oldDev != 0 && newDev != oldDev { continue }
                keepRoots.append(r)
                keepDevices.append(oldDev)
            }
            let beforeCount = current.activeCount
            _ = current.pruneScope(
                keepingRoots: keepRoots,
                rootDevices: keepDevices,
                volumeFingerprints: current.volumeFingerprints,
                customExcludedPaths: FileSearchIndexConfiguration.collapseOverlappingPaths(
                    current.customExcludedPaths + resolved.customExcludedPaths
                ),
                customExcludedDirectoryNames: current.customExcludedDirectoryNames.union(resolved.customExcludedDirectoryNames)
            )
            let pruned = current.activeCount != beforeCount
            if pruned { self.committedRevision &+= 1 }
            return (false, pruned, self.lastEventId, current)
        }

        guard currentGeneration() == generation else { return }

        if pruneResult.canPruneOnly, let liveIndex = pruneResult.liveIndex {
            // 先取出配置变更期间已在监听队列里排队的事件，按新范围过滤并应用后再决定复用或重启监听流
            drainAndApplyPendingEventsOnWorkQueue()
            guard currentGeneration() == generation else { return }

            let watching: Bool
            if checkAndUpdateStreamIfHealthy(scope: scope, expectedGeneration: generation) {
                watching = true
            } else {
                let since = reliableSinceEventId(fallback: pruneResult.eventId)
                guard let startedWatch = startEventStreamForGeneration(generation, scope: scope, since: since) else { return }
                watching = startedWatch
            }

            if pruneResult.prunedAny || rwLock.read({ self.isDirty }) {
                persistSnapshotIfDirty(force: true, expectedGeneration: generation)
            }
            publishReadyState(index: liveIndex, watching: watching, generation: generation)
            return
        }

        if pruneResult.prunedAny, let liveIndex = pruneResult.liveIndex {
            let count = liveIndex.activeCount
            let memBytes = liveIndex.estimatedMemoryBytes
            DispatchQueue.main.async {
                guard self.currentGeneration() == generation else { return }
                self.indexedCount = count
                self.estimatedMemoryBytes = memBytes
                self.indexRevision &+= 1
            }
        }

        performFullRebuild(generation: generation, preResolved: (resolved, includeHidden))
    }

    /// 判断新范围是否可完全通过原地裁剪旧索引达成（无新增根目录、无设备变更、无取消排除、无隐藏目录开关变化）。
    private static func canSatisfyByInPlacePrune(
        currentIndex: FileSearchIndex,
        resolved: FileSearchResolvedScope,
        includeHidden: Bool,
        newMatcher: FileSearchIndexPolicy.PathMatcher
    ) -> Bool {
        guard currentIndex.includeHiddenDirectories == includeHidden else { return false }

        var oldRootInfo: [String: (index: Int, device: dev_t)] = [:]
        oldRootInfo.reserveCapacity(currentIndex.roots.count)
        for (i, r) in currentIndex.roots.enumerated() {
            oldRootInfo[r] = (i, i < currentIndex.rootDevices.count ? currentIndex.rootDevices[i] : 0)
        }
        var lastOldIdx = -1
        for (root, newDev) in zip(resolved.activeRoots, resolved.activeDevices) {
            guard let info = oldRootInfo[root], info.index > lastOldIdx else { return false }
            lastOldIdx = info.index
            if newDev != 0 && info.device != 0 && newDev != info.device { return false }
        }
        for oldExcluded in currentIndex.customExcludedPaths where !newMatcher.isCustomExcludedPath(oldExcluded) {
            return false
        }
        return currentIndex.customExcludedDirectoryNames.isSubset(of: resolved.customExcludedDirectoryNames)
    }

    private func performFullRebuild(
        generation: UInt64,
        preResolved: (FileSearchResolvedScope, Bool)? = nil
    ) {
        guard currentGeneration() == generation else { return }
        pendingRebuildWork?.cancel()
        pendingRebuildWork = nil
        guard markFullRebuildRequired(expectedGeneration: generation) else { return }
        stopEventStreamSync()

        let resolved: FileSearchResolvedScope
        let includeHidden: Bool
        if let preResolved {
            (resolved, includeHidden) = preResolved
        } else {
            let settings = currentSettings()
            includeHidden = settings.includeHidden
            resolved = resolveScope(settings: settings)
            publishStatuses(resolved.statuses)
        }
        guard currentGeneration() == generation else { return }

        let scope = ActiveScope(resolved: resolved, home: homePath, includeHidden: includeHidden)
        if resolved.activeRoots.isEmpty {
            commitEmptyIndex(scope: scope, generation: generation)
            return
        }

        recordFullRebuild()
        invalidateDiskSnapshot()
        withGenerationLock {
            if buildGeneration == generation {
                hasPublishedReadyState = false
                lastPublishedWatching = false
            }
        }
        DispatchQueue.main.async {
            guard self.currentGeneration() == generation else { return }
            self.state = .indexing(scanned: 0)
        }

        let startEventId = UInt64(FSEventsGetCurrentEventId())
        let progressLock = NSLock()
        var lastProgressUpdate = Date.distantPast
        let built = FileSearchIndex.build(
            roots: resolved.activeRoots,
            rootDevices: resolved.activeDevices,
            home: homePath,
            includeHiddenDirectories: includeHidden,
            customExcludedPaths: resolved.customExcludedPaths,
            customExcludedDirectoryNames: resolved.customExcludedDirectoryNames,
            volumeFingerprints: resolved.volumeFingerprints,
            preResolvedRoots: true,
            prebuiltMatcher: scope.pathMatcher,
            concurrency: 4,
            isCancelled: { [weak self] in
                guard let self else { return true }
                return self.currentGeneration() != generation
            },
            onProgress: { [weak self] count in
                let now = Date()
                progressLock.lock()
                let shouldEmit = now.timeIntervalSince(lastProgressUpdate) >= 0.12
                if shouldEmit { lastProgressUpdate = now }
                progressLock.unlock()
                guard shouldEmit else { return }
                DispatchQueue.main.async {
                    guard let self, self.currentGeneration() == generation else { return }
                    self.state = .indexing(scanned: count)
                }
            }
        )

        guard let built else { return }
        guard commitIndexState(
            scope: scope,
            index: built,
            eventId: startEventId,
            persistedEventId: nil,
            dirty: true,
            needsRebuild: false,
            expectedGeneration: generation
        ) else { return }
        persistSnapshotIfDirty(force: true, expectedGeneration: generation)
        refreshStandardAppsOnWorkQueue(publishRevisionIfChanged: false)

        guard let watching = startEventStreamForGeneration(generation, scope: scope, since: startEventId) else { return }
        publishReadyState(index: built, watching: watching, generation: generation)
    }

    private func publishReadyState(index: FileSearchIndex, watching: Bool, generation: UInt64) {
        watchUnindexedStandardApps(coveredBy: watching ? index.pathMatcher : nil)
        let count = index.activeCount
        let memBytes = index.estimatedMemoryBytes
        let diskBytes = Self.diskSnapshotSize(at: snapshotURL)
        DispatchQueue.main.async {
            let allowed = self.withGenerationLock { () -> Bool in
                guard self.buildGeneration == generation else { return false }
                self.hasPublishedReadyState = true
                self.lastPublishedWatching = watching
                return true
            }
            guard allowed else { return }
            self.indexedCount = count
            self.snapshotByteCount = diskBytes
            self.estimatedMemoryBytes = memBytes
            self.indexRevision &+= 1
            let now = Date()
            self.state = watching ? .ready(count: count, lastUpdated: now) : .watchFailed(count: count, lastUpdated: now)
        }
    }

    private func stopAndClear(generation: UInt64, removeSnapshot: Bool) {
        removeVolumeObservers()
        stopEventStreamSync()
        workQueue.async { [weak self] in
            guard let self, self.currentGeneration() == generation else { return }
            self.watchUnindexedStandardApps(coveredBy: nil)
            self.clearOnWorkQueue(generation: generation, removeSnapshot: removeSnapshot)
            // 等同队列的监听启动后核对一次，避免切换期间漏掉应用变更。
            self.workQueue.async { [weak self] in
                guard let self, self.currentGeneration() == generation else { return }
                self.refreshStandardAppsOnWorkQueue(publishRevisionIfChanged: true)
            }
        }
    }

    private func clearOnWorkQueue(generation: UInt64, removeSnapshot: Bool) {
        self.cancelPendingWorkOnWorkQueue()
        let sinceNow = UInt64(kFSEventStreamEventIdSinceNow)
        guard self.commitIndexState(
            scope: nil,
            index: nil,
            eventId: sinceNow,
            persistedEventId: sinceNow,
            dirty: false,
            needsRebuild: false,
            expectedGeneration: generation
        ) else { return }
        if removeSnapshot { try? FileManager.default.removeItem(at: self.snapshotURL) }
        self.publishClearedState(
            generation: generation,
            state: .disabled,
            diskBytes: Self.diskSnapshotSize(at: self.snapshotURL)
        )
    }

    // MARK: - FSEvents 增量同步（流代次 streamEpoch 独立于任务代次 buildGeneration）

    /// 为指定代次启动监听；若启动返回时该代次已过期，自动仅停止本次创建的流并返回 `nil`。
    private func startEventStreamForGeneration(_ generation: UInt64, scope: ActiveScope, since eventId: UInt64) -> Bool? {
        let (watching, epoch): (Bool, UInt64) = fsEventQueue.sync {
            guard self.currentGeneration() == generation else { return (false, 0) }
            return self.installEventStreamOnQueue(scope: scope, since: eventId)
        }
        guard currentGeneration() == generation else {
            if epoch != 0 {
                fsEventQueue.sync {
                    if self.streamEpoch == epoch { self.teardownEventStreamOnQueue() }
                }
            }
            return nil
        }
        return watching
    }

    private func hasActiveEventStream(matchingRoots roots: [String]) -> Bool {
        fsEventQueue.sync { streamActive && streamScope?.roots == roots }
    }

    private func currentStreamEpoch() -> UInt64 {
        fsEventQueue.sync { streamActive ? streamEpoch : 0 }
    }

    /// 若当前监听流存活且监听根一致，原地更新其范围匹配器并保留监听流与待处理事件。
    private func checkAndUpdateStreamIfHealthy(scope: ActiveScope, expectedGeneration: UInt64) -> Bool {
        fsEventQueue.sync {
            guard self.currentGeneration() == expectedGeneration,
                  self.streamActive,
                  self.streamScope?.roots == scope.roots else { return false }
            self.streamScope = scope
            return true
        }
    }

    // 只有串行 workQueue 真正开始应用时才取走事件。切换监听时也从同一处取，
    // 避免后来的事件先提交编号，导致早先已排队的目录更新被旧流代次丢弃。
    private func drainAndApplyPendingEventsOnWorkQueue(expectedEpoch: UInt64? = nil) {
        let drained: (paths: [String: Bool], maxEventId: UInt64, epoch: UInt64) = fsEventQueue.sync {
            if let expectedEpoch, expectedEpoch != streamEpoch { return ([:], 0, 0) }
            let batch = pendingEventPaths
            let maxId = pendingMaxEventId
            let epoch = streamActive ? streamEpoch : 0
            clearPendingEventsOnQueue()
            return (batch, maxId, epoch)
        }
        if !drained.paths.isEmpty || drained.maxEventId > 0 {
            applyDirectoryUpdates(paths: drained.paths, maxEventId: drained.maxEventId, streamEpoch: drained.epoch)
        }
    }

    private func stopEventStreamSync() {
        fsEventQueue.sync { self.teardownEventStreamOnQueue() }
    }

    private func clearPendingEventsOnQueue() {
        pendingDrainWork?.cancel()
        pendingDrainWork = nil
        pendingDrainIsIdleOnly = false
        pendingEventPaths.removeAll()
        pendingMaxEventId = 0
    }

    private func teardownEventStreamOnQueue() {
        streamEpoch &+= 1
        streamActive = false
        if let stream = eventStream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            eventStream = nil
        }
        streamScope = nil
        clearPendingEventsOnQueue()
    }

    private func installEventStreamOnQueue(scope: ActiveScope, since eventId: UInt64) -> (watching: Bool, epoch: UInt64) {
        teardownEventStreamOnQueue()
        streamEpoch &+= 1
        let assignedEpoch = streamEpoch
        streamScope = scope
        eventStreamRootsObserver?(scope.roots)

        if let starter = eventStreamStarter {
            let ok = starter(eventId)
            if ok {
                streamActive = true
                return (true, assignedEpoch)
            }
            streamScope = nil
            return (false, 0)
        }

        guard !scope.roots.isEmpty else { return (true, assignedEpoch) }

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

        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagNoDefer
                | kFSEventStreamCreateFlagWatchRoot
        )
        guard let stream = FSEventStreamCreate(
            nil,
            callback,
            &context,
            scope.roots as CFArray,
            FSEventStreamEventId(eventId),
            0.4,
            flags
        ) else {
            streamScope = nil
            NSLog("[FileSearchIndexService] 无法创建 FSEvents 监听")
            return (false, 0)
        }
        FSEventStreamSetDispatchQueue(stream, fsEventQueue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            streamScope = nil
            NSLog("[FileSearchIndexService] 启动 FSEvents 监听失败")
            return (false, 0)
        }
        eventStream = stream
        streamActive = true
        return (true, assignedEpoch)
    }

    /// 供测试在 fsEventQueue 上直接注入 FSEvents 事件批次。
    func enqueueFSEventsForTesting(paths: [String], flags: [FSEventStreamEventFlags], ids: [FSEventStreamEventId]) {
        fsEventQueue.sync { self.handleFSEvents(paths: paths, flags: flags, ids: ids) }
    }

    private func handleFSEvents(paths: [String], flags: [FSEventStreamEventFlags], ids: [FSEventStreamEventId]) {
        guard currentSettings().enabled, streamActive, let scope = streamScope else { return }
        let pathMatcher = scope.pathMatcher
        let currentEpoch = streamEpoch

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
            if (flag & historyDoneFlag) != 0 { continue }
            let eventId = idx < ids.count ? UInt64(ids[idx]) : 0
            if eventId > maxEventId && eventId != UInt64(kFSEventStreamEventIdSinceNow) {
                maxEventId = eventId
            }
            if (flag & rebuildFlags) != 0 {
                needsFullRebuild = true
                continue
            }
            let normalized = FileSearchIndexPolicy.normalizePath(path)
            if pathMatcher.shouldProcessNormalizedEventPath(normalized) != nil {
                let recursive = (flag & mustScanSubDirsFlag) != 0
                pendingEventPaths[normalized] = (pendingEventPaths[normalized] ?? false) || recursive
            }
        }

        // 不在 FSEvents 回调中提前推进 lastEventId，必须等 workQueue 实际应用完成后再推进
        if needsFullRebuild {
            clearPendingEventsOnQueue()
            rwLock.write { needsFullRebuildPending = true }
            workQueue.async { [weak self] in
                self?.scheduleDebouncedFullRebuildOnWorkQueue()
            }
            return
        }

        if isFullRebuildRequired() {
            clearPendingEventsOnQueue()
            return
        }

        if maxEventId > pendingMaxEventId { pendingMaxEventId = maxEventId }
        let hasPaths = !pendingEventPaths.isEmpty
        guard hasPaths || pendingMaxEventId > 0 else { return }

        if pendingDrainWork != nil {
            if !hasPaths || !pendingDrainIsIdleOnly { return }
            pendingDrainWork?.cancel()
            pendingDrainWork = nil
        }

        let isIdleOnly = !hasPaths
        pendingDrainIsIdleOnly = isIdleOnly
        let delay: TimeInterval = eventDebounceInterval <= 0
            ? 0
            : (isIdleOnly ? max(eventDebounceInterval, 2.0) : eventDebounceInterval)

        let work = DispatchWorkItem { [weak self] in
            self?.drainAndApplyPendingEventsOnWorkQueue(expectedEpoch: currentEpoch)
        }
        pendingDrainWork = work
        if delay <= 0 {
            workQueue.async(execute: work)
        } else {
            workQueue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func applyDirectoryUpdates(paths: [String: Bool], maxEventId: UInt64, streamEpoch expectedEpoch: UInt64) {
        guard expectedEpoch != 0,
              currentSettings().enabled,
              currentStreamEpoch() == expectedEpoch,
              !isFullRebuildRequired() else { return }

        let (scope, hasIndex) = rwLock.read { (activeScope, index != nil) }
        guard hasIndex else { return }

        // 即便整批路径均被排除，也走末尾同一个提交点确认事件编号。
        let sorted = paths.sorted { $0.key.count != $1.key.count ? $0.key.count < $1.key.count : $0.key < $1.key }
        var changed = false
        var touchedStandardAppDir = false
        // 递归覆盖前缀按索引根分组，避免父根递归更新误吞独立子根（Library 白名单显式工作区或嵌套挂载卷）的事件
        var coveredRecursivePrefixesByRoot: [Int: [String]] = [:]
        func alreadyScanned(_ path: String, root: Int) -> Bool {
            coveredRecursivePrefixesByRoot[root]?.contains {
                FileSearchIndexPolicy.relativeSubstring(of: path, underPrefix: $0) != nil
            } == true
        }

        for (rawPath, rawRecursive) in sorted {
            guard currentSettings().enabled,
                  currentStreamEpoch() == expectedEpoch,
                  !isFullRebuildRequired() else { return }

            guard let rawMatched = scope.pathMatcher.shouldProcessNormalizedEventPath(rawPath) else { continue }
            if alreadyScanned(rawPath, root: rawMatched.index) { continue }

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
                (targetPath, recursive, existingChildren, rootDevs) = (rawPath, rawRecursive, initialLookup.existingChildren, initialLookup.rootDevs)
            } else {
                var st = stat()
                if lstat(rawPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR {
                    (targetPath, recursive, existingChildren, rootDevs) = rwLock.read {
                        guard let current = index else { return (rawPath, rawRecursive, [], []) }
                        if let ancestor = current.nearestIndexedNode(forPath: rawPath) {
                            return (ancestor.path, true, current.existingChildDirectoryNames(atNodeIndex: ancestor.index), current.rootDevices)
                        }
                        return (rawPath, rawRecursive, [], current.rootDevices)
                    }
                } else {
                    (targetPath, recursive, existingChildren, rootDevs) = (rawPath, rawRecursive, [], initialLookup.rootDevs)
                }
            }

            let targetRootIndex: Int
            if targetPath == rawPath {
                targetRootIndex = rawMatched.index
            } else if let targetMatched = scope.pathMatcher.matchRoot(forNormalizedPath: targetPath) {
                targetRootIndex = targetMatched.index
            } else {
                continue
            }

            if targetPath != rawPath && alreadyScanned(targetPath, root: targetRootIndex) { continue }

            guard let snapshot = FileSearchIndex.scanDirectoryUpdate(
                atPath: targetPath,
                roots: scope.roots,
                rootDevices: rootDevs,
                home: homePath,
                includeHiddenDirectories: scope.includeHidden,
                existingChildDirNames: existingChildren,
                customExcludedPaths: scope.customExcludedPaths,
                customExcludedDirectoryNames: scope.customExcludedDirectoryNames,
                matcher: scope.pathMatcher,
                recursive: recursive
            ) else { continue }

            if case .needsFullRebuild = snapshot {
                rwLock.write { needsFullRebuildPending = true }
                scheduleDebouncedFullRebuildOnWorkQueue()
                return
            }

            let updated = rwLock.write { () -> Bool in
                guard !self.needsFullRebuildPending, let current = self.index else { return false }
                let didUpdate = current.applyDirectoryUpdate(snapshot)
                if didUpdate {
                    self.isDirty = true
                    self.committedRevision &+= 1
                }
                return didUpdate
            }
            if updated {
                changed = true
                if isStandardAppEventPath(targetPath) {
                    touchedStandardAppDir = true
                }
            }
            if recursive {
                coveredRecursivePrefixesByRoot[targetRootIndex, default: []]
                    .append(FileSearchIndexPolicy.pathPrefix(for: targetPath))
            }
        }

        guard currentSettings().enabled, currentStreamEpoch() == expectedEpoch else { return }
        let shouldPublishAndPersist = rwLock.write { () -> Bool in
            guard !self.needsFullRebuildPending, self.index != nil else { return false }
            if maxEventId > 0, (maxEventId > self.lastEventId || self.lastEventId == UInt64(kFSEventStreamEventIdSinceNow)) {
                self.lastEventId = maxEventId
            }
            return changed
        }

        if shouldPublishAndPersist {
            if touchedStandardAppDir {
                refreshStandardAppsOnWorkQueue(publishRevisionIfChanged: false)
            }
            let (count, memBytes) = rwLock.read { (index?.activeCount ?? 0, index?.estimatedMemoryBytes ?? 0) }
            let publishGeneration = currentGeneration()
            DispatchQueue.main.async {
                guard self.currentGeneration() == publishGeneration else { return }
                self.indexedCount = count
                self.estimatedMemoryBytes = memBytes
                self.indexRevision &+= 1
                switch self.state {
                case .ready: self.state = .ready(count: count, lastUpdated: Date())
                case .watchFailed: self.state = .watchFailed(count: count, lastUpdated: Date())
                case .disabled, .loadingCache, .indexing: break
                }
            }
            persistSnapshotIfDirty(force: false, expectedGeneration: publishGeneration)
        }
    }

    private func isFullRebuildRequired() -> Bool { rwLock.read { needsFullRebuildPending } }

    @discardableResult
    private func markFullRebuildRequired(expectedGeneration: UInt64) -> Bool {
        rwLock.write {
            guard self.currentGeneration() == expectedGeneration else { return false }
            needsFullRebuildPending = true
            return true
        }
    }

    private func invalidateDiskSnapshot() {
        try? FileManager.default.removeItem(at: snapshotURL)
        let diskBytes = Self.diskSnapshotSize(at: snapshotURL)
        DispatchQueue.main.async { self.snapshotByteCount = diskBytes }
    }

    private func scheduleDebouncedFullRebuildOnWorkQueue() {
        // 切换监听流不会修复不完整的索引，只有成功重建或清空后才可取消补扫。
        guard isFullRebuildRequired(), currentSettings().enabled else { return }
        invalidateDiskSnapshot()
        pendingRebuildWork?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingRebuildWork = nil
            guard self.isFullRebuildRequired() else { return }
            self.rebuildIndex()
        }
        pendingRebuildWork = item
        workQueue.asyncAfter(deadline: .now() + fullRebuildDebounceInterval, execute: item)
    }

    private func persistSnapshotIfDirty(force: Bool, expectedGeneration: UInt64?) {
        let snapshotInfo: (data: Data, eventId: UInt64)? = rwLock.read {
            if let expectedGeneration, self.currentGeneration() != expectedGeneration { return nil }
            guard !needsFullRebuildPending, let index else { return nil }
            let eventIdAdvanced = force && lastEventId != lastPersistedEventId
            guard isDirty || eventIdAdvanced else { return nil }
            if !force && Date().timeIntervalSince(lastSnapshotSaveDate) < 60 { return nil }
            return (index.serialize(lastEventId: lastEventId), lastEventId)
        }
        guard let snapshotInfo else { return }
        if let expectedGeneration, currentGeneration() != expectedGeneration { return }
        do {
            try PrivateStorage.ensurePrivateDirectory(snapshotURL.deletingLastPathComponent())
            try snapshotInfo.data.write(to: snapshotURL, options: .atomic)
            PrivateStorage.restrictFile(snapshotURL)
            if isFullRebuildRequired() || (expectedGeneration != nil && currentGeneration() != expectedGeneration) {
                invalidateDiskSnapshot()
                return
            }
            rwLock.write {
                if let expectedGeneration, self.currentGeneration() != expectedGeneration { return }
                self.isDirty = false
                self.lastPersistedEventId = snapshotInfo.eventId
                self.lastSnapshotSaveDate = Date()
            }
            let diskBytes = Int64(snapshotInfo.data.count)
            DispatchQueue.main.async {
                if let expectedGeneration, self.currentGeneration() != expectedGeneration { return }
                self.snapshotByteCount = diskBytes
            }
        } catch {
            NSLog("[FileSearchIndexService] 写入索引快照失败: %@", error.localizedDescription)
        }
    }
}
