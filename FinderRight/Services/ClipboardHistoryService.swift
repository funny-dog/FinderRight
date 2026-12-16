import AppKit
import Combine
import FinderRightKit

/// 轻量剪贴板历史服务：默认开启，在本机保留最近 N 条文本、图片或文件引用（关闭或清空时删除磁盘数据）。
final class ClipboardHistoryService: ObservableObject {
    static let shared = ClipboardHistoryService()

    private static let pollInterval: TimeInterval = 0.5
    private static let pollTolerance: TimeInterval = 0.15
    private static let sensitiveAppRefreshInterval: TimeInterval = 2.0
    private static let maxPendingTIFFCount = 4
    private static let maxPendingTIFFBytes = 64 * 1024 * 1024

    private enum CapturedPasteboardPayload {
        case ready(ClipboardItem.Kind)
        case pendingTIFF(Data, fallbackText: String?)
    }

    private struct PendingTIFFJob {
        let id: UUID
        let sequence: UInt64
        let capturedAt: Date
        let generation: UInt64
        let tiffData: Data
        let fallbackText: String?
    }

    @Published private(set) var items: [ClipboardItem] = []
    @Published private(set) var isEnabled: Bool
    @Published private(set) var limit: Int
    @Published private(set) var recordSensitive: Bool
    @Published private(set) var isPinned: Bool
    @Published private(set) var showDetails: Bool

    private let config: SharedConfig
    private let persistence: ClipboardHistoryPersistence
    private let ioQueue = DispatchQueue(label: "com.finderright.app.clipboardHistory.io", qos: .utility)
    private let imageQueue = DispatchQueue(label: "com.finderright.app.clipboardHistory.image", qos: .userInitiated)
    private let saveLock = NSLock()
    private var pendingPersistenceSnapshot: [ClipboardItem]?
    private var pendingTempRemovalURLs: [URL] = []
    private var pendingClearTempDirectory = false
    private var persistenceScheduled = false
    private let imageLock = NSLock()
    private var pendingTIFFJobs: [PendingTIFFJob] = []
    private var pendingTIFFBytes: Int = 0
    private var tiffWorkerRunning = false
    private var sessionGeneration: UInt64 = 0
    private var nextCaptureSequence: UInt64 = 0
    private var itemSequences: [UUID: UInt64] = [:]
    private var store: ClipboardHistoryStore
    private var timer: Timer?
    private var mouseMonitor: Any?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var sensitiveMenuBarPIDs: [pid_t: String] = [:]
    private var lastSensitiveAppRefresh: TimeInterval = 0
    private var sensitiveMenuBarTracker = ClipboardHistoryStore.SensitiveMenuBarTracker()
    private var lastChangeCount: Int
    private let suppressionLock = NSLock()
    private var internalSuppressionCount: Int = 0
    private let tempDragDirectory: URL

    init(config: SharedConfig = .shared,
         persistence: ClipboardHistoryPersistence = ClipboardHistoryPersistence()) {
        self.config = config
        self.persistence = persistence
        let savedLimit = config.clipboardHistoryLimit
        let enabled = config.clipboardEnabled
        self.isEnabled = enabled
        self.limit = savedLimit
        self.recordSensitive = config.clipboardRecordSensitive
        self.isPinned = config.clipboardWindowPinned
        self.showDetails = config.clipboardShowDetails
        self.lastChangeCount = NSPasteboard.general.changeCount
        self.tempDragDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FinderRightClipboard-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        if enabled {
            let restored = persistence.load(limit: savedLimit)
            self.store = ClipboardHistoryStore(limit: savedLimit, items: restored)
            self.items = self.store.items
            for item in self.store.items.reversed() {
                self.nextCaptureSequence += 1
                self.itemSequences[item.id] = self.nextCaptureSequence
            }
        } else {
            self.store = ClipboardHistoryStore(limit: savedLimit)
            self.items = []
            schedulePersistence(snapshot: [], clearTempDirectoryIfEmpty: true)
        }
    }

    deinit {
        timer?.invalidate()
        removeMouseMonitor()
        removeWorkspaceObservers()
        cleanupAllTemporaryFiles()
    }

    func start() {
        refreshConfig()
    }

    func setEnabled(_ enabled: Bool) {
        config.clipboardEnabled = enabled
        refreshConfig()
        GlobalClipboardShortcut.shared.refresh()
    }

    func setLimit(_ newLimit: Int) {
        config.clipboardHistoryLimit = newLimit
        refreshConfig()
    }

    func setRecordSensitive(_ enabled: Bool) {
        config.clipboardRecordSensitive = enabled
        refreshConfig()
    }

    func setPinned(_ pinned: Bool) {
        config.clipboardWindowPinned = pinned
        isPinned = config.clipboardWindowPinned
    }

    func setShowDetails(_ show: Bool) {
        config.clipboardShowDetails = show
        showDetails = config.clipboardShowDetails
    }

    func refreshConfig() {
        config.reload()
        let enabled = config.clipboardEnabled
        let configuredLimit = config.clipboardHistoryLimit
        let allowSensitive = config.clipboardRecordSensitive
        let pinned = config.clipboardWindowPinned
        let details = config.clipboardShowDetails

        if isEnabled != enabled { isEnabled = enabled }
        if limit != configuredLimit { limit = configuredLimit }
        if recordSensitive != allowSensitive { recordSensitive = allowSensitive }
        if isPinned != pinned { isPinned = pinned }
        if showDetails != details { showDetails = details }

        if enabled {
            let previousItems = store.items
            store.setLimit(configuredLimit)
            if store.items != previousItems {
                finishStoreMutation(previousIds: previousItems.map(\.id))
            }
            startPollingIfNeeded()
        } else {
            stopPolling()
            clear()
            ClipboardHistoryController.shared.close()
        }
    }

    func clear() {
        let previousIds = store.items.map(\.id)
        invalidatePendingImageWork()
        store.clear()
        itemSequences.removeAll()
        items = []
        ClipboardPreviewLoader.evictAll()
        schedulePersistence(
            snapshot: [],
            removingTempURLs: previousIds.map(temporaryFileURL(forItemId:)),
            clearTempDirectoryIfEmpty: true
        )
    }

    func removeItem(id: UUID) {
        guard store.items.contains(where: { $0.id == id }) else { return }
        store.remove(id: id)
        itemSequences.removeValue(forKey: id)
        items = store.items
        ClipboardPreviewLoader.evict(id: id)
        schedulePersistence(
            snapshot: store.items,
            removingTempURLs: [temporaryFileURL(forItemId: id)]
        )
    }

    /// 退出前停止轮询并等待在途写盘完成，保留持久化历史并清理拖拽临时文件。
    func prepareForTermination() {
        invalidatePendingImageWork()
        stopPolling()
        flushPendingSaveSync()
        cleanupAllTemporaryFiles()
    }

    /// 将条目写回系统剪贴板并置顶，返回是否写入成功
    @discardableResult
    func copyItem(_ item: ClipboardItem,
                  pasteboard: NSPasteboard = .general,
                  showToast: Bool = true) -> Bool {
        pasteboard.clearContents()

        let wrote: Bool
        switch item.kind {
        case .text(let text):
            wrote = pasteboard.setString(text, forType: .string)
        case .image(let data, _, _):
            wrote = pasteboard.setData(data, forType: .png)
        case .files(let urls):
            wrote = pasteboard.writeObjects(urls.map { $0 as NSURL })
        }

        if pasteboard === NSPasteboard.general {
            lastChangeCount = pasteboard.changeCount
        }
        guard wrote else {
            if showToast {
                ClipboardToast.showCopied(message: NSLocalizedString("无法写入剪贴板", comment: "notification"), isWarning: true)
            }
            return false
        }

        let seq = allocateCaptureSequence()
        commitRecordedKind(item.kind, id: item.id, copiedAt: Date(), sequence: seq)
        if showToast {
            ClipboardToast.showCopied()
        }
        return true
    }

    func filterDroppedFileURLs(_ urls: [URL]) -> [URL] {
        ClipboardHistoryStore.normalizedFileURLs(urls, excludingDirectory: tempDragDirectory)
    }

    /// 接收外部拖入的本地文件：同步写入系统剪贴板、记入历史顶部并持久化。
    @discardableResult
    func recordDroppedFiles(_ urls: [URL],
                            pasteboard: NSPasteboard = .general,
                            showToast: Bool = true) -> Bool {
        guard isEnabled else { return false }
        let filtered = filterDroppedFileURLs(urls)
        guard !filtered.isEmpty else { return false }
        return copyItem(ClipboardItem(kind: .files(filtered)), pasteboard: pasteboard, showToast: showToast)
    }

    static func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
        ClipboardFileContent.fileURLs(from: pasteboard)
    }

    /// 为图片条目生成临时 PNG 文件 URL，便于拖入 Finder 或其他接收文件的应用
    func temporaryDragFileURL(for item: ClipboardItem) -> URL? {
        guard case .image(let data, _, _) = item.kind else { return nil }
        let fileURL = temporaryFileURL(forItemId: item.id)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            return fileURL
        }
        do {
            try PrivateStorage.ensurePrivateDirectory(tempDragDirectory)
            try data.write(to: fileURL, options: .atomic)
            PrivateStorage.restrictFile(fileURL)
            return fileURL
        } catch {
            return nil
        }
    }

    // MARK: - 剪贴板轮询

    private func startPollingIfNeeded() {
        updateSensitiveTracking()
        guard timer == nil else { return }
        lastChangeCount = NSPasteboard.general.changeCount
        let pollTimer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            self?.pollPasteboard()
        }
        pollTimer.tolerance = Self.pollTolerance
        RunLoop.main.add(pollTimer, forMode: .common)
        timer = pollTimer
    }

    private func stopPolling() {
        timer?.invalidate()
        timer = nil
        clearSensitiveTracking()
    }

    private func updateSensitiveTracking() {
        guard isEnabled && !recordSensitive else {
            clearSensitiveTracking()
            return
        }
        installWorkspaceObserversIfNeeded()
        installMouseMonitorIfNeeded()
        refreshSensitiveMenuBarPIDs(force: true)
    }

    private func clearSensitiveTracking() {
        removeMouseMonitor()
        removeWorkspaceObservers()
        sensitiveMenuBarPIDs.removeAll()
        lastSensitiveAppRefresh = 0
        sensitiveMenuBarTracker.clear()
    }

    private func installWorkspaceObserversIfNeeded() {
        guard workspaceObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        let launchObserver = center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let bundleId = app.bundleIdentifier,
                  ClipboardHistoryStore.sensitiveMenuBarBundleIdentifiers.contains(bundleId) else { return }
            self.sensitiveMenuBarPIDs[app.processIdentifier] = bundleId
        }
        let terminateObserver = center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            // 仅移除已退出进程 PID，保留 sensitiveMenuBarTracker 的 1.5s 保护窗口，
            // 避免复制后菜单栏进程立即退出时提前解除保护导致敏感内容被误记入历史。
            self.handleSensitiveProcessTerminated(pid: app.processIdentifier)
        }
        workspaceObservers = [launchObserver, terminateObserver]
    }

    func handleSensitiveProcessTerminated(pid: pid_t) {
        sensitiveMenuBarPIDs.removeValue(forKey: pid)
    }

    private func removeWorkspaceObservers() {
        guard !workspaceObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            center.removeObserver(observer)
        }
        workspaceObservers.removeAll()
    }

    private func refreshSensitiveMenuBarPIDs(force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastSensitiveAppRefresh >= Self.sensitiveAppRefreshInterval else { return }
        lastSensitiveAppRefresh = now
        var pidBundleMap: [pid_t: String] = [:]
        for bundleId in ClipboardHistoryStore.sensitiveMenuBarBundleIdentifiers {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleId) {
                pidBundleMap[app.processIdentifier] = bundleId
            }
        }
        sensitiveMenuBarPIDs = pidBundleMap
    }

    private func installMouseMonitorIfNeeded() {
        guard mouseMonitor == nil else { return }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            self?.handleGlobalMouseDown()
        }
    }

    private func removeMouseMonitor() {
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
    }

    private func handleGlobalMouseDown() {
        guard isEnabled && !recordSensitive else { return }
        // 若缓存中尚无敏感菜单栏进程，在点击瞬间复核一次（覆盖进程首次启动或通知遗漏场景）；
        // 仅当进程确在运行时才调用 CGWindowListCopyWindowInfo。
        let popovers = visibleSensitiveMenuBarPopovers(forceAppRefresh: sensitiveMenuBarPIDs.isEmpty)
        guard !popovers.isEmpty else {
            sensitiveMenuBarTracker.clear()
            return
        }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let clickPoint = ClipboardHistoryStore.quartzPoint(
            fromCocoaPoint: NSEvent.mouseLocation,
            primaryScreenHeight: primaryHeight
        )
        if popovers.contains(where: { $0.insetBy(dx: -4, dy: -4).contains(clickPoint) }) {
            sensitiveMenuBarTracker.arm(changeCount: NSPasteboard.general.changeCount)
        } else {
            sensitiveMenuBarTracker.clear()
        }
    }

    private func visibleSensitiveMenuBarPopovers(forceAppRefresh: Bool) -> [CGRect] {
        refreshSensitiveMenuBarPIDs(force: forceAppRefresh)
        let pidBundleMap = sensitiveMenuBarPIDs
        guard !pidBundleMap.isEmpty else { return [] }
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windowList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var rects: [CGRect] = []
        for entry in windowList {
            guard let pidNumber = entry[kCGWindowOwnerPID as String] as? NSNumber,
                  let bundleId = pidBundleMap[pid_t(pidNumber.intValue)],
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }
            let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            if ClipboardHistoryStore.isSensitiveMenuBarPopover(
                ownerBundleIdentifier: bundleId,
                bounds: bounds,
                layer: layer
            ) {
                rects.append(bounds)
            }
        }
        return rects
    }

    private func focusedApplicationBundleIdentifier() -> String? {
        guard AXIsProcessTrusted() else { return nil }
        let systemWide = AXUIElementCreateSystemWide()
        var focusedApp: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &focusedApp) == .success,
              let focusedApp,
              CFGetTypeID(focusedApp) == AXUIElementGetTypeID() else {
            return nil
        }
        var pid: pid_t = 0
        let axElement = unsafeBitCast(focusedApp, to: AXUIElement.self)
        guard AXUIElementGetPid(axElement, &pid) == .success, pid != 0 else { return nil }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    }

    /// 内部中转借用系统剪贴板（如访达「编辑 → 拷贝」读取选中项）期间暂停轮询，避免把中间对象误录进历史。
    func beginInternalPasteboardSuppression() {
        suppressionLock.lock()
        internalSuppressionCount += 1
        suppressionLock.unlock()
    }

    /// 结束内部中转抑制；若中转未产出需记录的新内容（如失败或空选区），传入 `syncChangeCount: true` 跳过中转变化。
    func endInternalPasteboardSuppression(syncChangeCount: Bool) {
        let finalize = {
            if syncChangeCount {
                self.lastChangeCount = NSPasteboard.general.changeCount
            }
            self.suppressionLock.lock()
            self.internalSuppressionCount = max(0, self.internalSuppressionCount - 1)
            self.suppressionLock.unlock()
        }
        if Thread.isMainThread {
            finalize()
        } else {
            DispatchQueue.main.sync(execute: finalize)
        }
    }

    private func pollPasteboard() {
        guard isEnabled else { return }
        suppressionLock.lock()
        let suppressed = internalSuppressionCount > 0
        suppressionLock.unlock()
        guard !suppressed else { return }
        let pasteboard = NSPasteboard.general
        let currentCount = pasteboard.changeCount
        let changed = currentCount != lastChangeCount

        // 仅当敏感菜单栏进程在运行时（或剪贴板刚变更需兜底复核时）才枚举窗口，空转期零 WindowServer IPC
        let popoverVisible: Bool
        if !recordSensitive {
            popoverVisible = !visibleSensitiveMenuBarPopovers(forceAppRefresh: changed).isEmpty
        } else {
            popoverVisible = false
        }

        if popoverVisible && !changed {
            sensitiveMenuBarTracker.arm(changeCount: currentCount)
        }

        guard changed else { return }
        lastChangeCount = currentCount

        if !recordSensitive {
            let consumedGrace = sensitiveMenuBarTracker.consumeIfActive(newChangeCount: currentCount)
            if popoverVisible || consumedGrace {
                return
            }
        }

        guard let payload = readPasteboardPayload(from: pasteboard) else { return }
        let capturedSequence = allocateCaptureSequence()
        let capturedAt = Date()
        switch payload {
        case .ready(let kind):
            commitRecordedKind(kind, id: UUID(), copiedAt: capturedAt, sequence: capturedSequence)
        case .pendingTIFF(let tiffData, let fallbackText):
            enqueueTIFFJob(PendingTIFFJob(
                id: UUID(),
                sequence: capturedSequence,
                capturedAt: capturedAt,
                generation: currentSessionGeneration(),
                tiffData: tiffData,
                fallbackText: fallbackText
            ))
        }
    }

    /// 供测试注入外部剪贴板事件（覆盖持久化竞态、敏感保护窗口与异步 TIFF 顺序回归）。
    func enqueueTIFFForTesting(_ tiffData: Data, fallbackText: String? = nil) {
        guard isEnabled else { return }
        let seq = allocateCaptureSequence()
        enqueueTIFFJob(PendingTIFFJob(
            id: UUID(),
            sequence: seq,
            capturedAt: Date(),
            generation: currentSessionGeneration(),
            tiffData: tiffData,
            fallbackText: fallbackText
        ))
    }

    func recordKindForTesting(_ kind: ClipboardItem.Kind) {
        guard isEnabled else { return }
        let seq = allocateCaptureSequence()
        commitRecordedKind(kind, id: UUID(), copiedAt: Date(), sequence: seq)
    }

    func armSensitiveMenuBarForTesting(pid: pid_t, bundleId: String, changeCount: Int) {
        sensitiveMenuBarPIDs[pid] = bundleId
        sensitiveMenuBarTracker.arm(changeCount: changeCount)
    }

    func consumeSensitiveGraceForTesting(newChangeCount: Int) -> Bool {
        sensitiveMenuBarTracker.consumeIfActive(newChangeCount: newChangeCount)
    }

    func flushPendingWorkForTesting() {
        imageQueue.sync {}
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        flushPendingSaveSync()
    }

    private func allocateCaptureSequence() -> UInt64 {
        nextCaptureSequence += 1
        return nextCaptureSequence
    }

    private func currentSessionGeneration() -> UInt64 {
        imageLock.lock()
        defer { imageLock.unlock() }
        return sessionGeneration
    }

    private func invalidatePendingImageWork() {
        imageLock.lock()
        sessionGeneration &+= 1
        pendingTIFFJobs.removeAll(keepingCapacity: false)
        pendingTIFFBytes = 0
        imageLock.unlock()
    }

    private func enqueueTIFFJob(_ job: PendingTIFFJob) {
        imageLock.lock()
        pendingTIFFJobs.append(job)
        pendingTIFFBytes += job.tiffData.count
        while pendingTIFFJobs.count > Self.maxPendingTIFFCount
            || (pendingTIFFJobs.count > 1 && pendingTIFFBytes > Self.maxPendingTIFFBytes) {
            let dropped = pendingTIFFJobs.removeFirst()
            pendingTIFFBytes -= dropped.tiffData.count
        }
        let shouldStartWorker = !tiffWorkerRunning
        if shouldStartWorker { tiffWorkerRunning = true }
        imageLock.unlock()
        guard shouldStartWorker else { return }

        imageQueue.async { [weak self] in
            self?.drainPendingTIFFJobs()
        }
    }

    private func drainPendingTIFFJobs() {
        while true {
            imageLock.lock()
            guard !pendingTIFFJobs.isEmpty else {
                tiffWorkerRunning = false
                imageLock.unlock()
                return
            }
            let job = pendingTIFFJobs.removeFirst()
            pendingTIFFBytes -= job.tiffData.count
            let activeGeneration = sessionGeneration
            imageLock.unlock()

            guard activeGeneration == job.generation else { continue }
            let kind: ClipboardItem.Kind?
            if let (pngData, width, height) = ClipboardFileContent.normalizedPNG(from: job.tiffData),
               pngData.count <= ClipboardHistoryPersistence.maxImageBytes {
                kind = .image(pngData, pixelWidth: width, pixelHeight: height)
            } else if let fallbackText = job.fallbackText {
                kind = .text(fallbackText)
            } else {
                kind = nil
            }
            guard let kind, currentSessionGeneration() == job.generation else { continue }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isEnabled, self.currentSessionGeneration() == job.generation else { return }
                self.commitRecordedKind(kind, id: job.id, copiedAt: job.capturedAt, sequence: job.sequence)
            }
        }
    }

    private func commitRecordedKind(
        _ kind: ClipboardItem.Kind,
        id: UUID,
        copiedAt: Date,
        sequence: UInt64
    ) {
        let previousIds = store.items.map(\.id)
        let changed = store.recordOrdered(
            kind,
            id: id,
            copiedAt: copiedAt,
            sequence: sequence,
            sequenceOf: { self.itemSequences[$0.id] ?? 0 }
        )
        guard changed else { return }

        itemSequences[id] = sequence
        finishStoreMutation(previousIds: previousIds)
    }

    private func finishStoreMutation(previousIds: [UUID]) {
        let currentIds = Set(store.items.map(\.id))
        let droppedIds = previousIds.filter { !currentIds.contains($0) }
        for droppedId in droppedIds {
            itemSequences.removeValue(forKey: droppedId)
            ClipboardPreviewLoader.evict(id: droppedId)
        }
        items = store.items
        schedulePersistence(
            snapshot: store.items,
            removingTempURLs: droppedIds.map(temporaryFileURL(forItemId:))
        )
    }

    /// 统一串行合并所有磁盘写入与清空操作：始终按最终内存状态收敛，避免旧保存循环与独立清空任务乱序互踩。
    private func schedulePersistence(
        snapshot: [ClipboardItem],
        removingTempURLs: [URL] = [],
        clearTempDirectoryIfEmpty: Bool = false
    ) {
        saveLock.lock()
        pendingPersistenceSnapshot = snapshot
        if !removingTempURLs.isEmpty {
            pendingTempRemovalURLs.append(contentsOf: removingTempURLs)
        }
        if clearTempDirectoryIfEmpty {
            pendingClearTempDirectory = true
        }
        let shouldSchedule = !persistenceScheduled
        if shouldSchedule { persistenceScheduled = true }
        saveLock.unlock()
        guard shouldSchedule else { return }

        let persistence = self.persistence
        let tempDir = self.tempDragDirectory
        ioQueue.async { [weak self] in
            while let self {
                self.saveLock.lock()
                let nextSnapshot = self.pendingPersistenceSnapshot
                let tempURLs = self.pendingTempRemovalURLs
                let clearTempDir = self.pendingClearTempDirectory
                self.pendingPersistenceSnapshot = nil
                self.pendingTempRemovalURLs.removeAll(keepingCapacity: false)
                self.pendingClearTempDirectory = false
                if nextSnapshot == nil && tempURLs.isEmpty && !clearTempDir {
                    self.persistenceScheduled = false
                    self.saveLock.unlock()
                    return
                }
                self.saveLock.unlock()

                for url in tempURLs {
                    try? FileManager.default.removeItem(at: url)
                }
                if let snapshot = nextSnapshot {
                    if snapshot.isEmpty {
                        persistence.clear()
                        if clearTempDir {
                            try? FileManager.default.removeItem(at: tempDir)
                        }
                    } else {
                        persistence.save(snapshot)
                    }
                } else if clearTempDir {
                    try? FileManager.default.removeItem(at: tempDir)
                }
            }
        }
    }

    private func flushPendingSaveSync() {
        ioQueue.sync {}
    }

    private func readPasteboardPayload(from pasteboard: NSPasteboard) -> CapturedPasteboardPayload? {
        let types = pasteboard.types ?? []
        let typeSet = Set(types)

        if !recordSensitive {
            var typeIdentifiers = types.map(\.rawValue)
            if let itemTypes = pasteboard.pasteboardItems?.flatMap({ $0.types.map(\.rawValue) }) {
                typeIdentifiers.append(contentsOf: itemTypes)
            }
            let sourceBundleIds = [
                NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                focusedApplicationBundleIdentifier(),
            ].compactMap { $0 }
            if ClipboardHistoryStore.shouldIgnorePasteboard(
                typeIdentifiers: typeIdentifiers,
                sourceBundleIdentifiers: sourceBundleIds,
                allowSensitive: false
            ) {
                return nil
            }
        }

        if typeSet.contains(.fileURL) || typeSet.contains(ClipboardFileContent.filenamesPasteboardType) {
            let urls = Self.fileURLs(from: pasteboard)
            if !urls.isEmpty {
                return .ready(.files(urls))
            }
        }

        if typeSet.contains(.png),
           let pngData = pasteboard.data(forType: .png),
           pngData.count <= ClipboardHistoryPersistence.maxImageBytes,
           let (width, height) = ClipboardFileContent.validatedImageDimensions(from: pngData) {
            return .ready(.image(pngData, pixelWidth: width, pixelHeight: height))
        }

        if typeSet.contains(.tiff),
           let tiffData = pasteboard.data(forType: .tiff),
           !tiffData.isEmpty {
            return .pendingTIFF(tiffData, fallbackText: validString(from: pasteboard, typeSet: typeSet))
        }

        if let text = validString(from: pasteboard, typeSet: typeSet) {
            return .ready(.text(text))
        }

        return nil
    }

    private func validString(
        from pasteboard: NSPasteboard,
        typeSet: Set<NSPasteboard.PasteboardType>
    ) -> String? {
        guard typeSet.contains(.string),
              let text = pasteboard.string(forType: .string), !text.isEmpty,
              text.utf8.count <= ClipboardHistoryPersistence.maxTextUTF8Bytes else {
            return nil
        }
        return text
    }

    private func temporaryFileURL(forItemId id: UUID) -> URL {
        tempDragDirectory.appendingPathComponent("Clipboard-\(id.uuidString.prefix(8)).png")
    }

    private func cleanupAllTemporaryFiles() {
        try? FileManager.default.removeItem(at: tempDragDirectory)
    }
}
