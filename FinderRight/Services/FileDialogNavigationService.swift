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
    /// 交回系统后不再覆盖同一个面板，包括路径框或覆盖确认暂时取得焦点的情况。
    private var nativeOnly: SystemFileDialog?
    private lazy var panel: FileDialogFolderPanel = {
        let view = FileDialogFolderPanel()
        view.picked = { [weak self] in self?.jump(to: $0) }
        view.useSystem = { [weak self] in self?.returnToSystem() }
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
        nativeOnly = nil
        detach()
    }

    private func hide() {
        follow?.invalidate()
        follow = nil
        if dialog != nil { panel.dismissBrowser() }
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
        let excluded = nativeOnly
        queue.async { [self] in
            let found = SystemFileDialog.current(pid: pid)
            let snapshot: FinderWindowReader.Snapshot?
            let excludedStillOpen = excluded?.exists == true
            let skip: Bool
            if let excluded, let found {
                skip = excludedStillOpen && CFEqual(excluded.panel, found.panel)
            } else {
                skip = false
            }
            if let found, !skip, previous.map({ CFEqual($0.panel, found.panel) }) != true {
                snapshot = FinderWindowReader.snapshot {
                    FinderShortcutInterceptor.shared.readFinderWindowDirectories()
                }
            } else {
                snapshot = nil
            }
            let directory = snapshot == nil ? nil : found?.currentDirectory()
            let name = snapshot == nil ? nil : found?.saveNameField()?.copyAttribute(kAXValueAttribute) as? String
            DispatchQueue.main.async {
                self.scanning = false
                guard round == self.session, !self.jumping else { return }
                if !excludedStillOpen { self.nativeOnly = nil }
                guard let found, !skip, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                    self.hide()
                    return
                }
                self.dialog = found
                let browser = snapshot.map {
                    FileDialogBrowser(snapshot: $0, kind: found.kind, initial: directory, name: name)
                }
                self.panel.display(bounds: found.bounds, browser: browser)
                // 拖动、关闭通知并非所有宿主都会发出。只在面板可见期间校准位置。
                if self.follow == nil {
                    self.follow = Timer.scheduledTimer(withTimeInterval: 0.22, repeats: true) { [weak self] _ in
                        self?.scan()
                    }
                }
            }
        }
    }

    private func returnToSystem() {
        session += 1
        nativeOnly = dialog
        hide()
    }

    private func jump(to target: FileDialogNavigation.Target) {
        guard let dialog, !jumping else { return }
        jumping = true
        returnToSystem()
        let round = session
        let keyCode = FinderShortcutInterceptor.chord(for: ActionShortcut(key: "g", modifiers: 0))?.keyCode ?? kVK_ANSI_G
        GlobalDirectoryShortcut.shared.yieldToDialog(keyCode: keyCode)
        queue.async {
            let failure = dialog.apply(target, keyCode: keyCode) {
                DispatchQueue.main.sync { self.session == round }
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

    private func focusedControl() -> AXUIElement? {
        let app = Self.application(pid)
        guard active, app.copyAttribute(kAXFrontmostAttribute) as? Bool == true,
              let field = app.element(kAXFocusedUIElementAttribute),
              field.copyAttribute(kAXFocusedAttribute) as? Bool == true,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        return field
    }

    // 进程定向按键无法可靠送到远程面板。只在系统焦点与宿主一致时投递导航按键。
    private func key(_ code: Int, focus: AXUIElement, modifiers: CGEventFlags = []) -> Bool {
        let source = CGEventSource(stateID: .combinedSessionState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: false),
              let current = focusedControl(), CFEqual(current, focus) else { return false }
        var unit: UniChar = code == kVK_Return ? 13 : 103
        for event in [down, up] {
            event.flags = modifiers
            event.keyboardSetUnicodeString(stringLength: 1, unicodeString: &unit)
        }
        down.post(tap: .cgSessionEventTap)
        up.post(tap: .cgSessionEventTap)
        return true
    }

    var exists: Bool { panel.identifier == kind.rawValue }

    /// 宿主有时把前往文件夹作为独立焦点窗口暴露，有时只在焦点控件的祖先中出现。
    /// 不依赖固定父子层数，也不将其他输入框（文件名、搜索框）当成路径框。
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

    private func navigate(to url: URL, isFile: Bool, keyCode: Int, valid: () -> Bool) -> String? {
        guard valid(), let focus = focusedControl(), let current = Self.current(pid: pid),
              CFEqual(current.panel, panel), key(keyCode, focus: focus, modifiers: [.maskCommand, .maskShift]) else {
            return NSLocalizedString("文件窗口焦点已变化，已停止切换", comment: "")
        }
        let app = Self.application(pid)
        let deadline = ProcessInfo.processInfo.systemUptime + 1.6
        while valid() && ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.04)
            guard let field = pathField(app) else { continue }
            let path = isFile || url.path == "/" ? url.path : url.path + "/"
            guard valid(), AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, path as CFString) == .success else {
                return NSLocalizedString("系统路径框不可写，请手动选择目录", comment: "")
            }
            // 等待系统完成路径补全后，重新检查原始面板及路径框的身份和内容。
            Thread.sleep(forTimeInterval: 0.22)
            guard valid(), let focused = pathField(app), CFEqual(field, focused),
                  FileDialogNavigation.matchesPath(field.copyAttribute(kAXValueAttribute) as? String, directory: url),
                  key(kVK_Return, focus: field) else {
                return NSLocalizedString("路径或焦点已变化，请在系统窗口中确认", comment: "")
            }
            return nil
        }
        return NSLocalizedString("未识别到系统路径框，请手动选择目录", comment: "")
    }

    func apply(_ target: FileDialogNavigation.Target, keyCode: Int, stillCurrent: () -> Bool) -> String? {
        func valid() -> Bool { active && stillCurrent() }
        func original() -> Bool {
            guard valid(), let current = Self.current(pid: pid) else { return false }
            return CFEqual(current.panel, panel) && focusedControl() != nil
        }
        guard QuickSearchContextParser.directory(fromDocument: target.directory.absoluteString) != nil else {
            return NSLocalizedString("无法读取此目录", comment: "")
        }
        // 非激活浮窗关闭后，先等宿主拿回键盘焦点。
        for _ in 0..<15 {
            if !valid() || original() { break }
            Thread.sleep(forTimeInterval: 0.04)
        }
        guard original() else { return NSLocalizedString("文件窗口焦点已变化，已停止切换", comment: "") }
        let single = target.files.count == 1 ? target.files.first : nil
        if single != nil || currentDirectory()?.standardizedFileURL.path != target.directory.standardizedFileURL.path {
            if let failure = navigate(to: single ?? target.directory, isFile: single != nil,
                                      keyCode: keyCode, valid: valid) { return failure }
            let deadline = ProcessInfo.processInfo.systemUptime + 1.4
            while valid() && ProcessInfo.processInfo.systemUptime < deadline {
                Thread.sleep(forTimeInterval: 0.08)
                guard original() else { continue }
                if single != nil { break }
                if let current = currentDirectory(), current.standardizedFileURL.path != target.directory.standardizedFileURL.path {
                    continue
                }
                break
            }
            guard original() else { return NSLocalizedString("请在系统窗口中确认目标目录", comment: "") }
            if single == nil, let current = currentDirectory(),
               current.standardizedFileURL.path != target.directory.standardizedFileURL.path {
                return NSLocalizedString("请在系统窗口中确认目标目录", comment: "")
            }
        }
        if let name = target.name {
            guard kind == .save, let field = saveNameField(), original(),
                  AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, name as CFString) == .success,
                  field.copyAttribute(kAXValueAttribute) as? String == name else {
                return NSLocalizedString("请在系统窗口中填写文件名", comment: "")
            }
        }
        if !target.files.isEmpty {
            guard kind == .open, let list = selectFiles(target, valid: original) else {
                return NSLocalizedString("请在系统窗口中核对并选择文件", comment: "")
            }
            guard let button = controls().first(where: { $0.role == "AXButton" && $0.identifier == "OKButton" }) else {
                return NSLocalizedString("请在系统窗口中确认打开", comment: "")
            }
            // 应用可能异步校验类型。只触发一次，面板同步关闭时 AXPress 本身也可能返回错误。
            for _ in 0..<6 {
                if button.copyAttribute(kAXEnabledAttribute) as? Bool == true { break }
                if !original() { return nil }
                Thread.sleep(forTimeInterval: 0.05)
            }
            if original(), button.copyAttribute(kAXEnabledAttribute) as? Bool == true,
               target.canOpen(in: kind, selection: list.selectedURLs), valid() {
                AXUIElementPerformAction(button, kAXPressAction as CFString)
                for _ in 0..<16 {
                    Thread.sleep(forTimeInterval: 0.05)
                    if !original() { return nil }
                }
            }
            return NSLocalizedString("请在系统窗口中确认打开", comment: "")
        }
        return nil
    }
}

private extension SystemFileDialog {
    /// 仅遍历面板布局，跳过侧栏和文件行。按需、分段读取文件列表，避免一次跨进程取回整个大目录。
    func controls() -> [AXUIElement] {
        var result: [AXUIElement] = []
        var queue = panel.children
        while !queue.isEmpty && result.count < 90 {
            let item = queue.removeFirst()
            result.append(item)
            switch item.role {
            case "AXSplitGroup", "AXScrollArea", "AXGroup", "AXBrowser", "AXColumn":
                queue.append(contentsOf: item.children.prefix(32))
            default: break
            }
        }
        return result
    }

    func saveNameField() -> AXUIElement? {
        guard kind == .save else { return nil }
        return controls().first { item in
            guard item.role == "AXTextField" || item.role == "AXComboBox" else { return false }
            let id = (item.identifier ?? "").lowercased()
            return id.contains("saveas") || id.contains("save name") || id.contains("filename") || id == "namefield"
        }
    }

    func currentDirectory() -> URL? {
        if let value = panel.copyAttribute(kAXDocumentAttribute) as? String,
           let url = URL(string: value), url.isFileURL, url.hasDirectoryPath { return url }
        for list in controls().reversed() where list.isFileList {
            for row in list.fileRows(limit: 3) {
                if let url = row.itemURL() { return url.deletingLastPathComponent() }
            }
        }
        return nil
    }

    func selectFiles(_ target: FileDialogNavigation.Target, valid: () -> Bool) -> AXUIElement? {
        let paths = Set(target.files.map { $0.standardizedFileURL.path })
        let deadline = ProcessInfo.processInfo.systemUptime + 1.4
        repeat {
            guard valid() else { return nil }
            for list in controls().reversed() where list.isFileList {
                if target.canOpen(in: kind, selection: list.selectedURLs) { return list }
                // 单文件使用完整路径定位，等待系统完成选中，不遍历大目录。
                guard paths.count > 1 else { continue }
                var matches = [AXUIElement]()
                var remaining = paths
                for row in list.fileRows(limit: 500) {
                    if ProcessInfo.processInfo.systemUptime > deadline { return nil }
                    guard let path = row.itemURL(requireEnabled: true)?.standardizedFileURL.path,
                          remaining.remove(path) != nil else { continue }
                    matches.append(row)
                    if remaining.isEmpty { break }
                }
                guard remaining.isEmpty, valid() else { continue }
                guard AXUIElementSetAttributeValue(list, list.selectionKey as CFString, matches as CFArray) == .success else { return nil }
                return target.canOpen(in: kind, selection: list.selectedURLs) ? list : nil
            }
            Thread.sleep(forTimeInterval: 0.1)
        } while ProcessInfo.processInfo.systemUptime < deadline
        return nil
    }
}

private extension AXUIElement {
    var selectionKey: String { role == "AXList" ? kAXSelectedChildrenAttribute : kAXSelectedRowsAttribute }

    var selectedURLs: [URL?] {
        let rows = copyAttribute(selectionKey) as? [AXUIElement] ?? []
        return rows.map { $0.itemURL(requireEnabled: true) }
    }

    var isFileList: Bool {
        switch role {
        case "AXList", "AXTable": return true
        case "AXOutline": return identifier?.lowercased().contains("view") == true
        default: return false
        }
    }

    func fileRows(limit: Int) -> [AXUIElement] {
        let key = role == "AXList" ? kAXChildrenAttribute : kAXRowsAttribute
        var raw: CFArray?
        guard AXUIElementCopyAttributeValues(self, key as CFString, 0, limit, &raw) == .success,
              let rows = raw as? [AXUIElement] else { return [] }
        if rows.count == 1, let inner = rows.first, inner.role == "AXList" {
            var nested: CFArray?
            AXUIElementCopyAttributeValues(inner, kAXChildrenAttribute as CFString, 0, limit, &nested)
            return nested as? [AXUIElement] ?? []
        }
        return rows
    }

    /// 图标视图的路径通常在组内图像上，列表视图则在名称单元格中。不能只凭文件名选中。
    func itemURL(requireEnabled: Bool = false, depth: Int = 0) -> URL? {
        // 图标外层的 AXGroup 始终禁用。检查实际携带路径的文件控件，原生按钮可能仍然可按。
        func selectable() -> Bool { !requireEnabled || copyAttribute(kAXEnabledAttribute) as? Bool == true }
        let value = copyAttribute(kAXURLAttribute)
        if let url = (value as? URL) ?? (value as? String).flatMap(URL.init(string:)), url.isFileURL {
            guard selectable() else { return nil }
            return (url as NSURL).filePathURL ?? url
        }
        if let path = copyAttribute(kAXFilenameAttribute) as? String, path.hasPrefix("/") {
            guard selectable() else { return nil }
            return URL(fileURLWithPath: path)
        }
        if depth < 3 {
            for child in children.prefix(3) {
                if let url = child.itemURL(requireEnabled: requireEnabled, depth: depth + 1) { return url }
            }
        }
        return nil
    }
}
