import SwiftUI
import FinderRightKit

// MARK: - AppDelegate

final class AppDelegate: NSObject, NSApplicationDelegate {

    var statusItem: NSStatusItem?
    var onboardingWindow: NSWindow?
    var newYearCard: NSPanel?
    var settingsWindow: NSWindow?
    var receivedLaunchURL = false
    var quickSearchController: QuickSearchController?
    var reusableQuickSearchPanel: QuickSearchPanel?
    lazy var quickSearchContextCoordinator: QuickSearchContextCoordinator = QuickSearchContextCoordinator(
        onPresent: { [weak self] round, context in
            self?.openGoToDirectory(finderContext: context, launchRound: round)
        },
        onUpdateContext: { [weak self] round, context in
            self?.quickSearchController?.updateFinderContext(context, forRound: round)
        }
    )
    /// 菜单打开期间随更新状态刷新标题（检查中 / 下载进度 / 安装中）
    weak var updateMenuItem: NSMenuItem?

    /// 用户是否要求常驻显示 Dock 图标
    var alwaysShowDockIcon: Bool {
        UserDefaults.standard.object(forKey: "showDockIcon") as? Bool ?? false
    }

    /// 用户是否显示菜单栏图标
    var showMenuBarIcon: Bool {
        UserDefaults.standard.object(forKey: "showMenuBarIcon") as? Bool ?? true
    }

    func toggleQuickSearchFromShortcut() {
        if let quickSearchController, quickSearchController.shouldCloseFromShortcut {
            quickSearchController.close(restoreFocus: true)
        } else if FileDialogNavigationService.shared.focusInlineSearchIfDialogActive() {
            return
        } else {
            // 固定窗口在后台时也走正常呼出流程，重新读取访达选区。
            quickSearchContextCoordinator.invokeFromShortcut()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 撤销记录只存内存：清掉上次崩溃或强退残留的状态文件，免得扩展显示无效的撤销菜单项
        UndoCenter.shared.clear()

        // 「切换隐藏文件」在扩展端是无状态固定文案（见 FinderSync.menu(for:) 里该菜单项的说明），
        // 不再需要在启动时把 SharedConfig 锚定到 Finder 真实状态。

        // 根据偏好动态设定激活策略
        if alwaysShowDockIcon {
            NSApp.setActivationPolicy(.regular)
        } else {
            NSApp.setActivationPolicy(.accessory)
        }
        NSLog("[AppDelegate] activation policy = \(alwaysShowDockIcon ? "regular" : "accessory")")
        TransientWindowManager.shared.startTrackingFrontmostApplications()
        TransientWindowManager.shared.onClosed = {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                FinderShortcutInterceptor.shared.refresh()
            }
        }

        // 在任何窗口创建前应用用户选择的浅色 / 深色外观并同步主题配置
        FRAppearanceMode.stored.apply()
        SharedConfig.shared.appTheme = FRThemeID.current

        RecentOperations.shared.setCapacity(UserDefaults.standard.object(forKey: RecentOperations.capacityKey) as? Int ?? 100)
        TransferProgressController.shared.install()
        // 在更新日志和 Finder 扩展注册写入新版本前读取，包含自动更新后的后台重启。
        let previousVersion = UserDefaults.standard.string(forKey: FinderRestarter.lastVersionKey)
            ?? UserDefaults.standard.string(forKey: ChangelogBadgeStore.lastChangelogVersionKey)
        ChangelogBadgeStore.shared.evaluateOnLaunch(
            hasCompletedOnboarding: UserDefaults.standard.bool(forKey: "hasCompletedOnboarding")
        )
        setupStatusItem()

        // 注册 macOS Services：让右键操作在 iCloud / Google Drive 等 File Provider
        // 云盘文件夹中也可用（这些目录归云盘自己的扩展，FinderSync 扩展拿不到右键菜单）。
        // 先补上默认快捷键（每行只补一次、只填空位，不覆盖用户设置），
        // 再把设置里的快捷键同步成系统服务快捷键（覆盖升级前的旧状态），register 内会刷新服务缓存
        FinderShortcutInterceptor.applyDefaultShortcutsIfNeeded()
        let toggleQuickSearch: () -> Void = { [weak self] in self?.toggleQuickSearchFromShortcut() }
        GlobalDirectoryShortcut.shared.start(showPrompt: toggleQuickSearch)
        FileSearchIndexService.shared.start()
        QuickSearchHomeCache.shared.prewarm()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.prewarmQuickSearchPanelIfNeeded()
        }
        ClipboardHistoryService.shared.start()
        GlobalClipboardShortcut.shared.start { ClipboardHistoryController.shared.toggleFromShortcut() }
        ScreenshotService.shared.start()
        PrinterService.shared.start()
        QuickLookInfoBarService.shared.start()
        FileDialogNavigationService.shared.start()
        ServiceShortcutSync.run()
        ServicesProvider.register { [weak self] urls, caller in
            self?.quickSearchContextCoordinator.deliverService(urls: urls, callerBundleId: caller)
        }
        // 授权「辅助功能」后快捷键由按键拦截处理，访达在前台时生效
        FinderShortcutInterceptor.shared.start(showDirectoryPrompt: toggleQuickSearch)

        // 自动注册并启用自身包含的 FinderSync 扩展
        registerFinderSyncPlugin()

        // 新版完成基本初始化后回执，再报告上次更新遗留的错误
        confirmInstalledVersion()
        checkLastUpdateError()

        // 监听窗口关闭：当所有标准窗口都关闭后，恢复 accessory（隐藏 Dock 图标）
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowWillClose(_:)),
            name: NSWindow.willCloseNotification, object: nil)

        // 监听偏好变化：实时切换菜单栏图标显隐
        NotificationCenter.default.addObserver(
            self, selector: #selector(defaultsChanged),
            name: UserDefaults.didChangeNotification, object: nil)

        // 失败反馈独立于历史保留条数与菜单栏图标。
        NotificationCenter.default.addObserver(
            self, selector: #selector(operationDidFinish(_:)),
            name: RecentOperations.didFinishNotification, object: nil)

        NotificationCenter.default.addObserver(
            self, selector: #selector(updateStatusDidChange),
            name: UpdateChecker.statusDidChangeNotification, object: nil)

        NotificationCenter.default.addObserver(
            self, selector: #selector(openOnboarding),
            name: .openOnboarding, object: nil)

        UpdateChecker.shared.configureAutomaticUpdates()

        // 设置和引导也会排到主队列；把贺卡排在它们后面，后台启动同样会执行。
        defer {
            if AppUpdateTracker.claimNewYearCard(
                previousVersion: previousVersion,
                currentVersion: UpdateChecker.shared.currentAppVersion,
                defaults: .standard
            ) {
                DispatchQueue.main.async { [weak self] in
                    self?.newYearCard = NewYearCardPanel.present()
                }
            }
        }

        let showSettings = LaunchPresentation.shouldShowSettings(
            isDefaultLaunch: notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool ?? false,
            event: NSAppleEventManager.shared().currentAppleEvent,
            receivedURL: receivedLaunchURL,
            arguments: ProcessInfo.processInfo.arguments)
        NSLog("[AppDelegate] launch presentation: showSettings=\(showSettings)")
        guard showSettings else { return }

        // 仅主动打开时展示引导或设置，后台唤醒不标记引导完成。
        let hasCompletedOnboarding = UserDefaults.standard.bool(forKey: "hasCompletedOnboarding")
        if !hasCompletedOnboarding {
            // 弹出即视为已完成：用户若用红点直接关窗，OnboardingView 的「开始使用」不会执行，
            // 标志位会一直是 false，导致此后每次冷启动（含右键 IPC 冷启动、开机自启）
            // 都重复弹引导并抢焦。用户已看过引导即视为完成。
            UserDefaults.standard.set(true, forKey: "hasCompletedOnboarding")
            showOnboarding()
        } else {
            openSettings()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        UndoCenter.shared.clear()
        FileSearchIndexService.shared.prepareForTermination()
        ClipboardHistoryService.shared.prepareForTermination()
        QuickLookInfoBarService.shared.prepareForTermination()
        FileDialogNavigationService.shared.stop()
    }

    // MARK: - Reopen 响应（Spotlight / 启动台 / 访达重复打开）

    /// 只在用户主动"重新打开"已运行的 App（双击图标、启动台、Spotlight 回车）时由系统派发；
    /// 首次启动另由 LaunchPresentation 判断来源；Services 和 IPC 唤醒不应弹设置。
    ///
    /// ⚠️ 不要在 applicationDidBecomeActive 或 kAEOpenApplication/kAEReopenApplication
    /// AppleEvent 里弹设置：Services 派发会激活 App、IPC 冷启动会收到 kAEOpenApplication，
    /// 都会导致右键"打开终端"时误弹设置窗口并抢焦（2026-09 已修，勿回归）。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        NSLog("[AppDelegate] applicationShouldHandleReopen: hasVisibleWindows=\(flag)")
        openSettings()
        return true
    }

    var isUpdatingStatusItemVisibility = false
}
