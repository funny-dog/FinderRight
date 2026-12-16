import SwiftUI
import FinderRightKit

/// 权限授权期间贴边浮现的小型非激活引导卡。
/// 承载真实的 `FinderRight.app` 文件拖拽源、当前系统版本对应指引、实时检测状态与无障碍替代入口。
struct PermissionGuidePanelView: View {
    @ObservedObject var controller: PermissionGuideController
    @AppStorage(FRThemeID.storageKey) private var themeRaw = FRThemeID.midnight.rawValue

    private var session: PermissionGuideSession? {
        controller.activeSession
    }

    private var permissionTitle: String {
        switch session?.kind {
        case .fullDiskAccess:
            return NSLocalizedString("完全磁盘访问", comment: "")
        case .accessibility:
            return PrivacySettingsURL.usesRedesignedPrivacySettings()
                ? NSLocalizedString("系统与App保护覆盖", comment: "")
                : NSLocalizedString("辅助功能", comment: "")
        case .finderExtension, .none:
            return NSLocalizedString("系统权限", comment: "")
        }
    }

    private var instructionText: String {
        switch session?.kind {
        case .fullDiskAccess:
            if PrivacySettingsURL.usesRedesignedPrivacySettings() {
                return NSLocalizedString("先在「隐私与安全」中进入「完全磁盘访问权限」列表，再拖入下方图标或点「+」添加。", comment: "")
            }
            return NSLocalizedString("将下方 FinderRight.app 拖入「完全磁盘访问」列表并打开开关，或点列表「+」手动添加。", comment: "")
        case .accessibility:
            if PrivacySettingsURL.usesRedesignedPrivacySettings() {
                return NSLocalizedString("将下方图标拖入「系统与App保护覆盖」列表并允许；已在列表中请打开开关，更新后失效请移除再重新添加。", comment: "")
            }
            return NSLocalizedString("将下方图标拖入「辅助功能」列表并打开开关；已在列表中请打开开关，更新后失效请点「-」删除再重新添加。", comment: "")
        case .finderExtension, .none:
            return ""
        }
    }

    private var statusDisplay: (text: String, icon: String, color: Color) {
        switch session?.phase {
        case .granted:
            return (
                String(format: NSLocalizedString("已授权：%@", comment: ""), permissionTitle),
                "checkmark.circle.fill",
                FRTheme.okText
            )
        case .openSettingsFailed:
            return (
                NSLocalizedString("未能自动打开系统设置，请点击下方重试或手动打开「隐私与安全」", comment: ""),
                "exclamationmark.triangle.fill",
                FRTheme.danger
            )
        case .timedOut:
            return (
                NSLocalizedString("尚未检测到授权；如系统提示重新打开应用，按提示重开后点「重新检测」", comment: ""),
                "clock.badge.exclamationmark",
                FRTheme.warnText
            )
        case .awaitingAuthorization, .idle, .none:
            return (
                NSLocalizedString("正在后台检测授权状态，完成后自动更新", comment: ""),
                "dot.radiowaves.left.and.right",
                FRTheme.accentText
            )
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // 顶部标题栏（避开左侧关闭红点）
            HStack(spacing: 8) {
                FRIconChip(
                    systemName: session?.kind == .accessibility ? "accessibility" : "externaldrive.fill.badge.checkmark",
                    size: 22
                )
                .accessibilityHidden(true)

                Text(verbatim: permissionTitle)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(FRTheme.text)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Button {
                    controller.dismissGuide()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(FRTheme.mute)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(Text("关闭引导卡（Esc）"))
                .accessibilityIdentifier("permissionGuide.close")
                .accessibilityLabel(Text("关闭权限引导"))
            }
            .padding(.leading, 22)

            // 简洁指引
            Text(verbatim: instructionText)
                .font(.system(size: 12))
                .foregroundColor(FRTheme.mute)
                .fixedSize(horizontal: false, vertical: true)

            // 真实 App 拖拽源卡片
            PermissionAppDragView(
                validation: controller.appDragValidation,
                targetPermissionTitle: permissionTitle,
                onDragStateChanged: { dragging in
                    controller.setDraggingApp(dragging)
                },
                onRevealInFinder: {
                    controller.revealRunningAppInFinder()
                }
            )
            .frame(height: 76)

            // 实时检测状态条（AX 显式可读）
            let status = statusDisplay
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: status.icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(status.color)
                    .padding(.top, 1)
                    .accessibilityHidden(true)

                Text(verbatim: status.text)
                    .font(.system(size: 11.5))
                    .foregroundColor(status.color)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(FRTheme.field))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(FRTheme.fieldBorder, lineWidth: 1)
            )
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("permissionGuide.status")
            .accessibilityLabel(Text("授权检测状态"))
            .accessibilityValue(Text(verbatim: status.text))

            Spacer(minLength: 0)

            // 无障碍与非拖拽替代路径
            HStack(spacing: 8) {
                Button("在访达中显示") {
                    controller.revealRunningAppInFinder()
                }
                .buttonStyle(.frSecondary)
                .controlSize(.small)
                .accessibilityIdentifier("permissionGuide.revealApp")
                .accessibilityLabel(Text("在访达中显示 FinderRight.app"))

                if session?.phase == .openSettingsFailed || session?.phase == .timedOut {
                    Button("打开设置") {
                        controller.reopenSettingsForActiveSession()
                    }
                    .buttonStyle(.frSecondary)
                    .controlSize(.small)
                    .accessibilityIdentifier("permissionGuide.openSettings")
                }

                Spacer(minLength: 4)

                Button("重新检测") {
                    controller.recheckActiveSession()
                }
                .buttonStyle(.frPrimary)
                .controlSize(.small)
                .accessibilityIdentifier("permissionGuide.recheck")
            }
        }
        .padding(.top, 10)
        .padding(.horizontal, 16)
        .padding(.bottom, 14)
        .frame(width: PermissionGuideController.panelSize.width, height: PermissionGuideController.panelSize.height)
        .foregroundColor(FRTheme.text)
        .frWindowBackground()
        .ignoresSafeArea()
        .id(themeRaw)
    }
}
