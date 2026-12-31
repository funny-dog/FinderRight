import AppKit
import ApplicationServices
import Carbon.HIToolbox
import FinderRightKit

/// 仅观察前台应用的打开/保存对话框，在窗口旁显示轻量目录条并负责目录跳转。
/// 跨进程 AX 读取与目录切换均在串行后台队列上执行，不阻塞主线程。
final class FileDialogNavigationService: ObservableObject {
    static let shared = FileDialogNavigationService()
    private static let key = "fileDialogNavigationEnabled"
    @Published private(set) var isEnabled = UserDefaults.standard.bool(forKey: key)

    private let queue = DispatchQueue(label: "com.finderright.file-dialog", qos: .userInitiated)
    private var observer: AXObserver?
    private var activation: NSObjectProtocol?
    private var follow: Timer?
    private var refresh: DispatchWorkItem?
    private var session = 0
    private var scanning = false
    private var jumping = false
    private var dialog: SystemFileDialog?
    /// 用户主动收起后，在同一个对话框关闭前不再重复弹出。
    private var dismissedDialog: SystemFileDialog?

    private lazy var panel: FileDialogFolderPanel = {
        let view = FileDialogFolderPanel()
        view.picked = { [weak self] in self?.jump(to: $0) }
        view.dismissed = { [weak self] in self?.dismissForCurrentDialog() }
        return view
    }()

    private init() {}

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.key)
        if enabled { start() } else { stop() }
    }

    func start() {
        guard isEnabled, activation == nil else { return }
        activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.observeFrontApp() }
        observeFrontApp()
    }

    func stop() {
        if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
        activation = nil
        dismissedDialog = nil
        detach()
    }

    private func hide() {
        follow?.invalidate()
        follow = nil
        if dialog != nil || panel.isVisible { panel.dismissBar() }
        dialog = nil
    }

    private func dismissForCurrentDialog() {
        dismissedDialog = dialog
        hide()
    }

    private func detach() {
        session += 1
        refresh?.cancel()
        refresh = nil
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observer = nil
        hide()
    }

    private func observeFrontApp() {
        detach()
        guard isEnabled, FinderShortcutInterceptor.isAccessibilityTrustedSilently(),
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              pid != ProcessInfo.processInfo.processIdentifier else { return }
        let round = session
        queue.async {
            let app = SystemFileDialog.application(pid)
            var observer: AXObserver?
            AXObserverCreate(pid, { _, _, _, _ in
                FileDialogNavigationService.shared.scheduleScan()
            }, &observer)
            guard let observer else { return }
            for event in [kAXWindowCreatedNotification, kAXSheetCreatedNotification,
                          kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification,
                          kAXFocusedUIElementChangedNotification] {
                AXObserverAddNotification(observer, app, event as CFString, nil)
            }
            DispatchQueue.main.async {
                guard self.session == round else { return }
                self.observer = observer
                CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
                self.scheduleScan()
            }
        }
    }

    private func scheduleScan() {
        guard observer != nil, !jumping else { return }
        refresh?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.scan() }
        refresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }

    private func scan() {
        guard observer != nil, !jumping,
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
        guard !scanning else { scheduleScan(); return }
        scanning = true
        let round = session
        let previous = dialog
        let dismissed = dismissedDialog
        queue.async { [self] in
            let found = SystemFileDialog.current(pid: pid)
            let dismissedStillOpen = dismissed?.exists == true
            let skip: Bool
            if let dismissed, let found {
                skip = dismissedStillOpen && CFEqual(dismissed.panel, found.panel)
            } else {
                skip = false
            }

            let sections: FileDialogFolderPanel.Sections?
            if let found, !skip, previous.map({ CFEqual($0.panel, found.panel) }) != true {
                let finderFolders = FinderShortcutInterceptor.shared.readFinderWindowDirectories()
                SharedConfig.shared.reload()
                let favoriteFolders = FileDialogNavigation.favoriteFolders(
                    paths: SharedConfig.shared.orderedFavoriteDirectories
                )
                sections = FileDialogFolderPanel.Sections(finder: finderFolders, favorites: favoriteFolders)
            } else {
                sections = nil
            }

            DispatchQueue.main.async {
                self.scanning = false
                guard round == self.session, !self.jumping else { return }
                if !dismissedStillOpen { self.dismissedDialog = nil }
                guard let found, !skip, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                    self.hide()
                    return
                }
                if let sections, sections.isEmpty {
                    self.hide()
                    return
                }
                self.dialog = found
                self.panel.display(kind: found.kind, bounds: found.bounds, sections: sections)
                // 拖动、缩放、关闭通知并非所有宿主都会发出，仅在面板可见期间校准位置。
                if self.follow == nil {
                    self.follow = Timer.scheduledTimer(withTimeInterval: 0.22, repeats: true) { [weak self] _ in
                        self?.scan()
                    }
                }
            }
        }
    }

    private func jump(to target: URL) {
        guard let dialog, !jumping else { return }
        jumping = true
        let round = session
        let keyCode = FinderShortcutInterceptor.chord(for: ActionShortcut(key: "g", modifiers: 0))?.keyCode ?? kVK_ANSI_G
        GlobalDirectoryShortcut.shared.yieldToDialog(keyCode: keyCode)
        queue.async {
            let failure: String?
            if QuickSearchContextParser.directory(fromDocument: target.absoluteString) == nil {
                failure = NSLocalizedString("无法读取此目录", comment: "")
            } else if FileDialogNavigation.sameDirectory(dialog.currentDirectory(), target) {
                failure = nil
            } else {
                failure = dialog.navigate(to: target, keyCode: keyCode) {
                    DispatchQueue.main.sync { self.session == round }
                }
            }
            DispatchQueue.main.async {
                GlobalDirectoryShortcut.shared.resumeAfterDialog()
                self.jumping = false
                if let failure, self.session == round {
                    ClipboardToast.show(message: failure, style: .failure)
                }
                self.scheduleScan()
            }
        }
    }
}

private extension AXUIElement {
    func element(_ key: String) -> AXUIElement? { AXUIElement.from(copyAttribute(key)) }
    var identifier: String? { copyAttribute(kAXIdentifierAttribute) as? String }
    var role: String? { copyAttribute(kAXRoleAttribute) as? String }
}

private struct SystemFileDialog {
    let pid: pid_t
    let panel: AXUIElement
    let kind: FileDialogNavigation.Kind
    let bounds: CGRect

    static func application(_ pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.18)
        return app
    }

    static func current(pid: pid_t) -> Self? {
        guard var target = application(pid).element(kAXFocusedWindowAttribute) else { return nil }
        // 既有独立窗口，也有挂在文档窗口上的 Sheet；出现覆盖确认等子弹窗时自动让开。
        for _ in 0..<3 {
            guard let sheet = target.children.first(where: { $0.role == "AXSheet" }) else { break }
            target = sheet
        }
        guard let kind = FileDialogNavigation.kind(role: target.role, identifier: target.identifier),
              let bounds = target.windowAXFrame, !bounds.isEmpty else { return nil }
        return Self(pid: pid, panel: target, kind: kind, bounds: bounds)
    }

    var exists: Bool { panel.identifier == kind.rawValue }

    func currentDirectory() -> URL? {
        guard let value = panel.copyAttribute(kAXDocumentAttribute) as? String,
              let url = URL(string: value), url.isFileURL else { return nil }
        return QuickSearchContextParser.directory(fromDocument: value)
    }

    private var active: Bool {
        AXIsProcessTrusted() && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    private func focusedControl() -> AXUIElement? {
        let app = Self.application(pid)
        guard active, app.copyAttribute(kAXFrontmostAttribute) as? Bool == true,
              let field = app.element(kAXFocusedUIElementAttribute),
              field.copyAttribute(kAXFocusedAttribute) as? Bool == true,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        return field
    }

    // 进程定向按键无法可靠送到 XPC 远程文件面板；只在焦点与原宿主完全一致时投递导航按键。
    private func sendKey(_ code: Int, character: UniChar?, focus: AXUIElement, modifiers: CGEventFlags = []) -> Bool {
        let source = CGEventSource(stateID: .combinedSessionState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: false),
              let current = focusedControl(), CFEqual(current, focus) else { return false }
        for event in [down, up] {
            event.flags = modifiers
            if var unit = character {
                event.keyboardSetUnicodeString(stringLength: 1, unicodeString: &unit)
            }
        }
        down.post(tap: .cgSessionEventTap)
        up.post(tap: .cgSessionEventTap)
        return true
    }

    /// 宿主有时把前往文件夹作为独立焦点窗口暴露，有时只在焦点控件的祖先中出现。
    /// 仅认可归属当前对话框的 GoToWindow / PathTextField，不误写文件名或搜索框。
    private func pathField(_ app: AXUIElement) -> AXUIElement? {
        guard active, exists, let window = app.element(kAXFocusedWindowAttribute),
              let field = app.element(kAXFocusedUIElementAttribute),
              field.role == "AXTextField" || field.role == "AXComboBox" else { return nil }
        var ancestor: AXUIElement? = field
        var pathControl: AXUIElement?
        var goTo: AXUIElement?
        var inside = false
        for _ in 0..<14 {
            guard let node = ancestor, node.role != "AXApplication" else { break }
            if CFEqual(node, panel) { inside = true; break }
            if node.identifier == "PathTextField" { pathControl = node }
            if node.identifier == "GoToWindow" { goTo = node }
            ancestor = node.element(kAXParentAttribute)
        }
        guard inside, goTo != nil || pathControl != nil,
              CFEqual(window, panel) || goTo.map({ CFEqual(window, $0) }) == true ||
              panel.element(kAXWindowAttribute).map({ CFEqual(window, $0) }) == true else { return nil }
        return field
    }

    func navigate(to directory: URL, keyCode: Int, valid: () -> Bool) -> String? {
        guard active, valid(), let focus = focusedControl(),
              let current = Self.current(pid: pid), CFEqual(current.panel, panel),
              sendKey(keyCode, character: 103, focus: focus, modifiers: [.maskCommand, .maskShift]) else {
            return NSLocalizedString("文件窗口焦点已变化，已停止切换", comment: "")
        }
        let app = Self.application(pid)
        let openDeadline = ProcessInfo.processInfo.systemUptime + 1.5
        while active && valid() && ProcessInfo.processInfo.systemUptime < openDeadline {
            Thread.sleep(forTimeInterval: 0.015)
            guard let field = pathField(app) else { continue }
            let path = directory.path == "/" ? "/" : directory.path + "/"
            guard active, valid(),
                  AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, path as CFString) == .success else {
                return NSLocalizedString("系统路径框不可写，请手动选择目录", comment: "")
            }
            // 动态短轮询：连续两次确认焦点与完整路径稳定后立刻回车，尽量缩短路径框停留时间。
            let settleDeadline = ProcessInfo.processInfo.systemUptime + 0.35
            var stableChecks = 0
            Thread.sleep(forTimeInterval: 0.025)
            while active && valid() && ProcessInfo.processInfo.systemUptime < settleDeadline {
                if let focused = pathField(app), CFEqual(field, focused),
                   FileDialogNavigation.matchesPath(field.copyAttribute(kAXValueAttribute) as? String, directory: directory) {
                    stableChecks += 1
                    if stableChecks >= 2 {
                        guard sendKey(kVK_Return, character: 13, focus: field) else {
                            return NSLocalizedString("路径或焦点已变化，请在系统窗口中确认", comment: "")
                        }
                        return nil
                    }
                } else {
                    stableChecks = 0
                }
                Thread.sleep(forTimeInterval: 0.018)
            }
            return NSLocalizedString("路径或焦点已变化，请在系统窗口中确认", comment: "")
        }
        return NSLocalizedString("未识别到系统路径框，请手动选择目录", comment: "")
    }
}
