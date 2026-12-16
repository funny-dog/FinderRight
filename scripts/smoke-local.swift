import AppKit
import ApplicationServices
import Foundation

// 本地桌面端到端冒烟测试：
// 驱动真实打包出来的 FinderRight.app 窗口，覆盖所有设置分页、关于子弹窗、
// 简洁/完整模式切换、工具窗口 URL 入口，以及可选的 Finder 真实右键与 Quick Look 校验。
// 需要运行终端已获系统「辅助功能」权限；不修改真实用户文件，并在退出时恢复剪贴板。

private enum SmokeError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        if case .message(let text) = self { return text }
        return nil
    }
}

private struct PasteboardSnapshot {
    let items: [[NSPasteboard.PasteboardType: Data]]

    static func capture(from pb: NSPasteboard = .general) -> PasteboardSnapshot {
        let captured: [[NSPasteboard.PasteboardType: Data]] = (pb.pasteboardItems ?? []).map { item in
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    dict[type] = data
                }
            }
            return dict
        }
        return PasteboardSnapshot(items: captured)
    }

    func restore(to pb: NSPasteboard = .general) {
        pb.clearContents()
        guard !items.isEmpty else { return }
        let restored: [NSPasteboardItem] = items.map { dict in
            let item = NSPasteboardItem()
            for (type, data) in dict {
                item.setData(data, forType: type)
            }
            return item
        }
        pb.writeObjects(restored)
    }
}

// MARK: - AX 辅助

private enum AX {
    static func attribute<T>(_ element: AXUIElement, _ name: CFString) -> T? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, name, &value)
        guard err == .success else { return nil }
        return value as? T
    }

    static func children(of element: AXUIElement) -> [AXUIElement] {
        attribute(element, kAXChildrenAttribute as CFString) ?? []
    }

    static func windows(of app: AXUIElement) -> [AXUIElement] {
        attribute(app, kAXWindowsAttribute as CFString) ?? []
    }

    static func role(of element: AXUIElement) -> String? {
        attribute(element, kAXRoleAttribute as CFString)
    }

    static func title(of element: AXUIElement) -> String? {
        attribute(element, kAXTitleAttribute as CFString)
    }

    static func description(of element: AXUIElement) -> String? {
        attribute(element, kAXDescriptionAttribute as CFString)
    }

    static func identifier(of element: AXUIElement) -> String? {
        attribute(element, kAXIdentifierAttribute as CFString)
    }

    static func valueString(of element: AXUIElement) -> String? {
        if let str: String = attribute(element, kAXValueAttribute as CFString) { return str }
        return nil
    }

    static func frame(of element: AXUIElement) -> CGRect? {
        guard let posVal: AXValue = attribute(element, kAXPositionAttribute as CFString),
              let sizeVal: AXValue = attribute(element, kAXSizeAttribute as CFString) else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal, .cgPoint, &point),
              AXValueGetValue(sizeVal, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: point, size: size)
    }

    static func labels(of element: AXUIElement) -> [String] {
        [title(of: element), description(of: element), valueString(of: element), identifier(of: element)]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    static func findAll(in root: AXUIElement, maxDepth: Int = 18, where predicate: (AXUIElement) -> Bool) -> [AXUIElement] {
        var result: [AXUIElement] = []
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        while !queue.isEmpty {
            let (node, depth) = queue.removeFirst()
            if predicate(node) { result.append(node) }
            guard depth < maxDepth else { continue }
            for child in children(of: node) {
                queue.append((child, depth + 1))
            }
        }
        return result
    }

    static func isEnabled(_ element: AXUIElement) -> Bool {
        let enabled: Bool? = attribute(element, kAXEnabledAttribute as CFString)
        return enabled ?? true
    }

    static func findButton(in root: AXUIElement, titles: [String]) -> AXUIElement? {
        let targetSet = Set(titles)
        return findAll(in: root) { node in
            guard role(of: node) == (kAXButtonRole as String) else { return false }
            return labels(of: node).contains { label in
                targetSet.contains(label) || titles.contains(where: { label.contains($0) })
            }
        }.first
    }

    static func press(_ element: AXUIElement) throws {
        let err = AXUIElementPerformAction(element, kAXPressAction as CFString)
        if err != .success {
            throw SmokeError.message("AXPress 执行失败（错误码 \(err.rawValue)）")
        }
    }

    static func closeWindow(_ window: AXUIElement) throws {
        if let closeBtn: AXUIElement = attribute(window, kAXCloseButtonAttribute as CFString) {
            try press(closeBtn)
            return
        }
        throw SmokeError.message("未找到窗口关闭按钮")
    }
}

// MARK: - 主冒烟执行器

@main
struct SmokeLocalRunner {
    static func main() {
        do {
            try run()
        } catch {
            fputs("✗ 冒烟失败：\(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    private static func run() throws {
        let args = parseArgs()
        let appURL = URL(fileURLWithPath: args.appPath).standardizedFileURL
        guard FileManager.default.fileExists(atPath: appURL.path) else {
            throw SmokeError.message("找不到目标应用：\(appURL.path)")
        }
        guard AXIsProcessTrusted() else {
            throw SmokeError.message("当前终端未获得「辅助功能」权限，无法驱动 UI。请在 系统设置 → 隐私与安全性 → 辅助功能 中授权后重试。")
        }

        let clipboardBackup = PasteboardSnapshot.capture()
        defer { clipboardBackup.restore() }

        print("=== 本地桌面冒烟开始：\(appURL.path) ===")
        let runningApp = try launchApp(at: appURL)
        defer { terminateApp(runningApp) }

        let axApp = AXUIElementCreateApplication(runningApp.processIdentifier)

        try checkSettingsTabsAndSheets(app: runningApp, axApp: axApp, appURL: appURL)
        try checkToolWindows(app: runningApp, axApp: axApp, appURL: appURL)

        if args.withFinder {
            try checkFinderAndQuickLook(app: runningApp, axApp: axApp)
        }

        try ensureCleanQuit(runningApp)
        print("✓ 本地桌面冒烟全部通过！")
    }

    // MARK: - 参数解析

    private static func parseArgs() -> (appPath: String, withFinder: Bool) {
        var appPath = ""
        var withFinder = false
        var idx = 1
        let argv = CommandLine.arguments
        while idx < argv.count {
            switch argv[idx] {
            case "--app":
                idx += 1
                if idx < argv.count { appPath = argv[idx] }
            case "--with-finder":
                withFinder = true
            default:
                break
            }
            idx += 1
        }
        if appPath.isEmpty {
            appPath = FileManager.default.currentDirectoryPath + "/build/dmg-stage/FinderRight.app"
        }
        return (appPath, withFinder)
    }

    // MARK: - 启动与退出

    private static func launchApp(at appURL: URL) throws -> NSRunningApplication {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        config.createsNewApplicationInstance = true

        var launched: NSRunningApplication?
        var launchError: Error?
        let done = DispatchSemaphore(value: 0)
        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { app, err in
            launched = app
            launchError = err
            done.signal()
        }
        if done.wait(timeout: .now() + 15) == .timedOut {
            throw SmokeError.message("启动 \(appURL.lastPathComponent) 超时")
        }
        if let launchError { throw launchError }
        guard let app = launched else {
            throw SmokeError.message("未拿到已启动的应用实例")
        }

        try waitUntil(timeout: 8, message: "应用启动后未能保持存活") {
            !app.isTerminated && app.isFinishedLaunching
        }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.5))
        if app.isTerminated {
            throw SmokeError.message("应用启动后立即退出")
        }
        print("✓ 启动应用成功 (PID \(app.processIdentifier))")
        return app
    }

    private static func terminateApp(_ app: NSRunningApplication) {
        guard !app.isTerminated else { return }
        _ = app.terminate()
        let deadline = Date(timeIntervalSinceNow: 4)
        while !app.isTerminated && Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        if !app.isTerminated {
            _ = app.forceTerminate()
        }
    }

    private static func ensureCleanQuit(_ app: NSRunningApplication) throws {
        guard !app.isTerminated else {
            throw SmokeError.message("应用在测试结束前已意外退出")
        }
        _ = app.terminate()
        try waitUntil(timeout: 6, message: "应用未能正常响应退出") {
            app.isTerminated
        }
        print("✓ 优雅退出校验通过")
    }

    private static func openDeepLink(_ rawURL: String, appURL: URL, app: NSRunningApplication) throws {
        guard !app.isTerminated else {
            throw SmokeError.message("打开 \(rawURL) 前应用已崩溃/退出")
        }
        guard let url = URL(string: rawURL) else {
            throw SmokeError.message("无效 URL：\(rawURL)")
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.addsToRecentItems = false
        var openError: Error?
        let done = DispatchSemaphore(value: 0)
        NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config) { _, err in
            openError = err
            done.signal()
        }
        if done.wait(timeout: .now() + 10) == .timedOut {
            throw SmokeError.message("派发 URL 超时：\(rawURL)")
        }
        if let openError { throw openError }
    }

    // MARK: - 设置分页、子弹窗与模式切换

    private static func checkSettingsTabsAndSheets(app: NSRunningApplication, axApp: AXUIElement, appURL: URL) throws {
        // 如果首次运行弹出了引导窗口，先关掉它
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.3))
        for win in AX.windows(of: axApp) {
            let t = AX.title(of: win) ?? ""
            if t.contains("欢迎使用") || t.contains("Welcome") {
                try? AX.closeWindow(win)
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
            }
        }

        let tabs = [
            "general", "features", "extras", "shortcuts", "newfile", "favorites",
            "tools", "editors", "developer", "history", "permissions", "about"
        ]

        var settingsWindow: AXUIElement?
        for tab in tabs {
            try openDeepLink("finderright://settings/\(tab)", appURL: appURL, app: app)
            if settingsWindow == nil {
                settingsWindow = try waitForWindow(in: axApp, app: app, timeout: 6) { win in
                    AX.title(of: win) == "FinderRight"
                }
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.18))
            if app.isTerminated {
                throw SmokeError.message("切换到设置页 \(tab) 后应用崩溃")
            }
        }
        guard let win = settingsWindow else {
            throw SmokeError.message("未找到 FinderRight 设置窗口")
        }
        print("✓ 设置窗口全部 \(tabs.count) 个分页切换渲染通过")

        // 校验「关于」页 3 个子弹窗与诊断复制
        let changelogBtn = try waitForButton(in: win, app: app, titles: ["更新日志", "What's New"])
        try AX.press(changelogBtn)
        let changelogDone = try waitForButton(in: win, app: app, titles: ["完成", "Done"])
        try AX.press(changelogDone)
        try waitUntil(timeout: 3, message: "更新日志弹窗未关闭") {
            !app.isTerminated && AX.findButton(in: win, titles: ["在 GitHub Releases 查看完整历史", "View full history on GitHub Releases"]) == nil
        }

        let websiteBtn = try waitForButton(in: win, app: app, titles: ["官方网站", "Official Website"])
        try AX.press(websiteBtn)
        let websiteDone = try waitForButton(in: win, app: app, titles: ["完成", "Done"])
        try AX.press(websiteDone)
        try waitUntil(timeout: 3, message: "官方网站弹窗未关闭") {
            !app.isTerminated && AX.findButton(in: win, titles: ["完成", "Done"]) == nil
        }

        NSPasteboard.general.clearContents()
        let feedbackBtn = try waitForButton(in: win, app: app, titles: ["反馈与建议", "Feedback"])
        try AX.press(feedbackBtn)
        let copyDiagBtn = try waitForButton(in: win, app: app, titles: ["复制诊断信息", "Copy Diagnostics"])
        try AX.press(copyDiagBtn)
        try waitUntil(timeout: 3, message: "点击复制诊断信息后剪贴板未写入") {
            (NSPasteboard.general.string(forType: .string) ?? "").contains("FinderRight")
        }
        let cancelDiagBtn = try waitForButton(in: win, app: app, titles: ["取消", "Cancel"])
        try AX.press(cancelDiagBtn)
        try waitUntil(timeout: 3, message: "反馈与建议弹窗未关闭") {
            !app.isTerminated && AX.findButton(in: win, titles: ["复制诊断信息", "Copy Diagnostics"]) == nil
        }
        print("✓ 关于页子弹窗（更新日志 / 官方网站 / 反馈与诊断复制）通过")

        // 切换简洁模式与完整模式，确认尺寸变化后恢复完整模式
        let compactBtn = try waitForButton(in: win, app: app, titles: ["切换到简洁模式", "Switch to compact mode", "简洁模式", "Compact Mode"])
        try AX.press(compactBtn)
        try waitUntil(timeout: 4, message: "未能切换到简洁模式") {
            guard !app.isTerminated, let rect = AX.frame(of: win) else { return false }
            return rect.width <= 360
        }
        let fullBtn = try waitForButton(in: win, app: app, titles: ["切换到完整模式", "Switch to full mode", "完整模式", "Full Mode"])
        try AX.press(fullBtn)
        try waitUntil(timeout: 4, message: "未能恢复完整模式") {
            guard !app.isTerminated, let rect = AX.frame(of: win) else { return false }
            return rect.width >= 600
        }
        try waitUntil(timeout: 2, message: "切回完整模式后过渡未结束") {
            guard let btn = AX.findButton(in: win, titles: ["切换到简洁模式", "Switch to compact mode", "简洁模式", "Compact Mode"]) else {
                return false
            }
            return AX.isEnabled(btn)
        }

        try AX.closeWindow(win)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.25))
        print("✓ 简洁/完整模式切换与关闭设置窗口通过")
    }

    // MARK: - 独立工具窗口 URL 入口

    private static func checkToolWindows(app: NSRunningApplication, axApp: AXUIElement, appURL: URL) throws {
        let toolRoutes: [(url: String, titles: [String])] = [
            ("finderright://line-count", ["代码行数统计", "Count Lines of Code"]),
            ("finderright://compare-files", ["文件比较", "File Comparison"]),
            ("finderright://git-status", ["Git 状态", "Git Status"]),
        ]

        for route in toolRoutes {
            try openDeepLink(route.url, appURL: appURL, app: app)
            let win = try waitForWindow(in: axApp, app: app, timeout: 6) { w in
                let title = AX.title(of: w) ?? ""
                return route.titles.contains { title.contains($0) }
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.15))
            try AX.closeWindow(win)
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.15))
        }

        // 前往路径输入框（FRDialog 非模态浮窗）
        try openDeepLink("finderright://go-to-directory", appURL: appURL, app: app)
        let dialogWin = try waitForWindow(in: axApp, app: app, timeout: 6) { w in
            AX.findButton(in: w, titles: ["在访达中显示", "Reveal in Finder"]) != nil
        }
        let cancelBtn = try waitForButton(in: dialogWin, app: app, titles: ["取消", "Cancel"])
        try AX.press(cancelBtn)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.15))
        print("✓ 工具窗口 URL 入口（代码行数统计 / 文件比较 / Git 状态 / 打开路径）通过")
    }

    // MARK: - 可选：Finder 真实右键菜单 + Quick Look 扩展

    private static func checkFinderAndQuickLook(app: NSRunningApplication, axApp: AXUIElement) throws {
        // FinderSync 仅监控用户主目录（/Users/<name>）及外置卷，不监控 /var/folders 临时目录
        let tempDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".finderright-smoke-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sampleSwift = tempDir.appendingPathComponent("SmokeSample.swift")
        let sampleMD = tempDir.appendingPathComponent("SmokeNote.md")
        try "import Foundation\nlet smoke = 1\n".write(to: sampleSwift, atomically: true, encoding: .utf8)
        try "# FinderRight Smoke\n\n| A | B |\n|---|---|\n| 1 | 2 |\n".write(to: sampleMD, atomically: true, encoding: .utf8)

        guard let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first else {
            throw SmokeError.message("找不到访达进程")
        }

        let script = """
        tell application "Finder"
            activate
            reveal POSIX file "\(sampleSwift.path)"
        end tell
        """
        let osa = Process()
        osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        osa.arguments = ["-e", script]
        try osa.run()
        osa.waitUntilExit()
        guard osa.terminationStatus == 0 else {
            throw SmokeError.message("无法通过 Finder 打开临时测试目录")
        }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 1.0))

        let finderAX = AXUIElementCreateApplication(finder.processIdentifier)
        let finderWin = try waitForWindow(in: finderAX, app: finder, timeout: 6) { w in
            let title = AX.title(of: w) ?? ""
            return title.contains(tempDir.lastPathComponent)
        }

        // 定位访达中刚选中的 SmokeSample.swift 并呼出真实右键菜单
        guard let targetEl = findFinderItem(in: finderWin, filename: "SmokeSample.swift") else {
            throw SmokeError.message("在访达窗口中未定位到 SmokeSample.swift")
        }

        if AXUIElementPerformAction(targetEl, kAXShowMenuAction as CFString) != .success {
            if let rect = AX.frame(of: targetEl) {
                rightClick(at: CGPoint(x: rect.midX, y: rect.midY))
            }
        } else {
            // 若 AXShowMenu 未弹开菜单则用真实右键兜底
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.25))
            let hasMenu = !AX.findAll(in: finderAX, maxDepth: 6) { AX.role(of: $0) == (kAXMenuRole as String) }.isEmpty
            if !hasMenu, let rect = AX.frame(of: targetEl) {
                rightClick(at: CGPoint(x: rect.midX, y: rect.midY))
            }
        }

        let lineCountTitles = ["代码行数统计", "Count Lines of Code"]
        let copyPathTitles = ["复制路径", "Copy Path"]
        let menuItem = try waitForMenuItem(in: finderAX, titles: lineCountTitles + copyPathTitles, timeout: 5)
        let chosenTitle = AX.labels(of: menuItem).joined(separator: " ")
        try AX.press(menuItem)

        if lineCountTitles.contains(where: { chosenTitle.contains($0) }) {
            // 右键菜单触发后，应通过真实 IPC 打开代码行数统计窗口并可点击「复制表格」
            let lineCountWin = try waitForWindow(in: axApp, app: app, timeout: 8) { w in
                let title = AX.title(of: w) ?? ""
                return title.contains("代码行数统计") || title.contains("Count Lines of Code")
            }
            NSPasteboard.general.clearContents()
            let copyTableBtn = try waitForButton(in: lineCountWin, app: app, titles: ["复制表格", "Copy Table"], timeout: 6)
            try AX.press(copyTableBtn)
            try waitUntil(timeout: 3, message: "点击「复制表格」后未写入表格到剪贴板") {
                let text = NSPasteboard.general.string(forType: .string) ?? ""
                return text.contains("Language") && text.contains("Swift") && text.contains("SUM:")
            }
            try AX.closeWindow(lineCountWin)
            print("✓ 访达真实右键菜单 → XPC → 代码行数统计 → 复制表格端到端通过")
        } else {
            try waitUntil(timeout: 5, message: "点击「复制路径」后剪贴板未写入路径") {
                (NSPasteboard.general.string(forType: .string) ?? "").contains(sampleSwift.lastPathComponent)
            }
            print("✓ 访达真实右键菜单 → XPC → 复制路径端到端通过（未启用开发者工具时自动回退）")
        }
        try? AX.closeWindow(finderWin)

        // Quick Look 扩展登记与 qlmanage 缩略/预览探针校验
        let ql = Process()
        ql.executableURL = URL(fileURLWithPath: "/usr/bin/qlmanage")
        ql.arguments = ["-p", sampleMD.path]
        ql.standardOutput = Pipe()
        ql.standardError = Pipe()
        try ql.run()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 1.5))
        if ql.isRunning {
            ql.terminate()
            ql.waitUntilExit()
        } else if ql.terminationStatus != 0 {
            throw SmokeError.message("qlmanage 预览 Markdown 异常退出（status=\(ql.terminationStatus)）")
        }
        print("✓ Quick Look 预览启动探针通过")
    }

    private static func findFinderItem(in window: AXUIElement, filename: String) -> AXUIElement? {
        if let selectedRows: [AXUIElement] = AX.attribute(window, kAXSelectedRowsAttribute as CFString),
           let first = selectedRows.first {
            return first
        }
        return AX.findAll(in: window, maxDepth: 12) { node in
            let r = AX.role(of: node) ?? ""
            guard r == (kAXRowRole as String) || r == (kAXCellRole as String) || r == (kAXGroupRole as String) || r == "AXImage" else {
                return false
            }
            return AX.labels(of: node).contains { $0.contains(filename) }
        }.first
    }

    private static func rightClick(at point: CGPoint) {
        let down = CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown, mouseCursorPosition: point, mouseButton: .right)
        let up = CGEvent(mouseEventSource: nil, mouseType: .rightMouseUp, mouseCursorPosition: point, mouseButton: .right)
        down?.post(tap: .cghidEventTap)
        usleep(40_000)
        up?.post(tap: .cghidEventTap)
    }

    private static func waitForMenuItem(in root: AXUIElement, titles: [String], timeout: TimeInterval) throws -> AXUIElement {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            if let hit = AX.findAll(in: root, maxDepth: 10, where: { node in
                guard AX.role(of: node) == (kAXMenuItemRole as String) else { return false }
                return AX.labels(of: node).contains { label in
                    titles.contains { label.contains($0) }
                }
            }).first {
                return hit
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.08))
        }
        throw SmokeError.message("访达右键菜单中未出现预期菜单项：\(titles.joined(separator: " / "))")
    }

    // MARK: - 等待工具

    private static func waitForWindow(
        in axApp: AXUIElement,
        app: NSRunningApplication,
        timeout: TimeInterval,
        matching: (AXUIElement) -> Bool
    ) throws -> AXUIElement {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            if app.isTerminated {
                throw SmokeError.message("等待窗口期间应用意外退出")
            }
            if let match = AX.windows(of: axApp).first(where: matching) {
                return match
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        throw SmokeError.message("等待目标窗口超时")
    }

    private static func waitForButton(
        in root: AXUIElement,
        app: NSRunningApplication,
        titles: [String],
        timeout: TimeInterval = 5
    ) throws -> AXUIElement {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            if app.isTerminated {
                throw SmokeError.message("等待按钮期间应用意外退出")
            }
            if let btn = AX.findButton(in: root, titles: titles), AX.isEnabled(btn) {
                return btn
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        throw SmokeError.message("未找到可点击按钮：\(titles.joined(separator: " / "))")
    }

    private static func waitUntil(timeout: TimeInterval, message: String, condition: () -> Bool) throws {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while !condition() && Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        if !condition() {
            throw SmokeError.message(message)
        }
    }
}
