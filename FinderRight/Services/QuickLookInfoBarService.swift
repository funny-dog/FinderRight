import AppKit
import ApplicationServices
import FinderRightKit

/// 访达空格预览（Quick Look）跟随悬浮信息条。
///
/// - 仅在访达处于前台且已授予「辅助功能」权限时挂载轻量 `AXObserver` 与只读按键监听，访达在后台时零轮询、零开销。
/// - 不拦截空格键，完全保留系统原生 Quick Look 动画、Live Text、PDF 标注与方向键切换体验。
/// - 首次打开时等待系统飞出缩放动画落定后再在最终位置一次性淡入，避免半路闪现跳动。
/// - 仅在 Quick Look 面板实际可见期间维持轻量校准检查，关闭预览后立即停止。
final class QuickLookInfoBarService: ObservableObject {
    static let shared = QuickLookInfoBarService()

    static let enabledKey = "quickLookInfoBarEnabled"
    private static let finderBundleId = "com.apple.finder"

    /// 首次打开预览时，等待窗口坐标连续稳定（防止原生飞出动画半路闪现）
    private static let settlePollInterval: TimeInterval = 0.045
    private static let maxSettleWait: TimeInterval = 0.24
    private static let steadyPollInterval: TimeInterval = 0.15

    /// 触发或切换 Quick Look 的常见按键（仅只读观察，不拦截）：
    /// 49=Space, 53=Esc, 16=Y(⌘Y), 123..126=方向键
    private static let watchedKeyCodes: Set<UInt16> = [49, 53, 16, 123, 124, 125, 126]
    private static let windowNotifications: [String] = [
        kAXMovedNotification,
        kAXResizedNotification,
        kAXTitleChangedNotification,
        kAXUIElementDestroyedNotification,
    ]

    @Published private(set) var isEnabled: Bool
    @Published private(set) var hasAccessibilityAccess: Bool

    private let metadataQueue = DispatchQueue(label: "com.finderright.quicklook.metadata", qos: .userInitiated)
    private let dateFormatter = QuickLookInfoFormatter.defaultDateFormatter()
    private let panelController = QuickLookInfoBarPanelController()

    private var started = false
    private var finderPid: pid_t = 0
    private var finderApp: AXUIElement?
    private var observer: AXObserver?
    private var observedWindow: AXUIElement?
    private var keyMonitor: Any?

    private var syncTimer: Timer?
    private var settleTimer: Timer?
    private var pendingRefreshWork: DispatchWorkItem?
    private var followUpRefreshWork: DispatchWorkItem?
    private let generationLock = NSLock()
    private var metadataGeneration: UInt64 = 0

    private var currentWindowFrame: CGRect?
    private var currentURL: URL?
    private var currentDisplayText: String = ""
    private var lastCheckedOwnership: (url: URL?, title: String?, ownedByExtension: Bool)?
    private var cachedSelectionURLs: [URL] = []

    /// 首次显现防闪烁状态：窗口刚出现时先等飞出动画落定
    private var isWindowFrameSettled = false
    private var firstSeenWindowAt: Date?
    private var lastSampledWindowFrame: CGRect?

    /// 缓存自有预览扩展启用状态，用于自动避让自有扩展预览（避免内外双状态栏）
    private var previewExtensionEnabled = true
    private var markdownExtensionEnabled = true
    private var hasMarkdownConflict = false
    private var isRefreshingExtensions = false

    private init() {
        isEnabled = UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true
        hasAccessibilityAccess = FinderShortcutInterceptor.isAccessibilityTrustedSilently()
    }

    // MARK: - 生命周期与配置（主线程）

    func start() {
        guard !started else { return }
        started = true
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handleWorkspaceChange()
        }
        ws.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               app.bundleIdentifier == Self.finderBundleId {
                self?.deactivate()
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshPermission()
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.repositionVisibleBar()
        }
        refreshPermission()
    }

    /// 后台刷新两个自有预览扩展的启用状态与冲突情况（绝不阻塞主线程）。
    func refreshExtensionStates() {
        guard isEnabled, !isRefreshingExtensions else { return }
        isRefreshingExtensions = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let previewOn = (try? PreviewExtensionManager.isEnabled(PreviewExtensionManager.identifier)) ?? true
            let markdownOn = (try? PreviewExtensionManager.isEnabled(PreviewExtensionManager.markdownIdentifier)) ?? true
            let conflict = markdownOn && !PreviewExtensionManager.markdownConflicts().isEmpty
            DispatchQueue.main.async {
                guard let self else { return }
                self.isRefreshingExtensions = false
                guard self.previewExtensionEnabled != previewOn || self.markdownExtensionEnabled != markdownOn
                    || self.hasMarkdownConflict != conflict else { return }
                self.previewExtensionEnabled = previewOn
                self.markdownExtensionEnabled = markdownOn
                self.hasMarkdownConflict = conflict
                // 首次读取扩展状态时，预览可能已打开。用最新设置重新判断是否避让。
                if let url = self.currentURL {
                    self.loadMetadataAndPresent(for: url, generation: self.nextGeneration())
                }
            }
        }
    }

    func prepareForTermination() {
        deactivate()
    }

    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
        if enabled {
            refreshPermission()
        } else {
            deactivate()
        }
    }

    func refreshPermission() {
        handleWorkspaceChange()
        refreshExtensionStates()
    }

    func requestAccessibilityPermission() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        NSWorkspace.shared.open(PrivacySettingsURL.accessibility)
    }

    private func syncAccessibilityAccess() -> Bool {
        let trusted = FinderShortcutInterceptor.isAccessibilityTrustedSilently()
        if hasAccessibilityAccess != trusted {
            hasAccessibilityAccess = trusted
        }
        return trusted
    }

    private func deactivate() {
        followUpRefreshWork?.cancel()
        followUpRefreshWork = nil
        detachObserver()
        removeKeyMonitor()
        hideBar()
    }

    // MARK: - 访达前台状态、AXObserver 与只读按键观察

    private func handleWorkspaceChange() {
        guard isEnabled, syncAccessibilityAccess(),
              let front = NSWorkspace.shared.frontmostApplication,
              front.bundleIdentifier == Self.finderBundleId else {
            deactivate()
            return
        }
        attachObserverIfNeeded(pid: front.processIdentifier)
        installKeyMonitorIfNeeded()
        scheduleRefresh(delay: 0.02)
    }

    /// 访达的 QLPreviewPanel 是单例非激活面板：第二次按空格打开时只是 orderFront，
    /// 不会再派发 AXWindowCreated / AXFocusedWindowChanged。
    /// 因此在访达前台挂载只读按键监听（不拦截），捕获得到空格 / ⌘Y / Esc / 方向键后立即刷新状态。
    private func installKeyMonitorIfNeeded() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return }
            let code = event.keyCode
            guard Self.watchedKeyCodes.contains(code) else { return }
            if code == 16 && !event.modifierFlags.contains(.command) { return }
            DispatchQueue.main.async {
                guard self.isEnabled,
                      NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.finderBundleId else { return }
                self.scheduleRefresh(delay: 0.035, followUpDelay: code == 49 || code == 16 ? 0.16 : nil)
            }
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    private func attachObserverIfNeeded(pid: pid_t) {
        if finderPid == pid, observer != nil, finderApp != nil {
            return
        }
        detachObserver()
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var newObserver: AXObserver?
        let status = AXObserverCreate(pid, { _, element, notification, refcon in
            guard let refcon else { return }
            let service = Unmanaged<QuickLookInfoBarService>.fromOpaque(refcon).takeUnretainedValue()
            service.handleAXNotification(notification as String, element: element)
        }, &newObserver)
        guard status == .success, let newObserver else { return }

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let appNotifications: [String] = [
            kAXWindowCreatedNotification,
            kAXUIElementDestroyedNotification,
            kAXFocusedWindowChangedNotification,
            kAXMainWindowChangedNotification,
            kAXFocusedUIElementChangedNotification,
            kAXSelectedChildrenChangedNotification,
            kAXSelectedRowsChangedNotification,
            kAXTitleChangedNotification,
            kAXMovedNotification,
            kAXResizedNotification,
            "AXMenuClosed",
        ]
        for name in appNotifications {
            AXObserverAddNotification(newObserver, app, name as CFString, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(newObserver), .commonModes)

        finderPid = pid
        finderApp = app
        observer = newObserver
    }

    private func detachObserver() {
        detachObservedWindow()
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observer = nil
        finderApp = nil
        finderPid = 0
        cachedSelectionURLs = []
    }

    private func attachObservedWindow(_ window: AXUIElement) {
        if let existing = observedWindow, CFEqual(existing, window) {
            return
        }
        detachObservedWindow()
        guard let observer else { return }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for name in Self.windowNotifications {
            AXObserverAddNotification(observer, window, name as CFString, refcon)
        }
        observedWindow = window
    }

    private func detachObservedWindow() {
        guard let observer, let window = observedWindow else {
            observedWindow = nil
            return
        }
        for name in Self.windowNotifications {
            AXObserverRemoveNotification(observer, window, name as CFString)
        }
        observedWindow = nil
    }

    private func handleAXNotification(_ name: String, element: AXUIElement) {
        guard isEnabled else { return }
        if name == kAXMovedNotification || name == kAXResizedNotification {
            // 拖动或缩放 Quick Look 窗口时只刷新几何坐标，不重查选区或磁盘元数据
            if let tracked = observedWindow,
               (CFEqual(tracked, element) || isQuickLookWindow(element)),
               let frame = windowAXFrame(tracked),
               frame.width >= 60, frame.height >= 60 {
                currentWindowFrame = frame
                if isWindowFrameSettled {
                    repositionVisibleBar()
                } else {
                    lastSampledWindowFrame = frame
                }
                return
            }
        }
        if name == kAXUIElementDestroyedNotification,
           let tracked = observedWindow, CFEqual(tracked, element) {
            hideBar()
            return
        }
        let followUp: TimeInterval? = (name == "AXMenuClosed") ? 0.18 : nil
        scheduleRefresh(delay: 0.025, followUpDelay: followUp)
    }

    private func scheduleRefresh(delay: TimeInterval, followUpDelay: TimeInterval? = nil) {
        pendingRefreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.refreshState()
        }
        pendingRefreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)

        // 首次检查可能早于窗口出现，期间的 AX 通知和空结果都不能取消补查。
        if let followUpDelay {
            followUpRefreshWork?.cancel()
            let followUp = DispatchWorkItem { [weak self] in
                self?.refreshState()
            }
            followUpRefreshWork = followUp
            DispatchQueue.main.asyncAfter(deadline: .now() + followUpDelay, execute: followUp)
        }
    }

    // MARK: - 状态刷新与同步（主线程）

    private func refreshState() {
        guard isEnabled,
              NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.finderBundleId,
              let app = finderApp else {
            hideBar()
            return
        }

        // 未开预览时也轻量记录当前选中项，防止打开 Quick Look 瞬间焦点转入面板导致首帧选区空白
        let qlMatch = findQuickLookWindow(in: app, pid: finderPid)
        guard let qlMatch else {
            if let focusedSelection = readFocusedSelectionURLs(in: app), !focusedSelection.isEmpty {
                cachedSelectionURLs = focusedSelection
            }
            hideBar()
            return
        }

        attachObservedWindow(qlMatch.element)
        let frameChanged = currentWindowFrame != qlMatch.frame
        currentWindowFrame = qlMatch.frame
        startSyncTimerIfNeeded()

        let candidates = resolvePreviewCandidates(in: app, quickLookWindow: qlMatch.element)
        if !candidates.isEmpty { cachedSelectionURLs = candidates }
        let resolvedURL = QuickLookSelectionResolver.pickActiveURL(
            from: cachedSelectionURLs,
            windowTitle: qlMatch.title
        )

        // 自有扩展已自带窗口内底栏（含修改时间与关键统计）；稳态浏览同一项时复用检查结果，避免每 150ms 遍历 AX 子树。
        let ownedByExtension: Bool
        if let cached = lastCheckedOwnership, cached.url == resolvedURL, cached.title == qlMatch.title {
            ownedByExtension = cached.ownedByExtension
        } else {
            ownedByExtension = containsFinderRightPreviewStatus(in: qlMatch.element)
            lastCheckedOwnership = (resolvedURL, qlMatch.title, ownedByExtension)
        }
        let targetURL = ownedByExtension ? nil : resolvedURL
        if currentURL != targetURL {
            currentURL = targetURL
            currentDisplayText = ""
            let generation = nextGeneration()
            if let targetURL {
                loadMetadataAndPresent(for: targetURL, generation: generation)
            } else {
                panelController.hide()
            }
        } else if frameChanged, isWindowFrameSettled {
            repositionVisibleBar()
        }
        updateWindowSettleState(currentFrame: qlMatch.frame)
    }

    /// 首次检测到 Quick Look 窗口时，等待系统从图标飞出放大的过渡动画稳定后再展示悬浮条。
    private func updateWindowSettleState(currentFrame: CGRect) {
        if isWindowFrameSettled { return }

        let now = Date()
        if firstSeenWindowAt == nil {
            firstSeenWindowAt = now
            lastSampledWindowFrame = currentFrame
            startSettleTimerIfNeeded()
            return
        }

        let elapsed = now.timeIntervalSince(firstSeenWindowAt ?? now)
        let isStable: Bool
        if let prev = lastSampledWindowFrame {
            isStable = abs(prev.origin.x - currentFrame.origin.x) <= 2
                && abs(prev.origin.y - currentFrame.origin.y) <= 2
                && abs(prev.size.width - currentFrame.size.width) <= 2
                && abs(prev.size.height - currentFrame.size.height) <= 2
        } else {
            isStable = false
        }
        lastSampledWindowFrame = currentFrame

        if (isStable && elapsed >= Self.settlePollInterval) || elapsed >= Self.maxSettleWait {
            isWindowFrameSettled = true
            stopSettleTimer()
            repositionVisibleBar()
        }
    }

    private func startSettleTimerIfNeeded() {
        guard settleTimer == nil, !isWindowFrameSettled else { return }
        let timer = Timer(timeInterval: Self.settlePollInterval, repeats: true) { [weak self] _ in
            self?.checkSettleProgress()
        }
        RunLoop.main.add(timer, forMode: .common)
        settleTimer = timer
    }

    private func stopSettleTimer() {
        settleTimer?.invalidate()
        settleTimer = nil
    }

    private func checkSettleProgress() {
        guard !isWindowFrameSettled,
              let tracked = observedWindow,
              let frame = windowAXFrame(tracked),
              frame.width >= 60, frame.height >= 60 else {
            if observedWindow == nil { stopSettleTimer() }
            return
        }
        currentWindowFrame = frame
        updateWindowSettleState(currentFrame: frame)
    }

    private func startSyncTimerIfNeeded() {
        guard syncTimer == nil else { return }
        let timer = Timer(timeInterval: Self.steadyPollInterval, repeats: true) { [weak self] _ in
            self?.refreshState()
        }
        RunLoop.main.add(timer, forMode: .common)
        syncTimer = timer
    }

    private func stopSyncTimer() {
        syncTimer?.invalidate()
        syncTimer = nil
    }

    private func nextGeneration() -> UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        metadataGeneration &+= 1
        return metadataGeneration
    }

    private func isCurrentGeneration(_ generation: UInt64) -> Bool {
        generationLock.lock()
        defer { generationLock.unlock() }
        return metadataGeneration == generation
    }

    private func hideBar() {
        pendingRefreshWork?.cancel()
        pendingRefreshWork = nil
        stopSettleTimer()
        stopSyncTimer()
        detachObservedWindow()
        _ = nextGeneration()
        currentWindowFrame = nil
        currentURL = nil
        currentDisplayText = ""
        lastCheckedOwnership = nil
        isWindowFrameSettled = false
        firstSeenWindowAt = nil
        lastSampledWindowFrame = nil
        panelController.hide()
    }

    private func loadMetadataAndPresent(for url: URL, generation: UInt64) {
        let previewOn = previewExtensionEnabled
        let markdownOn = markdownExtensionEnabled
        let markdownConflict = hasMarkdownConflict

        metadataQueue.async { [weak self] in
            guard let self, self.isCurrentGeneration(generation) else { return }
            let owned = QuickLookExtensionOwnership.isHandledByFinderRight(
                url: url,
                previewExtensionEnabled: previewOn,
                markdownExtensionEnabled: markdownOn,
                hasMarkdownConflict: markdownConflict
            )
            let info = owned ? nil : QuickLookMetadataReader.read(url: url) {
                !self.isCurrentGeneration(generation)
            }
            DispatchQueue.main.async {
                guard self.isCurrentGeneration(generation) else { return }
                self.currentDisplayText = info.map {
                    QuickLookInfoFormatter.format($0, dateFormatter: self.dateFormatter) { key in
                        NSLocalizedString(key, comment: "Quick Look info bar")
                    }
                } ?? ""
                if self.currentDisplayText.isEmpty {
                    self.panelController.hide()
                } else {
                    self.repositionVisibleBar()
                }
            }
        }
    }

    private func repositionVisibleBar() {
        guard isWindowFrameSettled, let frame = currentWindowFrame, !currentDisplayText.isEmpty else { return }
        let text = currentDisplayText
        let screens = NSScreen.screens.map {
            QuickLookBarLayout.ScreenGeometry(frame: $0.frame, visibleFrame: $0.visibleFrame)
        }
        let primaryHeight = screens.first?.frame.height ?? 900
        let contentSize = panelController.preferredSize(for: text)
        let targetFrame = QuickLookBarLayout.barFrame(
            forWindowAXFrame: frame,
            contentSize: contentSize,
            screens: screens,
            primaryScreenHeight: primaryHeight
        )
        panelController.show(text: text, frame: targetFrame)
    }

    // MARK: - AX 窗口与选区探测

    private func findQuickLookWindow(in app: AXUIElement, pid: pid_t) -> (element: AXUIElement, frame: CGRect, title: String?)? {
        var candidates: [AXUIElement] = []
        if let focused = AXUIElement.from(app.copyAttribute(kAXFocusedWindowAttribute)) {
            candidates.append(focused)
        }
        if let windows = app.copyAttribute(kAXWindowsAttribute) as? [AnyObject] {
            for raw in windows {
                if let win = AXUIElement.from(raw),
                   !candidates.contains(where: { CFEqual($0, win) }) {
                    candidates.append(win)
                }
            }
        }
        lazy var onScreenFrames = finderOnScreenWindowFrames(pid: pid)
        for window in candidates where isQuickLookWindow(window) {
            guard let frame = windowAXFrame(window), frame.width >= 60, frame.height >= 60 else { continue }
            // 校验该单例面板当前确实在屏幕上可见（避免已 orderOut 的残留 AX 节点误触发）
            if !onScreenFrames.isEmpty && !onScreenFrames.contains(where: { framesRoughlyMatch($0, frame) }) {
                continue
            }
            let title = window.copyAttribute(kAXTitleAttribute) as? String
            return (window, frame, title)
        }
        return nil
    }

    private func finderOnScreenWindowFrames(pid: pid_t) -> [CGRect] {
        guard pid > 0,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var frames: [CGRect] = []
        for entry in list {
            guard (entry[kCGWindowOwnerPID as String] as? Int32) == pid,
                  let alpha = entry[kCGWindowAlpha as String] as? Double, alpha > 0.01,
                  let dict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict),
                  rect.width >= 60, rect.height >= 60 else {
                continue
            }
            frames.append(rect)
        }
        return frames
    }

    private func framesRoughlyMatch(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.origin.x - b.origin.x) <= 24
            && abs(a.origin.y - b.origin.y) <= 24
            && abs(a.size.width - b.size.width) <= 24
            && abs(a.size.height - b.size.height) <= 24
    }

    private func isQuickLookWindow(_ window: AXUIElement) -> Bool {
        if let subrole = window.copyAttribute(kAXSubroleAttribute) as? String {
            if subrole == "Quick Look" || subrole.localizedCaseInsensitiveContains("quicklook") {
                return true
            }
        }
        if let identifier = window.copyAttribute(kAXIdentifierAttribute) as? String {
            let lower = identifier.lowercased()
            if lower.contains("quicklook") || lower.contains("qlpreviewpanel") {
                return true
            }
        }
        return false
    }

    /// 轻量检测 Quick Look 窗口 AX 子树是否包含自有扩展状态栏标识（上限 35 个节点）。
    private func containsFinderRightPreviewStatus(in quickLookWindow: AXUIElement) -> Bool {
        var queue: [(AXUIElement, Int)] = [(quickLookWindow, 0)]
        var visited = 0
        while visited < queue.count, visited < 35 {
            let (node, depth) = queue[visited]
            visited += 1
            if let identifier = node.copyAttribute(kAXIdentifierAttribute) as? String,
               identifier == QuickLookExtensionOwnership.statusBarAccessibilityIdentifier {
                return true
            }
            guard depth < 5, queue.count < 35 else { continue }
            for child in node.children.prefix(min(10, 35 - queue.count)) {
                queue.append((child, depth + 1))
            }
        }
        return false
    }

    private func windowAXFrame(_ window: AXUIElement) -> CGRect? {
        guard let posVal = window.copyAttribute(kAXPositionAttribute),
              let sizeVal = window.copyAttribute(kAXSizeAttribute),
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }

    private func resolvePreviewCandidates(in app: AXUIElement, quickLookWindow: AXUIElement) -> [URL] {
        // 1. Quick Look 窗口自身直接暴露文件 URL/Document 时最直接
        if let direct = extractDirectURL(from: quickLookWindow) {
            return [direct]
        }
        // 2. 当前焦点仍在访达列表 / 图标 / 分栏 / 桌面视图时直接读选区（约 0.3–1 ms）
        if let focused = readFocusedSelectionURLs(in: app), !focused.isEmpty {
            return focused
        }
        // 3. 焦点落在 Quick Look 面板上时，从访达主窗口及桌面容器查找选中项
        var searchWindows: [AXUIElement] = []
        if let main = AXUIElement.from(app.copyAttribute(kAXMainWindowAttribute)),
           !CFEqual(main, quickLookWindow), !isQuickLookWindow(main) {
            searchWindows.append(main)
        }
        if let windows = app.copyAttribute(kAXWindowsAttribute) as? [AnyObject] {
            for raw in windows {
                guard let win = AXUIElement.from(raw),
                      !CFEqual(win, quickLookWindow),
                      !isQuickLookWindow(win),
                      !searchWindows.contains(where: { CFEqual($0, win) }) else { continue }
                searchWindows.append(win)
            }
        }
        for win in searchWindows {
            let found = findSelectedURLs(inContainer: win)
            if !found.isEmpty { return found }
        }
        return []
    }

    private func readFocusedSelectionURLs(in app: AXUIElement) -> [URL]? {
        guard let focused = AXUIElement.from(app.copyAttribute(kAXFocusedUIElementAttribute)) else {
            return nil
        }
        let direct = extractSelectionURLs(from: focused)
        if !direct.isEmpty { return direct }
        if let url = extractDirectURL(from: focused) {
            return [url]
        }
        return nil
    }

    private func findSelectedURLs(inContainer root: AXUIElement) -> [URL] {
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var visited = 0
        let maxVisited = 90
        let maxDepth = 7

        while visited < queue.count, visited < maxVisited {
            let (node, depth) = queue[visited]
            visited += 1

            let role = node.copyAttribute(kAXRoleAttribute) as? String ?? ""
            if role == kAXToolbarRole || role == kAXButtonRole || role == kAXStaticTextRole
                || role == kAXMenuBarRole || role == kAXPopUpButtonRole {
                continue
            }

            if role == kAXOutlineRole || role == kAXListRole || role == kAXBrowserRole
                || role == kAXTableRole || role == kAXScrollAreaRole || role == kAXGroupRole {
                let selected = extractSelectionURLs(from: node)
                if !selected.isEmpty {
                    return selected
                }
            }

            guard depth < maxDepth, queue.count < maxVisited else { continue }
            for child in node.children.prefix(maxVisited - queue.count) {
                queue.append((child, depth + 1))
            }
        }
        return []
    }

    private func extractSelectionURLs(from element: AXUIElement) -> [URL] {
        var items: [AXUIElement] = []
        if let selectedChildren = element.copyAttribute(kAXSelectedChildrenAttribute) as? [AnyObject] {
            items.append(contentsOf: selectedChildren.compactMap(AXUIElement.from))
        }
        if items.isEmpty, let selectedRows = element.copyAttribute(kAXSelectedRowsAttribute) as? [AnyObject] {
            items.append(contentsOf: selectedRows.compactMap(AXUIElement.from))
        }
        guard !items.isEmpty else { return [] }

        var urls: [URL] = []
        var seen: Set<String> = []
        for item in items.prefix(24) {
            if let url = extractFileURL(fromItem: item, depth: 0) {
                if seen.insert(url.path).inserted {
                    urls.append(url)
                }
            }
        }
        return urls
    }

    private func extractFileURL(fromItem element: AXUIElement, depth: Int) -> URL? {
        if let url = extractDirectURL(from: element) {
            return url
        }
        guard depth < 2 else { return nil }
        for child in element.children.prefix(8) {
            if let url = extractFileURL(fromItem: child, depth: depth + 1) {
                return url
            }
        }
        return nil
    }

    private func extractDirectURL(from element: AXUIElement) -> URL? {
        let attribute = element.copyAttribute(kAXURLAttribute)
        if let rawURL = attribute as? URL {
            return normalizeFileURL(rawURL)
        }
        if let rawString = attribute as? String,
           let parsed = URL(string: rawString) {
            return normalizeFileURL(parsed)
        }
        if let docString = element.copyAttribute(kAXDocumentAttribute) as? String,
           let parsed = URL(string: docString) {
            return normalizeFileURL(parsed)
        }
        return nil
    }

    private func normalizeFileURL(_ url: URL) -> URL? {
        guard url.isFileURL else { return nil }
        let resolved = (url as NSURL).filePathURL ?? url
        guard resolved.isFileURL, !resolved.path.isEmpty else { return nil }
        return resolved
    }
}

// MARK: - 悬浮胶囊面板

private final class QuickLookInfoBarPanelController {
    private let panel: NSPanel
    private let background: NSVisualEffectView
    private let borderLayer = CALayer()
    private let iconView: NSImageView
    private let label: NSTextField

    private let barHeight: CGFloat = 28
    private let horizontalPadding: CGFloat = 12
    private let iconSize: CGFloat = 12
    private let iconSpacing: CGFloat = 6
    private let measureLabel: NSTextField

    private var lastRenderedText: String = ""
    private var lastRenderedFrame: CGRect = .zero
    private var isFadingIn = false

    init() {
        background = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 260, height: barHeight))
        background.material = .hudWindow
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = barHeight / 2
        background.layer?.masksToBounds = true

        borderLayer.cornerRadius = barHeight / 2
        borderLayer.borderWidth = 0.75
        background.layer?.addSublayer(borderLayer)

        let iconConfig = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        iconView = NSImageView()
        iconView.image = NSImage(systemSymbolName: "clock", accessibilityDescription: nil)?
            .withSymbolConfiguration(iconConfig)
        iconView.contentTintColor = .secondaryLabelColor
        background.addSubview(iconView)

        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        label = NSTextField(labelWithString: "")
        label.font = font
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingMiddle
        label.maximumNumberOfLines = 1
        label.isBezeled = false
        label.drawsBackground = false
        label.isEditable = false
        label.isSelectable = false
        background.addSubview(label)

        measureLabel = NSTextField(labelWithString: "")
        measureLabel.font = font
        measureLabel.maximumNumberOfLines = 1
        measureLabel.isBezeled = false
        measureLabel.drawsBackground = false
        measureLabel.isEditable = false
        measureLabel.isSelectable = false

        panel = NSPanel(
            contentRect: background.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.contentView = background
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        // 高于 QLPreviewPanel（floating 层），但低于右键/系统菜单（popUpMenu 层），避免被预览窗压住
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
    }

    func preferredSize(for text: String) -> CGSize {
        // 用真实 NSTextField 测宽（包含 cell 内边距与中英混排等宽数字渲染宽度），再补 6pt 余量防止截断成省略号
        measureLabel.stringValue = text
        let textWidth = ceil(measureLabel.sizeThatFits(NSSize(width: CGFloat.greatestFiniteMagnitude, height: barHeight)).width) + 6
        let width = horizontalPadding + iconSize + iconSpacing + textWidth + horizontalPadding
        return CGSize(width: width, height: barHeight)
    }

    func show(text: String, frame: CGRect) {
        let wasVisible = panel.isVisible
        if wasVisible && text == lastRenderedText && frame == lastRenderedFrame {
            return
        }

        if text != lastRenderedText {
            label.stringValue = text
            lastRenderedText = text
        }
        if frame != lastRenderedFrame || !wasVisible {
            panel.setFrame(frame, display: true)
            layoutSubviews(in: NSRect(origin: .zero, size: frame.size))
            lastRenderedFrame = frame
        }

        if !wasVisible {
            isFadingIn = true
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.14
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }, completionHandler: { [weak self] in
                self?.isFadingIn = false
            })
        } else if !isFadingIn {
            panel.alphaValue = 1
        }
    }

    func hide() {
        isFadingIn = false
        lastRenderedText = ""
        lastRenderedFrame = .zero
        guard panel.isVisible else { return }
        panel.orderOut(nil)
    }

    private func layoutSubviews(in bounds: NSRect) {
        background.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        borderLayer.frame = bounds
        borderLayer.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        CATransaction.commit()

        iconView.frame = NSRect(
            x: horizontalPadding,
            y: round((bounds.height - iconSize) / 2),
            width: iconSize,
            height: iconSize
        )
        let labelX = iconView.frame.maxX + iconSpacing
        let labelWidth = max(0, bounds.width - labelX - horizontalPadding)
        let labelHeight = ceil(label.fittingSize.height)
        label.frame = NSRect(
            x: labelX,
            y: round((bounds.height - labelHeight) / 2),
            width: labelWidth,
            height: labelHeight
        )
    }
}
