import AppKit
import SwiftUI

/// 权限状态块：状态图标 + 标题 + 状态说明；未授权时展开说明、跳转按钮、实时状态反馈和授权步骤。
/// 访达扩展、完全磁盘访问与辅助功能共用，设置页与首次引导都放在卡片里使用。
struct PermissionBlock: View {
    enum StatusTone {
        case neutral
        case accent
        case ok
        case warn
        case danger
    }

    let title: LocalizedStringKey
    let granted: Bool
    /// 已授权时在标题下方显示的状态（访达扩展用「已启用」）
    var grantedDetail: LocalizedStringKey = "已授权"
    /// 未授权时在标题下方显示的后果说明
    let deniedDetail: LocalizedStringKey
    let explanation: LocalizedStringKey
    let openTitle: LocalizedStringKey
    var tip: LocalizedStringKey? = nil
    let steps: [LocalizedStringKey]
    var accessibilityScope: String = "permission"
    var statusMessage: String? = nil
    var statusTone: StatusTone = .neutral
    var onRevealApp: (() -> Void)? = nil
    let onOpen: () -> Void
    let onRecheck: () -> Void

    @Environment(\.frSettings) private var isSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                statusIcon

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(FRTheme.text)
                    if !isSettings {
                        Text(granted ? grantedDetail : deniedDetail)
                            .font(.system(size: 12))
                            .foregroundColor(granted ? FRTheme.okText : FRTheme.warnText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                if granted || isSettings {
                    FRChip(text: Text(granted ? grantedDetail : "未授权"), kind: granted ? .ok : .warn)
                        .help(Text(granted ? grantedDetail : deniedDetail))
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("\(accessibilityScope).status")
            .accessibilityValue(Text(granted ? grantedDetail : deniedDetail))

            if let statusMessage, !statusMessage.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: statusSymbol)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(statusColor)
                        .padding(.top, 1)
                        .accessibilityHidden(true)
                    Text(verbatim: statusMessage)
                        .font(.system(size: 12))
                        .foregroundColor(statusColor)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(FRTheme.field))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(FRTheme.fieldBorder, lineWidth: 1)
                )
                .accessibilityElement(children: .ignore)
                .accessibilityIdentifier("\(accessibilityScope).guideStatus")
                .accessibilityLabel(Text("授权引导状态"))
                .accessibilityValue(Text(verbatim: statusMessage))
            }

            if !granted {
                if !isSettings {
                    Text(explanation)
                        .font(.system(size: 12.5))
                        .foregroundColor(FRTheme.mute)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    Button(action: onOpen) { Text(openTitle) }
                        .buttonStyle(.frPrimary)
                        .accessibilityIdentifier("\(accessibilityScope).open")

                    Button(action: onRecheck) { Text("重新检测") }
                        .buttonStyle(.frSecondary)
                        .accessibilityIdentifier("\(accessibilityScope).recheck")
                }

                if let onRevealApp {
                    Button(action: onRevealApp) {
                        HStack(spacing: 4) {
                            Image(systemName: "folder")
                                .font(.system(size: 11))
                                .accessibilityHidden(true)
                            Text("在访达中显示 FinderRight.app")
                        }
                    }
                    .buttonStyle(.frLink)
                    .accessibilityIdentifier("\(accessibilityScope).revealApp")
                }

                if !isSettings, let tip {
                    Text(tip)
                        .font(.system(size: 12))
                        .foregroundColor(FRTheme.warnText)
                        .fixedSize(horizontal: false, vertical: true)
                }

                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 6) {
                        if isSettings {
                            Text(explanation)
                            if let tip { Text(tip) }
                        }
                        ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                            Text(step)
                        }
                    }
                    .font(.system(size: 12))
                    .foregroundColor(FRTheme.mute)
                    .padding(.top, 6)
                } label: {
                    Text("授权步骤说明")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(FRTheme.text)
                }
                .accessibilityIdentifier("\(accessibilityScope).steps")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var statusIcon: some View {
        let iconSize: CGFloat = 30
        return Image(systemName: granted ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
            .font(.system(size: 15, weight: .medium))
            .foregroundColor(granted ? FRTheme.okText : FRTheme.warnText)
            .frame(width: iconSize, height: iconSize)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(granted ? FRTheme.okBackground : FRTheme.warnBackground)
            )
            .accessibilityHidden(true)
    }

    private var statusSymbol: String {
        switch statusTone {
        case .ok: return "checkmark.circle.fill"
        case .danger: return "exclamationmark.triangle.fill"
        case .warn: return "clock.badge.exclamationmark"
        case .accent: return "dot.radiowaves.left.and.right"
        case .neutral: return "info.circle.fill"
        }
    }

    private var statusColor: Color {
        switch statusTone {
        case .ok: return FRTheme.okText
        case .danger: return FRTheme.danger
        case .warn: return FRTheme.warnText
        case .accent: return FRTheme.accentText
        case .neutral: return FRTheme.mute
        }
    }
}

/// 弱引用持有宿主 `NSWindow`，避免 SwiftUI `@FRState` 强持有导致窗口关闭后形成引用环泄漏。
final class WeakWindowBox {
    weak var window: NSWindow?
}

/// 读取当前 SwiftUI 视图实际所在的 `NSWindow`，用于多屏定位临时引导卡及监听来源窗口关闭。
struct PermissionHostWindowReader: NSViewRepresentable {
    let onResolve: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = HostWindowProbeView()
        view.onResolve = onResolve
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let probe = nsView as? HostWindowProbeView {
            probe.onResolve = onResolve
            probe.notifyWindowIfChanged()
        }
    }

    private final class HostWindowProbeView: NSView {
        var onResolve: ((NSWindow?) -> Void)?
        private weak var lastWindow: NSWindow?
        private var hasNotifiedInitial = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            notifyWindowIfChanged()
        }

        func notifyWindowIfChanged() {
            let win = window
            if hasNotifiedInitial && win === lastWindow {
                return
            }
            hasNotifiedInitial = true
            lastWindow = win
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.onResolve?(self.window)
            }
        }
    }
}
