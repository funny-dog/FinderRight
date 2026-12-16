import SwiftUI
import AppKit
import FinderRightKit

/// 完全磁盘访问（FDA）状态检测和引导界面
struct FullDiskAccessView: View {

    var source: PermissionGuideSource = .settings
    @ObservedObject private var guide = PermissionGuideController.shared
    @FRState private var hostWindowBox = WeakWindowBox()

    private var hasFDA: Bool {
        guide.grantedStates[.fullDiskAccess] ?? false
    }

    var body: some View {
        let feedback = guide.statusFeedback(for: .fullDiskAccess, source: source)
        PermissionBlock(
            title: "完全磁盘访问",
            granted: hasFDA,
            deniedDetail: "未授权 — 在 ~/Pictures、~/Documents 等受保护目录将无法工作",
            explanation: "用于在「文稿」「桌面」「下载」等受保护目录执行操作。",
            openTitle: "打开系统设置授权…",
            steps: Self.guideSteps,
            accessibilityScope: source.accessibilityScope(for: .fullDiskAccess),
            statusMessage: feedback?.message,
            statusTone: feedback?.tone ?? .neutral,
            onRevealApp: { guide.revealRunningAppInFinder() },
            onOpen: { guide.startGuide(kind: .fullDiskAccess, source: source, hostWindow: hostWindowBox.window) },
            onRecheck: { guide.refreshStatus(for: .fullDiskAccess, userInitiatedRecheck: true) }
        )
        .background(PermissionHostWindowReader { hostWindowBox.window = $0 })
        .onAppear {
            guide.refreshStatus(for: .fullDiskAccess)
        }
        // 从系统设置授权后切回本 App 时自动刷新，不必再手动点「重新检测」
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guide.refreshStatus(for: .fullDiskAccess)
        }
    }

    private static var guideSteps: [LocalizedStringKey] {
        if PrivacySettingsURL.usesRedesignedPrivacySettings() {
            return [
                "1. 点击上方按钮打开「隐私与安全」，向下找到并进入「完全磁盘访问权限」列表",
                "2. 将旁边引导卡上的 FinderRight.app 图标拖入列表（或点「+」手动添加），并按系统提示允许",
                "3. 授权生效后会自动更新；若系统提示需重新打开应用，重开后点击「重新检测」",
            ]
        }
        return [
            "1. 点击上方按钮，会自动跳转到「完全磁盘访问」列表",
            "2. 将旁边引导卡上的 FinderRight.app 图标拖入列表（或点「+」手动添加）",
            "3. 打开 FinderRight 旁边的开关",
            "4. 授权生效后会自动更新，也可随时点击「重新检测」",
        ]
    }
}

// MARK: - FDA 检测器

/// 检测主 App 当前是否拥有完全磁盘访问权限。
///
/// 没有官方 API 能直接查询 FDA 状态。我们用"侦测一个受保护位置"的方式：
///   - 尝试读 ~/Library/Application Support/com.apple.TCC （这是只有 FDA 才能读的位置）
///   - 或退而求其次：尝试列 ~/Library/Mail（FDA 保护）
enum FullDiskAccessChecker {

    /// 同步检测当前进程是否有 FDA
    static func check() -> Bool {
        let fm = FileManager.default
        let home = ("~" as NSString).expandingTildeInPath

        // 候选探测路径，从最可靠到次可靠
        let probes = [
            "\(home)/Library/Application Support/com.apple.TCC",
            "\(home)/Library/Safari",
            "\(home)/Library/Mail"
        ]
        for path in probes where fm.fileExists(atPath: path) {
            if (try? fm.contentsOfDirectory(atPath: path)) != nil {
                return true
            }
        }
        return false
    }

    static func openSettings() {
        NSWorkspace.shared.open(PrivacySettingsURL.fullDiskAccess())
    }
}
