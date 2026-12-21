import AppKit

private final class ToastActionButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// 两种复制入口共用的短提示，不激活应用或占用鼠标。
/// 背景颜色与 App 主题色动态关联，自动适配浅色 / 深色模式。
public final class ClipboardToast: NSObject {
    private static let shared = ClipboardToast()
    private let panel: NSPanel
    private let background: NSVisualEffectView
    private let tintView: NSView
    private let gradientLayer = CAGradientLayer()
    private let iconView: NSImageView
    private let label: NSTextField
    private let actionButton: ToastActionButton
    private var actionHandler: (() -> Void)?
    private var dismissTimer: Timer?

    private override init() {
        label = NSTextField(labelWithString: NSLocalizedString("已复制到剪贴板", comment: "clipboard feedback"))
        label.font = .systemFont(ofSize: 14, weight: .medium)
        label.lineBreakMode = .byTruncatingTail
        label.isBezeled = false
        label.drawsBackground = false
        label.isEditable = false
        label.isSelectable = false

        let iconConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        iconView = NSImageView()
        iconView.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(iconConfig)

        actionButton = ToastActionButton(title: "", target: nil, action: nil)
        actionButton.isBordered = false
        actionButton.wantsLayer = true
        actionButton.layer?.cornerRadius = 8
        actionButton.layer?.borderWidth = 1
        actionButton.isHidden = true

        background = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 160, height: 42))
        background.material = .popover
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 14
        background.layer?.masksToBounds = true

        tintView = NSView(frame: background.bounds)
        tintView.wantsLayer = true
        tintView.layer?.cornerRadius = 14
        tintView.layer?.masksToBounds = true

        gradientLayer.startPoint = CGPoint(x: 0, y: 0.5)
        gradientLayer.endPoint = CGPoint(x: 1, y: 0.5)
        gradientLayer.cornerRadius = 14
        gradientLayer.isHidden = true
        tintView.layer?.insertSublayer(gradientLayer, at: 0)

        background.addSubview(tintView)
        background.addSubview(iconView)
        background.addSubview(label)
        background.addSubview(actionButton)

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
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false

        super.init()
        actionButton.target = self
        actionButton.action = #selector(handleAction)
    }

    /// 撤销结果的提示样式：全部撤销 / 部分撤销 / 一项未撤销
    public enum Style {
        case success, partial, failure
    }

    /// 内部外观：复制提示跟随主题色，警告为橙色，撤销结果按 Style 用绿 / 黄 / 红
    private enum Look {
        case copied, warning, result(Style)
    }

    public static func showCopied(message: String? = nil, isWarning: Bool = false) {
        DispatchQueue.main.async { shared.show(message: message, look: isWarning ? .warning : .copied) }
    }

    /// 结果提示：支持可选操作按钮；无按钮时 3 秒自动消失，有按钮时停留 5 秒并允许点击。
    public static func show(
        message: String,
        style: Style,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) {
        DispatchQueue.main.async {
            shared.show(message: message, look: .result(style), actionTitle: actionTitle, action: action)
        }
    }

    @objc private func handleAction() {
        let handler = actionHandler
        dismiss()
        handler?()
    }

    private func dismiss() {
        dismissTimer?.invalidate()
        dismissTimer = nil
        actionHandler = nil
        panel.ignoresMouseEvents = true
        panel.orderOut(nil)
    }

    /// 根据当前主题色与外观动态更新背景与文字颜色及尺寸
    private func updateAppearanceAndLayout(message: String?, look: Look, actionTitle: String?, screenWidth: CGFloat) {
        SharedConfig.shared.reload()
        let theme = FRThemeID.current
        let palette = theme.palette

        let appearance = panel.effectiveAppearance
        let accent: NSColor, onAccent: NSColor, iconSymbol: String
        var accentGradientColors: (start: NSColor, end: NSColor)?
        switch look {
        case .copied:
            accent = palette.accent.resolved(for: appearance)
            onAccent = palette.onAccent.resolved(for: appearance)
            accentGradientColors = palette.accentGradient?.resolved(for: appearance)
            iconSymbol = "checkmark"
        case .warning:
            accent = FRColorPair(0xB05E09, 0xE59B3C).resolved(for: appearance)
            onAccent = FRColorPair(0xFFFFFF, 0x231505).resolved(for: appearance)
            iconSymbol = "exclamationmark.triangle"
        case .result(.success):
            accent = FRColorPair(0x118262, 0x3FD1A5).resolved(for: appearance)
            onAccent = FRColorPair(0xFFFFFF, 0x07241B).resolved(for: appearance)
            iconSymbol = "checkmark"
        case .result(.partial):
            accent = FRColorPair(0xB05E09, 0xE59B3C).resolved(for: appearance)
            onAccent = FRColorPair(0xFFFFFF, 0x231505).resolved(for: appearance)
            iconSymbol = "exclamationmark.triangle"
        case .result(.failure):
            accent = FRColorPair(0xC62828, 0xD44848).resolved(for: appearance)
            onAccent = .white
            iconSymbol = "xmark"
        }
        let iconConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: iconSymbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(iconConfig)

        label.stringValue = message ?? NSLocalizedString("已复制到剪贴板", comment: "clipboard feedback")
        label.textColor = onAccent
        label.sizeToFit()

        iconView.contentTintColor = onAccent

        let hasIcon = iconView.image != nil
        let leadingPadding: CGFloat = 18
        let iconSize: CGFloat = hasIcon ? 14 : 0
        let iconGap: CGFloat = hasIcon ? 8 : 0
        let height: CGFloat = 42

        let trimmedAction = actionTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasAction = actionHandler != nil && !(trimmedAction?.isEmpty ?? true)
        let actionGap: CGFloat = hasAction ? 10 : 0
        let trailingPadding: CGFloat = hasAction ? 10 : 18
        var actionWidth: CGFloat = 0
        let actionHeight: CGFloat = 26

        if hasAction, let title = trimmedAction {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                .foregroundColor: onAccent,
            ]
            let attributed = NSAttributedString(string: title, attributes: attrs)
            actionButton.attributedTitle = attributed
            actionButton.layer?.backgroundColor = onAccent.withAlphaComponent(0.18).cgColor
            actionButton.layer?.borderColor = onAccent.withAlphaComponent(0.28).cgColor
            actionWidth = ceil(attributed.size().width) + 20
            actionButton.isHidden = false
        } else {
            actionButton.isHidden = true
        }

        let maxPanelWidth = min(CGFloat(580), max(CGFloat(360), screenWidth - 48))
        let fixedWidth = leadingPadding + iconSize + iconGap + actionGap + actionWidth + trailingPadding
        let maxLabelWidth = max(60, maxPanelWidth - fixedWidth)
        let labelWidth = min(label.frame.width, maxLabelWidth)
        let contentWidth = fixedWidth + labelWidth
        let panelSize = NSSize(width: min(maxPanelWidth, max(contentWidth, 140)), height: height)

        background.frame = NSRect(origin: .zero, size: panelSize)
        tintView.frame = NSRect(origin: .zero, size: panelSize)
        tintView.layer?.backgroundColor = accent.cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.frame = tintView.bounds
        if let gradient = accentGradientColors {
            gradientLayer.colors = [gradient.start.cgColor, gradient.end.cgColor]
            gradientLayer.isHidden = false
        } else {
            gradientLayer.isHidden = true
        }
        CATransaction.commit()
        tintView.layer?.borderColor = onAccent.withAlphaComponent(0.18).cgColor
        tintView.layer?.borderWidth = 1

        if hasIcon {
            let iconY = (height - iconSize) / 2
            iconView.frame = NSRect(x: leadingPadding, y: iconY, width: iconSize, height: iconSize)
            iconView.isHidden = false
        } else {
            iconView.isHidden = true
        }

        let labelX = leadingPadding + iconSize + iconGap
        let labelY = (height - label.frame.height) / 2
        label.frame = NSRect(x: labelX, y: labelY, width: labelWidth, height: label.frame.height)

        if hasAction {
            let buttonX = labelX + labelWidth + actionGap
            let buttonY = (height - actionHeight) / 2
            actionButton.frame = NSRect(x: buttonX, y: buttonY, width: actionWidth, height: actionHeight)
        }

        panel.setContentSize(panelSize)
    }

    private func show(message: String?, look: Look, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) })
                ?? NSScreen.main else { return }
        dismissTimer?.invalidate()
        let hasValidAction = action != nil && !(actionTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        actionHandler = hasValidAction ? action : nil
        panel.ignoresMouseEvents = !hasValidAction

        updateAppearanceAndLayout(message: message, look: look, actionTitle: actionTitle, screenWidth: screen.visibleFrame.width)

        let frame = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.minY + 64))
        panel.orderFrontRegardless()
        NSAccessibility.post(element: panel, notification: .announcementRequested, userInfo: [
            .announcement: label.stringValue,
            .priority: NSAccessibilityPriorityLevel.medium.rawValue,
        ])
        let duration: TimeInterval
        if hasValidAction { duration = 5 }
        else if case .result = look { duration = 3 }
        else { duration = 1.2 }
        let timer = Timer(timeInterval: duration, repeats: false) { [weak self] _ in
            self?.dismiss()
        }
        RunLoop.main.add(timer, forMode: .common)
        dismissTimer = timer
    }
}
