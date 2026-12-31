import SwiftUI
import AppKit
import UniformTypeIdentifiers
import FinderRightKit

// MARK: - 三层导航与状态模型

enum QuickSearchLayer: Equatable {
    case search
    case actions
    case options(actionId: String)
}

enum QuickSearchActionEntry: Equatable {
    case finderPrefix
    case resultItem(QuickSearchResultItem)
}

enum QuickSearchStatusKind: Equatable {
    case info
    case resolving
    case running
    case accepted
    case succeeded
    case awaitingConfirmation
    case failed
}

struct QuickSearchStatus: Equatable {
    let kind: QuickSearchStatusKind
    let message: String
}

struct QuickSearchDialogContext: Equatable {
    let kind: FileDialogNavigation.Kind
    let appName: String
}

// MARK: - 视图模型

final class QuickSearchViewModel: ObservableObject {
    @Published var layer: QuickSearchLayer = .search
    @Published var dialogContext: QuickSearchDialogContext? = nil
    @Published var query: String = ""
    @Published var mode: QuickSearchMode = .favorites
    @Published var items: [QuickSearchResultItem] = []
    @Published var selectedId: String?
    @Published var errorMessage: String?
    @Published var hasConfiguredFavorites: Bool = false
    @Published var isLoadingHome = false

    var emptySearchHeight: CGFloat {
        if isLoadingHome {
            return QuickSearchController.resultsListHeight(itemCount: QuickSearchController.maxVisibleRows)
        }
        return showsHiddenDirsHint ? QuickSearchController.emptyBodyWithHintHeight : QuickSearchController.emptyBodyHeight
    }

    @Published var isIndexEnabled: Bool
    @Published var includeHiddenDirectories: Bool
    @Published var isIndexScopeEmpty: Bool
    @Published var isPinned: Bool
    @Published var indexState: FileSearchIndexService.State
    @Published var hasFullDiskAccess: Bool
    @Published var isInputFocused: Bool = true
    @Published var focusToken: Int = 0
    @Published var scrollRestoreToken: Int = 0

    // 动作层与选项层状态
    @Published var actionEntry: QuickSearchActionEntry?
    @Published var activeContext: QuickSearchActionContext = .none
    @Published var actionQuery: String = ""
    @Published var filteredActions: [QuickSearchAvailableAction] = []
    @Published var selectedActionId: String?
    @Published var activeOptionAction: QuickSearchAvailableAction?
    @Published var optionQuery: String = ""
    @Published var filteredOptions: [QuickSearchActionOption] = []
    @Published var selectedOptionId: String?
    @Published var isLoadingActions: Bool = false
    @Published var isExecutingAction: Bool = false
    @Published var statusBanner: QuickSearchStatus?

    let homePath: String

    init(
        initialQuery: String = "",
        errorMessage: String? = nil,
        isPinned: Bool = false,
        homePath: String = IPCBridge.realUserHomeDirectory.path,
        indexService: FileSearchIndexService = .shared
    ) {
        self.query = initialQuery
        self.errorMessage = errorMessage
        self.isPinned = isPinned
        self.homePath = homePath
        self.isIndexEnabled = indexService.isEnabled
        self.includeHiddenDirectories = indexService.includeHiddenDirectories
        self.isIndexScopeEmpty = indexService.isScopeEmpty
        self.indexState = indexService.state
        self.hasFullDiskAccess = indexService.hasFullDiskAccess
        if let errorMessage, !errorMessage.isEmpty {
            self.statusBanner = QuickSearchStatus(kind: .failed, message: errorMessage)
        }
    }

    var isDialogMode: Bool {
        dialogContext != nil
    }

    var showsTargetBanner: Bool {
        layer != .search || dialogContext != nil
    }

    var dialogCanSelectFileDirectly: Bool {
        guard dialogContext?.kind == .open, let item = selectedItem else { return false }
        return !(item.isDirectory && !item.isPackage)
    }

    var showsFullDiskWarning: Bool {
        layer == .search && mode == .files && isIndexEnabled && !hasFullDiskAccess
    }

    var showsHiddenDirsHint: Bool {
        layer == .search && mode == .files && isIndexEnabled && !isIndexScopeEmpty && !indexState.isBusy && !includeHiddenDirectories
    }

    var activeInputText: String {
        switch layer {
        case .search: return query
        case .actions: return actionQuery
        case .options: return optionQuery
        }
    }

    var activeRowCount: Int {
        switch layer {
        case .search: return items.count
        case .actions: return filteredActions.count
        case .options: return filteredOptions.count
        }
    }

    var visibleStatusBanner: QuickSearchStatus? {
        if let statusBanner, !statusBanner.message.isEmpty {
            return statusBanner
        }
        if let errorMessage, !errorMessage.isEmpty {
            return QuickSearchStatus(kind: .failed, message: errorMessage)
        }
        return nil
    }

    var selectedItem: QuickSearchResultItem? {
        if let selectedId, let matched = items.first(where: { $0.id == selectedId }) {
            return matched
        }
        return items.first
    }

    var primaryActionIsOpen: Bool {
        selectedItem?.opensDirectlyOnPrimarySubmit == true
    }

    var selectedAction: QuickSearchAvailableAction? {
        if let selectedActionId, let matched = filteredActions.first(where: { $0.id == selectedActionId }) {
            return matched
        }
        return filteredActions.first
    }

    var selectedOption: QuickSearchActionOption? {
        if let selectedOptionId, let matched = filteredOptions.first(where: { $0.id == selectedOptionId }) {
            return matched
        }
        return filteredOptions.first
    }

    var targetChipText: String {
        switch activeContext.summary {
        case .resolving:
            return NSLocalizedString("动作 · 读取中…", comment: "")
        case .none:
            return NSLocalizedString("动作 · 无文件目标", comment: "")
        case .directory(let name, _):
            return String(format: NSLocalizedString("动作 · %@", comment: ""), name)
        case .single(let name, _):
            return String(format: NSLocalizedString("动作 · %@", comment: ""), name)
        case .multiple(let count, _):
            return String(format: NSLocalizedString("动作 · %d 项", comment: ""), count)
        }
    }

    var targetDetailText: String {
        switch activeContext.summary {
        case .resolving:
            return NSLocalizedString("正在读取当前访达目标…", comment: "")
        case .none:
            return NSLocalizedString("未获取到选中文件或访达目录，仅显示全局动作", comment: "")
        case .directory(_, let path):
            return String(format: NSLocalizedString("当前目录：%@", comment: ""), abbreviatedPath(path))
        case .single(_, let path):
            if activeContext.items.first?.isPresent == false {
                return String(format: NSLocalizedString("目标已不存在：%@", comment: ""), abbreviatedPath(path))
            }
            return abbreviatedPath(path)
        case .multiple(let count, let names):
            return String(format: NSLocalizedString("共 %d 项：%@", comment: ""), count, names)
        }
    }

    var targetFullPathValue: String {
        switch activeContext.summary {
        case .resolving:
            return NSLocalizedString("正在读取目标", comment: "")
        case .none:
            return NSLocalizedString("无文件目标", comment: "")
        case .directory(_, let path):
            return path
        case .single(_, let path):
            return path
        case .multiple(let count, let names):
            return String(format: NSLocalizedString("共 %d 项：%@", comment: ""), count, names)
        }
    }

    var optionBreadcrumbText: String? {
        guard case .options = layer, let action = activeOptionAction else { return nil }
        let title = NSLocalizedString(action.definition.titleKey, comment: "")
        let prompt = action.definition.optionPromptKey.map { NSLocalizedString($0, comment: "") }
            ?? NSLocalizedString("选择选项", comment: "")
        return "\(title) › \(prompt)"
    }

    func abbreviatedPath(_ path: String) -> String {
        PathFormatter.abbreviatingHome(path, home: homePath)
    }

    func moveSelection(delta: Int) {
        switch layer {
        case .search:
            selectedId = movedSelectionId(ids: items.map(\.id), current: selectedId, delta: delta)
        case .actions:
            selectedActionId = movedSelectionId(ids: filteredActions.map(\.id), current: selectedActionId, delta: delta)
        case .options:
            selectedOptionId = movedSelectionId(ids: filteredOptions.map(\.id), current: selectedOptionId, delta: delta)
        }
    }

    private func movedSelectionId(ids: [String], current: String?, delta: Int) -> String? {
        guard !ids.isEmpty else { return nil }
        guard let current, let idx = ids.firstIndex(of: current) else {
            return delta >= 0 ? ids.first : ids.last
        }
        let next = max(0, min(ids.count - 1, idx + delta))
        return ids[next]
    }
}

// MARK: - 图标缓存

private enum QuickSearchIconCache {
    private static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 400
        return c
    }()

    static func icon(for item: QuickSearchResultItem) -> NSImage {
        let key: NSString
        if item.isDirectory && !item.isPackage {
            key = "__dir__"
        } else if item.isPackage {
            key = item.path as NSString
        } else {
            key = "__file_plain__"
        }

        if let cached = cache.object(forKey: key) {
            return cached
        }

        let image: NSImage
        if item.isDirectory && !item.isPackage {
            image = NSWorkspace.shared.icon(for: .folder)
        } else if item.isPackage {
            image = NSWorkspace.shared.icon(forFile: item.path)
        } else {
            image = NSWorkspace.shared.icon(for: .data)
        }
        image.size = NSSize(width: 22, height: 22)
        cache.setObject(image, forKey: key)
        return image
    }
}

// MARK: - 主视图（FinderRight 弹窗卡片风格）

struct QuickSearchView: View {
    @ObservedObject var viewModel: QuickSearchViewModel
    let onInputChange: (String) -> Void
    let onBeginInputEditing: () -> Void
    let onSubmit: (Bool) -> Void
    let onMoveSelection: (Int) -> Void
    let onSelectResultByMouse: (QuickSearchResultItem) -> Void
    let onQuickLookItem: (QuickSearchResultItem) -> Void
    let onDragBegan: (QuickSearchResultItem) -> Void
    let onDragEnded: (NSDragOperation, Bool) -> Void
    let onRevealInFinder: (QuickSearchResultItem) -> Void
    let onOpen: (QuickSearchResultItem) -> Void
    let onCopyPath: (QuickSearchResultItem) -> Void
    let onTogglePinItem: (QuickSearchResultItem) -> Void
    let onRemoveRecent: (QuickSearchResultItem) -> Void
    let onOpenActionsForItem: (QuickSearchResultItem) -> Void
    let onOpenActionsForCurrentSelection: () -> Void
    let onActivateAction: (QuickSearchAvailableAction) -> Void
    let onActivateOption: (QuickSearchActionOption) -> Void
    let onNavigateBack: () -> Void
    let onTabComplete: () -> Void
    let onCancel: () -> Void
    let onEnableIndex: () -> Void
    let onEnableIncludeHiddenDirectories: () -> Void
    let onRebuildIndex: () -> Void
    let onTogglePin: () -> Void
    let onExitDialogMode: () -> Void
    let onGrantFullDiskAccess: () -> Void

    @AppStorage(FRThemeID.storageKey) private var themeRaw = FRThemeID.midnight.rawValue

    private var headerSymbol: String {
        switch viewModel.layer {
        case .search:
            switch viewModel.mode {
            case .path: return "arrow.right.circle"
            case .favorites, .files: return "magnifyingglass"
            }
        case .actions:
            return "bolt.circle"
        case .options:
            return viewModel.activeOptionAction?.definition.symbol ?? "slider.horizontal.3"
        }
    }

    private var inputPlaceholder: String {
        switch viewModel.layer {
        case .search:
            if let dialog = viewModel.dialogContext {
                return dialog.kind == .open
                    ? NSLocalizedString("搜索文件或输入路径（/、~/）以在打开窗口定位…", comment: "")
                    : NSLocalizedString("搜索目录、文件或输入路径（/、~/）以切换保存目录…", comment: "")
            }
            return NSLocalizedString("输入文件名、路径（/、~/）或 > 执行动作…", comment: "")
        case .actions:
            return NSLocalizedString("筛选动作（中英文均可）…", comment: "")
        case .options:
            if let promptKey = viewModel.activeOptionAction?.definition.optionPromptKey {
                return String(format: NSLocalizedString("筛选%@…", comment: ""), NSLocalizedString(promptKey, comment: ""))
            }
            return NSLocalizedString("筛选选项…", comment: "")
        }
    }

    private var inputAccessibilityLabel: String {
        switch viewModel.layer {
        case .search:
            return NSLocalizedString("快速搜索输入框", comment: "")
        case .actions:
            return NSLocalizedString("动作筛选输入框", comment: "")
        case .options:
            return NSLocalizedString("选项筛选输入框", comment: "")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar
                .padding(.leading, QuickSearchController.headerLeadingPadding)
                .padding(.trailing, QuickSearchController.horizontalPadding)

            VStack(alignment: .leading, spacing: 0) {
                if viewModel.layer != .search {
                    targetSummaryBar
                        .padding(.top, 8)
                } else if let dialog = viewModel.dialogContext {
                    dialogTargetBar(dialog)
                        .padding(.top, 8)
                }
                inputField
                    .padding(.top, 12)
                if let status = viewModel.visibleStatusBanner {
                    statusBannerView(status)
                        .padding(.top, 8)
                }
                contentCard
                    .padding(.top, 10)
                if viewModel.showsFullDiskWarning {
                    fullDiskAccessBanner
                        .padding(.top, 8)
                }
                footerBar
                    .padding(.top, 14)
            }
            .padding(.horizontal, QuickSearchController.horizontalPadding)
        }
        .padding(.top, QuickSearchController.topPadding)
        .padding(.bottom, QuickSearchController.bottomPadding)
        .frame(width: QuickSearchController.panelWidth, alignment: .leading)
        .foregroundColor(FRTheme.text)
        .frWindowBackground()
        .ignoresSafeArea()
        .id(themeRaw)
    }

    // MARK: - 顶栏

    private var headerBar: some View {
        HStack(spacing: 10) {
            FRIconChip(systemName: headerSymbol, size: QuickSearchController.headerHeight)
                .accessibilityHidden(true)

            Text("快速搜索")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(FRTheme.text)
                .lineLimit(1)

            modeBadge

            Spacer(minLength: 8)

            FRBrandBadge()
                .accessibilityHidden(true)

            if !viewModel.isDialogMode {
                FRHeaderIconButton(
                    systemName: viewModel.isPinned ? "pin.fill" : "pin",
                    isOn: viewModel.isPinned,
                    helpKey: viewModel.isPinned ? "已固定：打开或失焦后保持打开" : "未固定：打开或失焦后自动关闭",
                    accessibilityLabelKey: "固定快速搜索窗口",
                    action: onTogglePin
                )
                .accessibilityIdentifier("quickSearch.pin")
                .accessibilityValue(Text(viewModel.isPinned ? "已固定" : "未固定"))
            }
        }
        .frame(height: QuickSearchController.headerHeight)
    }

    @ViewBuilder
    private var modeBadge: some View {
        switch viewModel.layer {
        case .search:
            switch viewModel.mode {
            case .favorites:
                if viewModel.items.contains(where: { $0.isPinned || $0.kind == .recent }) {
                    FRChip(text: Text("常用"), kind: .accent)
                        .accessibilityIdentifier("quickSearch.target")
                } else {
                    FRChip(text: Text(viewModel.hasConfiguredFavorites ? "常用目录" : "快捷目录"), kind: .neutral)
                        .accessibilityIdentifier("quickSearch.target")
                }
            case .path:
                FRChip(text: Text("路径直达"), kind: .accent)
                    .accessibilityIdentifier("quickSearch.target")
            case .files:
                if !viewModel.items.isEmpty {
                    FRChip(text: Text(verbatim: "\(viewModel.items.count)"), kind: .accent)
                        .accessibilityIdentifier("quickSearch.target")
                        .accessibilityLabel(Text("搜索结果数量"))
                }
            }
        case .actions, .options:
            FRChip(text: Text(verbatim: viewModel.targetChipText), kind: viewModel.activeContext.hasItems || viewModel.activeContext.container != nil ? .accent : .neutral)
                .accessibilityHidden(true)
        }
    }

    // MARK: - 动作层 / 选项层目标与层级指示条

    private var targetSummaryBar: some View {
        HStack(spacing: 8) {
            Button(action: onNavigateBack) {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10.5, weight: .semibold))
                        .accessibilityHidden(true)
                    Text("返回")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundColor(FRTheme.accentText)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(FRTheme.selection))
            }
            .buttonStyle(.plain)
            .help(Text("返回上一层（Esc）"))
            .accessibilityIdentifier("quickSearch.back")
            .accessibilityLabel(Text("返回上一层"))

            if let breadcrumb = viewModel.optionBreadcrumbText {
                Text(verbatim: breadcrumb)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(FRTheme.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .accessibilityIdentifier("quickSearch.breadcrumb")
                    .accessibilityLabel(Text("当前步骤"))
                    .accessibilityValue(Text(verbatim: breadcrumb))

                Text(verbatim: "·")
                    .font(.system(size: 11.5))
                    .foregroundColor(FRTheme.mute)
                    .accessibilityHidden(true)
            }

            Text(verbatim: viewModel.targetDetailText)
                .font(.system(size: 11.5))
                .foregroundColor(FRTheme.mute)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(viewModel.targetFullPathValue)
                .accessibilityIdentifier("quickSearch.target")
                .accessibilityLabel(Text(verbatim: viewModel.targetChipText))
                .accessibilityValue(Text(verbatim: viewModel.targetFullPathValue))

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(height: QuickSearchController.targetBannerHeight)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(FRTheme.field))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(FRTheme.fieldBorder, lineWidth: 1)
        )
    }

    private func dialogTargetBar(_ dialog: QuickSearchDialogContext) -> some View {
        let formatKey = dialog.kind == .open
            ? NSLocalizedString("定位到 %@ · 打开窗口", comment: "")
            : NSLocalizedString("定位到 %@ · 保存窗口", comment: "")
        let label = String(format: formatKey, dialog.appName)
        return HStack(spacing: 8) {
            Image(systemName: dialog.kind == .open ? "folder.badge.magnifyingglass" : "folder")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(FRTheme.accentText)
                .accessibilityHidden(true)

            Text(verbatim: label)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(FRTheme.text)
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityIdentifier("quickSearch.dialogTarget")

            Spacer(minLength: 4)

            Button("切回常规搜索", action: onExitDialogMode)
                .buttonStyle(.frLink)
                .font(.system(size: 11.5))
                .help(Text("解除对话框定位，恢复常规快速搜索"))
                .accessibilityIdentifier("quickSearch.exitDialogMode")
        }
        .padding(.horizontal, 10)
        .frame(height: QuickSearchController.targetBannerHeight)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(FRTheme.field))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(FRTheme.fieldBorder, lineWidth: 1)
        )
    }

    // MARK: - 输入框

    private var inputField: some View {
        FRTextFieldContainer(
            symbol: viewModel.layer == .search ? headerSymbol : nil,
            isFocused: viewModel.isInputFocused,
            height: QuickSearchController.inputHeight
        ) {
            if viewModel.layer == .actions {
                Text(verbatim: viewModel.actionEntry == .finderPrefix ? ">" : "⌘K")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundColor(FRTheme.accentText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(FRTheme.selection))
                    .accessibilityHidden(true)
            } else if case .options = viewModel.layer {
                Image(systemName: headerSymbol)
                    .font(.system(size: 12))
                    .foregroundColor(FRTheme.accentText)
                    .accessibilityHidden(true)
            }

            QuickSearchTextField(
                text: Binding(
                    get: { viewModel.activeInputText },
                    set: { newValue in
                        guard viewModel.activeInputText != newValue else { return }
                        onInputChange(newValue)
                    }
                ),
                placeholder: inputPlaceholder,
                accessibilityLabel: inputAccessibilityLabel,
                focusToken: viewModel.focusToken,
                canBackOnEmptyDelete: viewModel.layer != .search,
                onFocusChanged: { focused in
                    viewModel.isInputFocused = focused
                },
                onBeginEditing: onBeginInputEditing,
                onMoveUp: { onMoveSelection(-1) },
                onMoveDown: { onMoveSelection(1) },
                onSubmit: onSubmit,
                onTab: onTabComplete,
                onBack: onNavigateBack,
                onCancel: onCancel
            )
            .frame(maxWidth: .infinity, minHeight: 22, maxHeight: 22)

            if !viewModel.activeInputText.isEmpty {
                Button {
                    onInputChange("")
                    viewModel.focusToken += 1
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundColor(FRTheme.mute)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
                .help(Text("清空输入"))
                .accessibilityIdentifier("quickSearch.clearInput")
                .accessibilityLabel(Text("清空输入"))
            }
        }
    }

    // MARK: - 状态反馈条（对用户与 AX 均显式可读）

    private func statusBannerView(_ status: QuickSearchStatus) -> some View {
        let isWorking = status.kind == .resolving || status.kind == .running || status.kind == .accepted
        return HStack(spacing: 6) {
            if isWorking {
                FRWorkingText(Text(verbatim: status.message), color: statusColor(for: status.kind))
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else {
                Image(systemName: statusIcon(for: status.kind))
                    .font(.system(size: 11.5))
                    .accessibilityHidden(true)
                Text(verbatim: status.message)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
        }
        .foregroundColor(statusColor(for: status.kind))
        .frame(height: QuickSearchController.statusBannerHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("quickSearch.status")
        .accessibilityLabel(Text("执行状态"))
        .accessibilityValue(Text(verbatim: status.message))
    }

    private func statusIcon(for kind: QuickSearchStatusKind) -> String {
        switch kind {
        case .failed: return "exclamationmark.triangle.fill"
        case .awaitingConfirmation: return "exclamationmark.circle.fill"
        case .accepted, .running, .resolving: return "clock.fill"
        case .succeeded: return "checkmark.circle.fill"
        case .info: return "info.circle.fill"
        }
    }

    private func statusColor(for kind: QuickSearchStatusKind) -> Color {
        switch kind {
        case .failed: return FRTheme.danger
        case .awaitingConfirmation: return FRTheme.warnText
        case .accepted, .running, .resolving: return FRTheme.accentText
        case .succeeded: return FRTheme.okText
        case .info: return FRTheme.mute
        }
    }

    // MARK: - 卡片式主体（三层共用）

    private var contentCard: some View {
        FRCard {
            switch viewModel.layer {
            case .search:
                searchResultsList
            case .actions:
                actionsList
            case .options:
                optionsList
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @ViewBuilder
    private var searchResultsList: some View {
        let activeSelectedId = viewModel.selectedItem?.id
        let highlightTerms = viewModel.mode == .files ? QuickSearchEngine.highlightTerms(forQuery: viewModel.query) : []
        if !viewModel.items.isEmpty {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(viewModel.items.enumerated()), id: \.element.id) { idx, item in
                            QuickSearchResultRow(
                                item: item,
                                dialogKind: viewModel.dialogContext?.kind,
                                highlightTerms: highlightTerms,
                                isSelected: activeSelectedId == item.id,
                                onSingleClick: { onSelectResultByMouse($0) },
                                onQuickLook: { onQuickLookItem($0) },
                                onOpenActions: { onOpenActionsForItem($0) },
                                onRevealInFinder: { onRevealInFinder($0) },
                                onOpen: { onOpen($0) },
                                onCopyPath: { onCopyPath($0) },
                                onTogglePinItem: { onTogglePinItem($0) },
                                onRemoveRecent: onRemoveRecent,
                                onDragBegan: { onDragBegan($0) },
                                onDragEnded: { op, outside in onDragEnded(op, outside) },
                                onActivate: { onRevealInFinder(item) }
                            )
                            .id(item.id)

                            if idx < viewModel.items.count - 1 {
                                FRDivider()
                            }
                        }
                    }
                }
                .accessibilityIdentifier("quickSearch.list")
                .frame(height: QuickSearchController.resultsListHeight(itemCount: viewModel.items.count))
                .onChange(of: viewModel.selectedId) { newId in
                    if let newId {
                        withAnimation(.easeOut(duration: 0.08)) {
                            proxy.scrollTo(newId)
                        }
                    }
                }
                .onChange(of: viewModel.scrollRestoreToken) { _ in
                    if let id = viewModel.selectedItem?.id {
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
            }
        } else {
            emptyStateView
                .frame(height: viewModel.emptySearchHeight)
                .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private var actionsList: some View {
        let activeSelectedId = viewModel.selectedAction?.id
        if viewModel.activeContext.isResolving || (viewModel.isLoadingActions && viewModel.filteredActions.isEmpty) {
            FRWorkingText(Text("正在读取可用动作…"))
                .font(.system(size: 12.5, weight: .medium))
                .frame(height: QuickSearchController.emptyBodyHeight)
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("quickSearch.list")
        } else if !viewModel.filteredActions.isEmpty {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(viewModel.filteredActions.enumerated()), id: \.element.id) { idx, action in
                            QuickSearchActionRow(
                                action: action,
                                subtitleText: formattedSubtitle(for: action),
                                isSelected: activeSelectedId == action.id,
                                isDisabled: viewModel.isExecutingAction,
                                onSelect: { viewModel.selectedActionId = action.id },
                                onActivate: { onActivateAction(action) }
                            )
                            .id(action.id)

                            if idx < viewModel.filteredActions.count - 1 {
                                FRDivider()
                            }
                        }
                    }
                }
                .accessibilityIdentifier("quickSearch.list")
                .frame(height: QuickSearchController.resultsListHeight(itemCount: viewModel.filteredActions.count))
                .onChange(of: viewModel.selectedActionId) { newId in
                    if let newId {
                        withAnimation(.easeOut(duration: 0.08)) {
                            proxy.scrollTo(newId)
                        }
                    }
                }
                .onChange(of: viewModel.scrollRestoreToken) { _ in
                    if let id = viewModel.selectedAction?.id {
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
            }
        } else {
            VStack(spacing: 6) {
                Image(systemName: "bolt.slash")
                    .font(.system(size: 20))
                    .foregroundColor(FRTheme.mute.opacity(0.75))
                    .accessibilityHidden(true)
                Text(viewModel.actionQuery.isEmpty ? "当前目标没有可用动作" : "未找到匹配的动作")
                    .font(.system(size: 12.5))
                    .foregroundColor(FRTheme.mute)
            }
            .frame(height: QuickSearchController.emptyBodyHeight)
            .frame(maxWidth: .infinity)
            .accessibilityIdentifier("quickSearch.list")
        }
    }

    @ViewBuilder
    private var optionsList: some View {
        let activeSelectedId = viewModel.selectedOption?.id
        if !viewModel.filteredOptions.isEmpty {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(viewModel.filteredOptions.enumerated()), id: \.element.id) { idx, option in
                            QuickSearchOptionRow(
                                option: option,
                                displaySubtitle: option.subtitle.map { viewModel.abbreviatedPath($0) },
                                isSelected: activeSelectedId == option.id,
                                isBusy: viewModel.isExecutingAction,
                                onSelect: { viewModel.selectedOptionId = option.id },
                                onActivate: { onActivateOption(option) }
                            )
                            .id(option.id)

                            if idx < viewModel.filteredOptions.count - 1 {
                                FRDivider()
                            }
                        }
                    }
                }
                .accessibilityIdentifier("quickSearch.list")
                .frame(height: QuickSearchController.resultsListHeight(itemCount: viewModel.filteredOptions.count))
                .onChange(of: viewModel.selectedOptionId) { newId in
                    if let newId {
                        withAnimation(.easeOut(duration: 0.08)) {
                            proxy.scrollTo(newId)
                        }
                    }
                }
            }
        } else {
            VStack(spacing: 6) {
                Image(systemName: "tray")
                    .font(.system(size: 20))
                    .foregroundColor(FRTheme.mute.opacity(0.75))
                    .accessibilityHidden(true)
                Text(viewModel.optionQuery.isEmpty ? "没有可用选项" : "未找到匹配的选项")
                    .font(.system(size: 12.5))
                    .foregroundColor(FRTheme.mute)
            }
            .frame(height: QuickSearchController.emptyBodyHeight)
            .frame(maxWidth: .infinity)
            .accessibilityIdentifier("quickSearch.list")
        }
    }

    private func formattedSubtitle(for action: QuickSearchAvailableAction) -> String? {
        guard let subtitle = action.subtitle else { return nil }
        switch subtitle {
        case .directory(let path):
            let display = viewModel.abbreviatedPath(path)
            if action.id == QuickSearchActionID.newFile {
                return String(format: NSLocalizedString("在此目录新建：%@", comment: ""), display)
            }
            return String(format: NSLocalizedString("目录：%@", comment: ""), display)
        case .itemCount(let count):
            if action.id == QuickSearchActionID.cutQueue {
                return String(format: NSLocalizedString("队列中有 %d 项", comment: ""), count)
            }
            if count == 1, let only = viewModel.activeContext.items.first, only.isFolder {
                return String(format: NSLocalizedString("操作目录：%@", comment: ""), only.name)
            }
            return String(format: NSLocalizedString("共 %d 项", comment: ""), count)
        case .verbatim(let text):
            return text
        }
    }

    @ViewBuilder
    private var emptyStateView: some View {
        if viewModel.isLoadingHome {
            ProgressView().controlSize(.small)
        } else if viewModel.mode == .files && !viewModel.isIndexEnabled {
            VStack(spacing: 8) {
                Text("已停用实时索引，仅支持路径直达；可在设置中开启或点击下方开启")
                    .font(.system(size: 12))
                    .foregroundColor(FRTheme.mute)
                    .multilineTextAlignment(.center)
                Button("开启实时索引", action: onEnableIndex)
                    .buttonStyle(.frSecondary)
                    .controlSize(.small)
            }
            .padding(.horizontal, 16)
        } else if viewModel.mode == .files && viewModel.isIndexScopeEmpty {
            VStack(spacing: 6) {
                Image(systemName: "folder.badge.minus")
                    .font(.system(size: 20))
                    .foregroundColor(FRTheme.mute.opacity(0.75))
                    .accessibilityHidden(true)
                Text("已清空索引范围，可在设置中添加目录")
                    .font(.system(size: 12.5))
                    .foregroundColor(FRTheme.mute)
            }
            .padding(.horizontal, 16)
        } else if viewModel.mode == .files && viewModel.indexState.isBusy {
            FRWorkingText(Text("正在建索引…"))
                .font(.system(size: 12.5, weight: .medium))
        } else {
            VStack(spacing: 6) {
                Image(systemName: viewModel.mode == .path ? "folder.badge.questionmark" : "magnifyingglass")
                    .font(.system(size: 20))
                    .foregroundColor(FRTheme.mute.opacity(0.75))
                    .accessibilityHidden(true)
                Text(viewModel.mode == .path ? "未找到这个路径" : "未找到匹配文件")
                    .font(.system(size: 12.5))
                    .foregroundColor(FRTheme.mute)
                if viewModel.showsHiddenDirsHint {
                    HStack(spacing: 4) {
                        Text("未索引以 . 开头的隐藏目录")
                            .font(.system(size: 11))
                            .foregroundColor(FRTheme.mute.opacity(0.85))
                        Button("包含隐藏目录内容", action: onEnableIncludeHiddenDirectories)
                            .buttonStyle(.frLink)
                    }
                    .padding(.top, 2)
                }
            }
        }
    }

    // MARK: - 权限提示条与标准按钮底栏

    private var fullDiskAccessBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.shield")
                .font(.system(size: 11.5))
                .foregroundColor(FRTheme.warnText)
                .accessibilityHidden(true)
            Text("尚未授予「完全磁盘访问」权限，部分目录（如桌面、文稿、下载）可能无法搜到")
                .font(.system(size: 11.5))
                .foregroundColor(FRTheme.warnText)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Button("授权权限", action: onGrantFullDiskAccess)
                .buttonStyle(.frLink)
        }
        .padding(.horizontal, 12)
        .frame(height: QuickSearchController.fdaBannerHeight)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(FRTheme.warnBackground))
    }

    private var footerBar: some View {
        HStack(spacing: 8) {
            if viewModel.layer == .search {
                searchFooterLeft
                Spacer(minLength: 8)
                if viewModel.isDialogMode {
                    if viewModel.dialogCanSelectFileDirectly {
                        Button("所在目录 ⌘↩") {
                            onSubmit(true)
                        }
                        .buttonStyle(.frSecondary)
                        .disabled(viewModel.selectedItem == nil)
                        .accessibilityIdentifier("quickSearch.secondaryButton")

                        Button("定位并选中") {
                            onSubmit(false)
                        }
                        .buttonStyle(.frPrimary)
                        .disabled(viewModel.selectedItem == nil)
                        .accessibilityIdentifier("quickSearch.primaryButton")
                    } else {
                        Button("跳转此目录") {
                            onSubmit(false)
                        }
                        .buttonStyle(.frPrimary)
                        .disabled(viewModel.selectedItem == nil)
                        .accessibilityIdentifier("quickSearch.primaryButton")
                    }
                } else {
                    Button("动作 ⌘K", action: onOpenActionsForCurrentSelection)
                        .buttonStyle(.frSecondary)
                        .disabled(viewModel.selectedItem == nil)
                        .accessibilityIdentifier("quickSearch.actionsButton")
                        .accessibilityLabel(Text("对选中项执行动作"))

                    Button(viewModel.primaryActionIsOpen ? "在访达中显示" : "打开") {
                        onSubmit(true)
                    }
                    .buttonStyle(.frSecondary)
                    .disabled(viewModel.selectedItem == nil)
                    .accessibilityIdentifier("quickSearch.secondaryButton")

                    Button(viewModel.primaryActionIsOpen ? "打开" : "在访达中显示") {
                        onSubmit(false)
                    }
                    .buttonStyle(.frPrimary)
                    .disabled(viewModel.selectedItem == nil)
                    .accessibilityIdentifier("quickSearch.primaryButton")
                }
            } else {
                Text(viewModel.layer == .actions ? "↑↓ 选择 · ↩ 执行 · Esc 返回" : "↑↓ 选择 · ↩ 确认执行 · Esc 返回")
                    .font(.system(size: 11))
                    .foregroundColor(FRTheme.mute)
                    .lineLimit(1)

                Spacer(minLength: 8)

                Button("返回", action: onNavigateBack)
                    .buttonStyle(.frSecondary)
                    .accessibilityIdentifier("quickSearch.secondaryButton")

                Button(primaryActionButtonTitle) {
                    onSubmit(false)
                }
                .buttonStyle(.frPrimary)
                .disabled(isPrimaryActionDisabled)
                .accessibilityIdentifier("quickSearch.primaryButton")
            }
        }
        .frame(height: QuickSearchController.footerHeight)
    }

    private var searchFooterLeft: some View {
        HStack(spacing: 6) {
            FRWorkingText(
                Text(verbatim: viewModel.indexState.statusText),
                active: viewModel.indexState.isBusy,
                color: viewModel.indexState.isWatchFailed ? FRTheme.warnText : nil
            )
            .font(.system(size: 11.5))
            .lineLimit(1)
            if viewModel.isIndexEnabled {
                Button(action: onRebuildIndex) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(FRTheme.mute)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
                .disabled(viewModel.indexState.isBusy)
                .help(Text("重新索引"))
                .accessibilityIdentifier("quickSearch.rebuildIndex")
                .accessibilityLabel(Text("重新索引"))
            }
            if viewModel.mode == .path {
                Text("Tab 补全")
                    .font(.system(size: 11))
                    .foregroundColor(FRTheme.mute.opacity(0.8))
                    .lineLimit(1)
            } else if !viewModel.items.isEmpty {
                Text("空格预览 · 可拖出")
                    .font(.system(size: 11))
                    .foregroundColor(FRTheme.mute.opacity(0.8))
                    .lineLimit(1)
            }
        }
    }

    private var primaryActionButtonTitle: LocalizedStringKey {
        switch viewModel.layer {
        case .actions:
            return viewModel.selectedAction?.hasOptions == true ? "下一步" : "执行"
        case .options:
            return "执行"
        case .search:
            return "在访达中显示"
        }
    }

    private var isPrimaryActionDisabled: Bool {
        guard !viewModel.isExecutingAction, !viewModel.activeContext.isResolving else { return true }
        switch viewModel.layer {
        case .search:
            return viewModel.selectedItem == nil
        case .actions:
            return viewModel.selectedAction == nil
        case .options:
            guard let option = viewModel.selectedOption else { return true }
            return !option.isEnabled
        }
    }
}

// MARK: - 搜索结果行

private struct QuickSearchResultRow: View {
    let item: QuickSearchResultItem
    let dialogKind: FileDialogNavigation.Kind?
    let highlightTerms: [String]
    let isSelected: Bool
    let onSingleClick: (QuickSearchResultItem) -> Void
    let onQuickLook: (QuickSearchResultItem) -> Void
    let onOpenActions: (QuickSearchResultItem) -> Void
    let onRevealInFinder: (QuickSearchResultItem) -> Void
    let onOpen: (QuickSearchResultItem) -> Void
    let onCopyPath: (QuickSearchResultItem) -> Void
    let onTogglePinItem: (QuickSearchResultItem) -> Void
    let onRemoveRecent: (QuickSearchResultItem) -> Void
    let onDragBegan: (QuickSearchResultItem) -> Void
    let onDragEnded: (NSDragOperation, Bool) -> Void
    let onActivate: () -> Void

    @FRState private var isHovering = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: QuickSearchIconCache.icon(for: item))
                .resizable()
                .interpolation(.high)
                .frame(width: 22, height: 22)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                if let localized = item.localizedDisplayName, !localized.isEmpty {
                    HStack(spacing: 5) {
                        Text(highlighted(localized, size: 13, baseWeight: .medium, baseColor: FRTheme.text))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text(highlighted(item.name, size: 11.5, baseWeight: .regular, baseColor: FRTheme.mute))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                } else {
                    Text(highlighted(item.name, size: 13, baseWeight: .medium, baseColor: FRTheme.text))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Text(verbatim: item.displayParentPath)
                    .font(.system(size: 11))
                    .foregroundColor(FRTheme.mute)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 6)

            if item.isPinned {
                Image(systemName: "pin.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(FRTheme.accentText.opacity(0.9))
                    .rotationEffect(.degrees(45))
                    .help(Text("已置顶"))
                    .accessibilityHidden(true)
            } else if item.kind == .recent {
                Image(systemName: "clock")
                    .font(.system(size: 11))
                    .foregroundColor(FRTheme.mute)
                    .help(Text("最近使用"))
                    .accessibilityHidden(true)
            }

            if item.kind == .exactPath {
                FRChip(text: Text("路径直达"), kind: .ok)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: QuickSearchController.rowHeight)
        .background(quickSearchRowBackground(isSelected: isSelected, isHovering: isHovering, colorScheme: colorScheme))
        .contentShape(Rectangle())
        .overlay {
            QuickSearchResultDragOverlay(
                item: item,
                dialogKind: dialogKind,
                onSingleClick: onSingleClick,
                onQuickLook: onQuickLook,
                onOpenActions: onOpenActions,
                onRevealInFinder: onRevealInFinder,
                onOpen: onOpen,
                onCopyPath: onCopyPath,
                onTogglePinItem: onTogglePinItem,
                onRemoveRecent: onRemoveRecent,
                onHoverChanged: { isHovering = $0 },
                onDragBegan: onDragBegan,
                onDragEnded: onDragEnded
            )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("quickSearch.result.\(QuickSearchActionCatalog.stableHash(item.path))")
        .accessibilityLabel(Text(verbatim: item.localizedDisplayName ?? item.name))
        .accessibilityValue(Text(verbatim: item.displayParentPath))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
        .accessibilityAction { onActivate() }
    }

    private func highlighted(_ text: String, size: CGFloat, baseWeight: Font.Weight, baseColor: Color) -> AttributedString {
        var attr = AttributedString(text)
        attr.font = .system(size: size, weight: baseWeight)
        attr.foregroundColor = baseColor
        let ranges = QuickSearchEngine.highlightRanges(in: text, terms: highlightTerms)
        for range in ranges {
            if let lower = AttributedString.Index(range.lowerBound, within: attr),
               let upper = AttributedString.Index(range.upperBound, within: attr) {
                attr[lower..<upper].foregroundColor = FRTheme.accentText
                attr[lower..<upper].font = .system(size: size, weight: .bold)
            }
        }
        return attr
    }
}

// MARK: - 一级动作行

private struct QuickSearchActionRow: View {
    let action: QuickSearchAvailableAction
    let subtitleText: String?
    let isSelected: Bool
    let isDisabled: Bool
    let onSelect: () -> Void
    let onActivate: () -> Void

    @FRState private var isHovering = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let localizedTitle = NSLocalizedString(action.definition.titleKey, comment: "")
        HStack(spacing: 10) {
            Image(systemName: action.definition.symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(isSelected ? FRTheme.accentText : FRTheme.text)
                .frame(width: 22, height: 22)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: localizedTitle)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(FRTheme.text)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if let subtitleText, !subtitleText.isEmpty {
                    Text(verbatim: subtitleText)
                        .font(.system(size: 11))
                        .foregroundColor(FRTheme.mute)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 6)

            if action.hasOptions {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(FRTheme.mute)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: QuickSearchController.rowHeight)
        .background(quickSearchRowBackground(isSelected: isSelected, isHovering: isHovering, colorScheme: colorScheme))
        .opacity(isDisabled ? 0.55 : 1)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .onTapGesture {
            onSelect()
            onActivate()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("quickSearch.action.\(action.id)")
        .accessibilityLabel(Text(verbatim: localizedTitle))
        .accessibilityValue(Text(verbatim: subtitleText ?? (action.hasOptions ? NSLocalizedString("含二级选项", comment: "") : "")))
        .accessibilityHint(Text(action.hasOptions ? "按回车进入下一级选项" : "按回车执行该动作"))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
        .accessibilityAction {
            if !isDisabled { onActivate() }
        }
    }
}

// MARK: - 二级选项行

private struct QuickSearchOptionRow: View {
    let option: QuickSearchActionOption
    let displaySubtitle: String?
    let isSelected: Bool
    let isBusy: Bool
    let onSelect: () -> Void
    let onActivate: () -> Void

    @FRState private var isHovering = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let titleText = option.titleIsLocalizationKey
            ? NSLocalizedString(option.title, comment: "")
            : option.title
        let disabledReason = option.disabledReasonKey.map { NSLocalizedString($0, comment: "") }
        let effectivelyEnabled = option.isEnabled && !isBusy

        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: titleText)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(option.isEnabled ? FRTheme.text : FRTheme.mute)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if let displaySubtitle, !displaySubtitle.isEmpty {
                    Text(verbatim: displaySubtitle)
                        .font(.system(size: 11))
                        .foregroundColor(FRTheme.mute)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 6)

            if let disabledReason {
                FRChip(text: Text(verbatim: disabledReason), kind: .warn)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: QuickSearchController.rowHeight)
        .background(quickSearchRowBackground(isSelected: isSelected, isHovering: isHovering && option.isEnabled, colorScheme: colorScheme))
        .opacity(option.isEnabled ? 1 : 0.65)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .onTapGesture {
            onSelect()
            if effectivelyEnabled { onActivate() }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("quickSearch.option.\(option.id)")
        .accessibilityLabel(Text(verbatim: titleText))
        .accessibilityValue(Text(verbatim: disabledReason ?? displaySubtitle ?? ""))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
        .disabled(!effectivelyEnabled)
        .accessibilityAction {
            if effectivelyEnabled { onActivate() }
        }
    }
}

@ViewBuilder
private func quickSearchRowBackground(isSelected: Bool, isHovering: Bool, colorScheme: ColorScheme) -> some View {
    if isSelected {
        Rectangle().fill(FRTheme.selectionFill(for: colorScheme))
    } else if isHovering {
        FRTheme.hover
    } else {
        Color.clear
    }
}

// MARK: - 原生输入框（正确处理中文 IME 组合态）

private final class QuickSearchNSTextField: NSTextField {
    var onFocusChange: ((Bool) -> Void)?
    var onBeginEditing: (() -> Void)?

    var isComposing: Bool {
        (currentEditor() as? NSTextView)?.hasMarkedText() == true
    }

    override func mouseDown(with event: NSEvent) {
        onBeginEditing?()
        super.mouseDown(with: event)
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            onFocusChange?(true)
            if !isComposing, let editor = currentEditor() {
                editor.selectedRange = NSRange(location: stringValue.utf16.count, length: 0)
            }
        }
        return ok
    }
}

private struct QuickSearchTextField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let accessibilityLabel: String
    let focusToken: Int
    let canBackOnEmptyDelete: Bool
    let onFocusChanged: (Bool) -> Void
    let onBeginEditing: () -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onSubmit: (Bool) -> Void
    let onTab: () -> Void
    let onBack: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> QuickSearchNSTextField {
        let field = QuickSearchNSTextField()
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13.5, weight: .regular)
        field.placeholderString = placeholder
        field.setAccessibilityIdentifier("quickSearch.input")
        field.setAccessibilityLabel(accessibilityLabel)
        field.lineBreakMode = .byTruncatingHead
        field.cell?.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.stringValue = text
        field.onFocusChange = onFocusChanged
        field.onBeginEditing = onBeginEditing
        field.delegate = context.coordinator
        context.coordinator.textField = field
        DispatchQueue.main.async {
            guard !field.isComposing else { return }
            field.window?.makeFirstResponder(field)
        }
        return field
    }

    func updateNSView(_ nsView: QuickSearchNSTextField, context: Context) {
        context.coordinator.parent = self
        nsView.onFocusChange = onFocusChanged
        nsView.onBeginEditing = onBeginEditing
        // 拼音尚未上屏时，编辑器比搜索词多一段临时文本。刷新结果不能回写旧值或移动光标。
        guard !nsView.isComposing else {
            context.coordinator.lastFocusToken = focusToken
            return
        }
        if nsView.placeholderString != placeholder {
            nsView.placeholderString = placeholder
        }
        if nsView.accessibilityLabel() != accessibilityLabel {
            nsView.setAccessibilityLabel(accessibilityLabel)
        }
        if nsView.stringValue != text {
            context.coordinator.isProgrammaticUpdate = true
            nsView.stringValue = text
            context.coordinator.isProgrammaticUpdate = false
            if let editor = nsView.currentEditor() {
                editor.selectedRange = NSRange(location: text.utf16.count, length: 0)
            }
        }
        if context.coordinator.lastFocusToken != focusToken {
            context.coordinator.lastFocusToken = focusToken
            DispatchQueue.main.async {
                guard !nsView.isComposing else { return }
                nsView.window?.makeFirstResponder(nsView)
                if let editor = nsView.currentEditor() {
                    editor.selectedRange = NSRange(location: nsView.stringValue.utf16.count, length: 0)
                }
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: QuickSearchTextField
        weak var textField: NSTextField?
        var isProgrammaticUpdate = false
        var lastFocusToken = 0

        init(parent: QuickSearchTextField) {
            self.parent = parent
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            parent.onFocusChanged(true)
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            parent.onFocusChanged(false)
        }

        func controlTextDidChange(_ obj: Notification) {
            guard !isProgrammaticUpdate, let field = obj.object as? QuickSearchNSTextField,
                  !field.isComposing else { return }
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            // 输入法正在拼写选词时，方向键 / 回车 / Esc / Tab / 退格一律交给输入法
            guard !textView.hasMarkedText() else { return false }

            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)):
                parent.onMoveUp()
                return true
            case #selector(NSResponder.moveDown(_:)):
                parent.onMoveDown()
                return true
            case #selector(NSResponder.insertNewline(_:)):
                let isCommand = NSApp.currentEvent?.modifierFlags.contains(.command) == true
                parent.onSubmit(isCommand)
                return true
            case #selector(NSResponder.insertTab(_:)):
                parent.onTab()
                return true
            case #selector(NSResponder.deleteBackward(_:)):
                parent.onBeginEditing()
                if parent.canBackOnEmptyDelete && textView.string.isEmpty {
                    parent.onBack()
                    return true
                }
                return false
            case #selector(NSResponder.deleteForward(_:)),
                 #selector(NSResponder.moveLeft(_:)),
                 #selector(NSResponder.moveRight(_:)),
                 #selector(NSResponder.moveWordLeft(_:)),
                 #selector(NSResponder.moveWordRight(_:)),
                 #selector(NSResponder.moveToBeginningOfLine(_:)),
                 #selector(NSResponder.moveToEndOfLine(_:)):
                parent.onBeginEditing()
                return false
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCancel()
                return true
            default:
                return false
            }
        }
    }
}
