import SwiftUI
import AppKit
import ApplicationServices  // for AXIsProcessTrusted...
import FinderRightKit

/// 辅助功能权限状态检测与引导
///
/// 用于：让"切换隐藏文件"通过 Cmd+Shift+. 快捷键实现，避免 killall Finder 关闭所有访达窗口、中断正在进行的拷贝或移动。
struct AccessibilityView: View {

    var source: PermissionGuideSource = .settings
    @ObservedObject private var guide = PermissionGuideController.shared
    @FRState private var hostWindowBox = WeakWindowBox()

    private var hasAccess: Bool {
        guide.grantedStates[.accessibility] ?? false
    }

    var body: some View {
        let feedback = guide.statusFeedback(for: .accessibility, source: source)
        PermissionBlock(
            title: "辅助功能",
            granted: hasAccess,
            deniedDetail: "未授权 — 「切换隐藏文件」需重启访达，会关闭所有访达窗口",
            explanation: "用于免重启切换隐藏文件，以及剪切、粘贴等访达快捷键。",
            openTitle: "打开辅助功能设置…",
            tip: "更新后若失效，在系统设置中删除旧项再重新添加。",
            steps: Self.guideSteps,
            accessibilityScope: source.accessibilityScope(for: .accessibility),
            statusMessage: feedback?.message,
            statusTone: feedback?.tone ?? .neutral,
            onRevealApp: { guide.revealRunningAppInFinder() },
            onOpen: { guide.startGuide(kind: .accessibility, source: source, hostWindow: hostWindowBox.window) },
            onRecheck: { guide.refreshStatus(for: .accessibility, userInitiatedRecheck: true) }
        )
        .background(PermissionHostWindowReader { hostWindowBox.window = $0 })
        .onAppear {
            guide.refreshStatus(for: .accessibility)
        }
        // 从系统设置授权后切回本 App 时自动刷新，不必再手动点「重新检测」
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guide.refreshStatus(for: .accessibility)
        }
    }

    private static var guideSteps: [LocalizedStringKey] {
        if PrivacySettingsURL.usesRedesignedPrivacySettings() {
            return [
                "1. 点击上方按钮，会跳转到「系统与App保护覆盖」列表",
                "2. 将旁边引导卡上的 FinderRight.app 拖入列表（或点「+」手动添加；若已在列表中请打开开关）",
                "3. 版本更新后若未生效：先移除 FinderRight 权限，再重新拖入或点「+」添加",
                "4. 授权生效后会自动更新，也可随时点击「重新检测」",
            ]
        }
        return [
            "1. 点击上方按钮，会跳转到「辅助功能」列表",
            "2. 若列表已有 FinderRight 请打开开关；没有则拖入旁边引导卡上的 FinderRight.app 或点「+」手动添加",
            "3. 版本更新后若未生效：先选中 FinderRight 点「-」删除旧项，再重新拖入或点「+」添加",
            "4. 授权生效后会自动更新，也可随时点击「重新检测」",
        ]
    }
}

/// 静默检测主 App 是否拥有辅助功能权限
enum AccessibilityChecker {
    static func check() -> Bool {
        // prompt=false：只查询，绝不弹对话框
        let opts = ["AXTrustedCheckOptionPrompt": false] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }
}
