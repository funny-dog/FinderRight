import AppKit
import Combine
import QuickLookUI
import SwiftUI
import FinderRightKit

private final class QuickSearchPreviewItem: NSObject, QLPreviewItem {
    let itemId: String
    let previewItemURL: URL?
    let previewItemTitle: String?

    init(itemId: String, url: URL, title: String) {
        self.itemId = itemId
        self.previewItemURL = url
        self.previewItemTitle = title
        super.init()
    }
}

// MARK: - 非激活搜索面板

final class QuickSearchPanel: NSPanel {
    var onCommandEnter: (() -> Void)?
    var onCommandCopy: (() -> Void)?
    var onCommandActions: (() -> Void)?
    var onCommandTogglePinItem: (() -> Void)?
    var onCloseWindow: (() -> Void)?
    var onMoveUp: (() -> Void)?
    var onMoveDown: (() -> Void)?
    var onCancel: (() -> Void)?
    var onSpaceKey: ((_ isRepeat: Bool) -> Bool)?
    var onBeginInputEditing: (() -> Void)?
    weak var previewController: QuickSearchController?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown,
           let textView = firstResponder as? NSTextView,
           textView.isFieldEditor {
            let pointInEditor = textView.convert(event.locationInWindow, from: nil)
            let hitEditor = textView.bounds.contains(pointInEditor)
            let hitField: Bool = {
                guard let field = textView.delegate as? NSTextField else { return false }
                return field.bounds.contains(field.convert(event.locationInWindow, from: nil))
            }()
            if hitEditor || hitField {
                onBeginInputEditing?()
            }
        }
        if event.type == .keyDown, handleShortcutEvent(event, allowPlainSpace: true) {
            return
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, handleShortcutEvent(event, allowPlainSpace: false) {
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

    fileprivate func handleQuickSearchShortcut(_ event: NSEvent) -> Bool {
        guard FinderShortcutInterceptor.shared.matchesQuickSearchShortcut(event) else { return false }
        if !event.isARepeat { onCloseWindow?() }
        return true
    }

    private func handleShortcutEvent(_ event: NSEvent, allowPlainSpace: Bool) -> Bool {
        let textView = firstResponder as? NSTextView
        let hasMarked = textView?.hasMarkedText() == true
        // 中文输入法拼写选词时，所有快捷键与空格都交给输入法
        guard !hasMarked else { return false }

        if handleQuickSearchShortcut(event) { return true }

        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let lowerChar = event.charactersIgnoringModifiers?.lowercased()

        // 空格键：仅在 sendEvent 路由一次，避免重复响应；处于结果导航态或预览态时触发 Quick Look
        if allowPlainSpace && event.keyCode == 49 && mods.isEmpty {
            return onSpaceKey?(event.isARepeat) == true
        }
        // 吞掉 Esc 自动重复，避免长按 Esc 在关闭预览或返回上一层后继续误关整个搜索面板
        if event.keyCode == 53 && mods.isEmpty && event.isARepeat {
            return true
        }

        // ⌘K：在搜索层针对当前选中项进入动作层
        if mods == .command && (event.keyCode == 40 || lowerChar == "k") {
            onCommandActions?()
            return true
        }
        // ⌘D：在搜索层置顶或取消置顶当前选中项
        if mods == .command && (event.keyCode == 2 || lowerChar == "d") {
            onCommandTogglePinItem?()
            return true
        }
        // ⌘↩：搜索层执行副动作（普通文件直接打开，应用包在访达中显示；动作层不穿透执行）
        if (event.keyCode == 36 || event.keyCode == 76) && mods == .command {
            onCommandEnter?()
            return true
        }
        // ⌘C：输入框无选区时复制选中结果路径；有选区时保留默认文本复制
        if (event.keyCode == 8 || lowerChar == "c") && mods == .command {
            let selectionLength = textView?.selectedRange().length ?? 0
            if selectionLength == 0 {
                onCommandCopy?()
                return true
            }
        }
        // ⌘W：无论处于哪一层，直接关闭快速搜索面板并交还焦点
        if (event.keyCode == 13 || lowerChar == "w") && mods == .command {
            onCloseWindow?()
            return true
        }
        // ⌃P / ⌃N 上下移动当前层候选
        if mods == .control {
            if lowerChar == "n" {
                onMoveDown?()
                return true
            }
            if lowerChar == "p" {
                onMoveUp?()
                return true
            }
        }
        return false
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        guard let panel else { return false }
        return previewController?.handleAcceptsPreviewPanelControl(panel) ?? false
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        guard let panel else { return }
        previewController?.handleBeginPreviewPanelControl(panel)
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        guard let panel else { return }
        previewController?.handleEndPreviewPanelControl(panel)
    }
}

// MARK: - 快速搜索控制器

/// 管理「快速搜索」浮动面板的展示、焦点交接、三层导航（搜索 / 动作 / 选项）、Quick Look 预览、拖放与可中断并行查询。
final class QuickSearchController: NSObject, NSWindowDelegate, QLPreviewPanelDataSource, QLPreviewPanelDelegate {

    static let panelWidth: CGFloat = 520
    static let horizontalPadding: CGFloat = 18
    static let headerLeadingPadding: CGFloat = 38
    static let topPadding: CGFloat = 6
    static let bottomPadding: CGFloat = 16
    static let headerHeight: CGFloat = 24
    static let targetBannerHeight: CGFloat = 28
    static let inputHeight: CGFloat = 34
    static let statusBannerHeight: CGFloat = 20
    static let rowHeight: CGFloat = 44
    static let maxVisibleRows: Int = 7
    static let emptyBodyHeight: CGFloat = 92
    static let emptyBodyWithHintHeight: CGFloat = 112
    static let fdaBannerHeight: CGFloat = 30
    static let footerHeight: CGFloat = 30
    private static let defaultShellHeight: CGFloat =
        topPadding + headerHeight + 12 + inputHeight + 10 + resultsListHeight(itemCount: maxVisibleRows) + 14 + footerHeight + bottomPadding

    /// 创建可复用的浮动窗口外壳：窗口样式、浮动层级与关闭开窗动画只配置一次，避免每次呼出重复触发 WindowServer 开销。
    static func makePanelShell() -> QuickSearchPanel {
        let initialRect = NSRect(x: 0, y: 0, width: panelWidth, height: defaultShellHeight)
        let panel = QuickSearchPanel(
            contentRect: initialRect,
            styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = NSLocalizedString("快速搜索", comment: "")
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.animationBehavior = .none
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.setAccessibilityIdentifier("quickSearch.panel")
        panel.setAccessibilityTitle(NSLocalizedString("快速搜索", comment: ""))
        // NSHostingView 直接作为 fullSizeContentView 窗口的 contentView 时，SwiftUI 会在布局后把窗口额外撑高一个标题栏安全区高度（+32 pt），
        // 导致后续高度同步反复在 460 与 492 间跳动；用普通 NSView 容器包裹后窗口高度始终精确可控。
        panel.contentView = NSView(frame: initialRect)
        return panel
    }

    static func resultsListHeight(itemCount: Int) -> CGFloat {
        let visible = min(maxVisibleRows, max(1, itemCount))
        return CGFloat(visible) * rowHeight + CGFloat(max(0, visible - 1))
    }

    private struct SavedSearchState {
        let query: String
        let mode: QuickSearchMode
        let items: [QuickSearchResultItem]
        let selectedId: String?
        let indexRevision: UInt64
        let isSearchUpToDate: Bool
    }

    private let viewModel: QuickSearchViewModel
    private let panel: QuickSearchPanel
    private let indexService: FileSearchIndexService
    private let config: SharedConfig
    private let homePath: String
    private let homeCache: QuickSearchHomeCache
    private var waitingToShow = false
    private let actionExecutor: QuickSearchActionExecutor
    private let searchQueue = DispatchQueue(label: "com.finderright.app.quickSearch.query", qos: .userInteractive)
    private var cachedFavorites: [String] = []
    private var cachedPinnedPaths: [String] = []

    /// 本次呼出对应的访达上下文与轮次（与 ⌘K 结果锁定彼此独立）
    private var finderContext: QuickSearchActionContext
    private var currentLaunchRound: UInt64
    /// 联动原生打开/保存对话框时的定位上下文；存在时快速搜索处于受限的「对话框定位模式」。
    private var dialogTarget: FileDialogQuickSearchTarget?
    private var didSelectDialogTarget = false

    /// 动作层状态与并发防串台代次
    private var savedSearchState: SavedSearchState?
    private var allAvailableActions: [QuickSearchAvailableAction] = []
    private var actionSessionToken: UInt64 = 0
    private var lastSubmittedActionId: String?

    private enum PendingSubmitAction {
        case primarySubmit
        case secondarySubmit
        case reveal
        case open
        case copyPath
        case openActions
        case togglePinItem
    }

    private let generationLock = NSLock()
    private var latestQueryGeneration: UInt64 = 0
    private var pendingSearchWork: DispatchWorkItem?
    private var appliedQueryGeneration: UInt64 = 0
    /// 最近一次实际应用到 `viewModel.items` 的索引提交版本，避免 250ms 防抖窗口内进入动作层误保存未来版本。
    private var appliedIndexRevision: UInt64 = 0
    private var lastScheduledSearchWasIndexRefresh = false
    private var pendingSubmit: (generation: UInt64, action: PendingSubmitAction)?
    var actionInterceptorForTesting: ((QuickSearchResultItem, Bool) -> Void)?
    /// 供自动化测试注入预览开关替身，避免无桌面会话时弹出系统 QLPreviewPanel。
    var previewPresenterForTesting: ((QuickSearchResultItem?) -> Bool)?

    /// Quick Look 预览与原生拖放状态
    private var previewInteraction = QuickSearchPreviewInteraction()
    private var activePreviewItem: QuickSearchPreviewItem?
    private var isOwningPreviewPanel = false
    private var isOpeningPreviewPanel = false
    private var isClosingPreviewPanel = false
    private var savedPreviewPanelLevel: NSWindow.Level?
    private var previewPanelObservers: [NSObjectProtocol] = []
    private var isDraggingResult = false
    private var needsInputQueryAfterDrag = false
    private var needsIndexRefreshAfterDrag = false
    private var shouldRestoreScrollOnNextSearchApply = false

    private var focusRetryTimer: Timer?
    private var cancellables = Set<AnyCancellable>()
    private var previousApp: NSRunningApplication?
    private var hasBecomeKey = false
    private var isClosing = false
    private var onClose: (() -> Void)?

    init(
        initialPath: String = "",
        failure: String? = nil,
        finderContext: QuickSearchActionContext = .none,
        launchRound: UInt64 = 0,
        dialogTarget: FileDialogQuickSearchTarget? = nil,
        indexService: FileSearchIndexService = .shared,
        config: SharedConfig = .shared,
        actionExecutor: QuickSearchActionExecutor = QuickSearchActionExecutor(),
        homeCache: QuickSearchHomeCache? = nil,
        reusablePanel: QuickSearchPanel? = nil,
        onClose: (() -> Void)? = nil
    ) {
        self.finderContext = finderContext
        self.currentLaunchRound = launchRound
        self.dialogTarget = dialogTarget
        self.indexService = indexService
        self.config = config
        self.homeCache = homeCache ?? QuickSearchHomeCache(config: config, indexService: indexService)
        self.actionExecutor = actionExecutor
        self.homePath = IPCBridge.realUserHomeDirectory.path
        self.onClose = onClose
        self.viewModel = QuickSearchViewModel(
            initialQuery: initialPath,
            errorMessage: failure,
            isPinned: false,
            homePath: self.homePath,
            indexService: indexService
        )
        if let dialogTarget {
            self.viewModel.dialogContext = QuickSearchDialogContext(kind: dialogTarget.kind, appName: dialogTarget.appName)
        }
        self.panel = reusablePanel ?? Self.makePanelShell()
        super.init()

        capturePreviousApp()

        refreshFavoritesCache()
        if QuickSearchEngine.mode(for: initialPath) == .favorites {
            if let page = self.homeCache.cachedPage(favorites: cachedFavorites, pinned: cachedPinnedPaths) {
                let items = dialogTarget != nil
                    ? page.items.filter { FileDialogNavigation.shouldIncludeSearchItem($0, mode: .favorites) }
                    : page.items
                viewModel.items = items
                viewModel.selectedId = items.first?.id
                viewModel.hasConfiguredFavorites = page.hasConfiguredFavorites
            } else {
                viewModel.isLoadingHome = true
            }
        }
        configurePanel()
        bindIndexUpdates()
        bindOperationNotifications()
        if dialogTarget == nil, let filter = QuickSearchActionQuery.filterText(from: initialPath) {
            enterFinderActions(initialFilter: filter)
        } else {
            let generation = runSearch(for: initialPath, immediate: true)
            // 快照已可操作，回车直接绑定当前选中项，不等待重排后再取第一项。
            if !viewModel.items.isEmpty { appliedQueryGeneration = generation }
        }
    }

    deinit {
        removePreviewPanelObservers()
        NotificationCenter.default.removeObserver(self)
        focusRetryTimer?.invalidate()
        focusRetryTimer = nil
        pendingSearchWork?.cancel()
        pendingSearchWork = nil
    }

    // MARK: - 窗口配置

    private func configurePanel() {
        panel.delegate = self

        panel.onCommandEnter = { [weak self] in
            self?.handleCommandEnter()
        }
        panel.onCommandCopy = { [weak self] in
            self?.handleCommandCopy()
        }
        panel.onCommandActions = { [weak self] in
            self?.openActionsForCurrentSelection()
        }
        panel.onCommandTogglePinItem = { [weak self] in
            self?.togglePinForCurrentSelection()
        }
        panel.onCloseWindow = { [weak self] in
            self?.close(restoreFocus: true)
        }
        panel.onMoveUp = { [weak self] in
            self?.moveSelection(delta: -1)
        }
        panel.onMoveDown = { [weak self] in
            self?.moveSelection(delta: 1)
        }
        panel.onCancel = { [weak self] in
            self?.handleCancelKey()
        }
        panel.onSpaceKey = { [weak self] isRepeat in
            self?.handleSpaceKey(isRepeat: isRepeat) ?? false
        }
        panel.onBeginInputEditing = { [weak self] in
            self?.handleBeginInputEditing()
        }
        panel.previewController = self

        let rootView = QuickSearchView(
            viewModel: viewModel,
            onInputChange: { [weak self] text in
                self?.handleInputChange(text)
            },
            onBeginInputEditing: { [weak self] in
                self?.handleBeginInputEditing()
            },
            onSubmit: { [weak self] isCommand in
                self?.handleSubmit(isCommand: isCommand)
            },
            onMoveSelection: { [weak self] delta in
                self?.moveSelection(delta: delta)
            },
            onSelectResultByMouse: { [weak self] item in
                self?.selectResultByMouse(item)
            },
            onQuickLookItem: { [weak self] item in
                self?.openPreview(for: item)
            },
            onDragBegan: { [weak self] item in
                self?.handleDragBegan(item)
            },
            onDragEnded: { [weak self] operation, droppedOutside in
                self?.handleDragEnded(operation: operation, droppedOutside: droppedOutside)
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
            onTogglePinItem: { [weak self] item in
                self?.togglePinnedItem(item)
            },
            onRemoveRecent: { [weak self] item in
                guard let self, item.kind == .recent else { return }
                self.homeCache.hideRecent(item.path)
                self.runSearch(for: self.viewModel.query, immediate: true)
            },
            onOpenActionsForItem: { [weak self] item in
                self?.enterActions(for: item)
            },
            onOpenActionsForCurrentSelection: { [weak self] in
                self?.openActionsForCurrentSelection()
            },
            onActivateAction: { [weak self] action in
                self?.activateAction(action)
            },
            onActivateOption: { [weak self] option in
                self?.activateOption(option)
            },
            onNavigateBack: { [weak self] in
                self?.navigateBackOneLayer()
            },
            onTabComplete: { [weak self] in
                self?.handleTabCompletion()
            },
            onCancel: { [weak self] in
                self?.handleCancelKey()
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
            onExitDialogMode: { [weak self] in
                self?.exitDialogMode()
            },
            onGrantFullDiskAccess: { [weak self] in
                self?.openFullDiskAccessSettings()
            }
        )

        let container: NSView
        if let existing = panel.contentView {
            container = existing
        } else {
            let created = NSView(frame: NSRect(x: 0, y: 0, width: Self.panelWidth, height: Self.defaultShellHeight))
            panel.contentView = created
            container = created
        }
        container.subviews.forEach { $0.removeFromSuperview() }
        let hosting = NSHostingView(rootView: rootView)
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        hosting.frame = container.bounds
        container.addSubview(hosting)
    }

    func refreshIndexedResults() {
        guard viewModel.layer == .search, QuickSearchEngine.mode(for: viewModel.query) == .files else { return }
        runSearch(for: viewModel.query, immediate: true, isIndexRefresh: true)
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
                self.refreshIndexedResults()
            }
            .store(in: &cancellables)

        indexService.$state
            .removeDuplicates()
            .dropFirst()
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
            .sink { [weak self] _ in self?.refreshIndexedResults() }
            .store(in: &cancellables)

        indexService.$indexConfig
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.viewModel.isIndexScopeEmpty = self.indexService.isScopeEmpty
            }
            .store(in: &cancellables)

        indexService.$hasFullDiskAccess
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] granted in
                guard let self else { return }
                self.viewModel.hasFullDiskAccess = granted
                self.updatePanelHeight(anchorTop: true)
            }
            .store(in: &cancellables)

        indexService.$includeHiddenDirectories
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] includeHidden in
                guard let self else { return }
                self.viewModel.includeHiddenDirectories = includeHidden
                self.updatePanelHeight(anchorTop: true)
            }
            .store(in: &cancellables)
    }

    private func bindOperationNotifications() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleOperationFinished(_:)),
            name: RecentOperations.didFinishNotification,
            object: nil
        )
    }

    @objc private func handleOperationFinished(_ notification: Notification) {
        guard let record = notification.object as? OperationRecord else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isClosing, self.viewModel.isPinned, self.viewModel.layer != .search,
                  let actionId = self.lastSubmittedActionId,
                  self.matchesSubmittedAction(actionId: actionId, recordKind: record.kind) else { return }
            if record.cancelled {
                self.viewModel.statusBanner = QuickSearchStatus(
                    kind: .info,
                    message: NSLocalizedString("操作已取消", comment: "")
                )
            } else if record.succeeded {
                self.viewModel.statusBanner = QuickSearchStatus(
                    kind: .succeeded,
                    message: String(format: NSLocalizedString("已完成：%@", comment: ""),
                                    OperationHistoryPresentation.actionTitle(record.kind))
                )
            } else {
                let failureText = OperationHistoryPresentation.failureSummary(record)
                let prefix = record.results.isEmpty
                    ? NSLocalizedString("操作失败：", comment: "")
                    : NSLocalizedString("部分失败：", comment: "")
                self.viewModel.statusBanner = QuickSearchStatus(kind: .failed, message: prefix + failureText)
                self.viewModel.errorMessage = prefix + failureText
            }
            self.updatePanelHeight(anchorTop: true)
            self.refreshCurrentActionLayerPreservingStatus()
        }
    }

    private func matchesSubmittedAction(actionId: String, recordKind: OperationRecord.Kind) -> Bool {
        switch (actionId, recordKind) {
        case (QuickSearchActionID.compressZip, .compress),
             (QuickSearchActionID.decompress, .decompress),
             (QuickSearchActionID.moveTo, .move),
             (QuickSearchActionID.copyTo, .copy),
             (QuickSearchActionID.convertImage, .convertImage),
             (QuickSearchActionID.scaleImage, .scaleImage),
             (QuickSearchActionID.newFile, .createFile),
             (QuickSearchActionID.undo, .undo):
            return true
        default:
            return false
        }
    }

    // MARK: - 展示、复用与上下文更新

    func show() {
        indexService.refreshPermissionStatus()
        waitingToShow = true
        if viewModel.isLoadingHome {
            // 冷启动只短暂等待首批结果，慢卷不能一直挡住输入框。
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(30)) { [weak self] in
                self?.presentIfWaiting()
            }
        } else {
            presentIfWaiting()
        }
    }

    private func presentIfWaiting() {
        guard waitingToShow, !isClosing else { return }
        waitingToShow = false
        positionCenteredUpperHalf()
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.makeKeyAndOrderFront(nil)
        scheduleFocusRetry()
    }

    func bringToFront(
        initialPath: String? = nil,
        failure: String? = nil,
        finderContext: QuickSearchActionContext? = nil,
        launchRound: UInt64? = nil,
        dialogTarget: FileDialogQuickSearchTarget? = nil
    ) {
        refreshFavoritesCache()
        capturePreviousApp()

        let previousDialogTarget = self.dialogTarget
        let hadDialogMode = viewModel.isDialogMode
        self.dialogTarget = dialogTarget
        self.didSelectDialogTarget = false
        if let previousDialogTarget {
            previousDialogTarget.cancel()
        }
        if let dialogTarget {
            viewModel.isPinned = false
            viewModel.dialogContext = QuickSearchDialogContext(kind: dialogTarget.kind, appName: dialogTarget.appName)
            if viewModel.layer != .search {
                resetToSearchRoot(clearQuery: false)
            } else if previewInteraction.isPreviewVisible {
                closePreview(restoreSearchFocus: false)
            }
        } else if hadDialogMode {
            viewModel.dialogContext = nil
        }

        // 新一轮呼出：清除旧上下文与旧动作层，避免串目标
        if let finderContext {
            self.finderContext = finderContext
            if let launchRound {
                self.currentLaunchRound = launchRound
            }
            if viewModel.layer != .search {
                resetToSearchRoot(clearQuery: true)
            } else if previewInteraction.isPreviewVisible {
                closePreview(restoreSearchFocus: false)
            }
        }

        if let initialPath, !initialPath.isEmpty {
            if dialogTarget == nil, let filter = QuickSearchActionQuery.filterText(from: initialPath) {
                enterFinderActions(initialFilter: filter)
            } else {
                if viewModel.layer != .search {
                    resetToSearchRoot(clearQuery: false)
                } else if previewInteraction.isPreviewVisible {
                    closePreview(restoreSearchFocus: false)
                }
                previewInteraction.didEditInput()
                viewModel.query = initialPath
                runSearch(for: initialPath, immediate: true)
            }
        } else if dialogTarget != nil || hadDialogMode {
            runSearch(for: viewModel.query, immediate: true)
            updatePanelHeight(anchorTop: true)
        }
        if let failure {
            viewModel.errorMessage = failure
            viewModel.statusBanner = QuickSearchStatus(kind: .failed, message: failure)
            updatePanelHeight(anchorTop: true)
        }
        if waitingToShow {
            if !viewModel.isLoadingHome || viewModel.layer != .search || !viewModel.query.isEmpty {
                presentIfWaiting()
            }
            return
        }
        viewModel.focusToken += 1
        panel.makeKeyAndOrderFront(nil)
        scheduleFocusRetry()
    }

    /// 后台解析完大批量访达选区后回调：仅当轮次一致时更新；绝不覆盖 ⌘K 锁定的搜索结果目标。
    func updateFinderContext(_ context: QuickSearchActionContext, forRound round: UInt64) {
        guard !isClosing, round == currentLaunchRound else { return }
        finderContext = context
        guard viewModel.layer != .search, viewModel.actionEntry == .finderPrefix else { return }
        viewModel.activeContext = context
        if context.isResolving {
            viewModel.statusBanner = QuickSearchStatus(kind: .resolving, message: NSLocalizedString("正在读取访达目标…", comment: ""))
            allAvailableActions = []
            viewModel.filteredActions = []
            viewModel.selectedActionId = nil
            updatePanelHeight(anchorTop: true)
        } else {
            if viewModel.statusBanner?.kind == .resolving {
                viewModel.statusBanner = nil
            }
            loadActions(for: context, preservingSelection: viewModel.selectedActionId)
        }
    }

    private func capturePreviousApp() {
        let currentPID = NSRunningApplication.current.processIdentifier
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.processIdentifier != currentPID {
            previousApp = frontmost
        }
    }

    private func clearOptionLayerState() {
        viewModel.activeOptionAction = nil
        viewModel.optionQuery = ""
        viewModel.filteredOptions = []
        viewModel.selectedOptionId = nil
    }

    private func clearActionLayerState() {
        allAvailableActions = []
        viewModel.layer = .search
        viewModel.actionEntry = nil
        viewModel.activeContext = .none
        viewModel.actionQuery = ""
        viewModel.filteredActions = []
        viewModel.selectedActionId = nil
        clearOptionLayerState()
        viewModel.isLoadingActions = false
        viewModel.isExecutingAction = false
    }

    private func deferSearchDuringDrag(isIndexRefresh: Bool) {
        if isIndexRefresh {
            needsIndexRefreshAfterDrag = true
        } else {
            needsInputQueryAfterDrag = true
        }
    }

    private func resetToSearchRoot(clearQuery: Bool) {
        closePreview(restoreSearchFocus: false)
        previewInteraction.didEditInput()
        shouldRestoreScrollOnNextSearchApply = false
        actionSessionToken &+= 1
        lastSubmittedActionId = nil
        savedSearchState = nil
        clearActionLayerState()
        viewModel.statusBanner = nil
        viewModel.errorMessage = nil
        if clearQuery {
            viewModel.query = ""
            runSearch(for: "", immediate: true)
        }
        updatePanelHeight(anchorTop: true)
    }

    private func refreshFavoritesCache() {
        config.reload()
        cachedFavorites = config.orderedFavoriteDirectories
        cachedPinnedPaths = config.quickSearchPinnedPaths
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
        var contentHeight = Self.topPadding + Self.headerHeight
        if viewModel.showsTargetBanner {
            contentHeight += 8 + Self.targetBannerHeight
        }
        contentHeight += 12 + Self.inputHeight
        if viewModel.visibleStatusBanner != nil {
            contentHeight += 8 + Self.statusBannerHeight
        }
        let count = viewModel.activeRowCount
        let cardBodyHeight: CGFloat
        if count == 0 {
            cardBodyHeight = viewModel.layer == .search ? viewModel.emptySearchHeight : Self.emptyBodyHeight
        } else {
            cardBodyHeight = Self.resultsListHeight(itemCount: count)
        }
        contentHeight += 10 + cardBodyHeight
        if viewModel.layer == .search && viewModel.showsFullDiskWarning {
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
            guard let self,
                  !self.isClosing,
                  !self.isOwningPreviewPanel,
                  !self.isOpeningPreviewPanel,
                  !self.isDraggingResult,
                  !self.panel.isKeyWindow else { return }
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
        if !isOwningPreviewPanel && !isOpeningPreviewPanel {
            viewModel.focusToken += 1
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        viewModel.isInputFocused = false
        guard hasBecomeKey, !isClosing, !viewModel.isPinned else { return }
        if isOpeningPreviewPanel || isDraggingResult {
            return
        }
        if isOwningPreviewPanel {
            // 等待系统完成窗口切换后再判断新焦点是否落在本搜索会话的 Quick Look 面板上
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isClosing, !self.viewModel.isPinned, !self.isDraggingResult else { return }
                if self.panel.isKeyWindow || self.isFocusInOwnedPreviewPanel() {
                    return
                }
                self.close(restoreFocus: false)
            }
            return
        }
        close(restoreFocus: true)
    }

    var isPinned: Bool {
        viewModel.isPinned
    }

    var shouldCloseFromShortcut: Bool {
        !isPinned || panel.isKeyWindow || isFocusInOwnedPreviewPanel()
    }

    func togglePin() {
        guard dialogTarget == nil else { return }
        viewModel.isPinned.toggle()
    }

    private func exitDialogMode() {
        guard let cancelled = dialogTarget else { return }
        dialogTarget = nil
        didSelectDialogTarget = false
        viewModel.dialogContext = nil
        cancelled.cancel()
        runSearch(for: viewModel.query, immediate: true)
        updatePanelHeight(anchorTop: true)
        viewModel.focusToken += 1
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
        isDraggingResult = false
        needsInputQueryAfterDrag = false
        needsIndexRefreshAfterDrag = false
        shouldRestoreScrollOnNextSearchApply = false

        closePreview(restoreSearchFocus: false)
        NotificationCenter.default.removeObserver(self)
        actionSessionToken &+= 1
        cancelPendingSearchAndSubmit()

        focusRetryTimer?.invalidate()
        focusRetryTimer = nil
        cancellables.removeAll()

        panel.delegate = nil
        panel.previewController = nil
        panel.onCommandEnter = nil
        panel.onCommandCopy = nil
        panel.onCommandActions = nil
        panel.onCommandTogglePinItem = nil
        panel.onCloseWindow = nil
        panel.onMoveUp = nil
        panel.onMoveDown = nil
        panel.onCancel = nil
        panel.onSpaceKey = nil
        panel.onBeginInputEditing = nil
        panel.makeFirstResponder(nil)
        panel.orderOut(nil)
        panel.contentView?.subviews.forEach { $0.removeFromSuperview() }

        let finishCallback = onClose
        onClose = nil
        let cancelledDialogTarget = didSelectDialogTarget ? nil : dialogTarget
        dialogTarget = nil
        finishCallback?()

        if restoreFocus {
            restorePreviousAppIfNeeded()
        }
        cancelledDialogTarget?.cancel()
    }

    private func restorePreviousAppIfNeeded() {
        guard let previousApp, !previousApp.isTerminated else { return }
        let currentPID = NSRunningApplication.current.processIdentifier
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if frontPID == currentPID || frontPID == previousApp.processIdentifier {
            previousApp.activate(options: [.activateIgnoringOtherApps])
        }
    }

    // MARK: - 统一输入与键盘路由

    private func cancelPendingSearchAndSubmit() {
        generationLock.lock()
        latestQueryGeneration &+= 1
        pendingSearchWork?.cancel()
        pendingSearchWork = nil
        generationLock.unlock()
        pendingSubmit = nil
    }

    private func handleInputChange(_ rawValue: String) {
        shouldRestoreScrollOnNextSearchApply = false
        previewInteraction.didEditInput()
        if previewInteraction.isPreviewVisible {
            closePreview(restoreSearchFocus: false)
        }
        switch viewModel.layer {
        case .search:
            if dialogTarget == nil, let filter = QuickSearchActionQuery.filterText(from: rawValue) {
                enterFinderActions(initialFilter: filter)
                return
            }
            viewModel.query = rawValue
            viewModel.errorMessage = nil
            if viewModel.statusBanner?.kind == .failed || viewModel.statusBanner?.kind == .info {
                viewModel.statusBanner = nil
            }
            runSearch(for: rawValue, immediate: false)

        case .actions:
            viewModel.actionQuery = rawValue
            clearTransientErrorOnFilterEdit()
            applyActionFilter(preservingSelection: viewModel.selectedActionId)

        case .options:
            viewModel.optionQuery = rawValue
            clearTransientErrorOnFilterEdit()
            applyOptionFilter(preservingSelection: viewModel.selectedOptionId)
        }
    }

    private func clearTransientErrorOnFilterEdit() {
        viewModel.errorMessage = nil
        if viewModel.statusBanner?.kind == .failed {
            viewModel.statusBanner = nil
        }
    }

    private func handleSubmit(isCommand: Bool) {
        switch viewModel.layer {
        case .search:
            dispatchSearchSelectionAction(isCommand ? .secondarySubmit : .primarySubmit)
        case .actions:
            // 动作层按 ↩ 或 ⌘↩ 绝不穿透执行底层搜索结果
            guard !viewModel.isExecutingAction, !viewModel.activeContext.isResolving,
                  let action = viewModel.selectedAction else { return }
            activateAction(action)
        case .options:
            guard !viewModel.isExecutingAction, !viewModel.activeContext.isResolving,
                  let option = viewModel.selectedOption else { return }
            activateOption(option)
        }
    }

    private func handleCommandEnter() {
        guard viewModel.layer == .search else { return }
        dispatchSearchSelectionAction(.secondarySubmit)
    }

    private func handleCommandCopy() {
        guard viewModel.layer == .search else { return }
        copyCurrentSelectionPath()
    }

    private func handleBeginInputEditing() {
        previewInteraction.didEditInput()
    }

    private func handleCancelKey() {
        switch previewInteraction.escapeKeyAction(isSearchLayer: viewModel.layer == .search) {
        case .closePreview:
            closePreview(restoreSearchFocus: true)
        case .navigateBack:
            navigateBackOneLayer()
        case .closePanel:
            close(restoreFocus: true)
        }
    }

    // MARK: - Quick Look 空格预览

    @discardableResult
    func handleSpaceKey(
        hasMarkedTextOverride: Bool? = nil,
        modifiers: NSEvent.ModifierFlags = [],
        isRepeat: Bool = false
    ) -> Bool {
        let hasMarked = hasMarkedTextOverride ?? ((panel.firstResponder as? NSTextView)?.hasMarkedText() == true)
        let action = previewInteraction.spaceKeyAction(
            isSearchLayer: viewModel.layer == .search,
            hasMarkedText: hasMarked,
            hasModifiers: !modifiers.intersection([.command, .option, .control, .shift]).isEmpty,
            hasPreviewableItem: viewModel.selectedItem != nil,
            isRepeat: isRepeat
        )
        switch action {
        case .passToTextField:
            return false
        case .ignoreRepeat:
            return true
        case .closePreview:
            closePreview(restoreSearchFocus: true)
            return true
        case .openPreview:
            guard let item = viewModel.selectedItem else { return false }
            openPreview(for: item)
            return true
        }
    }

    func openPreview(for item: QuickSearchResultItem) {
        guard viewModel.layer == .search, !isClosing else { return }
        viewModel.selectedId = item.id
        previewInteraction.didExplicitlySelectResult(inSearchLayer: true, hasResults: !viewModel.items.isEmpty)

        guard let url = QuickSearchFileTarget.previewURL(for: item) else {
            if previewInteraction.isPreviewVisible {
                closePreview(restoreSearchFocus: true)
            }
            let message = String(format: NSLocalizedString("「%@」不存在或无法预览", comment: ""), item.name)
            viewModel.statusBanner = QuickSearchStatus(kind: .info, message: message)
            updatePanelHeight(anchorTop: true)
            return
        }

        if viewModel.statusBanner?.kind == .info {
            viewModel.statusBanner = nil
            updatePanelHeight(anchorTop: true)
        }

        if previewInteraction.isPreviewVisible,
           activePreviewItem?.itemId == item.id,
           activePreviewItem?.previewItemURL == url {
            return
        }

        activePreviewItem = QuickSearchPreviewItem(itemId: item.id, url: url, title: item.name)

        if let tester = previewPresenterForTesting {
            let opened = tester(item)
            previewInteraction.setPreviewVisible(opened)
            if !opened { activePreviewItem = nil }
            return
        }

        focusRetryTimer?.invalidate()
        focusRetryTimer = nil

        if isOwningPreviewPanel,
           QLPreviewPanel.sharedPreviewPanelExists(),
           let qlPanel = QLPreviewPanel.shared(),
           (qlPanel.currentController as AnyObject?) === panel {
            qlPanel.reloadData()
            if !qlPanel.isVisible {
                qlPanel.makeKeyAndOrderFront(nil)
            }
            previewInteraction.setPreviewVisible(true)
            return
        }

        isOpeningPreviewPanel = true
        defer { isOpeningPreviewPanel = false }

        guard let qlPanel = QLPreviewPanel.shared() else {
            activePreviewItem = nil
            previewInteraction.setPreviewVisible(false)
            return
        }
        let wasQLPanelVisible = qlPanel.isVisible
        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }
        if !panel.isKeyWindow {
            panel.makeKeyAndOrderFront(nil)
        }
        // 严格遵循系统 responder chain 交接控制权：仅在 beginPreviewPanelControl 生效且归属本面板时才修改面板状态
        qlPanel.updateController()
        qlPanel.makeKeyAndOrderFront(nil)
        if !isOwningPreviewPanel {
            qlPanel.updateController()
        }
        guard isOwningPreviewPanel, (qlPanel.currentController as AnyObject?) === panel else {
            if !wasQLPanelVisible && qlPanel.currentController == nil {
                qlPanel.orderOut(nil)
            }
            if isOwningPreviewPanel {
                detachPreviewPanel(qlPanel, forceRestoreLevel: false)
            } else {
                activePreviewItem = nil
                previewInteraction.setPreviewVisible(false)
            }
            return
        }
        qlPanel.reloadData()
        previewInteraction.setPreviewVisible(true)
    }

    func closePreview(restoreSearchFocus: Bool) {
        let wasVisible = previewInteraction.isPreviewVisible || isOwningPreviewPanel
        previewInteraction.setPreviewVisible(false)
        activePreviewItem = nil

        if let tester = previewPresenterForTesting {
            if wasVisible {
                _ = tester(nil)
            }
            return
        }

        guard isOwningPreviewPanel else { return }
        isClosingPreviewPanel = true
        defer { isClosingPreviewPanel = false }

        if QLPreviewPanel.sharedPreviewPanelExists(), let qlPanel = QLPreviewPanel.shared() {
            if (qlPanel.currentController as AnyObject?) === panel {
                qlPanel.orderOut(nil)
            }
            if isOwningPreviewPanel {
                detachPreviewPanel(qlPanel, forceRestoreLevel: false)
            }
        } else {
            removePreviewPanelObservers()
            isOwningPreviewPanel = false
            savedPreviewPanelLevel = nil
        }

        if restoreSearchFocus && !isClosing {
            panel.makeKeyAndOrderFront(nil)
            viewModel.scrollRestoreToken += 1
        }
    }

    private func refreshPreviewForCurrentSelection() {
        guard previewInteraction.isPreviewVisible, viewModel.layer == .search else { return }
        guard let item = viewModel.selectedItem else {
            closePreview(restoreSearchFocus: true)
            return
        }
        openPreview(for: item)
    }

    /// 搜索结果异步刷新后核对当前预览目标是否仍然有效，避免预览与选中项脱节或无意义重载。
    private func reconcilePreviewWithSearchResults() {
        guard previewInteraction.isPreviewVisible else { return }
        if let currentPreviewId = activePreviewItem?.itemId,
           viewModel.selectedId == currentPreviewId,
           let matched = viewModel.items.first(where: { $0.id == currentPreviewId }),
           QuickSearchFileTarget.previewURL(for: matched) != nil {
            return
        }
        closePreview(restoreSearchFocus: isFocusInOwnedPreviewPanel())
    }

    private func isFocusInOwnedPreviewPanel() -> Bool {
        guard isOwningPreviewPanel, QLPreviewPanel.sharedPreviewPanelExists(), let qlPanel = QLPreviewPanel.shared() else {
            return false
        }
        return (qlPanel.currentController as AnyObject?) === panel
            && qlPanel.isVisible
            && (NSApp.keyWindow === qlPanel || qlPanel.isKeyWindow)
    }

    private func installPreviewPanelObservers(for qlPanel: QLPreviewPanel) {
        removePreviewPanelObservers()
        let center = NotificationCenter.default
        let willClose = center.addObserver(
            forName: NSWindow.willCloseNotification,
            object: qlPanel,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.isOwningPreviewPanel, !self.isClosingPreviewPanel else { return }
            self.detachPreviewPanel(qlPanel)
            if !self.isClosing {
                self.panel.makeKeyAndOrderFront(nil)
                self.viewModel.scrollRestoreToken += 1
            }
        }
        let didResignKey = center.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: qlPanel,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.isOwningPreviewPanel, !self.isClosingPreviewPanel, !self.isClosing else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isClosing, self.isOwningPreviewPanel, !self.isClosingPreviewPanel else { return }
                if self.panel.isKeyWindow || self.isFocusInOwnedPreviewPanel() || self.isDraggingResult {
                    return
                }
                if !self.viewModel.isPinned {
                    self.close(restoreFocus: false)
                }
            }
        }
        previewPanelObservers = [willClose, didResignKey]
    }

    private func removePreviewPanelObservers() {
        let center = NotificationCenter.default
        for observer in previewPanelObservers {
            center.removeObserver(observer)
        }
        previewPanelObservers.removeAll()
    }

    private func detachPreviewPanel(_ qlPanel: QLPreviewPanel, forceRestoreLevel: Bool = false) {
        if qlPanel.dataSource === self {
            qlPanel.dataSource = nil
        }
        if qlPanel.delegate === self {
            qlPanel.delegate = nil
        }
        if let savedLevel = savedPreviewPanelLevel {
            if forceRestoreLevel
                || (qlPanel.currentController as AnyObject?) === panel
                || qlPanel.currentController == nil {
                qlPanel.level = savedLevel
            }
            savedPreviewPanelLevel = nil
        }
        removePreviewPanelObservers()
        isOwningPreviewPanel = false
        activePreviewItem = nil
        previewInteraction.setPreviewVisible(false)
    }

    // MARK: - QLPreviewPanelController 回调

    func handleAcceptsPreviewPanelControl(_ qlPanel: QLPreviewPanel) -> Bool {
        !isClosing && viewModel.layer == .search && (activePreviewItem != nil || isOwningPreviewPanel)
    }

    func handleBeginPreviewPanelControl(_ qlPanel: QLPreviewPanel) {
        isOwningPreviewPanel = true
        if savedPreviewPanelLevel == nil {
            savedPreviewPanelLevel = qlPanel.level
        }
        if qlPanel.level.rawValue < panel.level.rawValue {
            qlPanel.level = panel.level
        }
        qlPanel.dataSource = self
        qlPanel.delegate = self
        installPreviewPanelObservers(for: qlPanel)
    }

    func handleEndPreviewPanelControl(_ qlPanel: QLPreviewPanel) {
        detachPreviewPanel(qlPanel, forceRestoreLevel: true)
    }

    // MARK: - QLPreviewPanelDataSource & QLPreviewPanelDelegate

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        activePreviewItem != nil ? 1 : 0
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        activePreviewItem
    }

    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard isOwningPreviewPanel,
              (panel?.currentController as AnyObject?) === self.panel,
              let event, event.type == .keyDown else { return false }
        if self.panel.handleQuickSearchShortcut(event) { return true }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let lowerChar = event.charactersIgnoringModifiers?.lowercased()

        // 空格或 Esc：关闭预览并恢复搜索窗口焦点；吞掉按键自动重复避免反复闪烁
        if mods.isEmpty && (event.keyCode == 49 || event.keyCode == 53) {
            if !event.isARepeat {
                closePreview(restoreSearchFocus: true)
            }
            return true
        }
        // 上下方向键或 ⌃P / ⌃N：切换搜索结果并同步更新预览内容
        if (mods.isEmpty && event.keyCode == 126) || (mods == .control && lowerChar == "p") {
            moveSelection(delta: -1)
            return true
        }
        if (mods.isEmpty && event.keyCode == 125) || (mods == .control && lowerChar == "n") {
            moveSelection(delta: 1)
            return true
        }
        return false
    }

    // MARK: - 鼠标选中与原生拖放生命周期

    private func selectResultByMouse(_ item: QuickSearchResultItem) {
        pendingSubmit = nil
        viewModel.selectedId = item.id
        previewInteraction.didExplicitlySelectResult(inSearchLayer: viewModel.layer == .search, hasResults: !viewModel.items.isEmpty)
        if !panel.isKeyWindow && !isOwningPreviewPanel {
            panel.makeKeyAndOrderFront(nil)
        }
        refreshPreviewForCurrentSelection()
    }

    private func handleDragBegan(_ item: QuickSearchResultItem) {
        let hadPendingSearch = appliedQueryGeneration != currentQueryGeneration()
        isDraggingResult = true
        if hadPendingSearch {
            deferSearchDuringDrag(isIndexRefresh: lastScheduledSearchWasIndexRefresh)
            cancelPendingSearchAndSubmit()
        } else {
            pendingSubmit = nil
        }
        focusRetryTimer?.invalidate()
        focusRetryTimer = nil
        if previewInteraction.isPreviewVisible || isOwningPreviewPanel {
            closePreview(restoreSearchFocus: false)
        }
    }

    private func handleDragEnded(operation: NSDragOperation, droppedOutside: Bool) {
        isDraggingResult = false
        guard !isClosing else {
            needsInputQueryAfterDrag = false
            needsIndexRefreshAfterDrag = false
            return
        }
        if operation != [] {
            // 拖放成功后不强制抢占接收方焦点；未固定窗口静默关闭
            if !viewModel.isPinned {
                needsInputQueryAfterDrag = false
                needsIndexRefreshAfterDrag = false
                close(restoreFocus: false)
                return
            }
        } else if droppedOutside && !viewModel.isPinned && !panel.isKeyWindow && !NSApp.isActive {
            needsInputQueryAfterDrag = false
            needsIndexRefreshAfterDrag = false
            close(restoreFocus: false)
            return
        }

        let shouldRunInputQuery = needsInputQueryAfterDrag
        let shouldRunIndexRefresh = needsIndexRefreshAfterDrag
        needsInputQueryAfterDrag = false
        needsIndexRefreshAfterDrag = false
        if viewModel.layer == .search {
            let actualMode = QuickSearchEngine.mode(for: viewModel.query)
            if shouldRunInputQuery || (shouldRunIndexRefresh && actualMode == .files) {
                runSearch(for: viewModel.query, immediate: true)
            }
        }
    }

    private func navigateBackOneLayer() {
        switch viewModel.layer {
        case .search:
            break
        case .options:
            viewModel.layer = .actions
            clearOptionLayerState()
            viewModel.errorMessage = nil
            if viewModel.statusBanner?.kind == .failed {
                viewModel.statusBanner = nil
            }
            viewModel.scrollRestoreToken += 1
            viewModel.focusToken += 1
            updatePanelHeight(anchorTop: true)

        case .actions:
            let previousEntry = viewModel.actionEntry
            let restored = savedSearchState
            actionSessionToken &+= 1
            savedSearchState = nil
            clearActionLayerState()
            viewModel.errorMessage = nil
            viewModel.statusBanner = nil

            if let restored {
                viewModel.query = restored.query
                viewModel.mode = restored.mode
                viewModel.selectedId = restored.selectedId
                let indexChanged = restored.mode == .files
                    && (restored.indexRevision != indexService.currentCommittedRevision || !indexService.isEnabled)
                if indexChanged || !restored.isSearchUpToDate {
                    // 动作层期间索引已变化或进入前查询未完成：清空旧行并立即重查，结果回填后再恢复滚动位置
                    viewModel.items = []
                    shouldRestoreScrollOnNextSearchApply = true
                    runSearch(for: restored.query, immediate: true)
                } else {
                    viewModel.items = restored.items
                    appliedIndexRevision = restored.indexRevision
                    appliedQueryGeneration = currentQueryGeneration()
                    viewModel.scrollRestoreToken += 1
                }
            } else {
                viewModel.query = ""
                runSearch(for: "", immediate: true)
            }

            // 若从搜索结果入口返回且原目标在磁盘上已消失，明确提示，不自动选中相邻项执行
            if case .resultItem(let item)? = previousEntry,
               !FileManager.default.fileExists(atPath: item.path) {
                viewModel.statusBanner = QuickSearchStatus(
                    kind: .info,
                    message: String(format: NSLocalizedString("原目标「%@」已移动或不存在", comment: ""), item.name)
                )
            }

            viewModel.focusToken += 1
            updatePanelHeight(anchorTop: true)
        }
    }

    // MARK: - 动作层与选项层

    /// 保存当前搜索层快照供 Esc 返回时复用；记录真正生成当前列表的 `appliedIndexRevision`。
    private func captureSavedSearchState(query: String) {
        closePreview(restoreSearchFocus: false)
        previewInteraction.didChangeLayer(isSearchLayer: false)
        let isUpToDate = appliedQueryGeneration == currentQueryGeneration()
        cancelPendingSearchAndSubmit()
        savedSearchState = SavedSearchState(
            query: query,
            mode: viewModel.mode,
            items: viewModel.items,
            selectedId: viewModel.selectedId,
            indexRevision: appliedIndexRevision,
            isSearchUpToDate: isUpToDate
        )
    }

    private func enterFinderActions(initialFilter: String) {
        guard dialogTarget == nil else { return }
        captureSavedSearchState(query: viewModel.query.hasPrefix(">") ? "" : viewModel.query)
        viewModel.layer = .actions
        viewModel.actionEntry = .finderPrefix
        viewModel.activeContext = finderContext
        viewModel.actionQuery = initialFilter
        clearOptionLayerState()
        viewModel.errorMessage = nil
        viewModel.isExecutingAction = false

        if finderContext.isResolving {
            allAvailableActions = []
            viewModel.filteredActions = []
            viewModel.selectedActionId = nil
            viewModel.isLoadingActions = true
            viewModel.statusBanner = QuickSearchStatus(
                kind: .resolving,
                message: NSLocalizedString("正在读取访达目标…", comment: "")
            )
            updatePanelHeight(anchorTop: true)
        } else {
            viewModel.statusBanner = nil
            loadActions(for: finderContext, preservingSelection: nil)
        }
        viewModel.focusToken += 1
    }

    func openActionsForCurrentSelection() {
        guard dialogTarget == nil, viewModel.layer == .search else { return }
        dispatchSearchSelectionAction(.openActions)
    }

    func togglePinForCurrentSelection() {
        guard viewModel.layer == .search else { return }
        dispatchSearchSelectionAction(.togglePinItem)
    }

    func togglePinnedItem(_ item: QuickSearchResultItem) {
        let nowPinned = config.toggleQuickSearchPinnedPath(item.path)
        cachedPinnedPaths = config.quickSearchPinnedPaths
        if QuickSearchEngine.mode(for: viewModel.query) != .favorites {
            homeCache.prewarm()
        }
        let formatKey = nowPinned ? "已置顶「%@」" : "已取消置顶「%@」"
        viewModel.statusBanner = QuickSearchStatus(
            kind: .info,
            message: String(format: NSLocalizedString(formatKey, comment: ""), item.localizedDisplayName ?? item.name)
        )
        viewModel.errorMessage = nil
        viewModel.selectedId = item.id
        runSearch(for: viewModel.query, immediate: true)
        updatePanelHeight(anchorTop: true)
    }

    func enterActions(for item: QuickSearchResultItem) {
        guard dialogTarget == nil else { return }
        // 保存原搜索状态（右键非高亮行时保留原本高亮的 selectedId，动作层绑定被点行）
        captureSavedSearchState(query: viewModel.query)
        let url = URL(fileURLWithPath: item.path, isDirectory: item.isDirectory)
        actionSessionToken &+= 1
        let token = actionSessionToken

        viewModel.layer = .actions
        viewModel.actionEntry = .resultItem(item)
        viewModel.actionQuery = ""
        clearOptionLayerState()
        viewModel.errorMessage = nil
        viewModel.statusBanner = nil
        viewModel.isExecutingAction = false
        viewModel.isLoadingActions = true
        viewModel.activeContext = .resolving
        allAvailableActions = []
        viewModel.filteredActions = []
        viewModel.selectedActionId = nil
        updatePanelHeight(anchorTop: true)
        viewModel.focusToken += 1

        let maxBytes = config.copyFileContentMaxBytes
        actionExecutor.performOnWorkQueue({ snapshot in
            let context = QuickSearchActionContext.selection([url], source: .result, textMaxBytes: maxBytes)
            let available = QuickSearchActionCatalog.available(context: context, snapshot: snapshot)
            return (context, available)
        }, completion: { [weak self] context, available in
            guard let self, !self.isClosing, token == self.actionSessionToken else { return }
            self.viewModel.isLoadingActions = false
            self.viewModel.activeContext = context
            self.allAvailableActions = available
            self.applyActionFilter(preservingSelection: nil)
            if let only = context.items.first, !only.isPresent {
                self.viewModel.statusBanner = QuickSearchStatus(
                    kind: .failed,
                    message: String(format: NSLocalizedString("目标「%@」已不存在，仅显示全局动作", comment: ""), item.name)
                )
                self.updatePanelHeight(anchorTop: true)
            }
        })
    }

    private func loadActions(
        for context: QuickSearchActionContext,
        preservingSelection selectedId: String?
    ) {
        actionSessionToken &+= 1
        let token = actionSessionToken
        viewModel.isLoadingActions = true
        actionExecutor.performOnWorkQueue({ snapshot in
            QuickSearchActionCatalog.available(context: context, snapshot: snapshot)
        }, completion: { [weak self] available in
            guard let self, !self.isClosing, token == self.actionSessionToken else { return }
            self.viewModel.isLoadingActions = false
            self.viewModel.activeContext = context
            self.allAvailableActions = available
            self.applyActionFilter(preservingSelection: selectedId)
        })
    }

    private func refreshCurrentActionLayerPreservingStatus() {
        guard viewModel.layer != .search else { return }
        let existingStatus = viewModel.statusBanner
        let currentActionId: String?
        if case .options(let id) = viewModel.layer {
            currentActionId = id
        } else {
            currentActionId = viewModel.selectedActionId
        }
        let currentOptionId = viewModel.selectedOptionId
        let baseContext = viewModel.activeContext

        actionSessionToken &+= 1
        let token = actionSessionToken
        let maxBytes = config.copyFileContentMaxBytes
        actionExecutor.performOnWorkQueue({ snapshot in
            let refreshed = baseContext.refreshed(textMaxBytes: maxBytes)
            let available = QuickSearchActionCatalog.available(context: refreshed, snapshot: snapshot)
            return (refreshed, available)
        }, completion: { [weak self] refreshed, available in
            guard let self, !self.isClosing, token == self.actionSessionToken else { return }
            self.viewModel.activeContext = refreshed
            self.allAvailableActions = available
            self.applyActionFilter(preservingSelection: currentActionId)

            if case .options(let optionActionId) = self.viewModel.layer {
                if let updated = self.allAvailableActions.first(where: { $0.id == optionActionId }), updated.hasOptions {
                    self.viewModel.activeOptionAction = updated
                    self.applyOptionFilter(preservingSelection: currentOptionId)
                } else {
                    self.viewModel.layer = .actions
                    self.clearOptionLayerState()
                }
            }
            if let existingStatus {
                self.viewModel.statusBanner = existingStatus
            }
            self.updatePanelHeight(anchorTop: true)
        })
    }

    private func applyActionFilter(preservingSelection preferredId: String?) {
        let filtered = QuickSearchActionCatalog.filter(allAvailableActions, text: viewModel.actionQuery)
        viewModel.filteredActions = filtered
        if let preferredId, filtered.contains(where: { $0.id == preferredId }) {
            viewModel.selectedActionId = preferredId
        } else {
            viewModel.selectedActionId = filtered.first?.id
        }
        updatePanelHeight(anchorTop: true)
    }

    private func applyOptionFilter(preservingSelection preferredId: String?) {
        let options = viewModel.activeOptionAction?.options ?? []
        let filtered = QuickSearchActionCatalog.filter(options, text: viewModel.optionQuery) { option in
            option.titleIsLocalizationKey ? NSLocalizedString(option.title, comment: "") : option.title
        }
        viewModel.filteredOptions = filtered
        if let preferredId, filtered.contains(where: { $0.id == preferredId }) {
            viewModel.selectedOptionId = preferredId
        } else {
            viewModel.selectedOptionId = filtered.first(where: \.isEnabled)?.id ?? filtered.first?.id
        }
        updatePanelHeight(anchorTop: true)
    }

    private func activateAction(_ action: QuickSearchAvailableAction) {
        guard !viewModel.isExecutingAction, !viewModel.activeContext.isResolving else { return }
        viewModel.selectedActionId = action.id
        if action.hasOptions {
            viewModel.layer = .options(actionId: action.id)
            viewModel.activeOptionAction = action
            viewModel.optionQuery = ""
            viewModel.errorMessage = nil
            if viewModel.statusBanner?.kind == .failed {
                viewModel.statusBanner = nil
            }
            applyOptionFilter(preservingSelection: nil)
            viewModel.focusToken += 1
            return
        }
        executeAction(actionId: action.id, optionId: nil)
    }

    private func activateOption(_ option: QuickSearchActionOption) {
        guard !viewModel.isExecutingAction, !viewModel.activeContext.isResolving,
              let action = viewModel.activeOptionAction else { return }
        viewModel.selectedOptionId = option.id
        guard option.isEnabled else {
            let reason = option.disabledReasonKey.map { NSLocalizedString($0, comment: "") }
                ?? NSLocalizedString("所选选项当前不可用", comment: "")
            viewModel.errorMessage = reason
            viewModel.statusBanner = QuickSearchStatus(kind: .failed, message: reason)
            updatePanelHeight(anchorTop: true)
            return
        }
        executeAction(actionId: action.id, optionId: option.id)
    }

    private func executeAction(actionId: String, optionId: String?) {
        guard !viewModel.isExecutingAction else { return }
        let context = viewModel.activeContext
        let token = actionSessionToken
        lastSubmittedActionId = actionId
        viewModel.isExecutingAction = true
        viewModel.errorMessage = nil
        viewModel.statusBanner = QuickSearchStatus(
            kind: .running,
            message: NSLocalizedString("正在执行…", comment: "")
        )
        updatePanelHeight(anchorTop: true)

        actionExecutor.execute(actionId: actionId, optionId: optionId, context: context) { [weak self] outcome in
            guard let self, !self.isClosing, token == self.actionSessionToken else { return }
            self.viewModel.isExecutingAction = false

            switch outcome {
            case .failed(let message):
                // 失败保持当前层、当前目标和筛选词，方便用户更正
                self.viewModel.errorMessage = message
                self.viewModel.statusBanner = QuickSearchStatus(kind: .failed, message: message)
                self.updatePanelHeight(anchorTop: true)
                self.viewModel.focusToken += 1

            case .accepted(let title, let handsOffFocus), .succeeded(let title, let handsOffFocus):
                let kind: QuickSearchStatusKind
                let format: String
                if case .accepted = outcome {
                    kind = .accepted
                    format = NSLocalizedString("已受理：%@，正在后台处理", comment: "")
                } else {
                    kind = .succeeded
                    format = NSLocalizedString("已完成：%@", comment: "")
                }
                self.viewModel.statusBanner = QuickSearchStatus(
                    kind: kind,
                    message: String(format: format, title)
                )
                self.updatePanelHeight(anchorTop: true)
                if !self.viewModel.isPinned {
                    self.close(restoreFocus: !handsOffFocus)
                } else {
                    self.refreshCurrentActionLayerPreservingStatus()
                }

            case .awaitingConfirmation(let title):
                self.viewModel.statusBanner = QuickSearchStatus(
                    kind: .awaitingConfirmation,
                    message: String(format: NSLocalizedString("等待确认：%@", comment: ""), title)
                )
                self.updatePanelHeight(anchorTop: true)
                if !self.viewModel.isPinned {
                    self.close(restoreFocus: false)
                }
            }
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
        previewInteraction.didExplicitlySelectResult(
            inSearchLayer: viewModel.layer == .search,
            hasResults: !viewModel.items.isEmpty
        )
        refreshPreviewForCurrentSelection()
    }

    /// 供测试或键盘输入变更调用，驱动当前层查询。
    func updateQueryForTesting(_ rawQuery: String, immediate: Bool = false) {
        if dialogTarget == nil, viewModel.layer == .search, let filter = QuickSearchActionQuery.filterText(from: rawQuery) {
            enterFinderActions(initialFilter: filter)
            return
        }
        switch viewModel.layer {
        case .search:
            previewInteraction.didEditInput()
            if previewInteraction.isPreviewVisible {
                closePreview(restoreSearchFocus: false)
            }
            viewModel.query = rawQuery
            runSearch(for: rawQuery, immediate: immediate)
        case .actions:
            handleInputChange(rawQuery)
        case .options:
            handleInputChange(rawQuery)
        }
    }

    // MARK: - 轻量测试探针（无副作用）

    var panelForTesting: QuickSearchPanel { panel }
    var isLoadingHomeForTesting: Bool { viewModel.isLoadingHome }
    var currentLayerForTesting: QuickSearchLayer { viewModel.layer }
    var activeContextForTesting: QuickSearchActionContext { viewModel.activeContext }
    var statusForTesting: QuickSearchStatus? { viewModel.statusBanner }
    var filteredActionsForTesting: [QuickSearchAvailableAction] { viewModel.filteredActions }
    var filteredOptionsForTesting: [QuickSearchActionOption] { viewModel.filteredOptions }
    var selectedActionIdForTesting: String? { viewModel.selectedActionId }
    var selectedOptionIdForTesting: String? { viewModel.selectedOptionId }
    var selectedSearchItemIdForTesting: String? { viewModel.selectedId }
    var searchItemsForTesting: [QuickSearchResultItem] { viewModel.items }
    var searchQueryForTesting: String { viewModel.query }
    var actionQueryForTesting: String { viewModel.actionQuery }
    var isExecutingActionForTesting: Bool { viewModel.isExecutingAction }
    var isPreviewVisibleForTesting: Bool { previewInteraction.isPreviewVisible }
    var focusModeForTesting: QuickSearchFocusMode { previewInteraction.focusMode }
    var scrollRestoreTokenForTesting: Int { viewModel.scrollRestoreToken }
    var isDialogModeForTesting: Bool { viewModel.isDialogMode }

    func exitDialogModeForTesting() { exitDialogMode() }
    func selectSearchItemForTesting(_ id: String?) { viewModel.selectedId = id }
    func moveSelectionForTesting(delta: Int) { moveSelection(delta: delta) }
    func selectActionForTesting(_ id: String?) { viewModel.selectedActionId = id }
    func selectOptionForTesting(_ id: String?) { viewModel.selectedOptionId = id }
    func submitCurrentLayerForTesting(isCommand: Bool = false) { handleSubmit(isCommand: isCommand) }
    func triggerBackForTesting() { navigateBackOneLayer() }
    func triggerEscapeForTesting() { handleCancelKey() }
    @discardableResult
    func triggerSpaceKeyForTesting(hasMarkedText: Bool = false, modifiers: NSEvent.ModifierFlags = [], isRepeat: Bool = false) -> Bool {
        handleSpaceKey(hasMarkedTextOverride: hasMarkedText, modifiers: modifiers, isRepeat: isRepeat)
    }
    func simulateDragBeganForTesting(_ item: QuickSearchResultItem) { handleDragBegan(item) }
    func simulateDragEndedForTesting(operation: NSDragOperation, droppedOutside: Bool) {
        handleDragEnded(operation: operation, droppedOutside: droppedOutside)
    }
    func togglePinSelectedItemForTesting() { togglePinForCurrentSelection() }
    func togglePinnedItemForTesting(_ item: QuickSearchResultItem) { togglePinnedItem(item) }

    private func executePendingSubmitAction(_ action: PendingSubmitAction, on item: QuickSearchResultItem) {
        switch action {
        case .primarySubmit:
            performAction(on: item, openDirectly: dialogTarget == nil && item.opensDirectlyOnPrimarySubmit)
        case .secondarySubmit:
            performAction(on: item, openDirectly: dialogTarget != nil ? true : !item.opensDirectlyOnPrimarySubmit)
        case .reveal: performAction(on: item, openDirectly: false)
        case .open: performAction(on: item, openDirectly: true)
        case .copyPath: copyPath(item)
        case .openActions:
            if dialogTarget == nil { enterActions(for: item) }
        case .togglePinItem: togglePinnedItem(item)
        }
    }

    private func dispatchSearchSelectionAction(_ action: PendingSubmitAction) {
        let latestGen = currentQueryGeneration()
        if appliedQueryGeneration == latestGen {
            pendingSubmit = nil
            guard let item = viewModel.selectedItem else { return }
            executePendingSubmitAction(action, on: item)
            return
        }
        let targetGen = hasPendingDebouncedSearch()
            ? runSearch(for: viewModel.query, immediate: true)
            : latestGen
        pendingSubmit = (targetGen, action)
    }

    func submitCurrentSelection(openDirectly: Bool) {
        guard viewModel.layer == .search else {
            handleSubmit(isCommand: openDirectly)
            return
        }
        dispatchSearchSelectionAction(openDirectly ? .open : .reveal)
    }

    func copyCurrentSelectionPath() {
        guard viewModel.layer == .search else { return }
        dispatchSearchSelectionAction(.copyPath)
    }

    @discardableResult
    private func runSearch(for rawQuery: String, immediate: Bool, isIndexRefresh: Bool = false) -> UInt64 {
        if isDraggingResult {
            deferSearchDuringDrag(isIndexRefresh: isIndexRefresh)
            return currentQueryGeneration()
        }
        lastScheduledSearchWasIndexRefresh = isIndexRefresh
        generationLock.lock()
        latestQueryGeneration &+= 1
        let gen = latestQueryGeneration
        pendingSearchWork?.cancel()
        pendingSearchWork = nil
        generationLock.unlock()

        // 索引刷新仍在查同一个词，回车跟随新结果；改词等主动操作则取消待执行动作。
        pendingSubmit = isIndexRefresh ? pendingSubmit.map { (gen, $0.action) } : nil

        let favorites = cachedFavorites
        let pinnedPaths = cachedPinnedPaths
        let home = homePath
        let service = indexService
        let usageStore = config.quickSearchUsage
        let mode = QuickSearchEngine.mode(for: rawQuery)
        let isDialogMode = (self.dialogTarget != nil)

        if mode == .favorites {
            homeCache.refresh(favorites: favorites, pinned: pinnedPaths) { [weak self] page in
                let items = isDialogMode
                    ? page.items.filter { FileDialogNavigation.shouldIncludeSearchItem($0, mode: .favorites) }
                    : page.items
                self?.applySearch(mode: .favorites, items: items, hasConfigured: page.hasConfiguredFavorites,
                                  generation: gen, indexRevision: 0, isIndexRefresh: isIndexRefresh)
            }
            return gen
        }

        let work = DispatchWorkItem { [weak self] in
            if let controller = self {
                controller.generationLock.lock()
                if controller.latestQueryGeneration == gen {
                    controller.pendingSearchWork = nil
                }
                controller.generationLock.unlock()
                if controller.isQueryCancelled(gen) { return }
            } else {
                return
            }
            let isCancelled: () -> Bool = { [weak self] in
                self?.isQueryCancelled(gen) ?? true
            }
            var usedIndexRevision = service.currentCommittedRevision
            let standardApps = isDialogMode ? [] : service.standardApps
            let usage = mode == .path ? QuickSearchUsage() : usageStore.snapshot()
            guard !isCancelled() else { return }
            let result = QuickSearchEngine.search(
                query: rawQuery,
                home: home,
                favoriteDirectories: favorites,
                pinnedPaths: pinnedPaths,
                standardApps: standardApps,
                usage: usage,
                recallScope: mode == .files && !usage.entries.isEmpty ? service.recallScope : nil,
                isCancelled: isCancelled,
                indexSearch: { q, limit in
                    let (matches, rev) = service.searchWithRevision(query: q, limit: limit, isCancelled: isCancelled)
                    usedIndexRevision = rev
                    return matches
                },
                limit: 60
            )
            let filteredItems = isDialogMode
                ? result.items.filter { FileDialogNavigation.shouldIncludeSearchItem($0, mode: result.mode) }
                : result.items
            guard !isCancelled() else { return }
            DispatchQueue.main.async { [weak self] in
                self?.applySearch(mode: result.mode, items: filteredItems, hasConfigured: nil,
                                  generation: gen, indexRevision: usedIndexRevision, isIndexRefresh: isIndexRefresh)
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

    private func applySearch(mode: QuickSearchMode, items: [QuickSearchResultItem], hasConfigured: Bool?,
                             generation gen: UInt64, indexRevision: UInt64, isIndexRefresh: Bool) {
        guard !isClosing, !isQueryCancelled(gen),
              viewModel.layer == .search else { return }
        if isDraggingResult {
            deferSearchDuringDrag(isIndexRefresh: isIndexRefresh)
            return
        }
        if let hasConfigured, viewModel.hasConfiguredFavorites != hasConfigured {
            viewModel.hasConfiguredFavorites = hasConfigured
        }
        if viewModel.isLoadingHome { viewModel.isLoadingHome = false }
        if viewModel.mode != mode { viewModel.mode = mode }
        if viewModel.items != items { viewModel.items = items }
        if !items.contains(where: { $0.id == viewModel.selectedId }) {
            viewModel.selectedId = items.first?.id
        }
        previewInteraction.didApplyAutomaticSelection(hasResults: !items.isEmpty)
        reconcilePreviewWithSearchResults()
        appliedIndexRevision = indexRevision
        appliedQueryGeneration = gen
        if shouldRestoreScrollOnNextSearchApply {
            shouldRestoreScrollOnNextSearchApply = false
            viewModel.scrollRestoreToken += 1
        }
        if waitingToShow {
            presentIfWaiting()
        } else {
            updatePanelHeight(anchorTop: true)
        }

        if let pending = pendingSubmit, pending.generation == gen {
            pendingSubmit = nil
            if let item = viewModel.selectedItem {
                executePendingSubmitAction(pending.action, on: item)
            }
        }
    }

    private func handleTabCompletion() {
        guard viewModel.layer == .search else { return }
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
            previewInteraction.didEditInput()
            if previewInteraction.isPreviewVisible {
                closePreview(restoreSearchFocus: false)
            }
            runSearch(for: completed, immediate: true)
        }
    }

    // MARK: - 搜索结果动作

    private func revealInFinder(_ item: QuickSearchResultItem) {
        performAction(on: item, openDirectly: false)
    }

    private func openItem(_ item: QuickSearchResultItem) {
        performAction(on: item, openDirectly: true)
    }

    private func recordUsage(_ path: String) {
        searchQueue.async { [store = config.quickSearchUsage, homeCache] in
            store.record(path)
            DispatchQueue.main.async { homeCache.prewarm() }
        }
    }

    private func performAction(on item: QuickSearchResultItem, openDirectly: Bool) {
        if let interceptor = actionInterceptorForTesting {
            interceptor(item, openDirectly)
            return
        }
        if let dialogTarget {
            guard let resolved = FileDialogNavigation.target(
                forPath: item.path,
                in: dialogTarget.kind,
                directoryOnly: openDirectly
            ) else {
                viewModel.statusBanner = QuickSearchStatus(
                    kind: .failed,
                    message: NSLocalizedString("目标文件已不存在或已被移动", comment: "")
                )
                updatePanelHeight(anchorTop: true)
                return
            }
            recordUsage(resolved.url.path)
            didSelectDialogTarget = true
            self.dialogTarget = nil
            close(restoreFocus: false)
            dialogTarget.select(resolved)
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
                    } else {
                        self.recordUsage(item.path)
                    }
                }
            } else {
                NSWorkspace.shared.activateFileViewerSelecting([url])
                self.recordUsage(item.path)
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
            self.recordUsage(directory.path)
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
