import AppKit
import ApplicationServices
import Carbon.HIToolbox
import FinderRightKit

/// 仅观察前台应用的窗口变化。跨进程读取和目录探测都在串行后台队列上。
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
    private lazy var panel: FileDialogFolderPanel = {
        let view = FileDialogFolderPanel()
        view.picked = { [weak self] in self?.jump(to: $0) }
        view.authorize = { [weak self] in self?.authorizeFinder() }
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
        detach()
    }

    private func hide() {
        follow?.invalidate()
        follow = nil
        if dialog != nil { panel.orderOut(nil) }
        dialog = nil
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

    private func authorizeFinder() {
        guard isEnabled, dialog != nil else { return }
        hide()
        queue.async {
            let status = FinderWindowReader.permission(request: true)
            DispatchQueue.main.async {
                guard self.isEnabled else { return }
                if status == OSStatus(errAEEventNotPermitted) {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!)
                }
                self.observeFrontApp()
            }
        }
    }

    private func scan() {
        guard observer != nil, !jumping, let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
        guard !scanning else { scheduleScan(); return }
        scanning = true
        let round = session
        let previous = dialog
        queue.async { [self] in
            let found = SystemFileDialog.current(pid: pid)
            let snapshot: FinderWindowReader.Snapshot?
            if let found, previous.map({ CFEqual($0.panel, found.panel) }) != true {
                snapshot = FinderWindowReader.snapshot {
                    FinderShortcutInterceptor.shared.readFinderWindowDirectories()
                }
            } else {
                snapshot = nil
            }
            DispatchQueue.main.async {
                self.scanning = false
                guard round == self.session, !self.jumping else { return }
                guard let found, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                    self.hide()
                    return
                }
                self.dialog = found
                self.panel.display(kind: found.kind, bounds: found.bounds, snapshot: snapshot)
                // 拖动、关闭通知并非所有宿主都会发出。只在面板可见期间校准位置。
                if self.follow == nil {
                    self.follow = Timer.scheduledTimer(withTimeInterval: 0.22, repeats: true) { [weak self] _ in
                        self?.scan()
                    }
                }
            }
        }
    }

    private func jump(to url: URL) {
        guard let dialog, !jumping else { return }
        jumping = true
        hide()
        let round = session
        let chord = FinderShortcutInterceptor.chord(for: ActionShortcut(key: "g", modifiers: 0))
        queue.async {
            let success = dialog.jump(to: url, keyCode: chord?.keyCode ?? kVK_ANSI_G) {
                DispatchQueue.main.sync { self.session == round }
            }
            DispatchQueue.main.async {
                self.jumping = false
                if !success, self.session == round {
                    ClipboardToast.show(message: NSLocalizedString("未能切换目录，请在文件窗口中手动选择", comment: ""), style: .failure)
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
        // 既有独立窗口，也有挂在文档窗口上的 Sheet。覆盖确认等子弹窗需让开。
        for _ in 0..<3 {
            guard let sheet = target.children.first(where: { $0.role == "AXSheet" }) else { break }
            target = sheet
        }
        guard let kind = FileDialogNavigation.kind(role: target.role, identifier: target.identifier),
              let bounds = target.windowAXFrame, !bounds.isEmpty else { return nil }
        return Self(pid: pid, panel: target, kind: kind, bounds: bounds)
    }

    private var active: Bool {
        AXIsProcessTrusted() && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    // 直接投递给宿主进程，不向系统全局按键流发送快速搜索快捷键。
    private func key(_ code: Int, modifiers: CGEventFlags = []) -> Bool {
        let source = CGEventSource(stateID: .privateState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: false),
              active else { return false }
        down.flags = modifiers
        up.flags = modifiers
        down.postToPid(pid)
        up.postToPid(pid)
        return true
    }

    private func pathField(_ app: AXUIElement) -> AXUIElement? {
        guard let window = app.element(kAXFocusedWindowAttribute),
              let field = app.element(kAXFocusedUIElementAttribute),
              field.role == "AXTextField" || field.role == "AXComboBox",
              let parent = field.element(kAXParentAttribute) else { return nil }
        let sheet = parent.identifier == "GoToWindow" ? parent : parent.element(kAXParentAttribute)
        guard let sheet, sheet.identifier == "GoToWindow",
              field.identifier == "PathTextField" || parent.identifier == "PathTextField",
              CFEqual(window, sheet) || CFEqual(window, panel),
              panel.children.contains(where: { CFEqual($0, sheet) }) ||
                sheet.element(kAXParentAttribute).map({ CFEqual($0, panel) }) == true,
              active else { return nil }
        return field
    }

    func jump(to url: URL, keyCode: Int, stillCurrent: () -> Bool) -> Bool {
        guard QuickSearchContextParser.directory(fromDocument: url.absoluteString) != nil,
              active, let current = Self.current(pid: pid), CFEqual(current.panel, panel),
              stillCurrent(), key(keyCode, modifiers: [.maskCommand, .maskShift]) else { return false }
        let app = Self.application(pid)
        let deadline = ProcessInfo.processInfo.systemUptime + 1.6
        while active && stillCurrent() && ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.04)
            guard let field = pathField(app) else { continue }
            let path = url.path == "/" ? "/" : url.path + "/"
            guard stillCurrent(),
                  AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, path as CFString) == .success else { return false }
            // 等路径补全，回车前再次检查同一弹窗、同一输入框和完整路径。
            Thread.sleep(forTimeInterval: 0.14)
            guard stillCurrent(), let focused = pathField(app), CFEqual(field, focused),
                  FileDialogNavigation.matchesPath(field.copyAttribute(kAXValueAttribute) as? String, directory: url),
                  let last = app.element(kAXFocusedUIElementAttribute), CFEqual(field, last) else { return false }
            return key(kVK_Return)
        }
        return false
    }
}
