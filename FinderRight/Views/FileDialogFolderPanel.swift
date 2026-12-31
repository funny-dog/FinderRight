import AppKit
import Combine
import FinderRightKit

// MARK: - 主题色解析与基础视图（复用 FRTheme / FRPalette）

private struct PanelTheme {
    private static let okBgPair = FRColorPair(NSColor(hex: 0x109664, alpha: 0.12), NSColor(hex: 0x50DCA0, alpha: 0.16))
    private static let okTextPair = FRColorPair(0x0B7A5A, 0x6EE7B7)

    let palette: FRPalette
    let appearance: NSAppearance
    let isDark: Bool

    init(appearance: NSAppearance?) {
        let effective = appearance ?? NSApp.effectiveAppearance
        self.palette = FRThemeID.current.palette
        self.appearance = effective
        self.isDark = effective.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    func color(_ key: KeyPath<FRPalette, FRColorPair>) -> NSColor {
        palette[keyPath: key].resolved(for: appearance)
    }

    var okBackground: NSColor { Self.okBgPair.resolved(for: appearance) }
    var okText: NSColor { Self.okTextPair.resolved(for: appearance) }

    static func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight = .medium) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: weight))
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// 主题化窗口底面：复刻 FRWindowBackground（纯色主题纯底，渐变主题叠对角底面与柔和微光）。
private final class ThemedPanelSurfaceView: NSView {
    var onAppearanceChanged: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        onAppearanceChanged?()
    }

    override func draw(_ dirtyRect: NSRect) {
        let theme = PanelTheme(appearance: effectiveAppearance)
        layer?.borderColor = theme.color(\.border).cgColor

        if let baseGrad = theme.palette.windowGradient?.resolved(for: theme.appearance),
           let linear = NSGradient(starting: baseGrad.start, ending: baseGrad.end) {
            linear.draw(in: bounds, angle: -45)
            if let accentGrad = theme.palette.accentGradient {
                let radius = max(bounds.width, bounds.height) * 0.9
                let topGlow = accentGrad.start.dark.withAlphaComponent(theme.isDark ? 0.14 : 0.22)
                let bottomGlow = accentGrad.end.dark.withAlphaComponent(theme.isDark ? 0.12 : 0.18)
                NSGradient(starting: topGlow, ending: .clear)?.draw(
                    fromCenter: NSPoint(x: 0, y: bounds.maxY), radius: 0,
                    toCenter: NSPoint(x: 0, y: bounds.maxY), radius: radius, options: []
                )
                NSGradient(starting: bottomGlow, ending: .clear)?.draw(
                    fromCenter: NSPoint(x: bounds.maxX, y: 0), radius: 0,
                    toCenter: NSPoint(x: bounds.maxX, y: 0), radius: radius, options: []
                )
            }
        } else {
            theme.color(\.window).setFill()
            bounds.fill()
        }
    }
}

/// 统一承载悬停追踪、首击响应、点击/拖拽分辨与文件拖出，消除各自定义控件的重复事件样板。
private class InteractiveThemedView: NSView, NSDraggingSource {
    private(set) var isHovered = false
    private(set) var isPressed = false
    private var trackingArea: NSTrackingArea?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        applyTheme()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        applyTheme()
    }

    func applyTheme() {}

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        // 只暴露 link/copy 语义，避免拖到其他应用时触发移动文件或目录。
        context == .outsideApplication ? [.link, .copy] : .generic
    }

    /// 统一处理点击与拖拽：移动超过 4pt 触发拖出，否则在松手且指针仍在视图内时触发点击。
    func trackClickOrDrag(
        downEvent: NSEvent,
        dragURL: (() -> URL?)? = nil,
        fallbackDragIcon: (() -> NSImage)? = nil,
        onClick: (NSEvent.ModifierFlags) -> Void
    ) {
        let downPoint = convert(downEvent.locationInWindow, from: nil)
        let modifiers = downEvent.modifierFlags
        var dragged = false
        var clicked = false
        isPressed = true
        applyTheme()

        window?.trackEvents(matching: [.leftMouseDragged, .leftMouseUp], timeout: 30, mode: .eventTracking) { next, stop in
            guard let next else { stop.pointee = true; return }
            let point = self.convert(next.locationInWindow, from: nil)
            switch next.type {
            case .leftMouseDragged:
                if let dragURL, hypot(point.x - downPoint.x, point.y - downPoint.y) >= 4 {
                    dragged = true
                    self.isPressed = false
                    self.applyTheme()
                    if let url = dragURL() {
                        self.beginFileDrag(url: url, event: downEvent, fallbackIcon: fallbackDragIcon?())
                    }
                    stop.pointee = true
                } else {
                    self.isPressed = self.bounds.contains(point)
                    self.applyTheme()
                }
            case .leftMouseUp:
                clicked = self.bounds.contains(point)
                self.isPressed = false
                self.applyTheme()
                stop.pointee = true
            default:
                break
            }
        }
        isPressed = false
        applyTheme()

        if !dragged && clicked {
            onClick(modifiers)
        }
    }

    private func beginFileDrag(url: URL, event: NSEvent, fallbackIcon: NSImage?) {
        let preview: NSImage
        if let rep = bitmapImageRepForCachingDisplay(in: bounds) {
            cacheDisplay(in: bounds, to: rep)
            let image = NSImage(size: bounds.size)
            image.addRepresentation(rep)
            preview = image
        } else {
            preview = fallbackIcon ?? NSWorkspace.shared.icon(forFile: url.path)
        }
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        item.setDraggingFrame(bounds, contents: preview)
        let session = beginDraggingSession(with: [item], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = false
    }
}

private final class HoverIconButton: InteractiveThemedView {
    var actionHandler: (() -> Void)?
    private let iconView = NSImageView()

    init(symbolName: String, pointSize: CGFloat = 10.5) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous
        iconView.imageScaling = .scaleNone
        iconView.image = PanelTheme.symbol(symbolName, size: pointSize, weight: .semibold)
        addSubview(iconView)
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        iconView.frame = bounds
    }

    override func mouseDown(with event: NSEvent) {
        trackClickOrDrag(downEvent: event) { _ in self.actionHandler?() }
    }

    override func applyTheme() {
        let theme = PanelTheme(appearance: effectiveAppearance)
        if isPressed {
            layer?.backgroundColor = theme.color(\.selection).cgColor
            iconView.contentTintColor = theme.color(\.accentText)
        } else if isHovered {
            layer?.backgroundColor = theme.color(\.hover).cgColor
            iconView.contentTintColor = theme.color(\.text)
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            iconView.contentTintColor = theme.color(\.mute)
        }
    }
}

private final class ThemedPrimaryButton: InteractiveThemedView {
    var actionHandler: (() -> Void)?
    private let label = NSTextField(labelWithString: "")

    init(title: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        label.stringValue = title
        label.font = .systemFont(ofSize: 11.5, weight: .semibold)
        label.alignment = .center
        addSubview(label)
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        label.frame = NSRect(x: 8, y: floor((bounds.height - 15) / 2), width: max(0, bounds.width - 16), height: 15)
    }

    override func mouseDown(with event: NSEvent) {
        trackClickOrDrag(downEvent: event) { _ in self.actionHandler?() }
    }

    override func applyTheme() {
        let theme = PanelTheme(appearance: effectiveAppearance)
        let alpha: CGFloat = isPressed ? 0.82 : (isHovered ? 0.92 : 1.0)
        layer?.backgroundColor = theme.color(\.accent).withAlphaComponent(alpha).cgColor
        label.textColor = theme.color(\.onAccent)
    }
}

private final class SearchBoxView: InteractiveThemedView {
    var onRequestFocus: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)?

    override var needsPanelToBecomeKey: Bool { true }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHoverChanged?(false)
    }

    override func mouseDown(with event: NSEvent) {
        onRequestFocus?()
    }
}

private final class InlineSearchTextField: NSTextField {
    var onRequestFocus: (() -> Void)?

    override var needsPanelToBecomeKey: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        onRequestFocus?()
        super.mouseDown(with: event)
    }
}

// MARK: - 目录行与搜索结果行

private final class ThemedFolderRow: InteractiveThemedView {
    let folderURL: URL
    let isFinderSection: Bool
    var actionHandler: (() -> Void)?

    private let iconBadge = NSView()
    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let chevronView = NSImageView()
    private let divider = NSView()

    init(frame: NSRect, url: URL, title: String, symbol: String, isFinderSection: Bool, showsDivider: Bool) {
        self.folderURL = url
        self.isFinderSection = isFinderSection
        super.init(frame: frame)
        wantsLayer = true
        let abbreviated = (url.path as NSString).abbreviatingWithTildeInPath
        toolTip = String(format: NSLocalizedString("%@（点击切换，或拖入对话框）", comment: ""), abbreviated)

        iconBadge.wantsLayer = true
        iconBadge.layer?.cornerRadius = 6
        iconBadge.layer?.cornerCurve = .continuous
        iconBadge.frame = NSRect(x: 10, y: 6, width: 22, height: 22)
        addSubview(iconBadge)

        iconView.image = PanelTheme.symbol(symbol, size: 11)
        iconView.imageScaling = .scaleNone
        iconView.frame = iconBadge.bounds
        iconBadge.addSubview(iconView)

        nameLabel.stringValue = title
        nameLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.frame = NSRect(x: 40, y: 9, width: max(40, frame.width - 66), height: 16)
        addSubview(nameLabel)

        chevronView.image = PanelTheme.symbol("arrow.up.right", size: 10, weight: .semibold)
        chevronView.imageScaling = .scaleNone
        chevronView.frame = NSRect(x: frame.width - 24, y: 10, width: 14, height: 14)
        chevronView.isHidden = true
        addSubview(chevronView)

        divider.wantsLayer = true
        divider.frame = NSRect(x: 40, y: 0, width: max(0, frame.width - 40), height: 1)
        divider.isHidden = !showsDivider
        addSubview(divider)

        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func mouseDown(with event: NSEvent) {
        trackClickOrDrag(downEvent: event, dragURL: { self.folderURL }) { _ in
            self.actionHandler?()
        }
    }

    override func applyTheme() {
        let theme = PanelTheme(appearance: effectiveAppearance)
        if isPressed {
            layer?.backgroundColor = theme.color(\.selection).cgColor
        } else if isHovered {
            layer?.backgroundColor = theme.color(\.hover).cgColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
        }
        let accentActive = isFinderSection || isHovered
        iconBadge.layer?.backgroundColor = theme.color(accentActive ? \.selection : \.hover).cgColor
        iconView.contentTintColor = theme.color(accentActive ? \.accentText : \.mute)
        nameLabel.textColor = theme.color(\.text)
        chevronView.contentTintColor = theme.color(\.accentText)
        chevronView.isHidden = !isHovered
        divider.layer?.backgroundColor = theme.color(\.border).cgColor
    }
}

private enum InlineSearchIconCache {
    private static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 200
        return c
    }()

    static func icon(for item: QuickSearchResultItem) -> NSImage {
        let key: NSString = (item.isDirectory && !item.isPackage) ? "__dir__" : (item.isPackage ? item.path as NSString : "__file__")
        if let cached = cache.object(forKey: key) { return cached }
        let image: NSImage = (item.isDirectory && !item.isPackage)
            ? NSWorkspace.shared.icon(for: .folder)
            : (item.isPackage ? NSWorkspace.shared.icon(forFile: item.path) : NSWorkspace.shared.icon(for: .data))
        image.size = NSSize(width: 22, height: 22)
        cache.setObject(image, forKey: key)
        return image
    }
}

/// 内嵌快速搜索结果行：复刻 QuickSearchResultRow 视觉（匹配词主题色高亮、左侧选中指示条、支持拖入与右键）。
private final class InlineSearchResultRow: InteractiveThemedView {
    let item: QuickSearchResultItem
    let dialogKind: FileDialogNavigation.Kind
    private let highlightTerms: [String]
    var isSelected: Bool { didSet { applyTheme() } }
    var onActivate: ((QuickSearchResultItem, _ directoryOnly: Bool) -> Void)?
    var onCopyPath: ((QuickSearchResultItem) -> Void)?

    private let selectionBar = NSView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let pathLabel = NSTextField(labelWithString: "")
    private let exactBadge = NSTextField(labelWithString: "")
    private let divider = NSView()

    init(
        frame: NSRect,
        item: QuickSearchResultItem,
        dialogKind: FileDialogNavigation.Kind,
        highlightTerms: [String],
        isSelected: Bool,
        showsDivider: Bool
    ) {
        self.item = item
        self.dialogKind = dialogKind
        self.highlightTerms = highlightTerms
        self.isSelected = isSelected
        super.init(frame: frame)
        wantsLayer = true
        toolTip = item.path

        selectionBar.wantsLayer = true
        selectionBar.layer?.cornerRadius = 1.5
        selectionBar.frame = NSRect(x: 2, y: 8, width: 3, height: frame.height - 16)
        addSubview(selectionBar)

        let iconView = NSImageView(frame: NSRect(x: 11, y: 11, width: 22, height: 22))
        iconView.image = InlineSearchIconCache.icon(for: item)
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        let hasExactBadge = (item.kind == .exactPath)
        let textX: CGFloat = 41
        let textW = max(40, frame.width - textX - (hasExactBadge ? 64 : 10))

        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.frame = NSRect(x: textX, y: 22, width: textW, height: 17)
        addSubview(nameLabel)

        pathLabel.stringValue = item.displayParentPath
        pathLabel.font = .systemFont(ofSize: 11)
        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.frame = NSRect(x: textX, y: 5, width: textW, height: 14)
        addSubview(pathLabel)

        if hasExactBadge {
            exactBadge.stringValue = NSLocalizedString("路径直达", comment: "")
            exactBadge.font = .systemFont(ofSize: 10, weight: .semibold)
            exactBadge.alignment = .center
            exactBadge.wantsLayer = true
            exactBadge.layer?.cornerRadius = 8
            exactBadge.layer?.masksToBounds = true
            exactBadge.frame = NSRect(x: frame.width - 58, y: 14, width: 50, height: 16)
            addSubview(exactBadge)
        } else {
            exactBadge.isHidden = true
        }

        divider.wantsLayer = true
        divider.frame = NSRect(x: 0, y: 0, width: frame.width, height: 1)
        divider.isHidden = !showsDivider
        addSubview(divider)

        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func mouseDown(with event: NSEvent) {
        trackClickOrDrag(
            downEvent: event,
            dragURL: { QuickSearchFileTarget.draggableURL(for: self.item) },
            fallbackDragIcon: { InlineSearchIconCache.icon(for: self.item) }
        ) { modifiers in
            self.onActivate?(self.item, modifiers.contains(.command))
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let theme = PanelTheme(appearance: effectiveAppearance)
        if isSelected {
            if let grad = theme.palette.accentGradient?.resolved(for: theme.appearance) {
                let alpha: CGFloat = theme.isDark ? 0.19 : 0.13
                if let linear = NSGradient(starting: grad.start.withAlphaComponent(alpha), ending: grad.end.withAlphaComponent(alpha)) {
                    linear.draw(in: bounds, angle: 0)
                    return
                }
            }
            theme.color(\.selection).setFill()
            bounds.fill()
        } else if isHovered {
            theme.color(\.hover).setFill()
            bounds.fill()
        }
    }

    override func applyTheme() {
        let theme = PanelTheme(appearance: effectiveAppearance)
        selectionBar.isHidden = !isSelected
        selectionBar.layer?.backgroundColor = theme.color(\.accent).cgColor
        nameLabel.attributedStringValue = highlightedTitle(theme: theme)
        pathLabel.textColor = theme.color(\.mute)
        if !exactBadge.isHidden {
            exactBadge.textColor = theme.okText
            exactBadge.layer?.backgroundColor = theme.okBackground.cgColor
        }
        divider.layer?.backgroundColor = theme.color(\.border).cgColor
        needsDisplay = true
    }

    private func highlightedTitle(theme: PanelTheme) -> NSAttributedString {
        let raw = item.localizedDisplayName ?? item.name
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingMiddle
        let attributed = NSMutableAttributedString(string: raw, attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
            .foregroundColor: theme.color(\.text),
            .paragraphStyle: paragraph,
        ])
        if !highlightTerms.isEmpty {
            let boldFont = NSFont.systemFont(ofSize: 12.5, weight: .bold)
            let accentText = theme.color(\.accentText)
            for range in QuickSearchEngine.highlightRanges(in: raw, terms: highlightTerms) {
                attributed.addAttributes([.font: boldFont, .foregroundColor: accentText], range: NSRange(range, in: raw))
            }
        }
        return attributed
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let isFolder = item.isDirectory && !item.isPackage
        if dialogKind == .open && !isFolder {
            addMenuItem(to: menu, titleKey: "在对话框中选中", action: #selector(handleSelect))
            addMenuItem(to: menu, titleKey: "跳转到所在目录", action: #selector(handleSelectParent))
        } else {
            addMenuItem(to: menu, titleKey: "跳转到此目录", action: #selector(handleSelect))
        }
        menu.addItem(.separator())
        addMenuItem(to: menu, titleKey: "复制路径", action: #selector(handleCopyPath))
        return menu
    }

    private func addMenuItem(to menu: NSMenu, titleKey: String, action: Selector) {
        let entry = NSMenuItem(title: NSLocalizedString(titleKey, comment: ""), action: action, keyEquivalent: "")
        entry.target = self
        menu.addItem(entry)
    }

    @objc private func handleSelect() { onActivate?(item, false) }
    @objc private func handleSelectParent() { onActivate?(item, true) }
    @objc private func handleCopyPath() { onCopyPath?(item) }
}

// MARK: - 主悬浮面板（遵循 FinderRight FRTheme 视觉体系）

/// 贴在系统打开/保存窗口旁的轻量悬浮窗：
/// - 视觉复用 FinderRight 主题色、卡片层次、图标胶囊与匹配词高亮，实时跟随 9 套主题与深浅外观；
/// - 平时非激活不抢焦点，展示访达窗口与常用目录（支持点击与拖入）；
/// - 点击搜索框或按快速搜索快捷键时原地激活搜索，直接复用快速搜索引擎定位文件与目录。
final class FileDialogFolderPanel: NSPanel, NSTextFieldDelegate, NSWindowDelegate {
    struct Sections: Equatable {
        let finder: [URL]
        let favorites: [URL]
        let searchShortcutHint: String?

        init(finder: [URL], favorites: [URL], searchShortcutHint: String? = nil) {
            self.finder = finder
            self.favorites = favorites
            self.searchShortcutHint = searchShortcutHint
        }

        var isEmpty: Bool { finder.isEmpty && favorites.isEmpty }
    }

    private static let panelWidth: CGFloat = 276
    private static let horizontalPadding: CGFloat = 12
    private static let topPadding: CGFloat = 11
    private static let bottomPadding: CGFloat = 9
    private static let headerHeight: CGFloat = 24
    private static let searchHeight: CGFloat = 32
    private static let footerHeight: CGFloat = 18
    private static let folderRowHeight: CGFloat = 34
    private static let sectionHeaderHeight: CGFloat = 24
    private static let searchRowHeight: CGFloat = 44
    private static let maxPanelHeight: CGFloat = 420

    private let indexService: FileSearchIndexService
    private let config: SharedConfig
    private let homePath: String
    private let searchQueue = DispatchQueue(label: "com.finderright.file-dialog.search", qos: .userInteractive)
    private let generationLock = NSLock()
    private var latestGeneration: UInt64 = 0
    private var pendingSearchWork: DispatchWorkItem?
    private var cancellables = Set<AnyCancellable>()
    private var focusRetryWork: DispatchWorkItem?
    private var themeObserver: NSObjectProtocol?

    private(set) var isSearchFocused = false
    private var isSearchBoxHovered = false
    private var kind: FileDialogNavigation.Kind?
    private var lastDialogBounds: CGRect?
    private var sections = Sections(finder: [], favorites: [])
    private var query = ""
    private var searchMode: QuickSearchMode = .favorites
    private var searchResults: [QuickSearchResultItem] = []
    private var selectedResultId: String?
    private var folderRows: [ThemedFolderRow] = []
    private var resultRows: [InlineSearchResultRow] = []
    private var sectionLabels: [NSTextField] = []
    private var sectionDividers: [NSView] = []
    private weak var emptyStateLabel: NSTextField?
    private weak var emptyStateIcon: NSImageView?
    private weak var enableIndexButton: ThemedPrimaryButton?

    // 常驻界面骨架：更新位置、主题和结果列表时不重建输入框，避免打断打字与中文输入法。
    private let surfaceView = ThemedPanelSurfaceView()
    private let headerIconBox = NSView()
    private let headerIconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let modeChip = NSTextField(labelWithString: "")
    private let closeButton = HoverIconButton(symbolName: "xmark", pointSize: 10)
    private let searchBox = SearchBoxView()
    private let searchIcon = NSImageView()
    private let searchField = InlineSearchTextField()
    private let shortcutChip = NSTextField(labelWithString: "")
    private let clearButton = HoverIconButton(symbolName: "xmark.circle.fill", pointSize: 12)
    private let cardContainer = NSView()
    private let scrollView = NSScrollView()
    private let brandIcon = NSImageView()
    private let brandLabel = NSTextField(labelWithString: "FinderRight")
    private let footerRightLabel = NSTextField(labelWithString: "")
    private let footerHintLabel = NSTextField(labelWithString: "")

    var pickedTarget: ((FileDialogNavigation.Target, _ fromKeyboardFocus: Bool) -> Void)?
    var dismissed: (() -> Void)?
    var onRestoreDialogFocus: (() -> Void)?

    // 配合 becomesKeyOnlyIfNeeded = true：点目录按钮不抢原对话框焦点，只有点搜索框或按快捷键时才成为 key window。
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(
        indexService: FileSearchIndexService = .shared,
        config: SharedConfig = .shared,
        homePath: String = IPCBridge.realUserHomeDirectory.path
    ) {
        self.indexService = indexService
        self.config = config
        self.homePath = homePath
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: 140),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = NSWindow.Level(rawValue: NSWindow.Level.modalPanel.rawValue + 1)
        isOpaque = false
        backgroundColor = .clear
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        hasShadow = true
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        delegate = self
        setupChrome()
        bindIndexUpdates()
        bindThemeUpdates()
    }

    deinit {
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    private func setupChrome() {
        surfaceView.onAppearanceChanged = { [weak self] in self?.applyTheme() }

        headerIconBox.wantsLayer = true
        headerIconBox.layer?.cornerRadius = 6
        headerIconBox.layer?.cornerCurve = .continuous
        headerIconView.imageScaling = .scaleNone
        headerIconBox.addSubview(headerIconView)
        surfaceView.addSubview(headerIconBox)

        titleLabel.stringValue = NSLocalizedString("目录跳转", comment: "")
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        surfaceView.addSubview(titleLabel)

        modeChip.font = .systemFont(ofSize: 10.5, weight: .semibold)
        modeChip.alignment = .center
        modeChip.wantsLayer = true
        modeChip.layer?.cornerRadius = 8
        modeChip.layer?.masksToBounds = true
        surfaceView.addSubview(modeChip)

        closeButton.toolTip = NSLocalizedString("隐藏此窗口的目录条", comment: "")
        closeButton.actionHandler = { [weak self] in self?.dismissed?() }
        surfaceView.addSubview(closeButton)

        searchBox.wantsLayer = true
        searchBox.layer?.cornerRadius = 8
        searchBox.layer?.cornerCurve = .continuous
        searchBox.layer?.borderWidth = 1
        searchBox.onRequestFocus = { [weak self] in self?.focusSearch() }
        searchBox.onHoverChanged = { [weak self] hovered in
            self?.isSearchBoxHovered = hovered
            self?.updateSearchBoxAppearance()
        }

        searchIcon.image = PanelTheme.symbol("magnifyingglass", size: 12)
        searchIcon.imageScaling = .scaleNone
        searchBox.addSubview(searchIcon)

        searchField.isEditable = true
        searchField.isSelectable = true
        searchField.isBordered = false
        searchField.isBezeled = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = .systemFont(ofSize: 12.5)
        searchField.lineBreakMode = .byTruncatingHead
        searchField.usesSingleLineMode = true
        searchField.cell?.usesSingleLineMode = true
        searchField.cell?.wraps = false
        searchField.cell?.isScrollable = true
        searchField.delegate = self
        searchField.onRequestFocus = { [weak self] in self?.focusSearch() }
        searchBox.addSubview(searchField)

        shortcutChip.font = .systemFont(ofSize: 10, weight: .medium)
        shortcutChip.alignment = .center
        shortcutChip.wantsLayer = true
        shortcutChip.layer?.cornerRadius = 5
        shortcutChip.layer?.cornerCurve = .continuous
        shortcutChip.layer?.masksToBounds = true
        searchBox.addSubview(shortcutChip)

        clearButton.toolTip = NSLocalizedString("清空输入", comment: "")
        clearButton.actionHandler = { [weak self] in self?.clearSearch(keepFocus: true) }
        clearButton.isHidden = true
        searchBox.addSubview(clearButton)
        surfaceView.addSubview(searchBox)

        cardContainer.wantsLayer = true
        cardContainer.layer?.cornerRadius = 12
        cardContainer.layer?.cornerCurve = .continuous
        cardContainer.layer?.masksToBounds = true
        cardContainer.layer?.borderWidth = 1

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
        cardContainer.addSubview(scrollView)
        surfaceView.addSubview(cardContainer)

        brandIcon.image = NSApp.applicationIconImage
        brandIcon.imageScaling = .scaleProportionallyUpOrDown
        surfaceView.addSubview(brandIcon)

        brandLabel.font = .systemFont(ofSize: 10.5)
        surfaceView.addSubview(brandLabel)

        footerRightLabel.stringValue = NSLocalizedString("点击或拖入", comment: "")
        footerRightLabel.font = .systemFont(ofSize: 10.5)
        footerRightLabel.alignment = .right
        surfaceView.addSubview(footerRightLabel)

        footerHintLabel.font = .systemFont(ofSize: 10.5)
        footerHintLabel.lineBreakMode = .byTruncatingTail
        footerHintLabel.isHidden = true
        surfaceView.addSubview(footerHintLabel)

        contentView = surfaceView
        applyTheme()
    }

    private func bindThemeUpdates() {
        themeObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.isVisible else { return }
            self.applyTheme()
        }
    }

    private func bindIndexUpdates() {
        indexService.$indexRevision
            .dropFirst()
            .debounce(for: .milliseconds(250), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.isVisible, self.isShowingSearchResults, self.searchMode == .files else { return }
                self.runSearch(for: self.query, immediate: true)
            }
            .store(in: &cancellables)

        indexService.$isEnabled
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.isVisible, self.isShowingSearchResults else { return }
                self.runSearch(for: self.query, immediate: true)
            }
            .store(in: &cancellables)

        indexService.$state
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.isVisible, self.isShowingSearchResults, self.searchResults.isEmpty else { return }
                self.rebuildListContent()
            }
            .store(in: &cancellables)
    }

    private var isShowingSearchResults: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var selectedSearchItem: QuickSearchResultItem? {
        if let selectedResultId, let matched = searchResults.first(where: { $0.id == selectedResultId }) {
            return matched
        }
        return searchResults.first
    }

    // MARK: - 主题应用

    private func applyTheme() {
        let theme = PanelTheme(appearance: surfaceView.effectiveAppearance)
        surfaceView.needsDisplay = true

        headerIconBox.layer?.backgroundColor = theme.color(\.selection).cgColor
        headerIconView.contentTintColor = theme.color(\.accentText)
        titleLabel.textColor = theme.color(\.text)
        modeChip.textColor = theme.color(\.accentText)
        modeChip.layer?.backgroundColor = theme.color(\.selection).cgColor
        closeButton.applyTheme()

        searchBox.layer?.backgroundColor = theme.color(\.field).cgColor
        searchField.textColor = theme.color(\.text)
        updateSearchPlaceholder(theme: theme)
        updateSearchBoxAppearance(theme: theme)
        shortcutChip.textColor = theme.color(\.mute)
        shortcutChip.layer?.backgroundColor = theme.color(\.hover).cgColor
        clearButton.applyTheme()

        cardContainer.layer?.backgroundColor = theme.color(\.card).cgColor
        cardContainer.layer?.borderColor = theme.color(\.border).cgColor

        let mute = theme.color(\.mute)
        brandLabel.textColor = mute
        footerRightLabel.textColor = mute.withAlphaComponent(0.8)
        footerHintLabel.textColor = mute

        let border = theme.color(\.border).cgColor
        for label in sectionLabels { label.textColor = mute }
        for line in sectionDividers { line.layer?.backgroundColor = border }
        for row in folderRows { row.applyTheme() }
        for row in resultRows { row.applyTheme() }
        emptyStateLabel?.textColor = mute
        emptyStateIcon?.contentTintColor = mute.withAlphaComponent(0.75)
        enableIndexButton?.applyTheme()
    }

    private func updateSearchBoxAppearance(theme: PanelTheme? = nil) {
        let t = theme ?? PanelTheme(appearance: surfaceView.effectiveAppearance)
        if isSearchFocused {
            searchBox.layer?.borderWidth = 1.5
            searchBox.layer?.borderColor = t.color(\.accent).cgColor
            searchIcon.contentTintColor = t.color(\.accentText)
        } else if isSearchBoxHovered {
            searchBox.layer?.borderWidth = 1
            searchBox.layer?.borderColor = t.color(\.text).withAlphaComponent(0.25).cgColor
            searchIcon.contentTintColor = t.color(\.mute)
        } else {
            searchBox.layer?.borderWidth = 1
            searchBox.layer?.borderColor = t.color(\.fieldBorder).cgColor
            searchIcon.contentTintColor = t.color(\.mute)
        }
    }

    private func updateSearchPlaceholder(theme: PanelTheme) {
        guard let kind else { return }
        let raw = kind == .open
            ? NSLocalizedString("搜索文件或输入路径…", comment: "")
            : NSLocalizedString("搜索目录或输入路径…", comment: "")
        searchField.placeholderAttributedString = NSAttributedString(string: raw, attributes: [
            .font: NSFont.systemFont(ofSize: 12.5),
            .foregroundColor: theme.color(\.mute).withAlphaComponent(0.85),
        ])
    }

    private func updateHeaderSymbolAndChip() {
        let symbol = isShowingSearchResults
            ? (searchMode == .path ? "arrow.right.circle" : "magnifyingglass")
            : "folder.fill"
        headerIconView.image = PanelTheme.symbol(symbol, size: 11, weight: .semibold)
        if let kind {
            modeChip.stringValue = kind == .open ? NSLocalizedString("打开", comment: "") : NSLocalizedString("保存", comment: "")
        }
    }

    // MARK: - 展示与焦点管理

    func display(kind: FileDialogNavigation.Kind, bounds: CGRect, sections newSections: Sections?) {
        let kindChanged = self.kind != kind
        let sectionsChanged = newSections != nil && newSections != self.sections
        self.kind = kind
        self.lastDialogBounds = bounds
        if let newSections { self.sections = newSections }

        if kindChanged { updateHeaderSymbolAndChip() }
        if sectionsChanged || kindChanged { updateSearchFieldDecorations() }

        let needsRebuild = kindChanged || (sectionsChanged && !isShowingSearchResults) || scrollView.documentView == nil
        if needsRebuild {
            rebuildListContent()
        }
        applyFrame(for: bounds)
        if !isVisible {
            if !needsRebuild { applyTheme() }
            orderFrontRegardless()
        }
    }

    func dismissBar() {
        cancelPendingSearch()
        focusRetryWork?.cancel()
        focusRetryWork = nil
        isSearchFocused = false
        isSearchBoxHovered = false
        makeFirstResponder(nil)
        orderOut(nil)
        kind = nil
        lastDialogBounds = nil
        sections = Sections(finder: [], favorites: [])
        query = ""
        searchField.stringValue = ""
        searchResults = []
        selectedResultId = nil
        folderRows = []
        resultRows = []
        sectionLabels = []
        sectionDividers = []
        scrollView.documentView = nil
    }

    /// 聚焦到贴边悬浮窗内的搜索框（鼠标点击搜索框或按快速搜索快捷键时调用）。
    /// 后台 .accessory 应用必须激活自身才能让系统与输入法把键盘事件稳定路由到本搜索框。
    func focusSearch() {
        isSearchFocused = true
        updateSearchBoxAppearance()
        activateSearchEditorIfNeeded()

        focusRetryWork?.cancel()
        let retry = DispatchWorkItem { [weak self] in
            guard let self, self.isVisible, self.isSearchFocused else { return }
            self.activateSearchEditorIfNeeded()
        }
        focusRetryWork = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: retry)
    }

    private func activateSearchEditorIfNeeded() {
        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }
        if !isKeyWindow {
            makeKeyAndOrderFront(nil)
        }
        if searchField.currentEditor() == nil {
            makeFirstResponder(searchField)
            if let editor = searchField.currentEditor() {
                editor.selectedRange = NSRange(location: searchField.stringValue.utf16.count, length: 0)
            }
        }
    }

    /// 结束搜索输入并归还焦点给系统文件对话框，保持悬浮窗贴边不消失。
    func endSearchFocus(clearQuery: Bool, restoreDialogFocus: Bool) {
        focusRetryWork?.cancel()
        focusRetryWork = nil
        if clearQuery { clearSearch(keepFocus: false) }
        isSearchFocused = false
        makeFirstResponder(nil)
        updateSearchBoxAppearance()
        if isKeyWindow { resignKey() }
        if restoreDialogFocus { onRestoreDialogFocus?() }
    }

    func windowDidResignKey(_ notification: Notification) {
        focusRetryWork?.cancel()
        focusRetryWork = nil
        isSearchFocused = false
        updateSearchBoxAppearance()
    }

    // MARK: - 键盘与鼠标事件路由

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            let pointInSearchBox = searchBox.convert(event.locationInWindow, from: nil)
            let hitClear = !clearButton.isHidden && clearButton.frame.contains(pointInSearchBox)
            if searchBox.bounds.contains(pointInSearchBox) && !hitClear {
                focusSearch()
            }
        }
        if event.type == .keyDown, handleKeyDown(event) { return }
        super.sendEvent(event)
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        let editor = firstResponder as? NSTextView
        if editor?.hasMarkedText() == true { return false }

        if FinderShortcutInterceptor.shared.matchesQuickSearchShortcut(event) {
            if !event.isARepeat { endSearchFocus(clearQuery: false, restoreDialogFocus: true) }
            return true
        }

        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let lower = event.charactersIgnoringModifiers?.lowercased()

        if mods == .control {
            if lower == "n" { moveSelection(delta: 1); return true }
            if lower == "p" { moveSelection(delta: -1); return true }
        }
        if mods == .command && (event.keyCode == 36 || event.keyCode == 76) {
            submitSelectedSearchResult(directoryOnly: true)
            return true
        }
        if mods == .command && (event.keyCode == 8 || lower == "c"),
           (editor?.selectedRange().length ?? 0) == 0,
           let item = selectedSearchItem {
            copyPath(item)
            return true
        }
        if mods == .command && (event.keyCode == 13 || lower == "w") {
            endSearchFocus(clearQuery: false, restoreDialogFocus: true)
            return true
        }
        return false
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        let editor = searchField.currentEditor() as? NSTextView
        guard editor?.hasMarkedText() != true else { return }
        applyQueryChange(searchField.stringValue, immediate: false)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if textView.hasMarkedText() { return false }
        switch commandSelector {
        case #selector(NSResponder.moveUp(_:)):
            moveSelection(delta: -1); return true
        case #selector(NSResponder.moveDown(_:)):
            moveSelection(delta: 1); return true
        case #selector(NSResponder.insertTab(_:)):
            return handleTabCompletion()
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            submitSelectedSearchResult(directoryOnly: NSApp.currentEvent?.modifierFlags.contains(.command) == true)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            if !query.isEmpty { clearSearch(keepFocus: true) }
            else { endSearchFocus(clearQuery: false, restoreDialogFocus: true) }
            return true
        default:
            return false
        }
    }

    // MARK: - 内嵌快速搜索

    private func applyQueryChange(_ newValue: String, immediate: Bool) {
        query = newValue
        updateSearchFieldDecorations()
        if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            cancelPendingSearch()
            searchMode = .favorites
            searchResults = []
            selectedResultId = nil
            updateHeaderSymbolAndChip()
            rebuildListContent()
            relayoutForCurrentDialog()
            return
        }
        runSearch(for: newValue, immediate: immediate)
    }

    private func clearSearch(keepFocus: Bool) {
        searchField.stringValue = ""
        applyQueryChange("", immediate: true)
        if keepFocus && isVisible { focusSearch() }
    }

    private func cancelPendingSearch() {
        generationLock.lock()
        latestGeneration &+= 1
        pendingSearchWork?.cancel()
        pendingSearchWork = nil
        generationLock.unlock()
    }

    private func isCancelled(_ generation: UInt64) -> Bool {
        generationLock.lock()
        defer { generationLock.unlock() }
        return latestGeneration != generation
    }

    private func runSearch(for rawQuery: String, immediate: Bool) {
        generationLock.lock()
        latestGeneration &+= 1
        let gen = latestGeneration
        pendingSearchWork?.cancel()
        pendingSearchWork = nil
        generationLock.unlock()

        let mode = QuickSearchEngine.mode(for: rawQuery)
        let favorites = sections.favorites.map(\.path)
        let home = homePath
        let service = indexService
        let usageStore = config.quickSearchUsage
        let pinnedPaths = config.quickSearchPinnedPaths

        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isCancelled(gen) else { return }
            let cancelled: () -> Bool = { [weak self] in self?.isCancelled(gen) ?? true }
            let usage = mode == .path ? QuickSearchUsage() : usageStore.snapshot()
            let result = FileDialogNavigation.search(
                query: rawQuery,
                home: home,
                favoriteDirectories: favorites,
                pinnedPaths: pinnedPaths,
                usage: usage,
                recallScope: mode == .files && !usage.entries.isEmpty ? service.recallScope : nil,
                isCancelled: cancelled,
                indexSearch: { q, limit in
                    service.searchWithRevision(query: q, limit: limit, isCancelled: cancelled).matches
                },
                limit: 30
            )
            guard !cancelled() else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isCancelled(gen) else { return }
                self.searchMode = result.mode
                self.searchResults = result.items
                if !result.items.contains(where: { $0.id == self.selectedResultId }) {
                    self.selectedResultId = result.items.first?.id
                }
                self.updateHeaderSymbolAndChip()
                self.rebuildListContent()
                self.relayoutForCurrentDialog()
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
    }

    private func handleTabCompletion() -> Bool {
        guard isShowingSearchResults, searchMode == .path,
              let completed = QuickSearchEngine.tabCompletionPath(
                  for: query, home: homePath, selectedItem: selectedSearchItem
              ) else { return false }
        searchField.stringValue = completed
        if let editor = searchField.currentEditor() {
            editor.selectedRange = NSRange(location: completed.utf16.count, length: 0)
        }
        applyQueryChange(completed, immediate: true)
        return true
    }

    private func moveSelection(delta: Int) {
        guard isShowingSearchResults, !searchResults.isEmpty else { return }
        let ids = searchResults.map(\.id)
        let nextIndex = selectedResultId.flatMap { ids.firstIndex(of: $0) }.map { max(0, min(ids.count - 1, $0 + delta)) }
            ?? (delta >= 0 ? 0 : ids.count - 1)
        selectedResultId = ids[nextIndex]
        for row in resultRows { row.isSelected = (row.item.id == selectedResultId) }
        if nextIndex < resultRows.count {
            resultRows[nextIndex].scrollToVisible(resultRows[nextIndex].bounds)
        }
        updateFooterText()
    }

    private func submitSelectedSearchResult(directoryOnly: Bool) {
        guard isShowingSearchResults, let item = selectedSearchItem else { return }
        activateSearchItem(item, directoryOnly: directoryOnly)
    }

    private func activateSearchItem(_ item: QuickSearchResultItem, directoryOnly: Bool) {
        guard let kind else { return }
        guard let target = FileDialogNavigation.target(forPath: item.path, in: kind, directoryOnly: directoryOnly) else {
            ClipboardToast.show(message: NSLocalizedString("目标文件已不存在或已被移动", comment: ""), style: .failure)
            return
        }
        let wasKey = isKeyWindow || isSearchFocused
        let pathToRecord = target.url.path
        searchQueue.async { [store = config.quickSearchUsage] in store.record(pathToRecord) }
        endSearchFocus(clearQuery: true, restoreDialogFocus: false)
        pickedTarget?(target, wasKey)
    }

    private func copyPath(_ item: QuickSearchResultItem) {
        config.reload()
        let formatted = PathFormatter.string(
            for: [URL(fileURLWithPath: item.path, isDirectory: item.isDirectory)],
            format: config.copyPathFormat,
            home: homePath
        )
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(formatted, forType: .string) {
            ClipboardToast.showCopied()
        } else {
            ClipboardToast.show(message: NSLocalizedString("无法写入剪贴板", comment: ""), style: .failure)
        }
    }

    // MARK: - 布局与内容渲染

    private func relayoutForCurrentDialog() {
        guard let bounds = lastDialogBounds else { return }
        applyFrame(for: bounds)
    }

    private func applyFrame(for dialogBounds: CGRect) {
        guard let first = NSScreen.screens.first else { return }
        let rect = QuickLookBarLayout.appKitWindowFrame(fromAXFrame: dialogBounds, primaryScreenHeight: first.frame.height)
        let screen = NSScreen.screens.max { $0.frame.intersection(rect).area < $1.frame.intersection(rect).area } ?? first

        let size = preferredSize()
        let frame = FileDialogNavigation.frame(dialog: rect, visible: screen.visibleFrame, size: size)
        let resized = self.frame.size != frame.size
        if self.frame != frame { setFrame(frame, display: true) }
        layoutChrome(size: frame.size)
        if resized { invalidateShadow() }
    }

    private func preferredSize() -> CGSize {
        let cardHeight = measureCardContentHeight()
        let total = Self.topPadding + Self.headerHeight + 10 + Self.searchHeight + 10 + cardHeight + 8 + Self.footerHeight + Self.bottomPadding
        return CGSize(width: Self.panelWidth, height: max(156, min(Self.maxPanelHeight, total)))
    }

    private func measureCardContentHeight() -> CGFloat {
        if isShowingSearchResults {
            if searchResults.isEmpty { return (!indexService.isEnabled && searchMode == .files) ? 94 : 68 }
            return CGFloat(searchResults.count) * Self.searchRowHeight
        }
        if sections.isEmpty { return 64 }
        var height: CGFloat = 0
        if !sections.finder.isEmpty { height += Self.sectionHeaderHeight + CGFloat(sections.finder.count) * Self.folderRowHeight }
        if !sections.favorites.isEmpty {
            if !sections.finder.isEmpty { height += 1 }
            height += Self.sectionHeaderHeight + CGFloat(sections.favorites.count) * Self.folderRowHeight
        }
        return height
    }

    private func layoutChrome(size: CGSize) {
        let pad = Self.horizontalPadding
        let contentW = size.width - pad * 2
        surfaceView.frame = NSRect(origin: .zero, size: size)

        let headerY = size.height - Self.topPadding - Self.headerHeight
        headerIconBox.frame = NSRect(x: pad, y: headerY + 1, width: 22, height: 22)
        headerIconView.frame = headerIconBox.bounds

        titleLabel.sizeToFit()
        let titleW = min(ceil(titleLabel.frame.width), 92)
        titleLabel.frame = NSRect(x: pad + 30, y: headerY + 4, width: titleW, height: 17)

        modeChip.sizeToFit()
        let chipW = max(36, ceil(modeChip.frame.width) + 14)
        modeChip.frame = NSRect(x: pad + 30 + titleW + 7, y: headerY + 4, width: chipW, height: 16)
        closeButton.frame = NSRect(x: size.width - pad - 22, y: headerY + 1, width: 22, height: 22)

        let searchY = headerY - 10 - Self.searchHeight
        searchBox.frame = NSRect(x: pad, y: searchY, width: contentW, height: Self.searchHeight)
        searchIcon.frame = NSRect(x: 9, y: 9, width: 14, height: 14)

        let trailingReserved: CGFloat
        if !query.isEmpty {
            trailingReserved = 28
        } else if let hint = sections.searchShortcutHint, !hint.isEmpty {
            shortcutChip.sizeToFit()
            let chipWidth = max(34, min(58, ceil(shortcutChip.frame.width) + 10))
            shortcutChip.frame = NSRect(x: contentW - chipWidth - 6, y: 8, width: chipWidth, height: 16)
            trailingReserved = chipWidth + 12
        } else {
            trailingReserved = 10
        }
        let nextSearchFieldFrame = NSRect(x: 29, y: 7, width: max(60, contentW - 29 - trailingReserved), height: 18)
        if searchField.frame != nextSearchFieldFrame { searchField.frame = nextSearchFieldFrame }
        clearButton.frame = NSRect(x: contentW - 25, y: 5, width: 22, height: 22)

        let footerY = Self.bottomPadding
        let showSearchFooter = isShowingSearchResults
        brandIcon.isHidden = showSearchFooter
        brandLabel.isHidden = showSearchFooter
        footerRightLabel.isHidden = showSearchFooter
        footerHintLabel.isHidden = !showSearchFooter
        if showSearchFooter {
            footerHintLabel.frame = NSRect(x: pad + 2, y: footerY + 1, width: contentW - 4, height: 15)
        } else {
            brandIcon.frame = NSRect(x: pad + 2, y: footerY + 2, width: 13, height: 13)
            brandLabel.frame = NSRect(x: pad + 19, y: footerY + 1, width: 96, height: 15)
            footerRightLabel.frame = NSRect(x: size.width - pad - 110, y: footerY + 1, width: 108, height: 15)
        }

        let cardBottom = footerY + Self.footerHeight + 8
        cardContainer.frame = NSRect(x: pad, y: cardBottom, width: contentW, height: max(48, searchY - 10 - cardBottom))
        scrollView.frame = cardContainer.bounds
    }

    private func updateSearchFieldDecorations() {
        let hasQuery = !query.isEmpty
        clearButton.isHidden = !hasQuery
        let hint = sections.searchShortcutHint ?? ""
        shortcutChip.stringValue = hint
        shortcutChip.isHidden = hasQuery || hint.isEmpty
    }

    private func updateFooterText() {
        guard isShowingSearchResults, let kind else { return }
        if searchMode == .path {
            footerHintLabel.stringValue = NSLocalizedString("↩ 跳转 · Tab 补全 · Esc 返回", comment: "")
        } else if kind == .open, let item = selectedSearchItem, !(item.isDirectory && !item.isPackage) {
            footerHintLabel.stringValue = NSLocalizedString("↩ 选中 · ⌘↩ 所在目录 · 可拖入 · Esc", comment: "")
        } else {
            footerHintLabel.stringValue = NSLocalizedString("↩ 跳转目录 · 可拖入 · Esc 返回", comment: "")
        }
    }

    private func rebuildListContent() {
        folderRows = []
        resultRows = []
        sectionLabels = []
        sectionDividers = []
        emptyStateLabel = nil
        emptyStateIcon = nil
        enableIndexButton = nil

        let cardWidth = Self.panelWidth - Self.horizontalPadding * 2
        let list = FlippedView(frame: NSRect(x: 0, y: 0, width: cardWidth, height: measureCardContentHeight()))

        if isShowingSearchResults {
            updateFooterText()
            if searchResults.isEmpty {
                addSearchEmptyState(to: list)
            } else if let kind {
                let terms = searchMode == .files ? QuickSearchEngine.highlightTerms(forQuery: query) : []
                let activeId = selectedSearchItem?.id
                for (index, item) in searchResults.enumerated() {
                    let row = InlineSearchResultRow(
                        frame: NSRect(x: 0, y: CGFloat(index) * Self.searchRowHeight, width: cardWidth, height: Self.searchRowHeight),
                        item: item,
                        dialogKind: kind,
                        highlightTerms: terms,
                        isSelected: item.id == activeId,
                        showsDivider: index < searchResults.count - 1
                    )
                    row.onActivate = { [weak self] picked, dirOnly in self?.activateSearchItem(picked, directoryOnly: dirOnly) }
                    row.onCopyPath = { [weak self] picked in self?.copyPath(picked) }
                    list.addSubview(row)
                    resultRows.append(row)
                }
            }
        } else if sections.isEmpty {
            addEmptyPlaceholder(
                symbol: "magnifyingglass",
                message: NSLocalizedString("输入文件名或路径（/、~/）快速定位", comment: ""),
                wrapping: true,
                to: list
            )
        } else {
            var y: CGFloat = 0
            if !sections.finder.isEmpty {
                y = addSection(title: NSLocalizedString("访达窗口", comment: ""), urls: sections.finder,
                               symbol: "macwindow", isFinderSection: true, to: list, startY: y)
                if !sections.favorites.isEmpty {
                    let sep = NSView(frame: NSRect(x: 0, y: y, width: cardWidth, height: 1))
                    sep.wantsLayer = true
                    list.addSubview(sep)
                    sectionDividers.append(sep)
                    y += 1
                }
            }
            if !sections.favorites.isEmpty {
                _ = addSection(title: NSLocalizedString("常用目录", comment: ""), urls: sections.favorites,
                               symbol: "star.fill", isFinderSection: false, to: list, startY: y)
            }
        }

        scrollView.documentView = list
        scrollView.contentView.scroll(to: .zero)
        applyTheme()
    }

    private func addSearchEmptyState(to container: NSView) {
        let width = container.bounds.width
        if searchMode == .files && !indexService.isEnabled {
            let label = NSTextField(wrappingLabelWithString: NSLocalizedString("未开启实时索引，仅支持输入 / 或 ~/ 路径", comment: ""))
            label.font = .systemFont(ofSize: 11.5)
            label.alignment = .center
            label.frame = NSRect(x: 14, y: 14, width: width - 28, height: 32)
            container.addSubview(label)
            emptyStateLabel = label

            let enableButton = ThemedPrimaryButton(title: NSLocalizedString("开启实时索引", comment: ""))
            enableButton.frame = NSRect(x: (width - 112) / 2, y: 54, width: 112, height: 26)
            enableButton.actionHandler = { [weak self] in self?.indexService.setEnabled(true) }
            container.addSubview(enableButton)
            enableIndexButton = enableButton
            return
        }

        let symbol = searchMode == .path ? "folder.badge.questionmark" : "magnifyingglass"
        let message: String
        if searchMode == .files && indexService.state.isBusy {
            message = NSLocalizedString("正在建索引…", comment: "")
        } else if searchMode == .path {
            message = NSLocalizedString("未找到这个路径", comment: "")
        } else {
            message = NSLocalizedString("未找到匹配文件", comment: "")
        }
        addEmptyPlaceholder(symbol: symbol, message: message, wrapping: false, to: container)
    }

    private func addEmptyPlaceholder(symbol: String, message: String, wrapping: Bool, to container: NSView) {
        let width = container.bounds.width
        let icon = NSImageView(frame: NSRect(x: (width - 18) / 2, y: 13, width: 18, height: 18))
        icon.image = PanelTheme.symbol(symbol, size: 14.5, weight: .regular)
        icon.imageScaling = .scaleNone
        container.addSubview(icon)
        emptyStateIcon = icon

        let label = wrapping ? NSTextField(wrappingLabelWithString: message) : NSTextField(labelWithString: message)
        label.font = .systemFont(ofSize: wrapping ? 11.5 : 12)
        label.alignment = .center
        label.frame = NSRect(x: 14, y: 36, width: width - 28, height: wrapping ? 24 : 18)
        container.addSubview(label)
        emptyStateLabel = label
    }

    private func addSection(
        title: String,
        urls: [URL],
        symbol: String,
        isFinderSection: Bool,
        to container: NSView,
        startY: CGFloat
    ) -> CGFloat {
        let width = container.bounds.width
        var y = startY

        let header = NSTextField(labelWithString: title)
        header.font = .systemFont(ofSize: 10.5, weight: .semibold)
        header.frame = NSRect(x: 12, y: y + 6, width: width - 50, height: 14)
        container.addSubview(header)
        sectionLabels.append(header)

        let countLabel = NSTextField(labelWithString: "\(urls.count)")
        countLabel.font = .systemFont(ofSize: 10, weight: .medium)
        countLabel.alignment = .right
        countLabel.frame = NSRect(x: width - 38, y: y + 6, width: 26, height: 14)
        container.addSubview(countLabel)
        sectionLabels.append(countLabel)
        y += Self.sectionHeaderHeight

        let labels = FavoriteDirectories.displayNames(for: urls.map(\.path), home: homePath)
        for (index, url) in urls.enumerated() {
            let row = ThemedFolderRow(
                frame: NSRect(x: 0, y: y, width: width, height: Self.folderRowHeight),
                url: url,
                title: labels[index],
                symbol: symbol,
                isFinderSection: isFinderSection,
                showsDivider: index < urls.count - 1
            )
            row.actionHandler = { [weak self] in
                guard let self else { return }
                let wasKey = self.isKeyWindow || self.isSearchFocused
                if wasKey { self.endSearchFocus(clearQuery: false, restoreDialogFocus: false) }
                self.pickedTarget?(.directory(url), wasKey)
            }
            container.addSubview(row)
            folderRows.append(row)
            y += Self.folderRowHeight
        }
        return y
    }

    // MARK: - 轻量测试接口

    func prepareForTesting(kind: FileDialogNavigation.Kind, sections: Sections = Sections(finder: [], favorites: [])) {
        self.kind = kind
        self.sections = sections
    }

    func updateQueryForTesting(_ rawQuery: String) {
        searchField.stringValue = rawQuery
        applyQueryChange(rawQuery, immediate: true)
    }

    var searchResultsForTesting: [QuickSearchResultItem] { searchResults }
    var selectedResultIdForTesting: String? { selectedResultId }
    var queryForTesting: String { query }

    func selectResultForTesting(_ id: String?) { selectedResultId = id }
    func submitSelectedForTesting(directoryOnly: Bool = false) { submitSelectedSearchResult(directoryOnly: directoryOnly) }
    func triggerTabCompletionForTesting() -> Bool { handleTabCompletion() }
}

private extension CGRect {
    var area: CGFloat { isNull ? 0 : width * height }
}
