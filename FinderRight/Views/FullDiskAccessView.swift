import SwiftUI
import AppKit
import FinderRightKit

/// 完全磁盘访问（FDA）状态检测和引导界面
struct FullDiskAccessView: View {

    @FRState private var hasFDA: Bool = FullDiskAccessChecker.check()

    var body: some View {
        PermissionBlock(
            title: "完全磁盘访问",
            granted: hasFDA,
            deniedDetail: "未授权 — 在 ~/Pictures、~/Documents 等受保护目录将无法工作",
            explanation: "用于在「文稿」「桌面」「下载」等受保护目录执行操作。",
            openTitle: "打开系统设置授权…",
            steps: Self.guideSteps,
            onOpen: FullDiskAccessChecker.openSettings,
            onRecheck: { hasFDA = FullDiskAccessChecker.check() }
        )
        .onAppear {
            hasFDA = FullDiskAccessChecker.check()
        }
        // 从系统设置授权后切回本 App 时自动刷新，不必再手动点「重新检测」
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            hasFDA = FullDiskAccessChecker.check()
        }
    }

    private static var guideSteps: [LocalizedStringKey] {
        if PrivacySettingsURL.usesRedesignedPrivacySettings() {
            return [
                "1. 点击上方按钮打开「隐私与安全」，向下找到并进入「完全磁盘访问权限」",
                "2. 点击列表底部 +，添加 FinderRight.app 并按系统提示允许",
                "3. 回到此处点击「重新检测」（若提示需重启应用，按提示重新打开即可）",
            ]
        }
        return [
            "1. 点击上方按钮，会自动跳转到「完全磁盘访问」列表",
            "2. 点击列表底部 +，添加 FinderRight.app",
            "3. 打开 FinderRight 旁边的开关",
            "4. 回到此处点击「重新检测」",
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
