import SwiftUI
import AppKit
import FinderRightKit

enum SettingsLayout: String {
    case classic, modern

    static let key = "settingsLayout"
    static var current: Self {
        Self(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .classic
    }

    var contentMaxWidth: CGFloat {
        self == .classic ? 680 : 668
    }
}

// MARK: - SettingsView

/// 设置窗口当前显示的标签页。由 finderright://settings/<页名> 链接与键盘导航共用（例如右键「管理常用目录…」）
final class SettingsNavigation: ObservableObject {
    static let shared = SettingsNavigation()
    @Published var selectedTab: SettingsView.SettingsTab = .general
    /// 快捷键录制器激活时暂停设置窗口自身键盘导航，避免抢占按键
    var isRecordingShortcut = false

    @discardableResult
    func handleKeyboardCommand(_ command: SettingsKeyboardCommand) -> Bool {
        let layout = SettingsLayout.current
        let tabs = SettingsView.SettingsTab.sidebarGroups(for: layout).flatMap(\.tabs)
        let currentIndex = tabs.firstIndex(of: layout == .classic ? selectedTab : selectedTab.parent) ?? 0
        guard let targetIndex = SettingsKeyboardNavigation.targetIndex(
            for: command,
            currentIndex: currentIndex,
            tabCount: tabs.count
        ) else {
            return false
        }
        let targetTab = tabs[targetIndex]
        if selectedTab != targetTab {
            selectedTab = targetTab
        }
        return true
    }
}

/// 设置窗口：左侧侧边栏导航 + 右侧卡片式内容。窗口为无标题栏样式，侧边栏延伸到红绿灯下方。
struct SettingsView: View {
    enum SettingsTab: String, CaseIterable {
        case general = "通用"
        case features = "右键菜单"
        case extras = "扩展功能"
        case newFile = "文件模板"
        case favorites = "常用目录"
        case shortcuts = "快捷键"
        case tools = "终端"
        case editors = "编辑器"
        case developer = "开发者工具"
        case history = "操作历史"
        case permissions = "权限与扩展"
        case about = "关于"

        /// 侧边栏分组顺序（同时作为键盘切页的唯一顺序来源）
        struct SidebarGroup: Identifiable {
            let id: String
            let titleKey: LocalizedStringKey
            let tabs: [SettingsTab]
        }

        static func sidebarGroups(for layout: SettingsLayout) -> [SidebarGroup] {
            let classic = layout == .classic
            return [
                SidebarGroup(id: "core", titleKey: "基础", tabs: classic ? [.general, .features, .extras, .shortcuts] : [.general, .features, .extras]),
                SidebarGroup(id: "custom", titleKey: "定制", tabs: classic ? [.newFile, .favorites, .tools, .editors, .developer] : [.tools, .shortcuts, .developer]),
                SidebarGroup(id: "system", titleKey: "系统", tabs: [.history, .permissions, .about]),
            ]
        }

        var icon: String {
            switch self {
            case .general: return "gearshape"
            case .features: return "list.bullet.rectangle"
            case .extras: return "square.grid.2x2"
            case .favorites: return "folder"
            case .shortcuts: return "keyboard"
            case .newFile: return "doc.badge.plus"
            case .tools: return "terminal"
            case .editors: return "curlybraces"
            case .developer: return "hammer"
            case .history: return "clock.arrow.circlepath"
            case .permissions: return "checkmark.shield"
            case .about: return "info.circle"
            }
        }

        var parent: Self {
            switch self {
            case .newFile, .favorites: return .features
            case .editors: return .tools
            default: return self
            }
        }

        var sidebarTitle: String {
            self == .tools ? "打开方式" : rawValue
        }

        var sections: [Self] {
            switch parent {
            case .features: return [.features, .newFile, .favorites]
            case .tools: return [.tools, .editors]
            default: return []
            }
        }

        /// finderright://settings/<urlName> 中使用的页名
        var urlName: String {
            switch self {
            case .general: return "general"
            case .features: return "features"
            case .extras: return "extras"
            case .favorites: return "favorites"
            case .shortcuts: return "shortcuts"
            case .newFile: return "newfile"
            case .tools: return "tools"
            case .editors: return "editors"
            case .developer: return "developer"
            case .history: return "history"
            case .permissions: return "permissions"
            case .about: return "about"
            }
        }
    }

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(SettingsLayout.key) private var layout = SettingsLayout.classic
    @ObservedObject private var navigation = SettingsNavigation.shared
    @ObservedObject private var presentation = SettingsPresentation.shared
    @ObservedObject private var changelogBadge = ChangelogBadgeStore.shared
    @AppStorage(FRThemeID.storageKey) private var themeRaw = FRThemeID.midnight.rawValue
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FRState private var hasLoadedFullLayout = !SettingsPresentation.shared.isCompact
    @FRState private var showingChangelog = false
    @FRState private var pendingChangelogAfterExpand = false

    @FRState private var iconStyle = SharedConfig.shared.menuIconStyle

    private var menuIconStyle: Binding<MenuIconStyle> {
        Binding(get: { iconStyle }, set: {
            iconStyle = $0
            SharedConfig.shared.menuIconStyle = $0
        })
    }

    var body: some View {
        let showCompact = presentation.isCompact
        let showFull = !presentation.isCompact
        let lockFullSize = presentation.isTransitioning || presentation.isCompact
        let compactAnimation: Animation? = reduceMotion ? nil : (showCompact ? .easeOut(duration: 0.22).delay(0.06) : .easeOut(duration: 0.12))
        let fullAnimation: Animation? = reduceMotion ? nil : (showFull ? .easeOut(duration: 0.22).delay(0.06) : .easeOut(duration: 0.13))

        Color.clear
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topTrailing) {
                ZStack(alignment: .topTrailing) {
                    CompactSettingsView(
                        menuIconStyle: menuIconStyle,
                        isActive: presentation.isCompact && !presentation.isTransitioning,
                        hasUnreadChangelog: changelogBadge.hasUnreadChangelog,
                        onOpenPermissions: {
                            navigation.selectedTab = .permissions
                            presentation.showFullSettings()
                        },
                        onOpenChangelog: openChangelog
                    )
                    .frame(width: SettingsWindowLayout.compactSize.width,
                           height: SettingsWindowLayout.compactSize.height)
                    .scaleEffect(showCompact ? 1 : 0.98, anchor: .topTrailing)
                    .opacity(showCompact ? 1 : 0)
                    .allowsHitTesting(showCompact && !presentation.isTransitioning)
                    .disabled(!showCompact && !presentation.isTransitioning)
                    .accessibilityHidden(!showCompact)
                    .animation(compactAnimation, value: showCompact)

                    if hasLoadedFullLayout {
                        fullLayout
                            .frame(width: lockFullSize ? presentation.fullSize.width : nil,
                                   height: lockFullSize ? presentation.fullSize.height : nil)
                            .frame(maxWidth: lockFullSize ? nil : .infinity,
                                   maxHeight: lockFullSize ? nil : .infinity)
                            .scaleEffect(showFull ? 1 : 0.96, anchor: .topTrailing)
                            .opacity(showFull ? 1 : 0)
                            .allowsHitTesting(showFull && !presentation.isTransitioning)
                            .disabled(!showFull && !presentation.isTransitioning)
                            .accessibilityHidden(!showFull)
                            .animation(fullAnimation, value: showFull)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .clipped()
            }
            .overlay(alignment: .topTrailing) {
                SettingsModeButton(isCompact: presentation.isCompact,
                                   isTransitioning: presentation.isTransitioning,
                                   reduceMotion: reduceMotion) {
                    presentation.toggle(reduceMotion: reduceMotion)
                }
                .padding(.top, 8)
                .padding(.trailing, 12)
            }
            .onAppear {
                if !hasLoadedFullLayout {
                    DispatchQueue.main.async {
                        hasLoadedFullLayout = true
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                iconStyle = SharedConfig.shared.menuIconStyle
            }
            .onChange(of: presentation.isCompact) { compact in
                if !compact {
                    hasLoadedFullLayout = true
                }
            }
            .onChange(of: presentation.isTransitioning) { transitioning in
                if !transitioning, pendingChangelogAfterExpand {
                    pendingChangelogAfterExpand = false
                    if !presentation.isCompact {
                        showingChangelog = true
                    }
                }
            }
            .sheet(isPresented: $showingChangelog) {
                ChangelogSheet(isPresented: $showingChangelog)
                    .environment(\.frSimple, layout == .modern)
            }
            // 主题色变化时整棵视图重建，让所有动态颜色按新主题重新取值
            .id(themeRaw)
            .frWindowBackground()
            .ignoresSafeArea()
    }

    private func openChangelog() {
        changelogBadge.markChangelogRead()
        guard presentation.isCompact else {
            showingChangelog = true
            return
        }
        presentation.showFullSettings()
        if presentation.isTransitioning {
            pendingChangelogAfterExpand = true
        } else {
            showingChangelog = true
        }
    }

    private var fullLayout: some View {
        HStack(spacing: 0) {
            SettingsSidebar(
                layout: layout,
                selection: $navigation.selectedTab,
                hasUnreadChangelog: changelogBadge.hasUnreadChangelog,
                onOpenChangelog: openChangelog
            )

            Rectangle()
                .fill(FRTheme.border)
                .frame(width: 1)

            page
                .padding(.top, layout == .classic ? 28 : (navigation.selectedTab.sections.isEmpty ? 26 : 40))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    if layout == .modern && colorScheme == .light && FRThemeID.current == .midnight { Color.white }
                    else { FRWindowBackground() }
                }
        }
        .environment(\.frSimple, layout == .modern)
    }

    @ViewBuilder
    private var page: some View {
        let tab = navigation.selectedTab
        let isEmbedded = layout == .modern && !tab.sections.isEmpty
        VStack(alignment: .leading, spacing: isEmbedded ? 14 : 24) {
            if isEmbedded && tab != .features {
                SettingsSectionHeader(selection: $navigation.selectedTab) { EmptyView() }
                    .padding(.horizontal, 28)
                    .frame(maxWidth: layout.contentMaxWidth, alignment: .leading)
                    .frame(maxWidth: .infinity)
            }
            tabContent
                .environment(\.frPageLayout, FRPageLayout(isEmbedded: isEmbedded, maxWidth: layout.contentMaxWidth))
        }
    }

    @ViewBuilder private var tabContent: some View {
        switch navigation.selectedTab {
        case .general: GeneralTab(layout: $layout)
        case .features: ContextMenuTab(layout: layout, iconStyle: menuIconStyle, selection: $navigation.selectedTab)
        case .extras: FeaturesTab()
        case .favorites: FavoritesTab()
        case .shortcuts: ShortcutsTab()
        case .newFile: NewFileTab()
        case .tools: ToolsTab()
        case .editors: EditorsTab()
        case .developer: DeveloperToolsTab()
        case .history: OperationHistoryView()
        case .permissions: PermissionsTab()
        case .about: AboutTab()
        }
    }
}

struct SettingsSectionHeader<Actions: View>: View {
    @Binding var selection: SettingsView.SettingsTab
    @ViewBuilder let actions: Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(LocalizedStringKey(selection.parent.sidebarTitle))
                    .font(.system(size: 20, weight: .bold))
                    .foregroundColor(FRTheme.text)
                Spacer()
                actions
            }
            HStack(spacing: 20) {
                ForEach(selection.sections, id: \.self) { tab in
                    let selected = selection == tab
                    Button { selection = tab } label: {
                        Text(LocalizedStringKey(tab == .features ? "菜单项" : tab.rawValue))
                            .font(.system(size: 13, weight: selected ? .semibold : .regular))
                            .foregroundColor(selected ? FRTheme.text : FRTheme.mute)
                            .padding(.bottom, 8)
                            .contentShape(Rectangle())
                            .overlay(alignment: .bottom) {
                                if selected { Rectangle().fill(FRTheme.accent).frame(height: 2) }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(alignment: .bottom) { FRDivider() }
        }
    }
}

// MARK: - 侧边栏

private struct SettingsSidebar: View {
    let layout: SettingsLayout
    @Binding var selection: SettingsView.SettingsTab
    let hasUnreadChangelog: Bool
    let onOpenChangelog: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("compactSidebar") private var classicCompact = false
    @AppStorage("modernCompactSidebar") private var modernCompact = true

    private var isCompactSidebar: Bool {
        get { layout == .classic ? classicCompact : modernCompact }
        nonmutating set {
            if layout == .classic { classicCompact = newValue } else { modernCompact = newValue }
        }
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func sidebarTab(_ tab: SettingsView.SettingsTab) -> SettingsView.SettingsTab {
        layout == .modern && trimmedQuery.isEmpty ? tab.parent : tab
    }

    @FRState private var query = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var groups: [SettingsView.SettingsTab.SidebarGroup] {
        let term = trimmedQuery
        let groups = SettingsView.SettingsTab.sidebarGroups(for: layout)
        guard layout == .modern, !term.isEmpty else { return groups }
        return groups.compactMap { group in
            let tabs = group.tabs.flatMap { tab in
                [tab] + tab.sections.filter { $0 != tab }
            }.filter { tab in
                [tab.sidebarTitle, tab.rawValue].contains {
                    NSLocalizedString($0, comment: "").localizedStandardContains(term)
                }
            }
            return tabs.isEmpty ? nil : .init(id: group.id, titleKey: group.titleKey, tabs: tabs)
        }
    }

    var body: some View {
        let rowSpacing: CGFloat = layout == .modern ? 3 : 2
        VStack(alignment: .leading, spacing: 0) {
            if layout == .classic {
                HStack(spacing: 10) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 30, height: 30)
                    Text(verbatim: "FinderRight")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(FRTheme.text)
                }
                .padding(.top, 46)
                .padding(.horizontal, 16)
            } else {
                HStack(spacing: 4) {
                    TextField("搜索设置", text: $query)
                        .textFieldStyle(.plain)
                        .onSubmit {
                            if let first = groups.first?.tabs.first { selection = first }
                        }
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain)
                            .foregroundColor(FRTheme.mute)
                            .help("清除搜索")
                            .accessibilityLabel("清除搜索")
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background(FRTheme.card, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(FRTheme.fieldBorder))
                .padding(.horizontal, 10)
                .padding(.top, 40)
            }

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: isCompactSidebar ? rowSpacing : 16) {
                        if groups.isEmpty {
                            FRFootnote(Text("没有匹配的设置"))
                        }
                        ForEach(groups) { group in
                            VStack(alignment: .leading, spacing: rowSpacing) {
                                if !isCompactSidebar {
                                    Text(group.titleKey)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundColor(FRTheme.mute.opacity(0.85))
                                        .padding(.horizontal, 10)
                                        .padding(.bottom, 4)
                                }
                                ForEach(group.tabs, id: \.self) { tab in
                                    SidebarItem(layout: layout, tab: tab, isSelected: sidebarTab(selection) == tab) {
                                        selection = tab
                                    }
                                    .id(tab)
                                }
                            }
                        }
                    }
                }
                .onChange(of: selection) { newTab in
                    if reduceMotion {
                        proxy.scrollTo(sidebarTab(newTab))
                    } else {
                        withAnimation(.easeOut(duration: 0.16)) {
                            proxy.scrollTo(sidebarTab(newTab))
                        }
                    }
                }
            }
            .padding(.top, layout == .classic ? 22 : 6)
            .padding(.horizontal, 10)

            Spacer(minLength: 0)

            if layout == .classic {
                FRDivider()
                    .padding(.horizontal, 14)
                    .padding(.bottom, 6)
            }

            HStack {
                SidebarVersionButton(
                    version: UpdateChecker.shared.currentAppVersion,
                    hasUnreadChangelog: hasUnreadChangelog,
                    action: onOpenChangelog
                )
                Spacer(minLength: 0)
                FRIconButton(
                    systemName: isCompactSidebar ? "list.bullet.indent" : "list.bullet",
                    help: isCompactSidebar ? LocalizedStringKey("切换为分组侧边栏") : LocalizedStringKey("切换为紧凑侧边栏")
                ) {
                    if reduceMotion {
                        isCompactSidebar.toggle()
                    } else {
                        withAnimation(.easeOut(duration: 0.18)) {
                            isCompactSidebar.toggle()
                        }
                    }
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, 14)
            .padding(.bottom, layout == .classic ? 10 : 6)
        }
        .frame(width: 200)
        .frame(maxHeight: .infinity)
        .background {
            if layout == .modern && colorScheme == .light && FRThemeID.current == .midnight {
                Color(nsColor: NSColor(hex: 0xF4F4F2))
            } else {
                FRSidebarBackground()
            }
        }
    }
}

private struct SidebarVersionButton: View {
    let version: String
    let hasUnreadChangelog: Bool
    let action: () -> Void

    @FRState private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(verbatim: "v\(version)")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundColor(isHovering ? FRTheme.text : FRTheme.mute)
                if hasUnreadChangelog {
                    FRChip(text: Text(verbatim: "New"), kind: .accent)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHovering ? FRTheme.hover : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovering)
        .help(hasUnreadChangelog ? LocalizedStringKey("查看新版更新日志") : LocalizedStringKey("查看更新日志"))
    }
}

private struct SidebarItem: View {
    @Environment(\.colorScheme) private var colorScheme
    let layout: SettingsLayout
    let tab: SettingsView.SettingsTab
    let isSelected: Bool
    let action: () -> Void
    @FRState private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        Button(action: action) {
            if layout == .classic {
                HStack(spacing: 10) {
                    Image(systemName: tab.icon)
                        .font(.system(size: 14))
                        .frame(width: 20)
                        .foregroundColor(isSelected ? FRTheme.accentText : FRTheme.mute)
                    Text(LocalizedStringKey(tab.rawValue))
                        .font(.system(size: 13.5, weight: isSelected ? .semibold : .regular))
                        .foregroundColor(isSelected ? FRTheme.text : FRTheme.mute)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isSelected ? FRTheme.selectionFill(for: colorScheme) : AnyShapeStyle(isHovering ? FRTheme.hover : Color.clear))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(isSelected ? FRTheme.accent.opacity(0.18) : Color.clear, lineWidth: 1)
                )
                .contentShape(Rectangle())
            } else {
                Text(LocalizedStringKey(tab.sidebarTitle))
                    .font(.system(size: 14, weight: isSelected ? .semibold : .regular))
                    .foregroundColor(FRTheme.text)
                    .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                    .padding(.horizontal, 10)
                    .background(RoundedRectangle(cornerRadius: 6)
                        .fill(isSelected ? FRTheme.selection : (isHovering ? FRTheme.hover : .clear)))
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovering)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
