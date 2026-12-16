import SwiftUI
import AppKit
import FinderSync
import FinderRightKit

/// 访达扩展启用状态检测与引导
///
/// 右键菜单全部由 FinderRightSync 扩展提供：扩展未启用时，FinderRight 在访达里完全不可见。
/// 访达扩展保持独立启用路径，不展示拖 App 授权卡。
struct FinderExtensionView: View {

    var source: PermissionGuideSource = .settings
    @ObservedObject private var guide = PermissionGuideController.shared
    @FRState private var hostWindowBox = WeakWindowBox()

    private var enabled: Bool {
        guide.grantedStates[.finderExtension] ?? false
    }

    var body: some View {
        let feedback = guide.statusFeedback(for: .finderExtension, source: source)
        PermissionBlock(
            title: "访达扩展",
            granted: enabled,
            grantedDetail: "已启用",
            deniedDetail: "未启用 — 访达右键菜单中不会出现 FinderRight",
            explanation: "右键菜单由访达扩展提供，需在系统设置中启用。",
            openTitle: "打开扩展设置…",
            tip: "启用后若仍无菜单，可点下方「重启访达」。",
            steps: [
                "1. 点击上方按钮，会跳转到系统设置的扩展管理",
                "2. 在列表中找到 FinderRight",
                "3. 打开 FinderRight 的访达扩展开关",
                "4. 启用后状态会自动刷新，也可点「重新检测」",
            ],
            accessibilityScope: source.accessibilityScope(for: .finderExtension),
            statusMessage: feedback?.message,
            statusTone: feedback?.tone ?? .neutral,
            onRevealApp: nil,
            onOpen: { guide.startGuide(kind: .finderExtension, source: source, hostWindow: hostWindowBox.window) },
            onRecheck: { guide.refreshStatus(for: .finderExtension, userInitiatedRecheck: true) }
        )
        .background(PermissionHostWindowReader { hostWindowBox.window = $0 })
        .onAppear {
            guide.refreshStatus(for: .finderExtension)
        }
        // 从系统设置启用后切回本 App 时自动刷新
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guide.refreshStatus(for: .finderExtension)
        }
    }
}

/// 查询 / 管理本 App 内嵌的访达扩展。系统专为宿主 App 提供了这两个接口，
/// 比解析 `pluginkit -m` 输出更轻，可以在每次打开菜单栏菜单时同步调用。
enum FinderExtensionChecker {
    static var fastCheck: Bool { FIFinderSyncController.isExtensionEnabled }

    static func check() -> Bool {
        if fastCheck { return true }
        return checkPluginKitFallback()
    }

    static func checkAsync(_ completion: @escaping (Bool) -> Void) {
        if fastCheck {
            completion(true)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let enabled = checkPluginKitFallback()
            DispatchQueue.main.async {
                completion(enabled)
            }
        }
    }

    // 兜底：macOS 13 上 `isExtensionEnabled` 会在扩展**确实已启用**时也返回 false
    // （VM macOS 13.3.1 实测：访达右键菜单可用、扩展进程在跑，但此接口恒为 false），
    // 于是设置页永远显示「未启用」。退回 PluginKit 查询，行首 '+' 表示启用、'-' 表示被忽略。
    private static func checkPluginKitFallback() -> Bool {
        let enabledByPluginKit = pluginKitSaysEnabled()
        NSLog("[FinderExtensionChecker] isExtensionEnabled=false, pluginkit 判定=\(enabledByPluginKit)")
        return enabledByPluginKit
    }

    /// 打开系统设置中管理访达扩展的位置（各系统版本入口不同，由系统负责定位）
    static func openSettings() {
        FIFinderSyncController.showExtensionManagementInterface()
    }

    /// `pluginkit -m -i <本扩展 id>`：只列出本扩展，解析首字符状态位
    private static func pluginKitSaysEnabled() -> Bool {
        let syncBundleId: String = {
            if let url = Bundle.main.builtInPlugInsURL?.appendingPathComponent("FinderRightSync.appex"),
               let id = Bundle(url: url)?.bundleIdentifier {
                return id
            }
            return "com.finderright.app.sync"
        }()

        let (status, text) = PluginKitRunner.run(["-m", "-i", syncBundleId])
        guard status == 0 else {
            NSLog("[FinderExtensionChecker] pluginkit 查询失败 (exit=\(status))")
            return false
        }
        return FinderSyncElection.parse(text).contains { $0.bundleId == syncBundleId && $0.state == "+" }
    }
}

/// 当前运行时的安装方式
enum AppRuntime {
    /// 是否运行在 App Translocation 的临时只读副本里。
    ///
    /// 带隔离标记（quarantine）的 app 从下载目录直接打开时，macOS 不会原地运行，而是只读挂载到
    /// `/private/var/folders/…/AppTranslocation/<uuid>/d/` 下再执行。此时系统登记的扩展路径与实际
    /// 运行的副本对不上：扩展状态可能误判为未启用、定向唤醒主 App 会被 LaunchServices 拒绝。
    static var isTranslocated: Bool {
        Bundle.main.bundleURL.path.contains("/AppTranslocation/")
    }
}
