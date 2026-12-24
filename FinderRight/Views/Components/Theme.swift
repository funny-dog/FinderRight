import SwiftUI
import AppKit
@_exported import FinderRightKit


/// 界面主题。颜色按系统外观动态取值，深色 / 浅色自动切换；主题色由 FRThemeID.current 决定
enum FRTheme {
    /// 窗口内容区背景
    static let window = themed(\.window)
    /// 侧边栏背景
    static let sidebar = themed(\.sidebar)
    /// 卡片背景
    static let card = themed(\.card)
    /// 卡片 / 分隔线描边
    static let border = themed(\.border)

    /// 主文字
    static let text = themed(\.text)
    /// 次要文字
    static let mute = themed(\.mute)

    /// 强调色（填充用）
    static let accent = themed(\.accent)
    /// 开关关闭态的轨道与滑块：比卡片底色明显亮一档，深色下也能一眼看出轮廓
    static let switchOffTrack = themed(\.switchOffTrack)
    static let switchOffKnob = themed(\.switchOffKnob)
    /// 强调色（文字 / 图标用）：浅色下加深，保证在浅底上的对比度
    static let accentText = themed(\.accentText)
    /// 压在强调色填充上的文字
    static let onAccent = themed(\.onAccent)
    /// 选中 / 图标底色：强调色的淡化版
    static let selection = themed(\.selection)
    /// 悬停底色
    static let hover = themed(\.hover)

    /// 按钮 / 选择器 / 输入框底色与描边
    static let field = themed(\.field)
    static let fieldBorder = themed(\.fieldBorder)

    /// 分段选择器轨道、滑块及下拉触发器动态色
    static let segmentedTrack = themed(\.segmentedTrack)
    static let segmentedTrackBorder = themed(\.segmentedTrackBorder)
    static let segmentedThumb = themed(\.segmentedThumb)
    static let segmentedThumbBorder = themed(\.segmentedThumbBorder)
    static let dropdownFill = themed(\.dropdownFill)
    static let dropdownHoverFill = themed(\.dropdownHoverFill)
    static let cardShadow = themed(\.cardShadow)

    /// 状态色：表达含义，不随主题变化
    static let okBackground = dynamic(FRColorPair(NSColor(hex: 0x109664, alpha: 0.12), NSColor(hex: 0x50DCA0, alpha: 0.16)))
    static let okText = dynamic(FRColorPair(0x0B7A5A, 0x6EE7B7))
    static let warnBackground = dynamic(FRColorPair(NSColor(hex: 0xDC7800, alpha: 0.14), NSColor(hex: 0xFFAA3C, alpha: 0.16)))
    static let warnText = dynamic(FRColorPair(0x9A5200, 0xFFB84D))
    static let danger = dynamic(FRColorPair(0xC62828, 0xFF7A7A))

    /// 强调色填充：渐变主题返回双色线性渐变，纯色主题回退纯色
    static func accentFill(
        of theme: FRThemeID? = nil,
        for colorScheme: ColorScheme,
        startPoint: UnitPoint = .leading,
        endPoint: UnitPoint = .trailing
    ) -> AnyShapeStyle {
        let resolved = theme ?? .current
        if let gradient = resolved.palette.accentGradient {
            return AnyShapeStyle(LinearGradient(
                colors: [gradient.start.color(for: colorScheme), gradient.end.color(for: colorScheme)],
                startPoint: startPoint,
                endPoint: endPoint
            ))
        }
        return AnyShapeStyle(theme.map { dynamic($0.palette.accent) } ?? accent)
    }

    /// 强调文字 / 图标前景：渐变主题返回双色线性渐变，纯色主题回退 accentText
    static func accentTextFill(of theme: FRThemeID? = nil, for colorScheme: ColorScheme) -> AnyShapeStyle {
        let resolved = theme ?? .current
        if let gradient = resolved.palette.accentGradient {
            return AnyShapeStyle(LinearGradient(
                colors: [gradient.start.color(for: colorScheme), gradient.end.color(for: colorScheme)],
                startPoint: .leading,
                endPoint: .trailing
            ))
        }
        return AnyShapeStyle(theme.map { dynamic($0.palette.accentText) } ?? accentText)
    }

    /// 选中底色填充：渐变主题返回低透明度双色渐变，纯色主题回退 selection
    static func selectionFill(of theme: FRThemeID? = nil, for colorScheme: ColorScheme) -> AnyShapeStyle {
        let resolved = theme ?? .current
        if let gradient = resolved.palette.accentGradient {
            let alpha = colorScheme == .dark ? 0.19 : 0.13
            return AnyShapeStyle(LinearGradient(
                colors: [
                    gradient.start.color(for: colorScheme).opacity(alpha),
                    gradient.end.color(for: colorScheme).opacity(alpha),
                ],
                startPoint: .leading,
                endPoint: .trailing
            ))
        }
        return AnyShapeStyle(theme.map { dynamic($0.palette.selection) } ?? selection)
    }

    private static func themed(_ key: KeyPath<FRPalette, FRColorPair>) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            resolve(FRThemeID.current.palette[keyPath: key], for: appearance)
        })
    }

    private static func dynamic(_ pair: FRColorPair) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            resolve(pair, for: appearance)
        })
    }

    private static func resolve(_ pair: FRColorPair, for appearance: NSAppearance) -> NSColor {
        pair.resolved(for: appearance)
    }
}

private extension FRColorPair {
    func color(for colorScheme: ColorScheme) -> Color {
        Color(nsColor: colorScheme == .dark ? dark : light)
    }
}

/// 共享静态微氛围渐变底面：浅色使用高明度发光色光晕增强层次，深色维持柔和暗调微光
private struct FRAmbientGradientSurface: View {
    let baseGradient: FRGradientPair
    let accentGradient: FRGradientPair?
    let startPoint: UnitPoint
    let endPoint: UnitPoint
    let lightGlow: (topOpacity: Double, topRadius: CGFloat, bottomOpacity: Double, bottomRadius: CGFloat)
    let darkGlow: (topOpacity: Double, topRadius: CGFloat, bottomOpacity: Double, bottomRadius: CGFloat)

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let glow = isDark ? darkGlow : lightGlow
        ZStack {
            LinearGradient(
                colors: [baseGradient.start.color(for: colorScheme), baseGradient.end.color(for: colorScheme)],
                startPoint: startPoint,
                endPoint: endPoint
            )
            if let accentGradient {
                // 浅色底面直接叠加高明度发光色（dark 段），避免深色强调色把浅色底压灰
                let glowStart = Color(nsColor: accentGradient.start.dark)
                let glowEnd = Color(nsColor: accentGradient.end.dark)
                RadialGradient(
                    colors: [glowStart.opacity(glow.topOpacity), .clear],
                    center: .topLeading,
                    startRadius: 0,
                    endRadius: glow.topRadius
                )
                RadialGradient(
                    colors: [glowEnd.opacity(glow.bottomOpacity), .clear],
                    center: .bottomTrailing,
                    startRadius: 0,
                    endRadius: glow.bottomRadius
                )
            }
        }
    }
}

/// 窗口内容区背景：纯色主题为纯色，渐变主题叠静态双色底面与对角微光
struct FRWindowBackground: View {
    var body: some View {
        let palette = FRThemeID.current.palette
        if let windowGradient = palette.windowGradient {
            FRAmbientGradientSurface(
                baseGradient: windowGradient,
                accentGradient: palette.accentGradient,
                startPoint: .topLeading,
                endPoint: .bottomTrailing,
                lightGlow: (topOpacity: 0.24, topRadius: 540, bottomOpacity: 0.22, bottomRadius: 560),
                darkGlow: (topOpacity: 0.14, topRadius: 420, bottomOpacity: 0.13, bottomRadius: 440)
            )
        } else {
            FRTheme.window
        }
    }
}

/// 侧边栏背景：纯色主题为纯色，渐变主题叠温和纵向底色与边缘微光
struct FRSidebarBackground: View {
    var body: some View {
        let palette = FRThemeID.current.palette
        if let sidebarGradient = palette.sidebarGradient {
            FRAmbientGradientSurface(
                baseGradient: sidebarGradient,
                accentGradient: palette.accentGradient,
                startPoint: .top,
                endPoint: .bottom,
                lightGlow: (topOpacity: 0.18, topRadius: 320, bottomOpacity: 0.16, bottomRadius: 300),
                darkGlow: (topOpacity: 0.10, topRadius: 260, bottomOpacity: 0.09, bottomRadius: 240)
            )
        } else {
            FRTheme.sidebar
        }
    }
}

extension View {
    /// 统一窗口背景（自适应当前主题的纯色或微氛围渐变）
    func frWindowBackground() -> some View {
        background(FRWindowBackground())
    }

    /// 统一侧边栏背景（自适应当前主题的纯色或微氛围渐变）
    func frSidebarBackground() -> some View {
        background(FRSidebarBackground())
    }
}

// MARK: - 页面外壳

/// 简约布局的子页由外层统一显示标题和分段导航。
struct FRPageLayout {
    var isEmbedded = false
    var maxWidth: CGFloat = 680
}

private struct FRPageLayoutKey: EnvironmentKey {
    static let defaultValue = FRPageLayout()
}

private struct FRSimpleKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var frPageLayout: FRPageLayout {
        get { self[FRPageLayoutKey.self] }
        set { self[FRPageLayoutKey.self] = newValue }
    }

    var frSimple: Bool {
        get { self[FRSimpleKey.self] }
        set { self[FRSimpleKey.self] = newValue }
    }
}

struct FRPage<Content: View>: View {
    @Environment(\.frPageLayout) private var pageLayout
    @Environment(\.frSimple) private var simple
    let title: LocalizedStringKey
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: simple ? 14 : 24) {
                if !pageLayout.isEmbedded {
                    Text(title)
                        .font(.system(size: simple ? 20 : 24, weight: .bold))
                        .foregroundColor(FRTheme.text)
                }
                content
            }
            .padding(.horizontal, simple ? 28 : 32)
            .padding(.top, pageLayout.isEmbedded ? 2 : (simple ? 16 : 30))
            .padding(.bottom, simple ? 24 : 32)
            .frame(maxWidth: pageLayout.maxWidth, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }
}

/// 一组设置：小标题 + 卡片 + 可选脚注
struct FRSection<Content: View, Header: View>: View {
    @Environment(\.frSimple) private var simple
    @ViewBuilder let header: Header
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: simple ? 6 : 8) {
            header
            content
        }
    }
}

extension FRSection where Header == FRCaption {
    init(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) {
        self.header = FRCaption(title)
        self.content = content()
    }
}

/// 标题和操作放不下时整组换行，避免按钮文字逐字折行。
struct FRSectionToolbar<Title: View, Actions: View>: View {
    @Environment(\.frSimple) private var simple
    @ViewBuilder let title: Title
    @ViewBuilder let actions: Actions

    var body: some View {
        if simple {
            ViewThatFits(in: .horizontal) {
                inline
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) { title }
                    HStack(spacing: 8) { actions }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            inline
        }
    }

    private var inline: some View {
        HStack(spacing: 8) {
            title
            Spacer()
            actions
        }
    }
}

/// 卡片上方的小标题
struct FRCaption: View {
    let title: LocalizedStringKey

    init(_ title: LocalizedStringKey) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundColor(FRTheme.mute)
            .padding(.leading, 4)
    }
}

/// 卡片下方的说明文字
struct FRFootnote: View {
    let text: Text

    init(_ text: Text) { self.text = text }

    var body: some View {
        text
            .font(.system(size: 12))
            .foregroundColor(FRTheme.mute)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4)
    }
}

// MARK: - 卡片与行

struct FRCard<Content: View>: View {
    @Environment(\.frSimple) private var simple
    @ViewBuilder let content: Content

    var body: some View {
        let radius: CGFloat = simple ? 10 : 12
        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(FRTheme.card))
        .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(FRTheme.border, lineWidth: 1))
        .shadow(color: simple ? .clear : FRTheme.cardShadow, radius: simple ? 0 : 3, y: simple ? 0 : 1)
    }
}

/// 卡片内行与行之间的分隔线
struct FRDivider: View {
    var body: some View {
        Rectangle()
            .fill(FRTheme.border)
            .frame(height: 1)
    }
}

/// 标准设置行：左侧标题 + 说明，右侧放任意控件
struct FRRow<Trailing: View>: View {
    @Environment(\.frSimple) private var simple
    let title: Text
    var subtitle: Text? = nil
    var keepsSubtitle: Bool = false
    @ViewBuilder let trailing: Trailing

    var body: some View {
        let hidesSubtitle = simple && !keepsSubtitle
        let row = HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                title
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(FRTheme.text)
                if let subtitle, !hidesSubtitle {
                    subtitle
                        .font(.system(size: 12))
                        .foregroundColor(FRTheme.mute)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            trailing
        }
        .padding(.horizontal, simple ? 14 : 16)
        .padding(.vertical, simple ? 6 : 11)
        .frame(minHeight: simple ? (subtitle != nil && !hidesSubtitle ? 52 : 38) : 48)

        if hidesSubtitle, let subtitle {
            row
                .contentShape(Rectangle())
                .help(subtitle)
        } else {
            row
        }
    }
}

extension FRRow where Trailing == EmptyView {
    init(title: Text, subtitle: Text? = nil, keepsSubtitle: Bool = false) {
        self.title = title
        self.subtitle = subtitle
        self.keepsSubtitle = keepsSubtitle
        self.trailing = EmptyView()
    }
}

// MARK: - 控件

/// 开关：自绘轨道与滑块，开 / 关两态颜色都由主题控制（原生开关的 tint 会被系统淡化，关闭态也改不了色）。
/// 外层用 Button 保留键盘操作，无障碍语义交给原生 Toggle 表达
struct FRSwitch: View {
    let label: LocalizedStringKey
    @Binding var isOn: Bool

    @FRState private var isHovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private let width: CGFloat = 38
    private let height: CGFloat = 22
    private let inset: CGFloat = 2

    var body: some View {
        let activeHover = isHovering && isEnabled
        Button {
            if reduceMotion {
                isOn.toggle()
            } else {
                withAnimation(.easeOut(duration: 0.15)) { isOn.toggle() }
            }
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(isOn ? FRTheme.accentFill(for: colorScheme) : AnyShapeStyle(FRTheme.switchOffTrack))
                    .overlay(
                        Capsule()
                            .strokeBorder(activeHover ? FRTheme.accentText.opacity(0.4) : Color.clear, lineWidth: 1)
                    )
                Circle()
                    .fill(isOn ? FRTheme.onAccent : FRTheme.switchOffKnob)
                    .shadow(color: .black.opacity(0.25), radius: 1, y: 0.5)
                    .padding(inset)
            }
            .frame(width: width, height: height)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: activeHover)
        .opacity(isEnabled ? 1 : 0.45)
        .accessibilityRepresentation {
            Toggle(label, isOn: $isOn)
        }
    }
}

/// 胶囊分段选择器：外层微凹轨道，内层浮起高亮胶囊，适用于二选一或少量固定选项
struct FRSegmentedPicker<Selection: Hashable>: View {
    let label: LocalizedStringKey
    @Binding var selection: Selection
    let options: [(value: Selection, titleKey: String)]

    @FRState private var hovered: Selection?
    @Namespace private var thumbNamespace
    @Environment(\.controlSize) private var controlSize
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Environment(\.frSimple) private var simple
    private var isSmall: Bool { simple || controlSize == .small }

    init(label: LocalizedStringKey, selection: Binding<Selection>, options: [(value: Selection, titleKey: String)]) {
        self.label = label
        self._selection = selection
        self.options = options
    }

    init<Data: RandomAccessCollection>(
        label: LocalizedStringKey,
        selection: Binding<Selection>,
        _ data: Data,
        titleKey: KeyPath<Data.Element, String>
    ) where Data.Element == Selection {
        self.label = label
        self._selection = selection
        self.options = data.map { ($0, $0[keyPath: titleKey]) }
    }

    var body: some View {
        if simple, options.count > 2, let current = options.first(where: { $0.value == selection }) {
            FRPicker(label: label, titleKey: current.titleKey, selection: $selection) {
                ForEach(options, id: \.value) { option in
                    Text(LocalizedStringKey(option.titleKey)).tag(option.value)
                }
            }
        } else {
            segments
        }
    }

    private var segments: some View {
        HStack(spacing: 2) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                let isSelected = selection == option.value
                let isHovered = hovered == option.value
                Button {
                    if reduceMotion {
                        selection = option.value
                    } else {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            selection = option.value
                        }
                    }
                } label: {
                    Text(LocalizedStringKey(option.titleKey))
                        .font(.system(size: isSmall ? 11.5 : 12.5, weight: isSelected ? .semibold : .medium))
                        .foregroundColor(isSelected ? FRTheme.accentText : (isHovered ? FRTheme.text.opacity(0.88) : FRTheme.mute))
                        .lineLimit(1)
                        .padding(.horizontal, isSmall ? 9 : 12)
                        .padding(.vertical, isSmall ? 4 : 5)
                        .background {
                            if isSelected {
                                selectedCapsule
                            } else if isHovered {
                                Capsule()
                                    .fill(FRTheme.hover)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside {
                        hovered = option.value
                    } else if hovered == option.value {
                        hovered = nil
                    }
                }
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(isSmall ? 2.5 : 3)
        .background(Capsule().fill(FRTheme.segmentedTrack))
        .overlay(Capsule().strokeBorder(FRTheme.segmentedTrackBorder, lineWidth: 1))
        .fixedSize()
        .opacity(isEnabled ? 1 : 0.45)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(label))
    }

    @ViewBuilder
    private var selectedCapsule: some View {
        let base = Capsule()
            .fill(FRTheme.segmentedThumb)
            .overlay(Capsule().strokeBorder(FRTheme.segmentedThumbBorder, lineWidth: 1))
            .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
        if reduceMotion {
            base
        } else {
            base.matchedGeometryEffect(id: "thumb", in: thumbNamespace)
        }
    }
}

/// 深色模式分段选择器：通用设置与简洁模式共用；尺寸自动响应外层 `.controlSize(...)`。
struct FRAppearancePicker: View {
    @AppStorage(FRAppearanceMode.storageKey) private var appearanceRaw = FRAppearanceMode.system.rawValue

    var body: some View {
        FRSegmentedPicker(
            label: "深色模式",
            selection: Binding(
                get: { FRAppearanceMode(rawValue: appearanceRaw) ?? .system },
                set: { newValue in
                    guard newValue.rawValue != appearanceRaw else { return }
                    appearanceRaw = newValue.rawValue
                    newValue.apply()
                }
            ),
            FRAppearanceMode.allCases,
            titleKey: \.titleKey
        )
    }
}

/// 下拉选择器：自定义胶囊触发器 + 原生系统菜单（保留勾选、键盘导航与无障碍语义）
struct FRPicker<Selection: Hashable, Content: View>: View {
    let label: LocalizedStringKey
    let title: Text
    @Binding var selection: Selection
    var fullWidth: Bool = false
    @ViewBuilder let content: Content

    @FRState private var isHovering = false
    @Environment(\.controlSize) private var controlSize
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        label: LocalizedStringKey,
        title: Text,
        selection: Binding<Selection>,
        fullWidth: Bool = false,
        @ViewBuilder content: () -> Content
    ) {
        self.label = label
        self.title = title
        self._selection = selection
        self.fullWidth = fullWidth
        self.content = content()
    }

    init(
        label: LocalizedStringKey,
        titleKey: String,
        selection: Binding<Selection>,
        fullWidth: Bool = false,
        @ViewBuilder content: () -> Content
    ) {
        self.init(
            label: label,
            title: Text(LocalizedStringKey(titleKey)),
            selection: selection,
            fullWidth: fullWidth,
            content: content
        )
    }

    @Environment(\.frSimple) private var simple
    private var isSmall: Bool { simple || controlSize == .small }

    var body: some View {
        let activeHover = isHovering && isEnabled
        Menu {
            Picker(label, selection: $selection) {
                content
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: isSmall ? 6 : 8) {
                title
                    .font(.system(size: isSmall ? 11.5 : 12.5, weight: .medium))
                    .foregroundColor(FRTheme.text)
                    .lineLimit(1)
                if fullWidth {
                    Spacer(minLength: 8)
                }
                ZStack {
                    Circle()
                        .fill(activeHover ? FRTheme.selection : FRTheme.segmentedTrack)
                        .frame(width: isSmall ? 16 : 20, height: isSmall ? 16 : 20)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: isSmall ? 8.5 : 9.5, weight: .semibold))
                        .foregroundColor(activeHover ? FRTheme.accentText : FRTheme.mute)
                }
            }
            .padding(.leading, isSmall ? 10 : 12)
            .padding(.trailing, isSmall ? 5 : 6)
            .frame(height: isSmall ? 24 : 28)
            .frame(maxWidth: fullWidth ? .infinity : nil, alignment: .leading)
            .background(Capsule().fill(activeHover ? FRTheme.dropdownHoverFill : FRTheme.dropdownFill))
            .overlay(
                Capsule().strokeBorder(activeHover ? FRTheme.accentText.opacity(0.45) : FRTheme.fieldBorder, lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.06), radius: 2, y: 1)
            .contentShape(Capsule())
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .fixedSize(horizontal: !fullWidth, vertical: true)
        .opacity(isEnabled ? 1 : 0.45)
        .onHover { isHovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: activeHover)
        .accessibilityLabel(Text(label))
    }
}

/// 主题色选择：一排可直接点选的色块（纯色与渐变主题之间以细竖线分隔），选中项外加一圈描边
struct FRThemeSwatches: View {
    private let selected: FRThemeID?
    private let showsCheckmark: Bool
    private let onSelect: (FRThemeID) -> Void
    @FRState private var hovered: FRThemeID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    init(selection: Binding<FRThemeID>) {
        self.selected = selection.wrappedValue
        self.showsCheckmark = false
        self.onSelect = { selection.wrappedValue = $0 }
    }

    init(optionalSelection: Binding<FRThemeID?>) {
        self.selected = optionalSelection.wrappedValue
        self.showsCheckmark = true
        self.onSelect = { theme in
            optionalSelection.wrappedValue = (optionalSelection.wrappedValue == theme) ? nil : theme
        }
    }

    private var solidThemes: [FRThemeID] {
        FRThemeID.allCases.filter { !$0.isGradient }
    }

    private var gradientThemes: [FRThemeID] {
        FRThemeID.allCases.filter { $0.isGradient }
    }

    var body: some View {
        HStack(spacing: 6) {
            ForEach(solidThemes) { theme in
                swatchButton(theme)
            }
            if !gradientThemes.isEmpty {
                Rectangle()
                    .fill(FRTheme.border)
                    .frame(width: 1, height: 14)
                    .padding(.horizontal, 2)
                ForEach(gradientThemes) { theme in
                    swatchButton(theme)
                }
            }
        }
    }

    @ViewBuilder
    private func swatchButton(_ theme: FRThemeID) -> some View {
        let isSelected = selected == theme
        let isHovered = hovered == theme
        Button {
            onSelect(theme)
        } label: {
            ZStack {
                Circle()
                    .fill(FRTheme.accentFill(of: theme, for: colorScheme, startPoint: .topLeading, endPoint: .bottomTrailing))
                    .overlay(Circle().strokeBorder(FRTheme.border, lineWidth: 1))
                    .frame(width: 18, height: 18)
                if isSelected && showsCheckmark {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(theme.palette.onAccent.color(for: colorScheme))
                }
            }
            .padding(3)
            .overlay(
                Circle().strokeBorder(
                    isSelected ? FRTheme.text.opacity(0.6) : (isHovered ? FRTheme.text.opacity(0.28) : Color.clear),
                    lineWidth: 1.5
                )
            )
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside {
                hovered = theme
            } else if hovered == theme {
                hovered = nil
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovered)
        .help(Text(LocalizedStringKey(theme.titleKey)))
        .accessibilityLabel(Text(LocalizedStringKey(theme.titleKey)))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct MenuIconStyleRow: View {
    @Binding var style: MenuIconStyle
    var compact = false

    var body: some View {
        FRRow(title: Text("右键菜单图标")) {
            HStack(spacing: 8) {
                MenuIconPreview(style: style, count: compact ? 1 : 3)
                FRPicker(label: "右键菜单图标", titleKey: style.titleKey, selection: $style) {
                    ForEach(MenuIconStyle.allCases) { item in
                        Text(LocalizedStringKey(item.titleKey)).tag(item)
                    }
                }
                .controlSize(.small)
            }
        }
    }
}

/// 右键菜单图标风格实时预览（展示具有代表性的功能图标样式）
struct MenuIconPreview: View {
    let style: MenuIconStyle
    let count: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var sampleFeatures: [MenuFeature] {
        let sampleIds = [
            MenuFeatureCatalog.newFile,
            MenuFeatureCatalog.copyPath,
            MenuFeatureCatalog.openTerminal,
        ]
        return Array(sampleIds.prefix(count).compactMap { MenuFeatureCatalog.feature(forId: $0) })
    }

    var body: some View {
        HStack(spacing: 6) {
            if style != .none {
                ForEach(sampleFeatures) { feature in
                    MenuFeatureIcon(feature: feature, style: style)
                        .help(Text(LocalizedStringKey(feature.nameKey)))
                }
            }
        }
        .frame(minHeight: 20)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(LocalizedStringKey("右键菜单预览")))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: style)
    }
}

struct MenuFeatureIcon: View {
    let feature: MenuFeature
    let style: MenuIconStyle

    var body: some View {
        switch style {
        case .tile:
            ZStack {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color(nsColor: feature.tint.dynamicTileColor()))
                    .frame(width: 18, height: 18)
                Image(systemName: feature.systemImage)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(feature.tint.darkGlyph ? Color(nsColor: NSColor(hex: 0x2B2200)) : .white)
            }
        case .tinted:
            Image(systemName: feature.systemImage)
                .font(.system(size: 12.5, weight: .regular))
                .foregroundColor(Color(nsColor: feature.tint.dynamicLineColor()))
                .frame(width: 18, height: 18)
        case .modern:
            Image(systemName: feature.systemImage)
                .font(.system(size: 12.5, weight: .regular))
                .foregroundColor(FRTheme.text)
                .frame(width: 18, height: 18)
        case .none:
            EmptyView()
        }
    }
}

struct FRButtonStyle: ButtonStyle {
    enum Kind {
        case secondary
        case primary
        case destructive
    }

    var kind: Kind = .secondary
    var isCapsule: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        FRButtonBody(kind: kind, isCapsule: isCapsule, configuration: configuration)
    }
}

private struct FRButtonBody: View {
    @Environment(\.frSimple) private var simple
    let kind: FRButtonStyle.Kind
    let isCapsule: Bool
    let configuration: ButtonStyleConfiguration
    @FRState private var isHovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var activeHover: Bool { isHovering && isEnabled }

    // 胶囊危险按钮（高 28、圆角 14）用于与同行 FRPicker 胶囊对齐；常规按钮统一圆角 8
    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: simple || isCapsule ? 14 : 8, style: .continuous)
    }

    private var textColor: Color {
        switch kind {
        case .primary: return FRTheme.onAccent
        case .destructive: return FRTheme.danger
        case .secondary: return FRTheme.text
        }
    }

    private var fillStyle: AnyShapeStyle {
        switch kind {
        case .primary:
            return FRTheme.accentFill(for: colorScheme)
        case .destructive:
            return AnyShapeStyle(activeHover ? FRTheme.dropdownHoverFill : (isCapsule ? FRTheme.dropdownFill : FRTheme.field))
        case .secondary:
            return AnyShapeStyle(activeHover ? FRTheme.dropdownHoverFill : FRTheme.field)
        }
    }

    private var borderColor: Color {
        switch kind {
        case .primary: return .clear
        case .destructive: return activeHover ? FRTheme.danger.opacity(0.45) : FRTheme.fieldBorder
        case .secondary: return activeHover ? FRTheme.accentText.opacity(0.35) : FRTheme.fieldBorder
        }
    }

    private var pressedOpacity: Double {
        guard isEnabled else { return 0.45 }
        guard configuration.isPressed else { return 1 }
        return kind == .primary ? 0.82 : 0.72
    }

    var body: some View {
        let primary = kind == .primary
        configuration.label
            .font(.system(size: simple ? 12 : 12.5, weight: primary ? .semibold : .medium))
            .foregroundColor(textColor)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, simple ? 10 : (isCapsule ? 14 : 12))
            .padding(.vertical, simple || isCapsule ? 0 : 5)
            .frame(height: simple ? 24 : (isCapsule ? 28 : nil))
            .background(
                shape.fill(fillStyle)
                    .overlay(shape.fill(primary && activeHover ? Color.white.opacity(0.10) : Color.clear))
            )
            .overlay(shape.strokeBorder(borderColor, lineWidth: 1))
            .shadow(color: .black.opacity(isCapsule && !simple ? 0.06 : 0), radius: 2, y: 1)
            .opacity(pressedOpacity)
            .contentShape(shape)
            .onHover { isHovering = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: activeHover)
    }
}

extension ButtonStyle where Self == FRButtonStyle {
    static var frSecondary: FRButtonStyle { FRButtonStyle(kind: .secondary) }
    static var frPrimary: FRButtonStyle { FRButtonStyle(kind: .primary) }
    static var frDestructive: FRButtonStyle { FRButtonStyle(kind: .destructive) }
    static var frDestructiveCapsule: FRButtonStyle { FRButtonStyle(kind: .destructive, isCapsule: true) }
}

/// 文字链接式按钮（小号强调色文字）
struct FRLinkButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        FRLinkBody(configuration: configuration)
    }
}

private struct FRLinkBody: View {
    let configuration: ButtonStyleConfiguration
    @FRState private var isHovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let activeHover = isHovering && isEnabled
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .foregroundColor(FRTheme.accentText)
            .underline(activeHover)
            .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.4)
            .contentShape(Rectangle())
            .onHover { isHovering = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: activeHover)
    }
}

extension ButtonStyle where Self == FRLinkButtonStyle {
    static var frLink: FRLinkButtonStyle { FRLinkButtonStyle() }
}

/// 纯文字扫光提示（模拟 Agent 工作中动画）：所有实例共享全局相位，30fps 节流，遵循减弱动态效果
struct FRWorkingText: View {
    let text: Text
    var active: Bool = true
    var color: Color? = nil
    var cycleDuration: TimeInterval = 1.5

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ text: Text, active: Bool = true, color: Color? = nil, cycleDuration: TimeInterval = 1.5) {
        self.text = text
        self.active = active
        self.color = color
        self.cycleDuration = cycleDuration
    }

    var body: some View {
        if active && !reduceMotion && cycleDuration > 0 {
            let baseColor = color.map { colorScheme == .dark ? $0.opacity(0.72) : $0 }
                ?? (colorScheme == .dark ? FRTheme.mute.opacity(0.58) : FRTheme.mute)
            let highlightColor = colorScheme == .dark ? FRTheme.text.opacity(0.95) : Color.white.opacity(0.66)

            text
                .foregroundColor(baseColor)
                .overlay {
                    TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                        let t = context.date.timeIntervalSinceReferenceDate
                        let raw = t.truncatingRemainder(dividingBy: cycleDuration) / cycleDuration
                        let phase = raw < 0 ? raw + 1 : raw
                        let center = -0.35 + phase * 1.70
                        let halfWidth = 0.30

                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.0),
                                .init(color: highlightColor.opacity(0.35), location: 0.25),
                                .init(color: highlightColor, location: 0.5),
                                .init(color: highlightColor.opacity(0.35), location: 0.75),
                                .init(color: .clear, location: 1.0),
                            ],
                            startPoint: UnitPoint(x: center - halfWidth, y: 0.35),
                            endPoint: UnitPoint(x: center + halfWidth, y: 0.65)
                        )
                    }
                    .mask(text)
                    .allowsHitTesting(false)
                }
        } else {
            text.foregroundColor(color ?? FRTheme.mute)
        }
    }
}

/// 状态小标签
struct FRChip: View {
    enum Kind {
        case accent
        case ok
        case warn
        case neutral
    }

    let text: Text
    var kind: Kind = .neutral

    var body: some View {
        text
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundColor(foreground)
            .padding(.horizontal, 9)
            .padding(.vertical, 2)
            .background(Capsule().fill(background))
            .fixedSize()
    }

    private var foreground: Color {
        switch kind {
        case .accent: return FRTheme.accentText
        case .ok: return FRTheme.okText
        case .warn: return FRTheme.warnText
        case .neutral: return FRTheme.mute
        }
    }

    private var background: Color {
        switch kind {
        case .accent: return FRTheme.selection
        case .ok: return FRTheme.okBackground
        case .warn: return FRTheme.warnBackground
        case .neutral: return FRTheme.hover
        }
    }
}

/// 圆角方块图标（功能、终端、权限等行的前导图标）
struct FRIconChip: View {
    enum Style {
        case accent
        case subtle
    }

    let systemName: String
    var size: CGFloat = 30
    var style: Style = .accent
    var theme: FRThemeID? = nil
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
        Image(systemName: systemName)
            .font(.system(size: size * 0.48, weight: .medium))
            .foregroundStyle(style == .accent ? FRTheme.accentTextFill(of: theme, for: colorScheme) : AnyShapeStyle(FRTheme.text.opacity(0.76)))
            .frame(width: size, height: size)
            .background(shape.fill(style == .accent ? FRTheme.selectionFill(of: theme, for: colorScheme) : AnyShapeStyle(FRTheme.hover)))
            .overlay(
                shape.strokeBorder(style == .subtle ? FRTheme.border : Color.clear, lineWidth: 0.5)
            )
    }
}

/// 行首拖动把手
struct FRGrip: View {
    var body: some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(FRTheme.mute.opacity(0.8))
            .frame(width: 18, height: 24)
            .contentShape(Rectangle())
    }
}

/// 统一输入框容器：可选前置图标 + 圆角 8 描边 + 悬停 / 焦点态高亮
struct FRTextFieldContainer<Content: View>: View {
    var symbol: String? = nil
    var isFocused: Bool = false
    var height: CGFloat? = 32
    @ViewBuilder let content: Content

    @FRState private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 8) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 12.5))
                    .foregroundColor(isFocused ? FRTheme.accentText : FRTheme.mute)
                    .accessibilityHidden(true)
            }
            content
        }
        .padding(.horizontal, 10)
        .padding(.vertical, height == nil ? 6 : 0)
        .frame(height: height)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(FRTheme.field))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(borderColor, lineWidth: isFocused ? 1.5 : 1)
        )
        .onHover { isHovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isFocused)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovering)
    }

    private var borderColor: Color {
        if isFocused { return FRTheme.accent }
        if isHovering { return FRTheme.text.opacity(0.25) }
        return FRTheme.fieldBorder
    }
}

/// 统一行内图标按钮：26×26 触控区，悬停柔和底色，删除类操作悬停显警示色
struct FRIconButton: View {
    let systemName: String
    let help: LocalizedStringKey
    var isDestructive: Bool = false
    let action: () -> Void

    @FRState private var isHovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let activeHover = isHovering && isEnabled
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundColor(activeHover ? (isDestructive ? FRTheme.danger : FRTheme.text) : FRTheme.mute)
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(activeHover ? (isDestructive ? FRTheme.danger.opacity(0.12) : FRTheme.hover) : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.45)
        .onHover { isHovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: activeHover)
        .help(help)
        .accessibilityLabel(Text(help))
    }
}

/// 顶栏切换图标按钮：统一固定/详情切换态视觉样式（带外框与选中高亮）
struct FRHeaderIconButton: View {
    let systemName: String
    let isOn: Bool
    let helpKey: String
    let accessibilityLabelKey: LocalizedStringKey
    let action: () -> Void

    @FRState private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(isOn || isHovering ? FRTheme.accentText : FRTheme.text)
                .frame(width: 26, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isOn ? FRTheme.selection : (isHovering ? FRTheme.dropdownHoverFill : FRTheme.field))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(isOn ? FRTheme.accentText.opacity(0.5) : (isHovering ? FRTheme.accentText.opacity(0.35) : FRTheme.fieldBorder), lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovering)
        .help(Text(LocalizedStringKey(helpKey)))
        .accessibilityLabel(Text(accessibilityLabelKey))
        .accessibilityValue(Text(LocalizedStringKey(isOn ? "已开启" : "已关闭")))
    }
}

/// 顶栏来源标识：从访达或快捷键唤起独立面板时标明归属应用
struct FRBrandBadge: View {
    var body: some View {
        HStack(spacing: 4) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 14, height: 14)
            Text("FinderRight")
                .font(.system(size: 11))
                .foregroundStyle(FRTheme.mute)
        }
        .accessibilityElement(children: .combine)
    }
}

extension View {
    /// 拖拽排序目标行反馈：轻柔高亮 + 顶部 2pt 强调色插入指示线
    func frDropTarget(_ isTargeted: Bool) -> some View {
        background(isTargeted ? FRTheme.selection.opacity(0.35) : Color.clear)
            .overlay(alignment: .top) {
                Capsule()
                    .fill(FRTheme.accent)
                    .frame(height: 2)
                    .padding(.horizontal, 12)
                    .opacity(isTargeted ? 1 : 0)
            }
    }
}
