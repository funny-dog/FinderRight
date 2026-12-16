import AppKit
import SwiftUI
import FinderRightKit

/// 真实 App 包文件拖拽源（AppKit 原生 `NSDraggingSource`）。
///
/// - 始终绑定实际运行主程序的 `Bundle.main.bundleURL`，不硬编码 `/Applications` 或猜测其他副本；
/// - 仅向外提供单个原生文件 URL（`NSDraggingItem(pasteboardWriter: url as NSURL)`），不改通用剪贴板；
/// - `acceptsFirstMouse` = true 且 `mouseDownCanMoveWindow` = false：系统设置在前台时第一次按住图标即可直接拖出，窗口不跟着动；
/// - 仅提供非破坏性拖动语义 `[.copy, .generic]`，不允许移动或删除源 App。
struct PermissionAppDragView: NSViewRepresentable {
    let validation: AppBundleDragTarget.Validation
    let targetPermissionTitle: String
    let onDragStateChanged: (Bool) -> Void
    let onRevealInFinder: () -> Void

    func makeNSView(context: Context) -> PermissionAppDragNSView {
        let view = PermissionAppDragNSView()
        view.configure(
            validation: validation,
            targetPermissionTitle: targetPermissionTitle,
            onDragStateChanged: onDragStateChanged,
            onRevealInFinder: onRevealInFinder
        )
        return view
    }

    func updateNSView(_ nsView: PermissionAppDragNSView, context: Context) {
        nsView.configure(
            validation: validation,
            targetPermissionTitle: targetPermissionTitle,
            onDragStateChanged: onDragStateChanged,
            onRevealInFinder: onRevealInFinder
        )
    }
}

final class PermissionAppDragNSView: NSView, NSDraggingSource {
    private var validation: AppBundleDragTarget.Validation = .invalid(reasonKey: "")
    private var targetPermissionTitle: String = ""
    private var onDragStateChanged: ((Bool) -> Void)?
    private var onRevealInFinder: (() -> Void)?

    private var mouseDownEvent: NSEvent?
    private var didStartDrag = false
    private var isDraggingSessionActive = false

    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "")
    private let pathLabel = NSTextField(labelWithString: "")
    private let gripView = NSImageView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupSubviews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 系统设置在前台时，未激活浮窗的第一次按下即可直接起拖，不必先点一次激活。
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// 明确禁止背景拖窗抢走此区域的鼠标按下，确保按住图标只发起文件拖动。
    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() {
        if validation.isReady {
            addCursorRect(bounds, cursor: .openHand)
        }
    }

    private func setupSubviews() {
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 1

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.setAccessibilityElement(false)

        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        nameLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.setAccessibilityElement(false)

        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        hintLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.setAccessibilityElement(false)

        pathLabel.translatesAutoresizingMaskIntoConstraints = false
        pathLabel.font = .systemFont(ofSize: 10.5, weight: .regular)
        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.setAccessibilityElement(false)

        gripView.translatesAutoresizingMaskIntoConstraints = false
        gripView.image = NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: nil)
        gripView.contentTintColor = .secondaryLabelColor
        gripView.setAccessibilityElement(false)

        let textStack = NSStackView(views: [nameLabel, hintLabel, pathLabel])
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2

        addSubview(iconView)
        addSubview(textStack)
        addSubview(gripView)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 44),
            iconView.heightAnchor.constraint(equalToConstant: 44),

            textStack.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: gripView.leadingAnchor, constant: -8),

            gripView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            gripView.centerYAnchor.constraint(equalTo: centerYAnchor),
            gripView.widthAnchor.constraint(equalToConstant: 14),
            gripView.heightAnchor.constraint(equalToConstant: 14),
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityIdentifier("permissionGuide.app")
    }

    func configure(
        validation: AppBundleDragTarget.Validation,
        targetPermissionTitle: String,
        onDragStateChanged: @escaping (Bool) -> Void,
        onRevealInFinder: @escaping () -> Void
    ) {
        self.validation = validation
        self.targetPermissionTitle = targetPermissionTitle
        self.onDragStateChanged = onDragStateChanged
        self.onRevealInFinder = onRevealInFinder

        switch validation {
        case .ready(let url, let displayName):
            let appIcon = NSWorkspace.shared.icon(forFile: url.path)
            appIcon.size = NSSize(width: 44, height: 44)
            iconView.image = appIcon
            nameLabel.stringValue = "\(displayName).app"
            hintLabel.stringValue = String(
                format: NSLocalizedString("按住图标拖入「%@」列表", comment: ""),
                targetPermissionTitle
            )
            let displayPath = Self.abbreviatedPath(url.path)
            pathLabel.stringValue = displayPath
            toolTip = url.path
            gripView.isHidden = false

            setAccessibilityLabel(String(format: NSLocalizedString("拖出 %@.app 进行授权", comment: ""), displayName))
            setAccessibilityValue(url.path)
            setAccessibilityHelp(NSLocalizedString("按住拖入系统设置权限列表；若不便拖拽，按下此按钮可在访达中显示应用位置", comment: ""))
            setAccessibilityEnabled(true)

        case .translocated(let url):
            iconView.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
            iconView.contentTintColor = .systemOrange
            nameLabel.stringValue = NSLocalizedString("临时副本无法拖入授权", comment: "")
            hintLabel.stringValue = NSLocalizedString("请先移入「应用程序」文件夹后重开", comment: "")
            pathLabel.stringValue = Self.abbreviatedPath(url.path)
            toolTip = url.path
            gripView.isHidden = true

            setAccessibilityLabel(NSLocalizedString("当前为临时副本，不可拖出授权", comment: ""))
            setAccessibilityValue(NSLocalizedString("请将 FinderRight.app 移入应用程序文件夹并重新打开", comment: ""))
            setAccessibilityHelp(NSLocalizedString("按下可在访达中打开应用位置", comment: ""))
            setAccessibilityEnabled(true)

        case .invalid(let reasonKey):
            iconView.image = NSImage(systemSymbolName: "exclamationmark.circle.fill", accessibilityDescription: nil)
            iconView.contentTintColor = .systemOrange
            nameLabel.stringValue = NSLocalizedString("无法直接拖出应用", comment: "")
            hintLabel.stringValue = NSLocalizedString(reasonKey, comment: "")
            pathLabel.stringValue = ""
            toolTip = NSLocalizedString(reasonKey, comment: "")
            gripView.isHidden = true

            setAccessibilityLabel(NSLocalizedString("无法直接拖出应用", comment: ""))
            setAccessibilityValue(NSLocalizedString(reasonKey, comment: ""))
            setAccessibilityEnabled(false)
        }

        updateAppearanceColors()
        window?.invalidateCursorRects(for: self)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    private func updateAppearanceColors() {
        let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        if validation.isReady {
            layer?.backgroundColor = (isDark
                ? NSColor.controlAccentColor.withAlphaComponent(0.14)
                : NSColor.controlAccentColor.withAlphaComponent(0.08)).cgColor
            layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.42 : 0.30).cgColor
            nameLabel.textColor = .labelColor
            hintLabel.textColor = .controlAccentColor
            pathLabel.textColor = .secondaryLabelColor
        } else {
            layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(isDark ? 0.16 : 0.10).cgColor
            layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.35).cgColor
            nameLabel.textColor = .labelColor
            hintLabel.textColor = .systemOrange
            pathLabel.textColor = .secondaryLabelColor
        }
    }

    // MARK: - 鼠标与原生文件拖拽

    override func mouseDown(with event: NSEvent) {
        mouseDownEvent = event
        didStartDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard !didStartDrag, !isDraggingSessionActive,
              let url = validation.draggableURL,
              let downEvent = mouseDownEvent else { return }

        let dx = event.locationInWindow.x - downEvent.locationInWindow.x
        let dy = event.locationInWindow.y - downEvent.locationInWindow.y
        guard hypot(dx, dy) >= 3 else { return }

        let localPoint = convert(downEvent.locationInWindow, from: nil)
        let dragFrame = NSRect(x: localPoint.x - 24, y: localPoint.y - 24, width: 48, height: 48)
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 48, height: 48)

        let item = Self.makeDraggingItem(for: url, frame: dragFrame, icon: icon)
        didStartDrag = true
        isDraggingSessionActive = true
        onDragStateChanged?(true)
        beginDraggingSession(with: [item], event: downEvent, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownEvent = nil
        didStartDrag = false
    }

    /// 供产品代码与测试共用：以单个原生文件 URL 构造拖拽项，不接触通用剪贴板。
    static func makeDraggingItem(for url: URL, frame: NSRect, icon: NSImage) -> NSDraggingItem {
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        item.setDraggingFrame(frame, contents: icon)
        return item
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        // 仅允许非破坏性复制/通用拖入，绝不提供 .move 或 .delete，保护原 App 包
        [.copy, .generic]
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        // 拖拽结束或接收方接受都不能代表授权生效；仅结束拖动状态并允许再次重试
        mouseDownEvent = nil
        didStartDrag = false
        isDraggingSessionActive = false
        onDragStateChanged?(false)
    }

    // MARK: - 无障碍替代操作（供键盘与 AX Agent 触发）

    override func accessibilityPerformPress() -> Bool {
        guard validation.isReady || {
            if case .translocated = validation { return true }
            return false
        }() else { return false }
        onRevealInFinder?()
        return true
    }

    private static func abbreviatedPath(_ path: String) -> String {
        let home = IPCBridge.realUserHomeDirectory.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}
