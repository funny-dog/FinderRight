import SwiftUI
import FinderRightKit

extension AppDelegate {
    // 供 Settings scene 的 ⌘, 命令与状态栏菜单共用（@objc 供 #selector 使用）
    @objc func openSettings() {
        NSApp.setActivationPolicy(.regular)
        // accessory→regular 切换需延一拍，否则窗口创建早于策略生效会不显示
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.settingsWindow == nil {
                let win = SettingsWindow(
                    contentRect: NSRect(origin: .zero, size: SettingsWindowLayout.defaultFullSize),
                    // 侧边栏延伸到标题栏下方：隐藏标题文字、标题栏透明。
                    // 刻意不设 isMovableByWindowBackground：整窗背景拖动会和 SwiftUI 的拖拽排序抢事件，
                    // 在 macOS 13 上表现为「拖手柄时窗口跟着鼠标走、无法换行」（Issue #7）。
                    // 拖动窗口改用顶端一条显式的拖动条（installTitleDragBar）
                    styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                    backing: .buffered,
                    defer: false
                )
                win.title = "FinderRight"
                win.titlebarAppearsTransparent = true
                win.titleVisibility = .hidden
                win.isReleasedWhenClosed = false
                // NSHostingController/NSHostingView 直接作为 contentView 时会在布局后覆盖 NSWindow.minSize，
                // 改用普通 NSView 容器包裹并清空 sizingOptions，保证最小尺寸下限稳定生效。
                let container = NSView(frame: NSRect(origin: .zero, size: SettingsWindowLayout.defaultFullSize))
                let hostingView = NSHostingView(rootView: SettingsView())
                hostingView.sizingOptions = []
                hostingView.autoresizingMask = [.width, .height]
                hostingView.frame = container.bounds
                container.addSubview(hostingView)
                win.contentView = container
                SettingsPresentation.shared.attach(to: win)
                installTitleDragBar(in: win)
                self.settingsWindow = win
            }
            self.settingsWindow?.makeKeyAndOrderFront(nil)
            self.settingsWindow?.orderFrontRegardless()
            if let window = self.settingsWindow {
                TransientWindowManager.shared.registerStandardWindow(window)
            }
            if NSApp.activationPolicy() != .regular {
                NSApp.setActivationPolicy(.regular)
            }
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// 在窗口顶端挂一条显式的拖动条，取代 isMovableByWindowBackground。
    /// 直接 addSubview 而不走 SwiftUI 的 overlay：NSViewRepresentable 能否拿到鼠标事件
    /// 取决于 SwiftUI 的命中测试，实测不稳定；这里需要的是确定性。
    func installTitleDragBar(in window: NSWindow) {
        guard let content = window.contentView else { return }
        let bar = WindowDragBar()
        bar.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: content.topAnchor),
            // 让开红绿灯：即使它们与内容区的层叠顺序变化也不会被拖动条盖住
            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 78),
            // 右上角留给模式胶囊，避免拖动条抢走按钮点击。
            bar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -148),
            bar.heightAnchor.constraint(equalToConstant: 28),
        ])
    }

    func prewarmQuickSearchPanelIfNeeded() {
        guard reusableQuickSearchPanel == nil else { return }
        reusableQuickSearchPanel = QuickSearchController.makePanelShell()
    }

    func openGoToDirectory(
        initialPath: String = "",
        failure: String? = nil,
        finderContext: QuickSearchActionContext = .none,
        launchRound: UInt64 = 0,
        dialogTarget: FileDialogQuickSearchTarget? = nil
    ) {
        if let quickSearchController {
            quickSearchController.bringToFront(
                initialPath: initialPath,
                failure: failure,
                finderContext: finderContext,
                launchRound: launchRound,
                dialogTarget: dialogTarget
            )
            return
        }

        let panel = reusableQuickSearchPanel ?? QuickSearchController.makePanelShell()
        reusableQuickSearchPanel = panel

        let controller = QuickSearchController(
            initialPath: initialPath,
            failure: failure,
            finderContext: finderContext,
            launchRound: launchRound,
            dialogTarget: dialogTarget,
            homeCache: .shared,
            reusablePanel: panel,
            onClose: { [weak self] in
                self?.quickSearchController = nil
            }
        )
        quickSearchController = controller
        controller.show()
    }

    /// 设置页「重新查看引导」：从头开始
    @objc func openOnboarding() {
        showOnboarding()
    }

    /// 菜单栏「启用 Finder 扩展…」：直接从扩展步骤开始
    @objc func openExtensionSetup() {
        showOnboarding(startingAt: OnboardingView.extensionStep)
    }

    /// 引导窗口已打开时只把它提到前面，不重置用户当前所在的步骤
    func showOnboarding(startingAt step: Int = 0) {
        NSApp.setActivationPolicy(.regular)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.onboardingWindow == nil {
                let hosting = NSHostingController(rootView: OnboardingView(initialStep: step, onClose: { [weak self] in
                    self?.onboardingWindow?.close()
                }))
                let win = NSWindow(contentViewController: hosting)
                win.title = self.L("欢迎使用 FinderRight")
                win.styleMask = [.titled, .closable, .fullSizeContentView]
                win.titlebarAppearsTransparent = true
                win.titleVisibility = .hidden
                win.isMovableByWindowBackground = true
                win.isReleasedWhenClosed = false
                win.setContentSize(NSSize(width: 600, height: 500))
                win.center()
                self.onboardingWindow = win
            }
            self.onboardingWindow?.makeKeyAndOrderFront(nil)
            self.onboardingWindow?.orderFrontRegardless()
            if let window = self.onboardingWindow {
                TransientWindowManager.shared.registerStandardWindow(window)
            }
            if NSApp.activationPolicy() != .regular {
                NSApp.setActivationPolicy(.regular)
            }
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    // MARK: - 窗口与激活策略

    /// 标准窗口关闭后统一恢复来源应用与 Dock 状态；临时窗口 delegate 也会登记，管理器会去重。
    @objc func windowWillClose(_ note: Notification) {
        guard let closing = note.object as? NSWindow else { return }
        if closing === settingsWindow {
            SettingsPresentation.shared.detach(from: closing)
            // 关闭后 AppKit 可能仍持有窗口，释放保存名称供下次创建恢复。
            closing.setFrameAutosaveName("")
            settingsWindow = nil
        }
        if closing === onboardingWindow { onboardingWindow = nil }
        TransientWindowManager.shared.windowWillClose(closing)
    }

}

// MARK: - 设置窗口（键盘导航与 ⌘W 关闭）

private final class SettingsWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, handleKeyDown(event) {
            return
        }
        super.sendEvent(event)
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let input = SettingsKeyInput(
            keyCode: event.keyCode,
            charactersIgnoringModifiers: event.charactersIgnoringModifiers,
            hasCommand: flags.contains(.command),
            hasControl: flags.contains(.control),
            hasOption: flags.contains(.option),
            hasShift: flags.contains(.shift)
        )
        let context = SettingsKeyboardContext(
            isCompactMode: SettingsPresentation.shared.isCompact,
            isTransitioning: SettingsPresentation.shared.isTransitioning,
            hasPresentedSheet: attachedSheet != nil,
            isRecordingShortcut: SettingsNavigation.shared.isRecordingShortcut,
            isEditingText: isEditingText,
            isControlFocused: isControlFocused
        )
        guard let command = SettingsKeyboardNavigation.command(for: input, context: context) else {
            return false
        }
        switch command {
        case .closeWindow:
            performClose(nil)
            return true
        case .selectTab, .selectPreviousTab, .selectNextTab:
            let previousTab = SettingsNavigation.shared.selectedTab
            guard SettingsNavigation.shared.handleKeyboardCommand(command) else {
                return false
            }
            if SettingsNavigation.shared.selectedTab != previousTab {
                makeFirstResponder(nil)
            }
            return true
        }
    }

    private var isEditingText: Bool {
        guard let responder = firstResponder else { return false }
        if responder is NSText { return true }
        if let textField = responder as? NSTextField, textField.isEditable { return true }
        return false
    }

    private var isControlFocused: Bool {
        guard let responder = firstResponder else { return false }
        return responder is NSPopUpButton
            || responder is NSSegmentedControl
            || responder is NSSlider
            || responder is NSStepper
            || responder is NSTableView
            || responder is NSOutlineView
            || responder is NSComboBox
            || responder is NSDatePicker
    }
}

// MARK: - 窗口拖动条

/// 窗口顶端的拖动条：只有这一条响应「拖窗口」。
///
/// 之前用 isMovableByWindowBackground 让整个窗口背景可拖，它会和 SwiftUI 的拖拽会话抢同一个
/// mouseDown：在 macOS 13 上两条路径同时启动，窗口跟着鼠标走，指针相对列表行的位移恒为 0，
/// 拖拽排序因此永远换不了行（Issue #7）。改成只留一条后既彻底避开抢事件，
/// 也符合设置窗口「点开关时不该把窗口拖走」的预期。
private final class WindowDragBar: NSView {
    override var isOpaque: Bool { false }

    /// 窗口未激活时第一次按下也能直接开拖，与系统标题栏一致
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        // 双击与系统标题栏行为保持一致（设置 - 桌面与程序坞 - 双击窗口标题栏）
        if event.clickCount == 2 {
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
            case "Minimize": window.performMiniaturize(nil)
            case "None": break
            default:
                if window.styleMask.contains(.resizable) { window.zoom(nil) }
            }
            return
        }
        window.performDrag(with: event)
    }
}
