import SwiftUI
import AppKit
import UniformTypeIdentifiers
import FinderRightKit

// MARK: - 视图模型

final class QuickSearchViewModel: ObservableObject {
    @Published var query: String = ""
    @Published var mode: QuickSearchMode = .favorites
    @Published var items: [QuickSearchResultItem] = []
    @Published var selectedId: String?
    @Published var errorMessage: String?
    @Published var isIndexEnabled: Bool
    @Published var includeHiddenDirectories: Bool
    @Published var isPinned: Bool
    @Published var indexState: FileSearchIndexService.State
    @Published var hasFullDiskAccess: Bool
    @Published var isInputFocused: Bool = true
    @Published var focusToken: Int = 0

    init(
        initialQuery: String = "",
        errorMessage: String? = nil,
        isPinned: Bool = false,
        indexService: FileSearchIndexService = .shared
    ) {
        self.query = initialQuery
        self.errorMessage = errorMessage
        self.isPinned = isPinned
        self.isIndexEnabled = indexService.isEnabled
        self.includeHiddenDirectories = indexService.includeHiddenDirectories
        self.indexState = indexService.state
        self.hasFullDiskAccess = indexService.hasFullDiskAccess
    }

    var showsFullDiskWarning: Bool {
        mode == .files && isIndexEnabled && !hasFullDiskAccess
    }

    var showsHiddenDirsHint: Bool {
        mode == .files && isIndexEnabled && !indexState.isBusy && !includeHiddenDirectories
    }

    var selectedItem: QuickSearchResultItem? {
        if let selectedId, let matched = items.first(where: { $0.id == selectedId }) {
            return matched
        }
        return items.first
    }

    func moveSelection(delta: Int) {
        guard !items.isEmpty else {
            selectedId = nil
            return
        }
        guard let current = selectedId,
              let idx = items.firstIndex(where: { $0.id == current }) else {
            selectedId = delta >= 0 ? items.first?.id : items.last?.id
            return
        }
        let next = max(0, min(items.count - 1, idx + delta))
        selectedId = items[next].id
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
            let ext = (item.name as NSString).pathExtension.lowercased()
            key = ext.isEmpty ? "__file_plain__" : ("ext:" + ext) as NSString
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
            let ext = (item.name as NSString).pathExtension
            if !ext.isEmpty, let type = UTType(filenameExtension: ext) {
                image = NSWorkspace.shared.icon(for: type)
            } else {
                image = NSWorkspace.shared.icon(forFile: item.path)
            }
        }
        image.size = NSSize(width: 22, height: 22)
        cache.setObject(image, forKey: key)
        return image
    }
}

// MARK: - 主视图（FinderRight 弹窗卡片风格）

struct QuickSearchView: View {
    @ObservedObject var viewModel: QuickSearchViewModel
    let onQueryChange: (String) -> Void
    let onRevealInFinder: (QuickSearchResultItem) -> Void
    let onOpen: (QuickSearchResultItem) -> Void
    let onCopyPath: (QuickSearchResultItem) -> Void
    let onTabComplete: () -> Void
    let onCancel: () -> Void
    let onEnableIndex: () -> Void
    let onEnableIncludeHiddenDirectories: () -> Void
    let onRebuildIndex: () -> Void
    let onTogglePin: () -> Void
    let onGrantFullDiskAccess: () -> Void

    @AppStorage(FRThemeID.storageKey) private var themeRaw = FRThemeID.midnight.rawValue
    @FRState private var lastClickId: String?
    @FRState private var lastClickTime: Date = .distantPast

    private var headerSymbol: String {
        switch viewModel.mode {
        case .path: return "arrow.right.circle"
        case .favorites, .files: return "magnifyingglass"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar
                .padding(.leading, QuickSearchController.headerLeadingPadding)
                .padding(.trailing, QuickSearchController.horizontalPadding)

            VStack(alignment: .leading, spacing: 0) {
                inputField
                    .padding(.top, 12)
                if let error = viewModel.errorMessage, !error.isEmpty {
                    errorBanner(error)
                        .padding(.top, 8)
                }
                resultsCard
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

    // MARK: - 顶栏（对齐 FRDialog）

    private var headerBar: some View {
        HStack(spacing: 10) {
            FRIconChip(systemName: headerSymbol, size: QuickSearchController.headerHeight)

            Text("快速搜索")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(FRTheme.text)
                .lineLimit(1)

            modeBadge

            Spacer(minLength: 8)

            HStack(spacing: 4) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 14, height: 14)
                Text("FinderRight")
                    .font(.system(size: 11))
                    .foregroundStyle(FRTheme.mute)
            }
            .accessibilityElement(children: .combine)

            FRHeaderIconButton(
                systemName: viewModel.isPinned ? "pin.fill" : "pin",
                isOn: viewModel.isPinned,
                helpKey: viewModel.isPinned ? "已固定：打开或失焦后保持打开" : "未固定：打开或失焦后自动关闭",
                accessibilityLabelKey: "固定快速搜索窗口",
                action: onTogglePin
            )
        }
        .frame(height: QuickSearchController.headerHeight)
    }

    @ViewBuilder
    private var modeBadge: some View {
        switch viewModel.mode {
        case .favorites:
            FRChip(text: Text(SharedConfig.shared.favoriteDirectories.isEmpty ? "快捷目录" : "常用目录"), kind: .neutral)
        case .path:
            FRChip(text: Text("路径直达"), kind: .accent)
        case .files:
            if !viewModel.items.isEmpty {
                FRChip(text: Text(verbatim: "\(viewModel.items.count)"), kind: .accent)
            }
        }
    }

    // MARK: - 输入框（对齐 FRTextFieldContainer）

    private var inputField: some View {
        FRTextFieldContainer(
            symbol: headerSymbol,
            isFocused: viewModel.isInputFocused,
            height: QuickSearchController.inputHeight
        ) {
            QuickSearchTextField(
                text: Binding(
                    get: { viewModel.query },
                    set: { newValue in
                        guard viewModel.query != newValue else { return }
                        viewModel.query = newValue
                        viewModel.errorMessage = nil
                        onQueryChange(newValue)
                    }
                ),
                placeholder: NSLocalizedString("输入文件名或路径（/、~/）…", comment: ""),
                focusToken: viewModel.focusToken,
                onFocusChanged: { focused in
                    viewModel.isInputFocused = focused
                },
                onMoveUp: { viewModel.moveSelection(delta: -1) },
                onMoveDown: { viewModel.moveSelection(delta: 1) },
                onSubmit: { isCommand in
                    guard let item = viewModel.selectedItem else { return }
                    if isCommand {
                        onOpen(item)
                    } else {
                        onRevealInFinder(item)
                    }
                },
                onTab: onTabComplete,
                onCancel: onCancel
            )
            .frame(maxWidth: .infinity, minHeight: 22, maxHeight: 22)

            if viewModel.indexState.isBusy {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.75)
                    .help(Text("正在建索引…"))
            }

            if !viewModel.query.isEmpty {
                Button {
                    viewModel.query = ""
                    viewModel.errorMessage = nil
                    onQueryChange("")
                    viewModel.focusToken += 1
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundColor(FRTheme.mute)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
                .help(Text("清空搜索框"))
                .accessibilityLabel(Text("清空搜索框"))
            }
        }
    }

    private func errorBanner(_ text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11.5))
            Text(verbatim: text)
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .foregroundColor(FRTheme.danger)
        .frame(height: QuickSearchController.errorBannerHeight)
    }

    // MARK: - 卡片式结果区（对齐 FRCard + CutQueueView）

    private var resultsCard: some View {
        FRCard {
            if !viewModel.items.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(viewModel.items.enumerated()), id: \.element.id) { idx, item in
                                QuickSearchResultRow(
                                    item: item,
                                    query: viewModel.mode == .files ? viewModel.query : "",
                                    isSelected: viewModel.selectedItem?.id == item.id
                                ) {
                                    handleRowClick(item)
                                }
                                .id(item.id)
                                .contextMenu {
                                    Button("在访达中显示") { onRevealInFinder(item) }
                                    Button("打开") { onOpen(item) }
                                    Button("复制路径") { onCopyPath(item) }
                                }

                                if idx < viewModel.items.count - 1 {
                                    FRDivider()
                                }
                            }
                        }
                    }
                    .frame(height: QuickSearchController.resultsListHeight(itemCount: viewModel.items.count))
                    .onChange(of: viewModel.selectedId) { newId in
                        if let newId {
                            withAnimation(.easeOut(duration: 0.08)) {
                                proxy.scrollTo(newId)
                            }
                        }
                    }
                }
            } else {
                emptyStateView
                    .frame(height: viewModel.showsHiddenDirsHint ? QuickSearchController.emptyBodyWithHintHeight : QuickSearchController.emptyBodyHeight)
                    .frame(maxWidth: .infinity)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func handleRowClick(_ item: QuickSearchResultItem) {
        let now = Date()
        if lastClickId == item.id && now.timeIntervalSince(lastClickTime) < 0.35 {
            lastClickId = nil
            lastClickTime = .distantPast
            onOpen(item)
        } else {
            lastClickId = item.id
            lastClickTime = now
            viewModel.selectedId = item.id
        }
    }

    @ViewBuilder
    private var emptyStateView: some View {
        if viewModel.mode == .files && !viewModel.isIndexEnabled {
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
        } else if viewModel.mode == .files && viewModel.indexState.isBusy {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("正在建索引…")
                    .font(.system(size: 12.5))
                    .foregroundColor(FRTheme.mute)
            }
        } else {
            VStack(spacing: 6) {
                Image(systemName: viewModel.mode == .path ? "folder.badge.questionmark" : "magnifyingglass")
                    .font(.system(size: 20))
                    .foregroundColor(FRTheme.mute.opacity(0.75))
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
            HStack(spacing: 6) {
                Text(viewModel.indexState.statusText)
                    .font(.system(size: 11.5))
                    .foregroundColor(FRTheme.mute)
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
                    .accessibilityLabel(Text("重新索引"))
                }
                if viewModel.mode == .path {
                    Text("Tab 补全")
                        .font(.system(size: 11))
                        .foregroundColor(FRTheme.mute.opacity(0.8))
                        .lineLimit(1)
                } else if !viewModel.items.isEmpty {
                    Text("⌘C 复制路径")
                        .font(.system(size: 11))
                        .foregroundColor(FRTheme.mute.opacity(0.8))
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            Button("打开") {
                if let item = viewModel.selectedItem { onOpen(item) }
            }
            .buttonStyle(.frSecondary)
            .disabled(viewModel.selectedItem == nil)

            Button("在访达中显示") {
                if let item = viewModel.selectedItem { onRevealInFinder(item) }
            }
            .buttonStyle(.frPrimary)
            .disabled(viewModel.selectedItem == nil)
        }
        .frame(height: QuickSearchController.footerHeight)
    }
}

// MARK: - 单行结果视图

private struct QuickSearchResultRow: View {
    let item: QuickSearchResultItem
    let query: String
    let isSelected: Bool
    let onTap: () -> Void

    @FRState private var isHovering = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: QuickSearchIconCache.icon(for: item))
                .resizable()
                .interpolation(.high)
                .frame(width: 22, height: 22)

            VStack(alignment: .leading, spacing: 1) {
                Text(highlightedName)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(verbatim: item.displayParentPath)
                    .font(.system(size: 11))
                    .foregroundColor(FRTheme.mute)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 6)

            if item.kind == .exactPath {
                FRChip(text: Text("路径直达"), kind: .ok)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: QuickSearchController.rowHeight)
        .background(rowBackground)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .onTapGesture(perform: onTap)
    }

    @ViewBuilder
    private var rowBackground: some View {
        if isSelected {
            Rectangle().fill(FRTheme.selectionFill(for: colorScheme))
        } else if isHovering {
            FRTheme.hover
        } else {
            Color.clear
        }
    }

    private var highlightedName: AttributedString {
        var attr = AttributedString(item.name)
        attr.foregroundColor = FRTheme.text
        let ranges = QuickSearchEngine.highlightRanges(in: item.name, forQuery: query)
        for range in ranges {
            if let lower = AttributedString.Index(range.lowerBound, within: attr),
               let upper = AttributedString.Index(range.upperBound, within: attr) {
                attr[lower..<upper].foregroundColor = FRTheme.accentText
                attr[lower..<upper].font = .system(size: 13, weight: .bold)
            }
        }
        return attr
    }
}

// MARK: - 原生输入框（正确处理中文 IME 组合态）

private final class QuickSearchNSTextField: NSTextField {
    var onFocusChange: ((Bool) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            onFocusChange?(true)
            if let editor = currentEditor() {
                editor.selectedRange = NSRange(location: stringValue.utf16.count, length: 0)
            }
        }
        return ok
    }
}

private struct QuickSearchTextField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let focusToken: Int
    let onFocusChanged: (Bool) -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onSubmit: (Bool) -> Void
    let onTab: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = QuickSearchNSTextField()
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13.5, weight: .regular)
        field.placeholderString = placeholder
        field.lineBreakMode = .byTruncatingHead
        field.cell?.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.stringValue = text
        field.onFocusChange = onFocusChanged
        field.delegate = context.coordinator
        context.coordinator.textField = field
        DispatchQueue.main.async {
            field.window?.makeFirstResponder(field)
        }
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        if let customField = nsView as? QuickSearchNSTextField {
            customField.onFocusChange = onFocusChanged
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
            guard !isProgrammaticUpdate, let field = obj.object as? NSTextField else { return }
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            // 输入法正在拼写选词时，方向键 / 回车 / Esc / Tab 一律交给输入法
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
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCancel()
                return true
            default:
                return false
            }
        }
    }
}
