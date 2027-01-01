import AppKit
import CoreGraphics
import FinderRightKit

// MARK: - 选区右下角悬浮工具条

func configureSnapshotCapsuleStyle(on view: NSView, stack: NSStackView? = nil) {
    // 胶囊本身为深色高对比背景，固定深色外观以便主题按钮（尤其石墨主题）在任意系统外观下都清晰醒目
    view.appearance = NSAppearance(named: .darkAqua)
    view.wantsLayer = true
    view.layer?.backgroundColor = NSColor(calibratedWhite: 0.13, alpha: 0.94).cgColor
    view.layer?.cornerRadius = 8
    view.layer?.borderWidth = 1
    view.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
    view.shadow = {
        let s = NSShadow()
        s.shadowColor = NSColor.black.withAlphaComponent(0.45)
        s.shadowBlurRadius = 12
        s.shadowOffset = NSSize(width: 0, height: -4)
        return s
    }()
    if let stack {
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 6)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        let trailing = stack.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        trailing.priority = .defaultHigh
        let bottom = stack.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        bottom.priority = .defaultHigh
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stack.topAnchor.constraint(equalTo: view.topAnchor),
            trailing,
            bottom,
        ])
    }
}

func makeSnapshotBarDivider(alpha: CGFloat) -> NSView {
    let line = NSView()
    line.wantsLayer = true
    line.layer?.backgroundColor = NSColor.white.withAlphaComponent(alpha).cgColor
    line.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
        line.widthAnchor.constraint(equalToConstant: 1),
        line.heightAnchor.constraint(equalToConstant: 16),
    ])
    return line
}

final class SnapshotAnnotationBarView: NSView {
    private let onBrushToggle: () -> Void
    private let onMosaicToggle: () -> Void
    private let onUndo: () -> Void
    private let onCopyText: () -> Void
    private let onScrollCapture: () -> Void

    private let stack = NSStackView()
    private let undoButton: SnapshotBarButton
    private let brushButton: SnapshotBarButton
    private let mosaicButton: SnapshotBarButton
    private let ocrButton: SnapshotBarButton
    private let scrollButton: SnapshotBarButton

    init(onBrushToggle: @escaping () -> Void,
         onMosaicToggle: @escaping () -> Void,
         onUndo: @escaping () -> Void,
         onCopyText: @escaping () -> Void,
         onScrollCapture: @escaping () -> Void,
         showsOCR: Bool = SharedConfig.shared.screenshotOCREnabled,
         showsScroll: Bool = SharedConfig.shared.screenshotScrollEnabled) {
        self.onBrushToggle = onBrushToggle
        self.onMosaicToggle = onMosaicToggle
        self.onUndo = onUndo
        self.onCopyText = onCopyText
        self.onScrollCapture = onScrollCapture
        self.undoButton = SnapshotBarButton(symbol: "arrow.uturn.backward", title: nil, minWidth: 28)
        self.brushButton = SnapshotBarButton(symbol: "paintbrush.pointed", title: nil, minWidth: 32, showsColorDot: true)
        self.mosaicButton = SnapshotBarButton(symbol: "checkerboard.rectangle", title: nil, minWidth: 30)
        self.ocrButton = SnapshotBarButton(symbol: "text.viewfinder", title: NSLocalizedString("复制文字", comment: ""))
        self.scrollButton = SnapshotBarButton(symbol: "arrow.down.to.line", title: NSLocalizedString("长截图", comment: ""))

        super.init(frame: .zero)
        configureSnapshotCapsuleStyle(on: self, stack: stack)

        undoButton.target = self
        undoButton.action = #selector(undoClicked)
        undoButton.toolTip = NSLocalizedString("撤销", comment: "")
        undoButton.isActionEnabled = false

        brushButton.target = self
        brushButton.action = #selector(brushClicked)
        brushButton.toolTip = NSLocalizedString("画笔", comment: "")

        mosaicButton.target = self
        mosaicButton.action = #selector(mosaicClicked)
        mosaicButton.toolTip = NSLocalizedString("马赛克打码", comment: "")

        ocrButton.target = self
        ocrButton.action = #selector(ocrClicked)
        ocrButton.toolTip = NSLocalizedString("识别选区文字并复制", comment: "")

        scrollButton.target = self
        scrollButton.action = #selector(scrollClicked)
        scrollButton.toolTip = NSLocalizedString("滚动长截图", comment: "")

        // 撤销固定在最左端，不夹在功能按钮之间
        stack.addArrangedSubview(undoButton)
        stack.addArrangedSubview(makeSnapshotBarDivider(alpha: 0.18))
        stack.addArrangedSubview(brushButton)
        stack.addArrangedSubview(mosaicButton)
        if showsOCR || showsScroll {
            stack.addArrangedSubview(makeSnapshotBarDivider(alpha: 0.18))
            if showsOCR {
                stack.addArrangedSubview(ocrButton)
            }
            if showsScroll {
                stack.addArrangedSubview(scrollButton)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var fittingSize: NSSize {
        stack.fittingSize
    }

    func setBrushActive(_ active: Bool) {
        brushButton.isSelectedState = active
    }

    func setMosaicActive(_ active: Bool) {
        mosaicButton.isSelectedState = active
    }

    func setBrushColor(_ color: ScreenshotRGBA) {
        brushButton.setColorDot(color.cgColor)
    }

    func setUndoEnabled(_ enabled: Bool) {
        undoButton.isActionEnabled = enabled
    }

    func setOCRBusy(_ busy: Bool) {
        ocrButton.isActionEnabled = !busy
        scrollButton.isActionEnabled = !busy
    }

    @objc private func brushClicked() { onBrushToggle() }
    @objc private func mosaicClicked() { onMosaicToggle() }
    @objc private func undoClicked() { onUndo() }
    @objc private func ocrClicked() { onCopyText() }
    @objc private func scrollClicked() { onScrollCapture() }
}

/// 滚动长截图模式下的左侧步进控制胶囊：`[↑] [↓] | [长截图(激活态)]`，
/// 支持点按单步与长按连续滚动（松手即停），与静态模式左侧胶囊位置和宽度无缝衔接。
final class ScrollStepBarView: NSView {
    private let onStepPressStart: (ScrollDirection) -> Void
    private let onStepPressEnd: (ScrollDirection) -> Void
    private let onExitScrollCapture: () -> Void

    private let stack = NSStackView()
    private let upButton: ScrollStepHoldButton
    private let downButton: ScrollStepHoldButton
    private let scrollButton: SnapshotBarButton

    init(onStepPressStart: @escaping (ScrollDirection) -> Void,
         onStepPressEnd: @escaping (ScrollDirection) -> Void,
         onExitScrollCapture: @escaping () -> Void) {
        self.onStepPressStart = onStepPressStart
        self.onStepPressEnd = onStepPressEnd
        self.onExitScrollCapture = onExitScrollCapture

        self.upButton = ScrollStepHoldButton(
            symbol: "arrow.up",
            accessibilityTitle: NSLocalizedString("向上步进", comment: ""),
            onPressStart: { onStepPressStart(.up) },
            onPressEnd: { onStepPressEnd(.up) }
        )
        self.downButton = ScrollStepHoldButton(
            symbol: "arrow.down",
            accessibilityTitle: NSLocalizedString("向下步进", comment: ""),
            onPressStart: { onStepPressStart(.down) },
            onPressEnd: { onStepPressEnd(.down) }
        )
        self.scrollButton = SnapshotBarButton(symbol: "arrow.down.to.line", title: NSLocalizedString("长截图", comment: ""))

        super.init(frame: .zero)
        configureSnapshotCapsuleStyle(on: self, stack: stack)

        upButton.toolTip = NSLocalizedString("向上步进（点按单步，长按连续，支持 ↑ 键）", comment: "")
        downButton.toolTip = NSLocalizedString("向下步进（点按单步，长按连续，支持 ↓ 键）", comment: "")

        scrollButton.isSelectedState = true
        scrollButton.target = self
        scrollButton.action = #selector(exitClicked)
        scrollButton.toolTip = NSLocalizedString("退出滚动长截图", comment: "")

        stack.addArrangedSubview(upButton)
        stack.addArrangedSubview(downButton)
        stack.addArrangedSubview(makeSnapshotBarDivider(alpha: 0.18))
        stack.addArrangedSubview(scrollButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var fittingSize: NSSize {
        stack.fittingSize
    }

    func setControlsEnabled(_ enabled: Bool) {
        upButton.isActionEnabled = enabled
        downButton.isActionEnabled = enabled
        scrollButton.isActionEnabled = enabled
    }

    func setStepButtonsEnabled(_ enabled: Bool) {
        upButton.isActionEnabled = enabled
        downButton.isActionEnabled = enabled
    }

    func setActiveStepDirection(_ direction: ScrollDirection) {
        upButton.isSteppingHighlighted = (direction == .up)
        downButton.isSteppingHighlighted = (direction == .down)
    }

    func setPressedStepDirection(_ direction: ScrollDirection) {
        upButton.setExternalPressed(direction == .up)
        downButton.setExternalPressed(direction == .down)
    }

    func stepButtonScreenRects(in window: NSWindow) -> (up: CGRect, down: CGRect) {
        layoutSubtreeIfNeeded()
        let upInWindow = upButton.convert(upButton.bounds, to: nil)
        let downInWindow = downButton.convert(downButton.bounds, to: nil)
        return (
            up: window.convertToScreen(upInWindow),
            down: window.convertToScreen(downInWindow)
        )
    }

    @objc private func exitClicked() {
        onExitScrollCapture()
    }
}

/// 支持「按下即开始、松手即停止」的步进图标按钮（作为 `ScrollInputEventTap` 不可用时的 AppKit 兜底）。
private final class ScrollStepHoldButton: NSView {
    private let onPressStart: () -> Void
    private let onPressEnd: () -> Void
    private let iconView = NSImageView()
    private var trackingAreaRef: NSTrackingArea?
    private var isHovered = false
    private var isPressed = false
    private var localMouseUpMonitor: Any?
    private var globalMouseUpMonitor: Any?

    var isActionEnabled = true {
        didSet {
            if !isActionEnabled {
                isHovered = false
                isPressed = false
                endPressIfNeeded()
            }
            alphaValue = isActionEnabled ? 1.0 : 0.35
            updateBackground()
        }
    }

    func setExternalPressed(_ pressed: Bool) {
        let next = isActionEnabled && pressed
        guard isPressed != next else { return }
        isPressed = next
        updateBackground()
    }

    var isSteppingHighlighted = false {
        didSet { updateBackground() }
    }

    init(symbol: String,
         accessibilityTitle: String,
         onPressStart: @escaping () -> Void,
         onPressEnd: @escaping () -> Void) {
        self.onPressStart = onPressStart
        self.onPressEnd = onPressEnd
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5

        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
        iconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: accessibilityTitle)?
            .withSymbolConfiguration(symbolConfig)
        iconView.imageScaling = .scaleNone
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            widthAnchor.constraint(equalToConstant: 30),
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        updateBackground()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        if let monitor = localMouseUpMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = globalMouseUpMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            endPressIfNeeded()
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0 else { return nil }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard isActionEnabled else { return }
        isHovered = true
        updateBackground()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateBackground()
    }

    override func mouseDown(with event: NSEvent) {
        guard isActionEnabled else { return }
        if isPressed {
            endPressIfNeeded()
        }
        isPressed = true
        updateBackground()
        onPressStart()

        if let existing = localMouseUpMonitor {
            NSEvent.removeMonitor(existing)
        }
        if let existing = globalMouseUpMonitor {
            NSEvent.removeMonitor(existing)
        }
        localMouseUpMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp, .otherMouseUp]) { [weak self] ev in
            self?.endPressIfNeeded()
            return ev
        }
        globalMouseUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp, .otherMouseUp]) { [weak self] _ in
            self?.endPressIfNeeded()
        }
    }

    override func mouseUp(with event: NSEvent) {
        endPressIfNeeded()
    }

    private func endPressIfNeeded() {
        if let monitor = localMouseUpMonitor {
            NSEvent.removeMonitor(monitor)
            localMouseUpMonitor = nil
        }
        if let monitor = globalMouseUpMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseUpMonitor = nil
        }
        guard isPressed else { return }
        isPressed = false
        updateBackground()
        onPressEnd()
    }

    private func updateBackground() {
        if isPressed || isSteppingHighlighted {
            let darkAppearance = NSAppearance(named: .darkAqua)
            let accent = FRThemeID.current.palette.accent.resolved(for: darkAppearance)
            layer?.backgroundColor = accent.withAlphaComponent(isPressed ? 0.90 : 0.45).cgColor
        } else if isActionEnabled && isHovered {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
        }
    }
}

final class SnapshotToolbarView: NSView {
    private let onCopy: () -> Void
    private let onSave: () -> Void
    private let onSaveDropdown: (NSView) -> Void
    private let onCancel: () -> Void

    private let stack = NSStackView()
    private let cancelButton: SnapshotBarButton
    private let saveButton: SnapshotBarButton
    private let saveDropdownButton: SnapshotBarButton
    private let copyButton: SnapshotBarButton

    init(onCopy: @escaping () -> Void,
         onSave: @escaping () -> Void,
         onSaveDropdown: @escaping (NSView) -> Void,
         onCancel: @escaping () -> Void) {
        self.onCopy = onCopy
        self.onSave = onSave
        self.onSaveDropdown = onSaveDropdown
        self.onCancel = onCancel
        self.cancelButton = SnapshotBarButton(symbol: "xmark", title: nil, minWidth: 28)
        self.saveButton = SnapshotBarButton(symbol: "square.and.arrow.down", title: NSLocalizedString("保存", comment: ""))
        self.saveDropdownButton = SnapshotBarButton(symbol: "chevron.down", title: nil, minWidth: 22)
        self.copyButton = SnapshotBarButton(
            symbol: "doc.on.doc",
            title: NSLocalizedString("复制", comment: ""),
            isPrimary: true
        )

        super.init(frame: .zero)
        configureSnapshotCapsuleStyle(on: self, stack: stack)

        copyButton.target = self
        copyButton.action = #selector(copyClicked)

        saveButton.target = self
        saveButton.action = #selector(saveClicked)

        saveDropdownButton.target = self
        saveDropdownButton.action = #selector(saveDropdownClicked)
        saveDropdownButton.toolTip = NSLocalizedString("保存到常用目录", comment: "")

        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        cancelButton.toolTip = NSLocalizedString("取消", comment: "")

        let saveGroup = NSStackView(views: [saveButton, makeSnapshotBarDivider(alpha: 0.14), saveDropdownButton])
        saveGroup.orientation = .horizontal
        saveGroup.spacing = 0
        saveGroup.alignment = .centerY

        stack.addArrangedSubview(cancelButton)
        stack.addArrangedSubview(makeSnapshotBarDivider(alpha: 0.18))
        stack.addArrangedSubview(saveGroup)
        stack.addArrangedSubview(copyButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var fittingSize: NSSize {
        stack.fittingSize
    }

    func setActionsEnabled(_ enabled: Bool) {
        cancelButton.isActionEnabled = enabled
        saveButton.isActionEnabled = enabled
        saveDropdownButton.isActionEnabled = enabled
        copyButton.isActionEnabled = enabled
    }

    @objc private func copyClicked() { onCopy() }
    @objc private func saveClicked() { onSave() }
    @objc private func saveDropdownClicked() { onSaveDropdown(saveDropdownButton) }
    @objc private func cancelClicked() { onCancel() }
}

final class SnapshotColorPaletteView: NSView {
    static let presetColors: [ScreenshotRGBA] = [
        ScreenshotRGBA(red: 1.0, green: 0.231, blue: 0.188),
        ScreenshotRGBA(red: 1.0, green: 0.8, blue: 0.0),
        ScreenshotRGBA(red: 0.204, green: 0.78, blue: 0.349),
        ScreenshotRGBA(red: 0.0, green: 0.478, blue: 1.0),
        ScreenshotRGBA(red: 1.0, green: 1.0, blue: 1.0),
        ScreenshotRGBA(red: 0.11, green: 0.11, blue: 0.118),
    ]

    private let onSelectColor: (ScreenshotRGBA) -> Void
    private let stack = NSStackView()
    private var swatchButtons: [SnapshotSwatchButton] = []

    init(initialColor: ScreenshotRGBA, onSelectColor: @escaping (ScreenshotRGBA) -> Void) {
        self.onSelectColor = onSelectColor
        super.init(frame: .zero)
        configureSnapshotCapsuleStyle(on: self, stack: stack)

        for color in Self.presetColors {
            let button = SnapshotSwatchButton(color: color)
            button.target = self
            button.action = #selector(swatchClicked(_:))
            swatchButtons.append(button)
            stack.addArrangedSubview(button)
        }
        setSelectedColor(initialColor)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var fittingSize: NSSize {
        stack.fittingSize
    }

    func setSelectedColor(_ color: ScreenshotRGBA) {
        for button in swatchButtons {
            button.isSelectedSwatch = (button.swatchColor == color)
        }
    }

    @objc private func swatchClicked(_ sender: SnapshotSwatchButton) {
        onSelectColor(sender.swatchColor)
    }
}

final class SnapshotMosaicWidthPaletteView: NSView {
    static let presetWidths: [CGFloat] = [12, 20, 32, 46]
    private static let dotDiameters: [CGFloat] = [6, 9, 12, 15]

    private let onSelectWidth: (CGFloat) -> Void
    private let stack = NSStackView()
    private var widthButtons: [SnapshotWidthDotButton] = []

    init(initialWidth: CGFloat, onSelectWidth: @escaping (CGFloat) -> Void) {
        self.onSelectWidth = onSelectWidth
        super.init(frame: .zero)
        configureSnapshotCapsuleStyle(on: self, stack: stack)

        for (index, width) in Self.presetWidths.enumerated() {
            let button = SnapshotWidthDotButton(
                strokeWidth: width,
                dotDiameter: Self.dotDiameters[index]
            )
            button.target = self
            button.action = #selector(widthClicked(_:))
            widthButtons.append(button)
            stack.addArrangedSubview(button)
        }
        setSelectedWidth(initialWidth)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var fittingSize: NSSize {
        stack.fittingSize
    }

    func setSelectedWidth(_ width: CGFloat) {
        for button in widthButtons {
            button.isSelectedOption = abs(button.strokeWidth - width) < 0.1
        }
    }

    @objc private func widthClicked(_ sender: SnapshotWidthDotButton) {
        onSelectWidth(sender.strokeWidth)
    }
}

private final class SnapshotWidthDotButton: NSButton {
    let strokeWidth: CGFloat
    private let dotDiameter: CGFloat
    private let dotLayer = CALayer()
    var isSelectedOption = false {
        didSet { updateAppearance() }
    }

    init(strokeWidth: CGFloat, dotDiameter: CGFloat) {
        self.strokeWidth = strokeWidth
        self.dotDiameter = dotDiameter
        super.init(frame: .zero)
        title = ""
        isBordered = false
        setButtonType(.momentaryChange)
        wantsLayer = true
        layer?.cornerRadius = 11
        toolTip = "\(Int(strokeWidth)) pt"

        dotLayer.backgroundColor = NSColor.white.withAlphaComponent(0.9).cgColor
        dotLayer.cornerRadius = dotDiameter / 2
        layer?.addSublayer(dotLayer)

        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 24),
            heightAnchor.constraint(equalToConstant: 22),
        ])
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        dotLayer.frame = NSRect(
            x: (bounds.width - dotDiameter) / 2,
            y: (bounds.height - dotDiameter) / 2,
            width: dotDiameter,
            height: dotDiameter
        )
    }

    private func updateAppearance() {
        layer?.backgroundColor = isSelectedOption
            ? NSColor.white.withAlphaComponent(0.24).cgColor
            : NSColor.clear.cgColor
        layer?.borderWidth = isSelectedOption ? 1 : 0
        layer?.borderColor = isSelectedOption
            ? NSColor.white.withAlphaComponent(0.45).cgColor
            : nil
    }
}

final class SnapshotSwatchButton: NSButton {
    let swatchColor: ScreenshotRGBA
    private let dotLayer = CALayer()
    var isSelectedSwatch = false {
        didSet { updateAppearance() }
    }

    init(color: ScreenshotRGBA) {
        self.swatchColor = color
        super.init(frame: .zero)
        title = ""
        isBordered = false
        setButtonType(.momentaryChange)
        wantsLayer = true
        layer?.cornerRadius = 11

        dotLayer.backgroundColor = color.cgColor
        dotLayer.cornerRadius = 6.5
        dotLayer.borderWidth = 1
        dotLayer.borderColor = NSColor.white.withAlphaComponent(0.35).cgColor
        layer?.addSublayer(dotLayer)

        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 22),
            heightAnchor.constraint(equalToConstant: 22),
        ])
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        dotLayer.frame = NSRect(x: (bounds.width - 13) / 2, y: (bounds.height - 13) / 2, width: 13, height: 13)
    }

    private func updateAppearance() {
        layer?.backgroundColor = isSelectedSwatch
            ? NSColor.white.withAlphaComponent(0.22).cgColor
            : NSColor.clear.cgColor
        dotLayer.borderWidth = isSelectedSwatch ? 1.5 : 1
        dotLayer.borderColor = NSColor.white.withAlphaComponent(isSelectedSwatch ? 0.95 : 0.35).cgColor
    }
}

final class SnapshotBarButton: NSButton {
    private let isPrimary: Bool
    private var isHovered = false
    private var trackingAreaRef: NSTrackingArea?
    private var colorDotLayer: CALayer?

    var isSelectedState = false {
        didSet { updateBackground() }
    }

    var isActionEnabled = true {
        didSet {
            isEnabled = isActionEnabled
            if !isActionEnabled { isHovered = false }
            alphaValue = isActionEnabled ? 1.0 : 0.35
            updateBackground()
        }
    }

    init(symbol: String,
         title: String?,
         minWidth: CGFloat? = nil,
         isPrimary: Bool = false,
         showsColorDot: Bool = false) {
        self.isPrimary = isPrimary
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        wantsLayer = true
        layer?.cornerRadius = 5

        let foregroundColor: NSColor
        if isPrimary {
            SharedConfig.shared.reload()
            let darkAppearance = NSAppearance(named: .darkAqua)
            foregroundColor = FRThemeID.current.palette.onAccent.resolved(for: darkAppearance)
        } else {
            foregroundColor = .white
        }
        let textWeight: NSFont.Weight = isPrimary ? .semibold : .medium
        contentTintColor = foregroundColor
        font = .systemFont(ofSize: 12, weight: textWeight)

        let symbolConfig = NSImage.SymbolConfiguration(pointSize: title == nil ? 11 : 12, weight: textWeight)
            .applying(NSImage.SymbolConfiguration(paletteColors: [foregroundColor]))
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
            .withSymbolConfiguration(symbolConfig)

        if let title {
            self.title = title
            imagePosition = .imageLeading
            imageHugsTitle = true
            attributedTitle = NSAttributedString(
                string: " " + title,
                attributes: [
                    .foregroundColor: foregroundColor,
                    .font: NSFont.systemFont(ofSize: 12, weight: textWeight),
                ]
            )
        } else {
            self.title = ""
            imagePosition = .imageOnly
        }

        if showsColorDot {
            let dot = CALayer()
            dot.cornerRadius = 3.5
            dot.borderWidth = 1
            dot.borderColor = NSColor.white.withAlphaComponent(0.85).cgColor
            dot.backgroundColor = SnapshotColorPaletteView.presetColors[0].cgColor
            layer?.addSublayer(dot)
            colorDotLayer = dot
        }

        updateBackground()

        translatesAutoresizingMaskIntoConstraints = false
        let width = minWidth ?? (intrinsicContentSize.width + 16)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            widthAnchor.constraint(greaterThanOrEqualToConstant: width),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        colorDotLayer?.frame = NSRect(x: bounds.width - 10, y: 3, width: 7, height: 7)
    }

    func setColorDot(_ cgColor: CGColor) {
        colorDotLayer?.backgroundColor = cgColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard isActionEnabled else { return }
        isHovered = true
        updateBackground()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateBackground()
    }

    private func updateBackground() {
        if isPrimary {
            let darkAppearance = NSAppearance(named: .darkAqua)
            let accent = FRThemeID.current.palette.accent.resolved(for: darkAppearance)
            layer?.backgroundColor = (isHovered ? accent.withAlphaComponent(0.85) : accent).cgColor
        } else if isSelectedState {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.24).cgColor
            layer?.borderWidth = 1
            layer?.borderColor = NSColor.white.withAlphaComponent(0.45).cgColor
        } else {
            layer?.borderWidth = 0
            layer?.backgroundColor = (isActionEnabled && isHovered)
                ? NSColor.white.withAlphaComponent(0.14).cgColor
                : NSColor.clear.cgColor
        }
    }
}
