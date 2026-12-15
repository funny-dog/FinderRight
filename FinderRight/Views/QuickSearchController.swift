import AppKit
import Combine
import SwiftUI
import FinderRightKit

// MARK: - 非激活搜索面板

final class QuickSearchPanel: NSPanel {
    var onCommandEnter: (() -> Void)?
    var onCommandCopy: (() -> Void)?
    var onMoveUp: (() -> Void)?
    var onMoveDown: (() -> Void)?
    var onCancel: (() -> Void)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, handleShortcutEvent(event) {
            return
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, handleShortcutEvent(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    @objc func copy(_ sender: Any?) {
        let textView = firstResponder as? NSTextView
        guard textView?.hasMarkedText() != true else { return }
        let selectionLength = textView?.selectedRange().length ?? 0
        guard selectionLength == 0 else { return }
        onCommandCopy?()
    }

    private func handleShortcutEvent(_ event: NSEvent) -> Bool {
        let textView = firstResponder as? NSTextView
        let hasMarked = textView?.hasMarkedText() == true
        guard !hasMarked else { return false }

        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        // ⌘↩：直接打开选中文件或目录
        if (event.keyCode == 36 || event.keyCode == 76) && mods == .command {
            onCommandEnter?()
            return true
        }
        // ⌘C：输入框无选区时复制选中结果路径；有选区时保留默认文本复制
        if event.keyCode == 8 && mods == .command {
            let selectionLength = textView?.selectedRange().length ?? 0
            if selectionLength == 0 {
                onCommandCopy?()
                return true
            }
        }
        // ⌘W：关闭快速搜索面板并交还焦点
        if event.keyCode == 13 && mods == .command {
            onCancel?()
            return true
        }
        // ⌃P / ⌃N 上下移动候选
        if mods == .control {
            if event.charactersIgnoringModifiers == "n" {
                onMoveDown?()
                return true
            }
            if event.charactersIgnoringModifiers == "p" {
                onMoveUp?()
                return true
            }
        }
        return false
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

// MARK: - 快速搜索控制器

/// 管理「快速搜索」浮动面板的展示、焦点交接、防闪烁激活策略与可中断并行查询。
final class QuickSearchController: NSObject, NSWindowDelegate {

    static let panelWidth: CGFloat = 520
    static let horizontalPadding: CGFloat = 18
    static let headerLeadingPadding: CGFloat = 38
    static let topPadding: CGFloat = 6
    static let bottomPadding: CGFloat = 16
    static let headerHeight: CGFloat = 24
    static let inputHeight: CGFloat = 34
    static let errorBannerHeight: CGFloat = 18
    static let rowHeight: CGFloat = 44
    static let maxVisibleRows: Int = 7
    static let emptyBodyHeight: CGFloat = 92
    static let emptyBodyWithHintHeight: CGFloat = 112
    static let fdaBannerHeight: CGFloat = 30
    static let footerHeight: CGFloat = 30

    static func resultsListHeight(itemCount: Int) -> CGFloat {
        let visible = min(maxVisibleRows, max(1, itemCount))
        return CGFloat(visible) * rowHeight + CGFloat(max(0, visible - 1))
    }

    private let viewModel: QuickSearchViewModel
    private let panel: QuickSearchPanel
    private let indexService: FileSearchIndexService
    private let config: SharedConfig
    private let homePath: String
    private let searchQueue = DispatchQueue(label: "com.finderright.app.quickSearch.query", qos: .userInteractive)
    private var cachedFavorites: [String] = []

    private enum PendingSubmitAction {
        case reveal
        case open
        case copyPath
    }

    private let generationLock = NSLock()
    private var latestQueryGeneration: UInt64 = 0
    private var pendingSearchWork: DispatchWorkItem?
    private var appliedQueryGeneration: UInt64 = 0
    private var pendingSubmit: (generation: UInt64, action: PendingSubmitAction)?
    var actionInterceptorForTesting: ((QuickSearchResultItem, Bool) -> Void)?

    private var focusRetryTimer: Timer?
    private var cancellables = Set<AnyCancellable>()
    private var previousApp: NSRunningApplication?
    private var hasBecomeKey = false
    private var isClosing = false
    private var onClose: (() -> Void)?

    init(
        initialPath: String = "",
        failure: String? = nil,
        indexService: FileSearchIndexService = .shared,
        config: SharedConfig = .shared,
        onClose: (() -> Void)? = nil
    ) {
        self.indexService = indexService
        self.config = config
        self.homePath = IPCBridge.realUserHomeDirectory.path
        self.onClose = onClose
        self.viewModel = QuickSearchViewModel(
            initialQuery: initialPath,
            errorMessage: failure,
            isPinned: false,
            indexService: indexService
        )
        self.panel = QuickSearchPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: 260),
            styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()

        let currentPID = NSRunningApplication.current.processIdentifier
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.processIdentifier != currentPID {
            self.previousApp = frontmost
        }

        configurePanel()
        refreshFavoritesCache()
        bindIndexUpdates()
        runSearch(for: initialPath, immediate: true)
    }

    deinit {
        focusRetryTimer?.invalidate()
        focusRetryTimer = nil
        pendingSearchWork?.cancel()
        pendingSearchWork = nil
    }

    // MARK: - 窗口配置

    private func configurePanel() {
        panel.title = NSLocalizedString("快速搜索", comment: "")
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.delegate = self

        panel.onCommandEnter = { [weak self] in
            self?.submitCurrentSelection(openDirectly: true)
        }
        panel.onCommandCopy = { [weak self] in
            self?.copyCurrentSelectionPath()
        }
        panel.onMoveUp = { [weak self] in
            self?.moveSelection(delta: -1)
        }
        panel.onMoveDown = { [weak self] in
            self?.moveSelection(delta: 1)
        }
        panel.onCancel = { [weak self] in
            self?.close(restoreFocus: true)
        }

        let rootView = QuickSearchView(
            viewModel: viewModel,
            onQueryChange: { [weak self] query in
                self?.runSearch(for: query, immediate: false)
            },
            onSubmit: { [weak self] openDirectly in
                self?.submitCurrentSelection(openDirectly: openDirectly)
            },
            onMoveSelection: { [weak self] delta in
                self?.moveSelection(delta: delta)
            },
            onRevealInFinder: { [weak self] item in
                self?.revealInFinder(item)
            },
            onOpen: { [weak self] item in
                self?.openItem(item)
            },
            onCopyPath: { [weak self] item in
                self?.copyPath(item)
            },
            onTabComplete: { [weak self] in
                self?.handleTabCompletion()
            },
            onCancel: { [weak self] in
                self?.close(restoreFocus: true)
            },
            onEnableIndex: { [weak self] in
                self?.indexService.setEnabled(true)
            },
            onEnableIncludeHiddenDirectories: { [weak self] in
                self?.indexService.setIncludeHiddenDirectories(true)
            },
            onRebuildIndex: { [weak self] in
                self?.indexService.rebuildIndex()
            },
            onTogglePin: { [weak self] in
                self?.togglePin()
            },
            onGrantFullDiskAccess: { [weak self] in
                self?.openFullDiskAccessSettings()
            }
        )

        let hosting = NSHostingView(rootView: rootView)
        hosting.sizingOptions = []
        panel.contentView = hosting
    }

    private func bindIndexUpdates() {
        indexService.$isEnabled
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                guard let self else { return }
                self.viewModel.isIndexEnabled = enabled
                self.updatePanelHeight(anchorTop: true)
                if self.viewModel.mode == .files {
                    self.runSearch(for: self.viewModel.query, immediate: true)
                }
            }
            .store(in: &cancellables)

        indexService.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self else { return }
                let oldShowsHint = self.viewModel.showsHiddenDirsHint
                self.viewModel.indexState = state
                if oldShowsHint != self.viewModel.showsHiddenDirsHint {
                    self.updatePanelHeight(anchorTop: true)
                }
            }
            .store(in: &cancellables)

        indexService.$indexRevision
            .dropFirst()
            .debounce(for: .milliseconds(250), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.viewModel.mode == .files else { return }
                self.runSearch(for: self.viewModel.query, immediate: true)
            }
            .store(in: &cancellables)

        indexService.$hasFullDiskAccess
            .receive(on: DispatchQueue.main)
            .sink { [weak self] granted in
                guard let self else { return }
                self.viewModel.hasFullDiskAccess = granted
                self.updatePanelHeight(anchorTop: true)
            }
            .store(in: &cancellables)

        indexService.$includeHiddenDirectories
            .receive(on: DispatchQueue.main)
            .sink { [weak self] includeHidden in
                guard let self else { return }
                self.viewModel.includeHiddenDirectories = includeHidden
                self.updatePanelHeight(anchorTop: true)
            }
            .store(in: &cancellables)
    }

    // MARK: - 展示与复用

    func show() {
        indexService.refreshPermissionStatus()
        refreshFavoritesCache()
        positionCenteredUpperHalf()
        updatePanelHeight(anchorTop: true)
        panel.makeKeyAndOrderFront(nil)
        scheduleFocusRetry()
    }

    func bringToFront(initialPath: String? = nil, failure: String? = nil) {
        refreshFavoritesCache()
        if let initialPath, !initialPath.isEmpty {
            viewModel.query = initialPath
            runSearch(for: initialPath, immediate: true)
        }
        if let failure {
            viewModel.errorMessage = failure
            updatePanelHeight(anchorTop: true)
        }
        viewModel.focusToken += 1
        panel.makeKeyAndOrderFront(nil)
        scheduleFocusRetry()
    }

    private func refreshFavoritesCache() {
        config.reload()
        cachedFavorites = config.orderedFavoriteDirectories
    }

    private func positionCenteredUpperHalf() {
        let mouseLocation = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else {
            panel.center()
            return
        }
        let targetHeight = desiredPanelHeight()
        let x = visible.midX - Self.panelWidth / 2
        let topY = visible.maxY - visible.height * 0.22
        let originY = max(visible.minY + 40, topY - targetHeight)
        panel.setFrame(NSRect(x: x, y: originY, width: Self.panelWidth, height: targetHeight), display: false)
    }

    private func desiredPanelHeight() -> CGFloat {
        var contentHeight = Self.topPadding
            + Self.headerHeight
            + 12 + Self.inputHeight
        if let err = viewModel.errorMessage, !err.isEmpty {
            contentHeight += 8 + Self.errorBannerHeight
        }
        let cardBodyHeight: CGFloat
        if viewModel.items.isEmpty {
            cardBodyHeight = viewModel.showsHiddenDirsHint ? Self.emptyBodyWithHintHeight : Self.emptyBodyHeight
        } else {
            cardBodyHeight = Self.resultsListHeight(itemCount: viewModel.items.count)
        }
        contentHeight += 10 + cardBodyHeight
        if viewModel.showsFullDiskWarning {
            contentHeight += 8 + Self.fdaBannerHeight
        }
        contentHeight += 14 + Self.footerHeight + Self.bottomPadding
        return panel.frameRect(forContentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: contentHeight)).height
    }

    private func updatePanelHeight(anchorTop: Bool) {
        let newHeight = desiredPanelHeight()
        var frame = panel.frame
        guard abs(frame.height - newHeight) > 0.5 || abs(frame.width - Self.panelWidth) > 0.5 else { return }
        let topY = frame.maxY
        frame.size.width = Self.panelWidth
        frame.size.height = newHeight
        if anchorTop {
            frame.origin.y = topY - newHeight
        }
        panel.setFrame(frame, display: true)
    }

    private func scheduleFocusRetry() {
        let retry = Timer(timeInterval: 0.15, repeats: false) { [weak self] _ in
            guard let self, !self.isClosing, !self.panel.isKeyWindow else { return }
            NSApp.activate(ignoringOtherApps: true)
            self.panel.makeKeyAndOrderFront(nil)
            self.viewModel.focusToken += 1
        }
        focusRetryTimer?.invalidate()
        focusRetryTimer = retry
        RunLoop.main.add(retry, forMode: .common)
    }

    // MARK: - NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) {
        hasBecomeKey = true
        viewModel.isInputFocused = true
        viewModel.focusToken += 1
    }

    func windowDidResignKey(_ notification: Notification) {
        viewModel.isInputFocused = false
        guard hasBecomeKey, !isClosing, !viewModel.isPinned else { return }
        close(restoreFocus: true)
    }

    var isPinned: Bool {
        viewModel.isPinned
    }

    func togglePin() {
        viewModel.isPinned.toggle()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        close(restoreFocus: true)
        return false
    }

    func windowWillClose(_ notification: Notification) {
        close(restoreFocus: false)
    }

    func close(restoreFocus: Bool) {
        guard !isClosing else { return }
        isClosing = true

        generationLock.lock()
        latestQueryGeneration &+= 1
        pendingSearchWork?.cancel()
        pendingSearchWork = nil
        generationLock.unlock()
        pendingSubmit = nil

        focusRetryTimer?.invalidate()
        focusRetryTimer = nil
        cancellables.removeAll()

        panel.delegate = nil
        panel.onCommandEnter = nil
        panel.onCommandCopy = nil
        panel.onMoveUp = nil
        panel.onMoveDown = nil
        panel.onCancel = nil
        panel.orderOut(nil)

        let finishCallback = onClose
        onClose = nil
        finishCallback?()

        if restoreFocus {
            restorePreviousAppIfNeeded()
        }
    }

    private func restorePreviousAppIfNeeded() {
        guard let previousApp, !previousApp.isTerminated else { return }
        let currentPID = NSRunningApplication.current.processIdentifier
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if frontPID == currentPID || frontPID == previousApp.processIdentifier {
            previousApp.activate(options: [.activateIgnoringOtherApps])
        }
    }

    // MARK: - 可取消并发查询与 Tab 补全

    private func currentQueryGeneration() -> UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        return latestQueryGeneration
    }

    private func hasPendingDebouncedSearch() -> Bool {
        generationLock.lock()
        defer { generationLock.unlock() }
        return pendingSearchWork != nil
    }

    private func isQueryCancelled(_ generation: UInt64) -> Bool {
        generationLock.lock()
        defer { generationLock.unlock() }
        return latestQueryGeneration != generation
    }

    private func moveSelection(delta: Int) {
        pendingSubmit = nil
        viewModel.moveSelection(delta: delta)
    }

    /// 供测试或键盘输入变更调用，驱动当前查询。
    func updateQueryForTesting(_ rawQuery: String, immediate: Bool = false) {
        viewModel.query = rawQuery
        runSearch(for: rawQuery, immediate: immediate)
    }

    func submitCurrentSelection(openDirectly: Bool) {
        let latestGen = currentQueryGeneration()
        if appliedQueryGeneration == latestGen {
            pendingSubmit = nil
            guard let item = viewModel.selectedItem else { return }
            performAction(on: item, openDirectly: openDirectly)
            return
        }
        let targetGen = hasPendingDebouncedSearch()
            ? runSearch(for: viewModel.query, immediate: true)
            : latestGen
        pendingSubmit = (targetGen, openDirectly ? .open : .reveal)
    }

    func copyCurrentSelectionPath() {
        let latestGen = currentQueryGeneration()
        if appliedQueryGeneration == latestGen {
            pendingSubmit = nil
            guard let item = viewModel.selectedItem else { return }
            copyPath(item)
            return
        }
        let targetGen = hasPendingDebouncedSearch()
            ? runSearch(for: viewModel.query, immediate: true)
            : latestGen
        pendingSubmit = (targetGen, .copyPath)
    }

    @discardableResult
    private func runSearch(for rawQuery: String, immediate: Bool) -> UInt64 {
        pendingSubmit = nil
        generationLock.lock()
        latestQueryGeneration &+= 1
        let gen = latestQueryGeneration
        pendingSearchWork?.cancel()
        pendingSearchWork = nil
        generationLock.unlock()

        let favorites = cachedFavorites
        let home = homePath
        let service = indexService
        let mode = QuickSearchEngine.mode(for: rawQuery)

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.generationLock.lock()
            if self.latestQueryGeneration == gen {
                self.pendingSearchWork = nil
            }
            self.generationLock.unlock()
            guard !self.isQueryCancelled(gen) else { return }
            let result = QuickSearchEngine.search(
                query: rawQuery,
                home: home,
                favoriteDirectories: favorites,
                indexSearch: { q, limit in
                    service.search(query: q, limit: limit, isCancelled: { [weak self] in
                        self?.isQueryCancelled(gen) ?? true
                    })
                },
                limit: 60
            )
            guard !self.isQueryCancelled(gen) else { return }
            let hasConfigured = result.mode == .favorites
                ? QuickSearchEngine.hasExistingFavoriteDirectories(favorites)
                : nil
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isClosing, !self.isQueryCancelled(gen) else { return }
                if let hasConfigured, self.viewModel.hasConfiguredFavorites != hasConfigured {
                    self.viewModel.hasConfiguredFavorites = hasConfigured
                }
                self.viewModel.mode = result.mode
                self.viewModel.items = result.items
                if let currentSelected = self.viewModel.selectedId,
                   result.items.contains(where: { $0.id == currentSelected }) {
                    // 保留已选项
                } else {
                    self.viewModel.selectedId = result.items.first?.id
                }
                self.appliedQueryGeneration = gen
                self.updatePanelHeight(anchorTop: true)

                if let pending = self.pendingSubmit, pending.generation == gen {
                    self.pendingSubmit = nil
                    if let item = self.viewModel.selectedItem {
                        switch pending.action {
                        case .reveal: self.performAction(on: item, openDirectly: false)
                        case .open: self.performAction(on: item, openDirectly: true)
                        case .copyPath: self.copyPath(item)
                        }
                    }
                }
            }
        }

        if immediate || mode != .files {
            searchQueue.async(execute: work)
        } else {
            generationLock.lock()
            pendingSearchWork = work
            generationLock.unlock()
            searchQueue.asyncAfter(deadline: .now() + 0.045, execute: work)
        }
        return gen
    }

    private func handleTabCompletion() {
        let isCurrent = appliedQueryGeneration == currentQueryGeneration()
        let activeMode = isCurrent ? viewModel.mode : QuickSearchEngine.mode(for: viewModel.query)
        guard activeMode == .path else { return }
        if let completed = QuickSearchEngine.tabCompletionPath(
            for: viewModel.query,
            home: homePath,
            selectedItem: isCurrent ? viewModel.selectedItem : nil
        ) {
            viewModel.query = completed
            viewModel.errorMessage = nil
            runSearch(for: completed, immediate: true)
        }
    }

    // MARK: - 结果动作

    private func revealInFinder(_ item: QuickSearchResultItem) {
        performAction(on: item, openDirectly: false)
    }

    private func openItem(_ item: QuickSearchResultItem) {
        performAction(on: item, openDirectly: true)
    }

    private func performAction(on item: QuickSearchResultItem, openDirectly: Bool) {
        if let interceptor = actionInterceptorForTesting {
            interceptor(item, openDirectly)
            return
        }
        let url = URL(fileURLWithPath: item.path, isDirectory: item.isDirectory)
        let enteredQuery = viewModel.query
        if !viewModel.isPinned {
            close(restoreFocus: false)
        }

        DispatchQueue.main.async {
            if item.isDirectory && !item.isPackage {
                self.openDirectoryInFinder(url, fallbackQuery: enteredQuery)
            } else if openDirectly {
                let openConfig = NSWorkspace.OpenConfiguration()
                openConfig.activates = true
                NSWorkspace.shared.open(url, configuration: openConfig) { _, error in
                    if let error {
                        DispatchQueue.main.async {
                            (NSApp.delegate as? AppDelegate)?.openGoToDirectory(
                                initialPath: enteredQuery,
                                failure: error.localizedDescription
                            )
                        }
                    }
                }
            } else {
                NSWorkspace.shared.activateFileViewerSelecting([url])
                NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder")
                    .first?.activate(options: [.activateIgnoringOtherApps])
            }
        }
    }

    private func openDirectoryInFinder(_ directory: URL, fallbackQuery: String) {
        guard let finder = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder") else {
            (NSApp.delegate as? AppDelegate)?.openGoToDirectory(
                initialPath: fallbackQuery,
                failure: NSLocalizedString("无法打开目录，请检查访问权限", comment: "")
            )
            return
        }
        let openConfig = NSWorkspace.OpenConfiguration()
        openConfig.activates = true
        NSWorkspace.shared.open([directory], withApplicationAt: finder, configuration: openConfig) { app, error in
            if let error {
                DispatchQueue.main.async {
                    (NSApp.delegate as? AppDelegate)?.openGoToDirectory(
                        initialPath: fallbackQuery,
                        failure: error.localizedDescription
                    )
                }
                return
            }
            DispatchQueue.main.async {
                app?.activate(options: [.activateIgnoringOtherApps])
            }
        }
    }

    @discardableResult
    func copyPath(_ item: QuickSearchResultItem, to pasteboard: NSPasteboard = .general) -> Bool {
        config.reload()
        let formatted = PathFormatter.string(
            for: [URL(fileURLWithPath: item.path, isDirectory: item.isDirectory)],
            format: config.copyPathFormat,
            home: homePath
        )
        pasteboard.clearContents()
        let ok = pasteboard.setString(formatted, forType: .string)
        if pasteboard === NSPasteboard.general {
            if ok {
                ClipboardToast.showCopied()
            } else {
                ClipboardToast.show(message: NSLocalizedString("无法写入剪贴板", comment: ""), style: .failure)
            }
        }
        return ok
    }

    private func openFullDiskAccessSettings() {
        close(restoreFocus: false)
        DispatchQueue.main.async {
            FullDiskAccessChecker.openSettings()
        }
    }
}
