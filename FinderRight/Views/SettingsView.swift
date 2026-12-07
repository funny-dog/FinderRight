import SwiftUI
import AppKit
import FinderRightKit

// MARK: - SettingsView

/// 设置窗口当前显示的标签页。由 finderright://settings/<页名> 链接驱动（例如右键「管理常用目录…」）
final class SettingsNavigation: ObservableObject {
    static let shared = SettingsNavigation()
    @Published var selectedTab: SettingsView.SettingsTab = .general
}

/// 设置窗口：左侧侧边栏导航 + 右侧卡片式内容。窗口为无标题栏样式，侧边栏延伸到红绿灯下方。
struct SettingsView: View {
    enum SettingsTab: String, CaseIterable {
        case general = "通用"
        case features = "功能"
        case newFile = "文件模板"
        case favorites = "常用目录"
        case shortcuts = "快捷键"
        case tools = "终端"
        case editors = "编辑器"
        case developer = "开发者工具"
        case history = "操作历史"
        case permissions = "权限与扩展"
        case about = "关于"

        var icon: String {
            switch self {
            case .general: return "gearshape"
            case .features: return "slider.horizontal.3"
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

        /// finderright://settings/<urlName> 中使用的页名
        var urlName: String {
            switch self {
            case .general: return "general"
            case .features: return "features"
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

    @ObservedObject private var navigation = SettingsNavigation.shared
    @ObservedObject private var presentation = SettingsPresentation.shared
    @ObservedObject private var changelogBadge = ChangelogBadgeStore.shared
    @AppStorage(FRThemeID.storageKey) private var themeRaw = FRThemeID.midnight.rawValue
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FRState private var hasLoadedFullLayout = !SettingsPresentation.shared.isCompact
    @FRState private var showingChangelog = false
    @FRState private var pendingChangelogAfterExpand = false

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
                selection: $navigation.selectedTab,
                hasUnreadChangelog: changelogBadge.hasUnreadChangelog,
                onOpenChangelog: openChangelog
            )

            Rectangle()
                .fill(FRTheme.border)
                .frame(width: 1)

            page
                .padding(.top, 28)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .frWindowBackground()
        }
    }

    @ViewBuilder
    private var page: some View {
        switch navigation.selectedTab {
        case .general: GeneralTab()
        case .features: FeaturesTab()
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

// MARK: - 侧边栏

private struct SettingsSidebar: View {
    @Binding var selection: SettingsView.SettingsTab
    let hasUnreadChangelog: Bool
    let onOpenChangelog: () -> Void
    @AppStorage("compactSidebar") private var isCompactSidebar = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct TabGroup: Identifiable {
        let id: String
        let titleKey: LocalizedStringKey
        let tabs: [SettingsView.SettingsTab]
    }

    private let groups: [TabGroup] = [
        TabGroup(id: "core", titleKey: "基础", tabs: [.general, .features, .shortcuts]),
        TabGroup(id: "custom", titleKey: "定制", tabs: [.newFile, .favorites, .tools, .editors]),
        TabGroup(id: "system", titleKey: "系统", tabs: [.developer, .history, .permissions, .about]),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 顶部留出红绿灯的位置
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

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: isCompactSidebar ? 2 : 16) {
                    ForEach(groups) { group in
                        VStack(alignment: .leading, spacing: 2) {
                            if !isCompactSidebar {
                                Text(group.titleKey)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundColor(FRTheme.mute.opacity(0.85))
                                    .padding(.horizontal, 10)
                                    .padding(.bottom, 4)
                            }
                            ForEach(group.tabs, id: \.self) { tab in
                                SidebarItem(tab: tab, isSelected: selection == tab) {
                                    selection = tab
                                }
                            }
                        }
                    }
                }
            }
            .padding(.top, 22)
            .padding(.horizontal, 10)

            Spacer(minLength: 0)

            FRDivider()
                .padding(.horizontal, 14)
                .padding(.bottom, 6)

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
            .padding(.bottom, 10)
        }
        .frame(width: 200)
        .frame(maxHeight: .infinity)
        .frSidebarBackground()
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
    let tab: SettingsView.SettingsTab
    let isSelected: Bool
    let action: () -> Void
    @FRState private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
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
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovering)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
