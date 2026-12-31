import AppKit
import Carbon
import FinderRightKit

// 测试程序不包含 FinderRightApp.swift 的 SwiftUI @main，保留其通知名供设置页编译。
extension Notification.Name {
    static let openOnboarding = Notification.Name("FinderRight.openOnboarding")
}

private final class DialogTestApplication: NSApplication {
    var modalCalls = 0
    var attentionRequests = 0

    override func runModal(for window: NSWindow) -> NSApplication.ModalResponse {
        modalCalls += 1
        return .cancel
    }

    override func requestUserAttention(_ requestType: NSApplication.RequestUserAttentionType) -> Int {
        attentionRequests += 1
        return 0
    }
}

@main
struct GlobalDirectoryShortcutTests {
    static func main() throws {
        precondition(!ServiceShortcutSync.defaultShowsServicesMenu, "在服务中显示 FinderRight 应默认关闭")
        let application = DialogTestApplication.shared as! DialogTestApplication
        application.setActivationPolicy(.prohibited)
        if CommandLine.arguments.contains("--file-dialog-quick-search") || CommandLine.arguments.count == 1 {
            try testFileDialogQuickSearchMode()
            if CommandLine.arguments.contains("--file-dialog-quick-search") { return }
        }
        if CommandLine.arguments.contains("--quick-search-refresh") || CommandLine.arguments.count == 1 {
            try testSubmitDuringIndexRefresh()
            try testStandardAppRefresh()
            if CommandLine.arguments.contains("--quick-search-refresh") { return }
        }
        testShortcutToggle()
        if CommandLine.arguments.contains("--shortcut-toggle") { return }
        testQuickSearchComposition()
        if CommandLine.arguments.contains("--quick-search-ime") { return }
        let delegate = AppDelegate()
        delegate.prewarmQuickSearchPanelIfNeeded()
        guard let prewarmedPanel = delegate.reusableQuickSearchPanel else {
            preconditionFailure("空闲预热应创建可复用的快速搜索面板外壳")
        }
        precondition(prewarmedPanel.animationBehavior == .none, "快速搜索面板应关闭系统开窗动画")
        precondition(prewarmedPanel.level == .floating, "快速搜索面板外壳应预设为浮动层级")
        precondition(prewarmedPanel.contentView != nil && prewarmedPanel.contentView?.subviews.isEmpty == true,
                     "预热外壳初始只包含空容器视图")
        weak var releasedController: QuickSearchController?
        autoreleasepool {
            delegate.openGoToDirectory(initialPath: "/")
            precondition(application.modalCalls == 0 && NSApp.modalWindow == nil, "快速搜索不能进入后台模态循环")
            guard let controller = delegate.quickSearchController else { preconditionFailure("非模态搜索面板应保持可用") }
            precondition(controller.panelForTesting === prewarmedPanel, "首次唤起应直接复用预热面板外壳")
            precondition(controller.panelForTesting.contentView?.subviews.count == 1, "打开时容器应挂载单个 SwiftUI 宿主视图")
            releasedController = controller
            delegate.openGoToDirectory()
            precondition(delegate.quickSearchController === controller, "重复唤起应复用搜索面板")
            let copyPasteboard = NSPasteboard.withUniqueName()
            defer { copyPasteboard.releaseGlobally() }
            let sampleItem = QuickSearchResultItem(
                path: "/tmp/demo.txt",
                name: "demo.txt",
                displayParentPath: "/tmp",
                isDirectory: false,
                kind: .indexedMatch
            )
            precondition(controller.copyPath(sampleItem, to: copyPasteboard), "快速搜索复制路径应写入剪贴板成功")
            let copiedPath = copyPasteboard.string(forType: .string) ?? ""
            precondition(copiedPath.contains("demo.txt"), "剪贴板应包含复制的文件路径，实际：\(copiedPath)")
            precondition(!controller.isPinned, "快速搜索每次打开默认应为非固定状态")
            controller.togglePin()
            precondition(controller.isPinned, "切换固定按钮后当前会话应保持固定")
            controller.windowWillClose(Notification(name: NSWindow.willCloseNotification))
            precondition(delegate.quickSearchController == nil, "取消后应清除搜索面板状态")
            precondition(prewarmedPanel.contentView?.subviews.isEmpty == true, "关闭后应从容器卸载旧的 SwiftUI 视图树")
        }
        let firstReleaseDeadline = Date(timeIntervalSinceNow: 2)
        while releasedController != nil && Date() < firstReleaseDeadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        precondition(releasedController == nil, "关闭后不能因闭包引用而泄漏")
        autoreleasepool {
            delegate.openGoToDirectory()
            guard let reopened = delegate.quickSearchController else { preconditionFailure("再次唤起应创建搜索面板") }
            precondition(reopened.panelForTesting === prewarmedPanel, "关闭后再次唤起应继续复用同一个面板外壳")
            releasedController = reopened
            precondition(!reopened.isPinned, "关闭后再次打开应恢复为非固定状态")
            reopened.windowWillClose(Notification(name: NSWindow.willCloseNotification))
            precondition(delegate.quickSearchController == nil, "再次取消后应清除搜索面板状态")
        }
        let secondReleaseDeadline = Date(timeIntervalSinceNow: 2)
        while releasedController != nil && Date() < secondReleaseDeadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        precondition(releasedController == nil, "再次关闭后不能因闭包引用而泄漏")
        precondition(application.attentionRequests == 0, "显示快速搜索面板不应请求 Dock 提醒")
        print("✓ 快速搜索面板：非模态、重复唤起、取消清理与释放检查通过")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let homeRoot = directory.appendingPathComponent("quick-search-home")
        try FileManager.default.createDirectory(at: homeRoot, withIntermediateDirectories: true)
        try testQuickSearchHome(root: homeRoot)
        try FileManager.default.removeItem(at: homeRoot)
        if CommandLine.arguments.contains("--quick-search-home") { return }
        let config = SharedConfig(fileURL: directory.appendingPathComponent("settings.plist"))
        let action = FinderKeyTakeover.goToDirectoryActionId
        let modifiers = Int(NSEvent.ModifierFlags([.command, .control, .option, .shift]).rawValue)
        let first = ActionShortcut(key: "\u{F709}", modifiers: modifiers) // F6
        let second = ActionShortcut(key: "\u{F70A}", modifiers: modifiers) // F7
        let controller = GlobalDirectoryShortcut(config: config)
        var invocations = 0
        controller.start { invocations += 1 }
        precondition(!controller.isEnabled && !config.globalOpenPathShortcut)

        controller.setEnabled(true)
        precondition(controller.isEnabled && !controller.isRegistered && controller.errorMessage != nil, "未设置组合时不能注册，但保留用户开关")
        config.setShortcut(first, forActionId: action)
        controller.setEnabled(true)
        precondition(controller.isEnabled && controller.isRegistered && controller.errorMessage == nil, "注册失败：\(controller.errorMessage ?? "")")
        precondition(!canRegister(first), "应已独占注册全局热键")
        controller.refresh()
        precondition(controller.isEnabled && controller.isRegistered, "重复刷新不应与自己冲突")

        var event: EventRef?
        precondition(CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed),
                                 0, OptionBits(kEventAttributeUserEvent), &event) == noErr)
        var id = EventHotKeyID(signature: 0x46525048, id: 1)
        precondition(SetEventParameter(event!, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                       MemoryLayout<EventHotKeyID>.size, &id) == noErr)
        precondition(SendEventToEventTarget(event!, GetApplicationEventTarget()) == noErr)
        ReleaseEvent(event!)
        // CI 负载下主队列回调可能显著晚于单个 50ms 窗口。
        let dispatchDeadline = Date(timeIntervalSinceNow: 5)
        while invocations == 0 && Date() < dispatchDeadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        precondition(invocations == 1, "系统热键事件应调用既有弹窗入口一次")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        precondition(invocations == 1, "热键事件不应重复调用弹窗入口")

        controller.setRecording(true)
        precondition(canRegister(first), "录制时释放旧组合")
        controller.setRecording(false)
        precondition(!canRegister(first), "结束录制后恢复注册")
        config.setShortcut(second, forActionId: action)
        controller.refresh()
        precondition(canRegister(first) && !canRegister(second), "改键后释放旧组合并注册新组合")
        controller.setEnabled(false)
        precondition(canRegister(second) && !config.globalOpenPathShortcut, "关闭时释放组合并持久化")

        var occupied: EventHotKeyRef?
        let chord = FinderShortcutInterceptor.chord(for: first)!
        let carbon = UInt32(cmdKey | controlKey | optionKey | shiftKey)
        precondition(RegisterEventHotKey(UInt32(chord.keyCode), carbon, EventHotKeyID(signature: 0x54455354, id: 2),
                                         GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &occupied) == noErr)
        config.setShortcut(first, forActionId: action)
        controller.setEnabled(true)
        precondition(controller.isEnabled && config.globalOpenPathShortcut && !controller.isRegistered && controller.errorMessage != nil,
                     "已被注册时未注册且给出错误，但保留用户开关")
        UnregisterEventHotKey(occupied!)
        controller.refresh()
        precondition(controller.isEnabled && controller.isRegistered && controller.errorMessage == nil && !canRegister(first),
                     "冲突解除后刷新应自动恢复注册")

        config.setShortcut(ActionShortcut(key: " ", modifiers: Int(NSEvent.ModifierFlags.command.rawValue)), forActionId: action)
        controller.setEnabled(true)
        precondition(controller.isEnabled && !controller.isRegistered && controller.errorMessage != nil, "系统组合不能全局注册")
        config.setShortcut(first, forActionId: action)
        controller.setEnabled(true)
        precondition(controller.isRegistered && controller.errorMessage == nil, "恢复合法组合后应重新注册")
        config.setShortcut(nil, forActionId: action)
        controller.refresh()
        precondition(controller.isEnabled && !controller.isRegistered && canRegister(first), "清除组合时注销热键但保留用户开关")
        config.setShortcut(first, forActionId: action)
        controller.refresh()
        precondition(controller.isRegistered && controller.errorMessage == nil && !canRegister(first), "重新设置组合后应自动恢复注册")
        controller.setEnabled(false)
        config.setShortcut(nil, forActionId: action)
        print("✓ 全局打开路径：默认关闭、事件派发、重复刷新、录制暂停、改键、关闭、冲突自动恢复和清除检查通过")

        let menu = NSMenu()
        func toolItems() -> (quickSearch: NSMenuItem, clipboard: NSMenuItem, screenshot: NSMenuItem) {
            menu.removeAllItems()
            delegate.populate(menu, clipboardEnabled: true, screenshotEnabled: true, config: config)
            guard let quickSearch = menu.items.first(where: { $0.action == #selector(AppDelegate.openQuickSearch) }),
                  let clipboard = menu.items.first(where: { $0.action == #selector(AppDelegate.openClipboardHistory) }),
                  let screenshot = menu.items.first(where: { $0.action == #selector(AppDelegate.triggerScreenshot) }) else {
                preconditionFailure("状态栏菜单应包含快速搜索、剪贴板与截图菜单项")
            }
            return (quickSearch, clipboard, screenshot)
        }

        let initialItems = toolItems()
        precondition(initialItems.quickSearch.keyEquivalent == "" && initialItems.quickSearch.keyEquivalentModifierMask.isEmpty,
                     "未设置快速搜索快捷键时菜单项右侧不应显示快捷键")
        precondition(initialItems.clipboard.keyEquivalent == "" && initialItems.clipboard.keyEquivalentModifierMask.isEmpty,
                     "未设置剪贴板快捷键时菜单项右侧不应显示快捷键")
        precondition(initialItems.screenshot.keyEquivalent == "" && initialItems.screenshot.keyEquivalentModifierMask.isEmpty,
                     "未设置截图快捷键时菜单项右侧不应显示快捷键")
        let targetSelectors: [Selector] = [
            #selector(AppDelegate.openQuickSearch),
            #selector(AppDelegate.openClipboardHistory),
            #selector(AppDelegate.triggerScreenshot),
            #selector(AppDelegate.openSettings),
            #selector(AppDelegate.checkForUpdates),
        ]
        for selector in targetSelectors {
            guard let item = menu.items.first(where: { $0.action == selector }) else {
                preconditionFailure("状态栏菜单缺少预期的菜单项：\(selector)")
            }
            precondition(!item.title.contains("…") && !item.title.contains("..."),
                         "状态栏静态菜单文案不应带省略号：\(item.title)")
        }

        let quickSearchShortcut = ActionShortcut(key: "G", modifiers: Int(NSEvent.ModifierFlags([.command, .shift]).rawValue))
        config.setShortcut(quickSearchShortcut, forActionId: FinderKeyTakeover.goToDirectoryActionId)
        let clipboardShortcut = ActionShortcut(key: "V", modifiers: Int(NSEvent.ModifierFlags([.command, .option]).rawValue))
        config.setShortcut(clipboardShortcut, forActionId: FinderKeyTakeover.clipboardActionId)
        config.setShortcut(FinderKeyTakeover.defaultScreenshotShortcut, forActionId: FinderKeyTakeover.screenshotActionId)
        let configuredItems = toolItems()
        precondition(configuredItems.quickSearch.keyEquivalent == "g"
                     && configuredItems.quickSearch.keyEquivalentModifierMask == [.command, .shift],
                     "快速搜索菜单项应显示用户设置的 ⇧⌘G 快捷键")
        precondition(configuredItems.clipboard.keyEquivalent == "v"
                     && configuredItems.clipboard.keyEquivalentModifierMask == [.command, .option],
                     "剪贴板菜单项应显示用户设置的 ⌥⌘V 快捷键")
        precondition(configuredItems.screenshot.keyEquivalent == "5"
                     && configuredItems.screenshot.keyEquivalentModifierMask == [.command, .shift],
                     "截图菜单项应显示用户设置的 ⇧⌘5 快捷键")

        config.setShortcut(nil, forActionId: FinderKeyTakeover.clipboardActionId)
        let clearedItems = toolItems()
        precondition(clearedItems.clipboard.keyEquivalent == "" && clearedItems.clipboard.keyEquivalentModifierMask.isEmpty,
                     "清空剪贴板快捷键后菜单项右侧应同步清除")
        precondition(clearedItems.screenshot.keyEquivalent == "5"
                     && clearedItems.screenshot.keyEquivalentModifierMask == [.command, .shift],
                     "清空剪贴板快捷键不应影响截图菜单项快捷键")
        print("✓ 状态栏菜单：剪贴板与截图快捷键显示与更新检查通过")

        let clipboardRoot = directory.appendingPathComponent("clipboard-service", isDirectory: true)
        let clipboardDir = clipboardRoot.appendingPathComponent("history", isDirectory: true)
        let clipboardConfig = SharedConfig(fileURL: clipboardRoot.appendingPathComponent("settings.plist"))
        precondition(clipboardConfig.clipboardEnabled, "剪贴板功能应默认开启")
        let persistence = ClipboardHistoryPersistence(directoryURL: clipboardDir)
        let isolatedPasteboard = NSPasteboard.withUniqueName()
        defer { isolatedPasteboard.releaseGlobally() }

        let fileA = directory.appendingPathComponent("drop-a.txt")
        let fileB = directory.appendingPathComponent("drop-b.txt")
        try Data("a".utf8).write(to: fileA)
        try Data("b".utf8).write(to: fileB)

        let service = ClipboardHistoryService(config: clipboardConfig, persistence: persistence)
        precondition(service.recordDroppedFiles([fileA, fileB], pasteboard: isolatedPasteboard, showToast: false),
                     "拖入有效文件应写入隔离剪贴板与历史记录")
        precondition(service.items.first?.kind == .files([fileA.standardizedFileURL, fileB.standardizedFileURL]),
                     "拖入文件应置顶进入剪贴板历史")
        let pbURLs = ClipboardHistoryService.fileURLs(from: isolatedPasteboard).map(\.standardizedFileURL)
        precondition(pbURLs == [fileA.standardizedFileURL, fileB.standardizedFileURL],
                     "拖入文件后应同时写入剪贴板：\(pbURLs)")
        precondition(!service.recordDroppedFiles([URL(string: "https://example.com")!], pasteboard: isolatedPasteboard, showToast: false),
                     "非 fileURL 不应被记录")
        service.prepareForTermination()

        let restarted = ClipboardHistoryService(config: clipboardConfig, persistence: persistence)
        precondition(restarted.items.first?.kind == .files([fileA.standardizedFileURL, fileB.standardizedFileURL]),
                     "退出重建服务后应仍保留已持久化的拖入文件记录")
        restarted.clear()
        restarted.prepareForTermination()
        precondition(!FileManager.default.fileExists(atPath: clipboardDir.path),
                     "清空历史并同步写盘后应删除磁盘目录")

        // 回归 1：持久化竞态（记录旧内容 -> clear -> 记录新内容 -> 等待写盘），磁盘必须保留新内容而非被清空覆盖
        let raceService = ClipboardHistoryService(config: clipboardConfig, persistence: persistence)
        for round in 0..<8 {
            raceService.recordKindForTesting(.text("old-item-\(round)"))
            raceService.clear()
            raceService.recordKindForTesting(.text("new-item-\(round)"))
            raceService.flushPendingWorkForTesting()
            let onDisk = persistence.load(limit: 5)
            precondition(raceService.items.map(\.kind) == [.text("new-item-\(round)")],
                         "内存应仅保留新内容：\(raceService.items.map(\.kind))")
            precondition(onDisk.map(\.kind) == [.text("new-item-\(round)")],
                         "第 \(round) 轮 old->clear->new 后磁盘历史不得为空或错乱：\(onDisk.map(\.kind))")
        }
        // 关闭 -> 重新启用 -> 记录新内容 -> 退出，磁盘应保留新内容
        raceService.setEnabled(false)
        raceService.setEnabled(true)
        raceService.recordKindForTesting(.text("after-reenable"))
        raceService.prepareForTermination()
        precondition(persistence.load(limit: 5).map(\.kind) == [.text("after-reenable")],
                     "关闭再重新启用后记录的新内容应正确落盘")

        // 回归 2：敏感菜单栏进程退出不得提前清空 1.5s 保护窗口
        let sensitiveService = ClipboardHistoryService(config: clipboardConfig, persistence: persistence)
        sensitiveService.armSensitiveMenuBarForTesting(
            pid: 99999,
            bundleId: "com.apple.Passwords.MenuBarExtra",
            changeCount: 100
        )
        sensitiveService.handleSensitiveProcessTerminated(pid: 99999)
        precondition(sensitiveService.consumeSensitiveGraceForTesting(newChangeCount: 101),
                     "敏感菜单栏进程退出后仍应保留 1.5 秒保护窗口")
        sensitiveService.prepareForTermination()

        // 回归 3：异步 TIFF 编码按实际捕获顺序落位、不淘汰更新记录，且 clear() 立即作废在途编码
        let tiffImage = NSImage(size: NSSize(width: 4, height: 4))
        tiffImage.lockFocus()
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: 4, height: 4).fill()
        tiffImage.unlockFocus()
        guard let sampleTIFF = tiffImage.tiffRepresentation else {
            preconditionFailure("无法生成测试 TIFF 数据")
        }

        clipboardConfig.clipboardHistoryLimit = 5
        let tiffService = ClipboardHistoryService(config: clipboardConfig, persistence: persistence)
        tiffService.clear()
        tiffService.flushPendingWorkForTesting()

        tiffService.enqueueTIFFForTesting(sampleTIFF)
        tiffService.recordKindForTesting(.text("newer-1"))
        tiffService.recordKindForTesting(.text("newer-2"))
        tiffService.flushPendingWorkForTesting()
        precondition(tiffService.items.count == 3, "应包含 2 条新文本与 1 条较早图片：\(tiffService.items.count)")
        precondition(tiffService.items[0].kind == .text("newer-2") && tiffService.items[1].kind == .text("newer-1"),
                     "较早捕获的 TIFF 后台编码完成后不得置顶覆盖更新文本")
        if case .image = tiffService.items[2].kind {
            // 符合预期：按捕获顺序排在较新文本之后
        } else {
            preconditionFailure("较早捕获的 TIFF 应排在较新文本之后")
        }

        // 满容量后旧 TIFF 不得淘汰更新的 5 条记录
        tiffService.clear()
        tiffService.flushPendingWorkForTesting()
        tiffService.enqueueTIFFForTesting(sampleTIFF)
        for i in 1...5 {
            tiffService.recordKindForTesting(.text("fresh-\(i)"))
        }
        tiffService.flushPendingWorkForTesting()
        precondition(tiffService.items.map(\.kind) == [
            .text("fresh-5"), .text("fresh-4"), .text("fresh-3"), .text("fresh-2"), .text("fresh-1")
        ], "较早 TIFF 完成编码后不得淘汰更新的 5 条记录")

        // clear() 应作废在途 TIFF 编码
        tiffService.enqueueTIFFForTesting(sampleTIFF)
        tiffService.clear()
        tiffService.flushPendingWorkForTesting()
        precondition(tiffService.items.isEmpty && !FileManager.default.fileExists(atPath: clipboardDir.path),
                     "clear() 后在途 TIFF 不得回填到内存或磁盘")
        tiffService.prepareForTermination()
        print("✓ 剪贴板文件拖入、持久化竞态、敏感保护窗口与异步 TIFF 顺序检查通过")

        let bareFunctionKeys = ["\u{F70B}", "\u{F70C}", "\u{F70D}", "\u{F70A}", "\u{F709}"] // F8–F10, F7, F6
        guard let freeKey = bareFunctionKeys.first(where: { canRegister(ActionShortcut(key: $0, modifiers: 0), carbonModifiers: 0) }) else {
            preconditionFailure("没有可用的测试功能键")
        }
        let fnShortcut = ActionShortcut(key: freeKey, modifiers: 0)
        config.setShortcut(fnShortcut, forActionId: FinderKeyTakeover.screenshotActionId)
        let screenshotService = ScreenshotService(config: config)
        screenshotService.setEnabled(true)
        precondition(screenshotService.isRegistered && screenshotService.errorMessage == nil,
                     "截图快捷键应支持单独设置功能键：\(screenshotService.errorMessage ?? "")")
        screenshotService.setEnabled(false)
        print("✓ 全局截图快捷键：支持单独功能键注册与释放检查通过")

        try testFileSearchIndexAndQuickSearch(root: directory)
        try testQuickSearchScopePreviewAndDrag(root: directory)
        try testQuickSearchContextualActions(root: directory)
    }

    private static func testQuickSearchComposition() {
        let controller = QuickSearchController(initialPath: "前")
        defer { controller.close(restoreFocus: false) }
        let panel = controller.panelForTesting
        panel.contentView?.layoutSubtreeIfNeeded()
        waitUntil(timeout: 2) { panel.firstResponder is NSTextView }
        guard let editor = panel.firstResponder as? NSTextView else {
            preconditionFailure("快速搜索输入框应获得焦点")
        }

        let selection = NSRange(location: NSNotFound, length: 0)
        editor.setMarkedText("pin", selectedRange: NSRange(location: 2, length: 0), replacementRange: selection)
        // 模拟停顿时面板刷新并收到重新聚焦请求。
        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: panel))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        precondition(controller.searchQueryForTesting == "前", "拼音未上屏时不应参与搜索")
        precondition(editor.string == "前pin" && editor.hasMarkedText(), "刷新不能清除未上屏的拼音")
        precondition(editor.selectedRange().location == 3, "重新聚焦不能移动拼音中的光标")

        editor.insertText("拼", replacementRange: selection)
        precondition(!editor.hasMarkedText() && controller.searchQueryForTesting == "前拼", "选词后应更新搜索词")
        print("✓ 快速搜索拼音停顿、刷新、光标与选词检查通过")
    }

    private static func testQuickSearchHome(root: URL) throws {
        let fm = FileManager.default
        let config = SharedConfig(fileURL: root.appendingPathComponent("home-settings.plist"))
        let service = FileSearchIndexService(config: config, homePath: root.path)
        let queue = DispatchQueue(label: "test.quickSearch.home")
        let cache = QuickSearchHomeCache(config: config, indexService: service, queue: queue)
        let folders = ["Projects", "Downloads", "Documents", "Design", "Photos", "Music", "Notes"].map {
            root.appendingPathComponent($0, isDirectory: true)
        }
        for folder in folders { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        let paths = folders.map(\.path)
        config.favoriteDirectories = paths
        config.quickSearchPinnedPaths = [paths[0]]
        config.quickSearchUsage.record(paths[1])
        func makeController() -> QuickSearchController {
            QuickSearchController(indexService: service, config: config, homeCache: cache)
        }

        // 暂停首页队列模拟慢卷，不依赖真实网络或磁盘速度。
        queue.suspend()
        let cold = makeController()
        cold.show()
        precondition(!cold.panelForTesting.isVisible && cold.isLoadingHomeForTesting)
        waitUntil(timeout: 1) { cold.panelForTesting.isVisible }
        precondition(cold.isLoadingHomeForTesting)
        let reservedHeight = cold.panelForTesting.frame.height
        cold.updateQueryForTesting(paths[2], immediate: true)
        waitUntil(timeout: 2) { cold.selectedSearchItemIdForTesting == paths[2] }
        queue.resume()
        waitUntil(timeout: 2) { cache.cachedPage(favorites: paths, pinned: [paths[0]]) != nil }
        precondition(cold.selectedSearchItemIdForTesting == paths[2], "迟到的首页不能覆盖路径查询")
        cold.close(restoreFocus: false)

        queue.suspend()
        let warm = makeController()
        warm.show()
        precondition(warm.panelForTesting.isVisible && !warm.isLoadingHomeForTesting)
        precondition(warm.searchItemsForTesting.map(\.path) == paths)
        precondition(warm.panelForTesting.frame.height == reservedHeight, "命中快照应直接使用完整列表高度")
        warm.moveSelectionForTesting(delta: 1)
        var submitted: String?
        warm.actionInterceptorForTesting = { item, _ in submitted = item.path }
        warm.submitCurrentSelection(openDirectly: false)
        precondition(submitted == paths[1], "校验期间回车应立即绑定快照选中项")
        try fm.removeItem(at: folders[0])
        queue.resume()
        waitUntil(timeout: 2) { warm.searchItemsForTesting.count == paths.count - 1 }
        precondition(warm.selectedSearchItemIdForTesting == paths[1])
        warm.close(restoreFocus: false)

        queue.suspend()
        let beforeRemoval = makeController()
        cache.hideRecent(paths[1])
        beforeRemoval.updateQueryForTesting("", immediate: true)
        queue.resume()
        waitUntil(timeout: 2) { beforeRemoval.searchItemsForTesting.first?.kind == .favorite }
        precondition(beforeRemoval.searchItemsForTesting.first?.path == paths[1])
        beforeRemoval.close(restoreFocus: false)

        config.favoriteDirectories = [paths[2]]
        config.quickSearchPinnedPaths = []
        config.quickSearchUsage.clear()
        cache.prewarm()
        let fresh = makeController()
        precondition(fresh.searchItemsForTesting.isEmpty, "清空或修改配置后不能复用旧快照")
        fresh.show()
        waitUntil(timeout: 2) { fresh.panelForTesting.isVisible && !fresh.isLoadingHomeForTesting }
        precondition(fresh.searchItemsForTesting.map(\.path) == [paths[2]])
        precondition(fresh.panelForTesting.frame.height < reservedHeight, "少量结果仍按内容调整高度")
        fresh.close(restoreFocus: false)

        queue.suspend()
        let emptyCache = QuickSearchHomeCache(config: config, indexService: service, queue: queue)
        let dismissed = QuickSearchController(indexService: service, config: config, homeCache: emptyCache)
        dismissed.show()
        dismissed.close(restoreFocus: false)
        queue.resume()
        waitUntil(timeout: 2) { emptyCache.cachedPage(favorites: [paths[2]], pinned: []) != nil }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        precondition(!dismissed.panelForTesting.isVisible, "提前关闭后不能被延时回调重新打开")
        print("✓ 快速搜索首页：冷启动、快照首帧、慢卷、输入与选中项、清空和关闭检查通过")
    }

    private static func testShortcutToggle() {
        let delegate = AppDelegate()
        let queue = DispatchQueue(label: "test.quickSearch.toggle")
        var presentations = 0
        var finderFront = true
        delegate.quickSearchContextCoordinator = QuickSearchContextCoordinator(
            workQueue: queue,
            isFinderFrontmost: { finderFront },
            isAccessibilityTrusted: { true },
            pressFinderGoToDirectoryService: { true },
            readFinderFrontDirectory: { nil },
            onPresent: { _, _ in presentations += 1 },
            onUpdateContext: { _, _ in }
        )
        delegate.toggleQuickSearchFromShortcut()
        queue.sync {}
        delegate.toggleQuickSearchFromShortcut()
        delegate.quickSearchContextCoordinator.deliverService(urls: [], callerBundleId: "com.apple.finder")
        queue.sync {}
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        precondition(presentations == 0, "连按取消后，迟到的访达回调不能重开搜索")

        finderFront = false
        delegate.toggleQuickSearchFromShortcut()
        waitUntil(timeout: 1) { presentations == 1 }
        let search = QuickSearchController(initialPath: "/", onClose: { [weak delegate] in
            delegate?.quickSearchController = nil
        })
        delegate.quickSearchController = search
        search.togglePin()
        delegate.toggleQuickSearchFromShortcut()
        waitUntil(timeout: 1) { presentations == 2 }
        precondition(delegate.quickSearchController === search, "固定搜索窗在后台时应先唤回")
        search.togglePin()
        delegate.toggleQuickSearchFromShortcut()
        precondition(delegate.quickSearchController == nil, "再次按快捷键应关闭搜索")

        let snapshot = SnapshotCaptureController.shared
        var captures: [(CGImage?) -> Void] = []
        precondition(!snapshot.cancelIfActive())
        snapshot.beginCapture { _, reply in captures.append(reply) }
        precondition(snapshot.cancelIfActive(), "抓图尚未返回时应允许取消")
        snapshot.beginCapture { _, reply in captures.append(reply) }
        precondition(captures.count == 2)
        captures[0](nil)
        precondition(snapshot.cancelIfActive(), "旧抓图回调不能清除新请求")
        captures[1](nil)
        precondition(!snapshot.cancelIfActive(), "取消后应回到空闲状态")
        print("✓ 同键开关：搜索取消与固定窗唤回、快照取消与迟到回调")
    }

    private static func waitUntil(timeout: TimeInterval, condition: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        precondition(condition(), "异步状态未在超时时间内完成")
    }

    private static func testSubmitDuringIndexRefresh() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = SharedConfig(fileURL: root.appendingPathComponent("settings.plist"))
        let files = ["alpha.txt", "beta.txt"].map { root.appendingPathComponent($0) }
        for file in files { try Data().write(to: file) }
        config.quickSearchPinnedPaths = files.map(\.path)
        let service = FileSearchIndexService(config: config, homePath: root.path)
        let search = QuickSearchController(initialPath: "alpha", indexService: service, config: config)
        defer { search.close(restoreFocus: false) }
        var actions: [String] = []
        search.actionInterceptorForTesting = { item, _ in actions.append(item.name) }
        waitUntil(timeout: 3) { search.searchItemsForTesting.first?.name == "alpha.txt" }

        // 在主队列接收结果前插入连续刷新，避免依赖查询速度或定时器。
        search.updateQueryForTesting("beta")
        search.submitCurrentLayerForTesting()
        search.refreshIndexedResults()
        search.refreshIndexedResults()
        waitUntil(timeout: 3) { search.searchItemsForTesting.first?.name == "beta.txt" }
        precondition(actions == ["beta.txt"], "同一查询的回车应跟随最新结果，只执行一次")

        search.updateQueryForTesting("beta")
        search.submitCurrentLayerForTesting()
        search.refreshIndexedResults()
        search.updateQueryForTesting("alpha", immediate: true)
        waitUntil(timeout: 3) { search.searchItemsForTesting.first?.name == "alpha.txt" }
        precondition(actions == ["beta.txt"], "换词后必须丢弃上一次回车")
        print("✓ 快速搜索：索引刷新保留回车，改词取消待执行动作")
    }

    private static func testFileSearchIndexAndQuickSearch(root: URL) throws {
        let fm = FileManager.default
        let indexRoot = root.appendingPathComponent("search-root", isDirectory: true)
        let subDir = indexRoot.appendingPathComponent("Sub", isDirectory: true)
        try fm.createDirectory(at: subDir, withIntermediateDirectories: true)
        try Data("alpha".utf8).write(to: indexRoot.appendingPathComponent("alpha-old.txt"))
        try Data("beta".utf8).write(to: indexRoot.appendingPathComponent("beta-new.txt"))
        try Data("nested".utf8).write(to: subDir.appendingPathComponent("nested-old.txt"))

        let indexConfig = SharedConfig(fileURL: root.appendingPathComponent("search-settings.plist"))
        indexConfig.fileSearchIndexEnabled = true

        // 1. 监听启动失败后不能显示为正常 .ready
        let failedWatcherService = FileSearchIndexService(
            config: indexConfig,
            snapshotURL: root.appendingPathComponent("failed-watch.bin"),
            homePath: indexRoot.path,
            roots: [indexRoot.path],
            eventDebounceInterval: 0.05,
            eventStreamStarter: { _ in false }
        )
        failedWatcherService.start()
        waitUntil(timeout: 5) { failedWatcherService.state.isWatchFailed }
        precondition(failedWatcherService.state.isWatchFailed, "监听启动失败应进入 .watchFailed 状态而非 .ready")
        precondition(!failedWatcherService.search(query: "alpha-old").isEmpty, "监听失败时已有索引仍应可检索")
        failedWatcherService.prepareForTermination()

        // 2. MustScanSubDirs、lastEventId 不提前推进、目录未变化不递增 indexRevision
        let liveService = FileSearchIndexService(
            config: indexConfig,
            snapshotURL: root.appendingPathComponent("live-index.bin"),
            homePath: indexRoot.path,
            roots: [indexRoot.path],
            eventDebounceInterval: 0.15,
            eventStreamStarter: { _ in true }
        )
        liveService.start()
        waitUntil(timeout: 5) {
            if case .ready = liveService.state { return true }
            return false
        }
        let initialEventId = liveService.currentLastEventId
        let revisionBeforeNoOp = liveService.indexRevision

        // 目录未变化时注入事件：应用后 lastEventId 推进但 indexRevision 不变（避免重复搜索）
        let noOpEventId = (initialEventId == UInt64(kFSEventStreamEventIdSinceNow) ? 1000 : initialEventId) + 10
        liveService.enqueueFSEventsForTesting(
            paths: [indexRoot.path],
            flags: [FSEventStreamEventFlags(kFSEventStreamEventFlagNone)],
            ids: [FSEventStreamEventId(noOpEventId)]
        )
        // 防抖尚未结束前，lastEventId 不应被提前推进
        precondition(liveService.currentLastEventId != noOpEventId, "事件尚未应用前不得提前推进 lastEventId")
        waitUntil(timeout: 5) { liveService.currentLastEventId == noOpEventId }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        precondition(liveService.indexRevision == revisionBeforeNoOp, "目录内容未变化不应递增 indexRevision")

        // 已有子目录新增深层文件 + MustScanSubDirs 事件：应递归更新且在应用后推进 lastEventId
        let deepAdded = subDir.appendingPathComponent("must-scan-added.txt")
        try Data("deep".utf8).write(to: deepAdded)
        let mustScanEventId = noOpEventId + 20
        liveService.enqueueFSEventsForTesting(
            paths: [indexRoot.path],
            flags: [FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)],
            ids: [FSEventStreamEventId(mustScanEventId)]
        )
        precondition(liveService.currentLastEventId < mustScanEventId, "MustScanSubDirs 应用前不得提前推进 lastEventId")
        waitUntil(timeout: 5) {
            liveService.currentLastEventId == mustScanEventId
                && !liveService.search(query: "must-scan-added").isEmpty
                && liveService.indexRevision > revisionBeforeNoOp
        }
        precondition(liveService.indexRevision > revisionBeforeNoOp, "真实新增文件后应递增 indexRevision")

        // 3. 快速输入后立即回车：不能操作到上一次查询结果
        let quickSearch = QuickSearchController(
            initialPath: "alpha-old",
            indexService: liveService,
            config: indexConfig
        )
        var actedItems: [(String, Bool)] = []
        quickSearch.actionInterceptorForTesting = { item, openDirectly in
            actedItems.append((item.name, openDirectly))
        }
        // 等待第一次查询完成（alpha-old.txt 已就绪）
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))

        // 快速输入新关键词并立刻按回车（15ms 防抖尚未完成，此时旧结果仍是 alpha-old.txt）
        quickSearch.updateQueryForTesting("beta-new", immediate: false)
        quickSearch.submitCurrentSelection(openDirectly: false)
        waitUntil(timeout: 5) { !actedItems.isEmpty }
        precondition(actedItems.count == 1 && actedItems[0].0 == "beta-new.txt",
                     "快速输入后立即回车应操作新查询结果 beta-new.txt，而非旧结果：\(actedItems)")

        // 输入无匹配词后立刻回车：不应触发任何操作，绝不误操作上一次的 beta-new.txt
        actedItems.removeAll()
        quickSearch.updateQueryForTesting("zzz-no-such-file-99999", immediate: false)
        quickSearch.submitCurrentSelection(openDirectly: true)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        precondition(actedItems.isEmpty, "无匹配查询后立即回车不应误操作上一次结果：\(actedItems)")

        quickSearch.close(restoreFocus: false)
        liveService.prepareForTermination()

        // 4. 等待全量重建期间快照与 lastEventId 一致性：退出、重启、重建完成与取消场景
        let rebuildRoot = root.appendingPathComponent("rebuild-consistency-root", isDirectory: true)
        try fm.createDirectory(at: rebuildRoot, withIntermediateDirectories: true)
        try Data("init".utf8).write(to: rebuildRoot.appendingPathComponent("initial-present.txt"))
        let rebuildSnapshotURL = root.appendingPathComponent("rebuild-consistency.bin")

        // 4A. 事件丢失 -> 等待期间收到正常事件 -> 全量重建开始前退出 -> 重启后必须完整恢复第一批遗漏变更与新变更
        let beforeQuitService = FileSearchIndexService(
            config: indexConfig,
            snapshotURL: rebuildSnapshotURL,
            homePath: rebuildRoot.path,
            roots: [rebuildRoot.path],
            eventDebounceInterval: 0.05,
            fullRebuildDebounceInterval: 1.5,
            eventStreamStarter: { _ in true }
        )
        beforeQuitService.start()
        waitUntil(timeout: 5) {
            if case .ready = beforeQuitService.state { return true }
            return false
        }
        precondition(fm.fileExists(atPath: rebuildSnapshotURL.path), "初始构建完成后应生成快照文件")
        let eventIdBeforeDrop = beforeQuitService.currentLastEventId
        let baseEventId = (eventIdBeforeDrop == UInt64(kFSEventStreamEventIdSinceNow) ? 5000 : eventIdBeforeDrop)

        // 模拟遗漏一批变更并收到 FSEvents 事件丢失通知（UserDropped）
        try Data("missed".utf8).write(to: rebuildRoot.appendingPathComponent("missed-before-drop.txt"))
        beforeQuitService.enqueueFSEventsForTesting(
            paths: [rebuildRoot.path],
            flags: [FSEventStreamEventFlags(kFSEventStreamEventFlagUserDropped)],
            ids: [FSEventStreamEventId(baseEventId + 100)]
        )
        precondition(beforeQuitService.hasPendingFullRebuild, "收到事件丢失后应立即标记待全量重建")

        // 等待延迟重建期间收到另一批正常事件（更高 eventId）
        try Data("normal".utf8).write(to: rebuildRoot.appendingPathComponent("normal-during-wait.txt"))
        beforeQuitService.enqueueFSEventsForTesting(
            paths: [rebuildRoot.path],
            flags: [FSEventStreamEventFlags(kFSEventStreamEventFlagNone)],
            ids: [FSEventStreamEventId(baseEventId + 200)]
        )
        // 等待超过 eventDebounceInterval，确认正常事件既未推进 lastEventId，旧快照也已作废
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        precondition(beforeQuitService.currentLastEventId == eventIdBeforeDrop,
                     "等待全量重建期间正常事件不得推进 lastEventId：期望 \(eventIdBeforeDrop)，实际 \(beforeQuitService.currentLastEventId)")
        precondition(!fm.fileExists(atPath: rebuildSnapshotURL.path),
                     "等待全量重建期间旧快照应被作废，防止崩溃或退出后重启跳过全量重建")

        // 在全量重建开始前退出应用
        beforeQuitService.prepareForTermination()
        precondition(beforeQuitService.currentLastEventId == eventIdBeforeDrop,
                     "退出时不得把等待全量重建期间的 eventId 推进")
        precondition(!fm.fileExists(atPath: rebuildSnapshotURL.path),
                     "等待全量重建期间退出不得写出含超前 eventId 的失效快照")

        // 重启应用并加载同一快照路径：应自动全量重建并恢复全部文件
        let restartedService = FileSearchIndexService(
            config: indexConfig,
            snapshotURL: rebuildSnapshotURL,
            homePath: rebuildRoot.path,
            roots: [rebuildRoot.path],
            eventDebounceInterval: 0.05,
            fullRebuildDebounceInterval: 0.15,
            eventStreamStarter: { _ in true }
        )
        restartedService.start()
        waitUntil(timeout: 5) {
            if case .ready = restartedService.state { return true }
            return false
        }
        precondition(!restartedService.hasPendingFullRebuild, "重启重建完成后待重建标记应清零")
        precondition(!restartedService.search(query: "missed-before-drop").isEmpty,
                     "重启后必须能搜到事件丢失前遗漏的文件")
        precondition(!restartedService.search(query: "normal-during-wait").isEmpty,
                     "重启后必须能搜到等待期间新增的文件")
        precondition(fm.fileExists(atPath: rebuildSnapshotURL.path), "重启重建完成后应落盘新的有效快照")

        // 4B. 延迟全量重建自然完成后应恢复正常增量事件推进
        let revisionBeforeKernelDrop = restartedService.indexRevision
        try Data("kernel-drop".utf8).write(to: rebuildRoot.appendingPathComponent("recovered-after-debounce.txt"))
        restartedService.enqueueFSEventsForTesting(
            paths: [rebuildRoot.path],
            flags: [FSEventStreamEventFlags(kFSEventStreamEventFlagKernelDropped)],
            ids: [FSEventStreamEventId(baseEventId + 300)]
        )
        precondition(restartedService.hasPendingFullRebuild)
        waitUntil(timeout: 5) {
            restartedService.indexRevision > revisionBeforeKernelDrop
                && !restartedService.hasPendingFullRebuild
                && !restartedService.search(query: "recovered-after-debounce").isEmpty
        }
        let afterDebounceEventId = restartedService.currentLastEventId
        let resumedEventId = (afterDebounceEventId == UInt64(kFSEventStreamEventIdSinceNow) ? baseEventId + 400 : afterDebounceEventId + 50)
        try Data("resumed".utf8).write(to: rebuildRoot.appendingPathComponent("resumed-incremental.txt"))
        restartedService.enqueueFSEventsForTesting(
            paths: [rebuildRoot.path],
            flags: [FSEventStreamEventFlags(kFSEventStreamEventFlagNone)],
            ids: [FSEventStreamEventId(resumedEventId)]
        )
        waitUntil(timeout: 5) {
            restartedService.currentLastEventId == resumedEventId
                && !restartedService.search(query: "resumed-incremental").isEmpty
        }

        // 4C. 重建触发后尚未完成即被取消（退出），重启后仍不丢变更
        try Data("cancel".utf8).write(to: rebuildRoot.appendingPathComponent("missed-before-cancel.txt"))
        restartedService.enqueueFSEventsForTesting(
            paths: [rebuildRoot.path],
            flags: [FSEventStreamEventFlags(kFSEventStreamEventFlagEventIdsWrapped)],
            ids: [FSEventStreamEventId(resumedEventId + 10)]
        )
        restartedService.rebuildIndex()
        restartedService.prepareForTermination()

        let recoveredAfterCancel = FileSearchIndexService(
            config: indexConfig,
            snapshotURL: rebuildSnapshotURL,
            homePath: rebuildRoot.path,
            roots: [rebuildRoot.path],
            eventDebounceInterval: 0.05,
            fullRebuildDebounceInterval: 0.2,
            eventStreamStarter: { _ in true }
        )
        recoveredAfterCancel.start()
        waitUntil(timeout: 5) {
            if case .ready = recoveredAfterCancel.state { return true }
            return false
        }
        precondition(!recoveredAfterCancel.search(query: "missed-before-cancel").isEmpty,
                     "重建被取消后重启仍应恢复遗漏文件")
        recoveredAfterCancel.prepareForTermination()

        print("✓ 快速搜索索引与面板：监听失败状态、MustScanSubDirs、lastEventId 一致性、等待全量重建快照一致性、无变化防重搜及快速输入回车防误触检查通过")
    }

    private static func testQuickSearchContextualActions(root: URL) throws {
        let fm = FileManager.default
        let workDir = root.appendingPathComponent("quick-actions", isDirectory: true)
        let destDir = root.appendingPathComponent("quick-actions-dest", isDirectory: true)
        let undoDir = root.appendingPathComponent("quick-actions-undo", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: undoDir, withIntermediateDirectories: true)

        let f1 = workDir.appendingPathComponent("b.txt")
        let f2 = workDir.appendingPathComponent("a.txt")
        let f3 = workDir.appendingPathComponent("c.txt")
        let img = workDir.appendingPathComponent("photo.png")
        try Data("one".utf8).write(to: f1)
        try Data("two".utf8).write(to: f2)
        try Data("three".utf8).write(to: f3)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: img)

        // 1. 多入口上下文协调：服务完整多选、AX 回退、迟到回调忽略、无授权降级、越界拒绝
        var presented: [(UInt64, QuickSearchActionContext)] = []
        var finderFront = true
        var axTrusted = true
        var pressResult = true
        let frontDir: URL? = workDir
        let coordQueue = DispatchQueue(label: "test.quickSearch.coord")
        let coordinator = QuickSearchContextCoordinator(
            coordinator: QuickSearchLaunchCoordinator(lateWindow: 3),
            workQueue: coordQueue,
            serviceTimeout: 0.08,
            providerBundleId: "com.finderright.test",
            isFinderFrontmost: { finderFront },
            isAccessibilityTrusted: { axTrusted },
            pressFinderGoToDirectoryService: { pressResult },
            readFinderFrontDirectory: { frontDir },
            textMaxBytes: { 1_048_576 },
            isSourcePathAllowed: { $0.hasPrefix(root.standardizedFileURL.path) },
            onPresent: { presented.append(($0, $1)) },
            onUpdateContext: { _, _ in }
        )

        // 1A. 访达前台快捷键触发服务并及时带 3 项有序返回
        coordinator.invokeFromShortcut()
        coordQueue.sync {}
        coordinator.deliverService(urls: [f1, f2, f3], callerBundleId: "com.apple.finder")
        waitUntil(timeout: 2) { presented.count == 1 }
        precondition(presented[0].1.items.map(\.url.path) == [f1, f2, f3].map(\.standardizedFileURL.path),
                     "服务完整多选应保留 3 项与原始顺序")

        // 1B. 服务按下成功但超时无回调 → 回退到 AXDocument 容器；随后迟到回调必须被忽略
        presented.removeAll()
        coordinator.invokeFromShortcut()
        waitUntil(timeout: 2) { presented.count == 1 }
        precondition(presented[0].1.source == .finderDirectory && !presented[0].1.hasItems
                     && presented[0].1.workingDirectory?.path == workDir.standardizedFileURL.path,
                     "超时应回退为访达当前目录容器，不把目录当选中项")
        coordinator.deliverService(urls: [f1], callerBundleId: "com.apple.finder")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
        precondition(presented.count == 1, "迟到的服务回调不得重复开窗或覆盖已展示的目标")

        // 1C. 访达无选中项（服务项不存在，按下失败）→ 立即回退到 AXDocument 目录
        presented.removeAll()
        pressResult = false
        coordinator.invokeFromShortcut()
        waitUntil(timeout: 2) { presented.count == 1 }
        precondition(presented[0].1.source == .finderDirectory && presented[0].1.workingDirectory?.path == workDir.standardizedFileURL.path,
                     "服务不可用时仍应打开快速搜索并回退到访达目录")

        // 1D. 无 AX 权限（其他应用全局呼出或未授权）→ 降级为无文件目标，不猜测目录
        presented.removeAll()
        finderFront = false
        axTrusted = false
        coordinator.invokeFromShortcut()
        waitUntil(timeout: 2) { presented.count == 1 }
        precondition(presented[0].1 == .none, "无 AX 权限应降级为无文件目标")

        // 1E. 外部应用调用服务传入越界路径 → 拒绝且不偷换为访达目录
        presented.removeAll()
        axTrusted = true
        coordinator.deliverService(urls: [URL(fileURLWithPath: "/etc/hosts")], callerBundleId: "com.thirdparty.other")
        waitUntil(timeout: 2) { presented.count == 1 }
        precondition(presented[0].1 == .none, "外部应用传入越界目标应拒绝并降级为无目标，不能偷换目录")

        // 1F. 跨轮次服务迟到与歧义防护（可控时间 + 两组不同路径）：绝不把旧轮次选区绑定为新一轮可执行目标
        do {
            var fakeNow = Date(timeIntervalSince1970: 1_800_000_000)
            var crossPresented: [(UInt64, QuickSearchActionContext)] = []
            var servicePressCount = 0
            let crossQueue = DispatchQueue(label: "test.quickSearch.crossRound")
            let crossCoord = QuickSearchContextCoordinator(
                coordinator: QuickSearchLaunchCoordinator(lateWindow: 3),
                workQueue: crossQueue,
                serviceTimeout: 0.05,
                now: { fakeNow },
                providerBundleId: "com.finderright.test",
                isFinderFrontmost: { true },
                isAccessibilityTrusted: { true },
                pressFinderGoToDirectoryService: {
                    servicePressCount += 1
                    return true
                },
                readFinderFrontDirectory: { workDir },
                textMaxBytes: { 1_048_576 },
                isSourcePathAllowed: { $0.hasPrefix(root.standardizedFileURL.path) },
                onPresent: { crossPresented.append(($0, $1)) },
                onUpdateContext: { _, _ in }
            )

            // 场景 1F-1：A 超时回退后立刻呼出 B → B 禁止重按服务，直接安全回退容器；A 迟到（groupA = [f1]）被吸收，不覆盖 B
            crossCoord.invokeFromShortcut()
            waitUntil(timeout: 2) { crossPresented.count == 1 }
            precondition(servicePressCount == 1, "A 应触发一次系统服务")
            precondition(crossPresented[0].1.source == .finderDirectory && !crossPresented[0].1.hasItems)

            fakeNow = fakeNow.addingTimeInterval(0.31)
            crossCoord.invokeFromShortcut()
            waitUntil(timeout: 2) { crossPresented.count == 2 }
            precondition(servicePressCount == 1, "存在未结清在途服务时，B 绝不得再触发第二次系统服务")
            precondition(crossPresented[1].1.source == .finderDirectory && !crossPresented[1].1.hasItems,
                         "存在歧义时 B 应安全回退到明确容器目录，绝不绑定未知选区")

            // A 的回调在 0.1s 后到达（携带旧选区 f1）：必须被吸收，不得开第 3 次窗，也不得把 f1 绑为可写目标
            fakeNow = fakeNow.addingTimeInterval(0.1)
            crossCoord.deliverService(urls: [f1], callerBundleId: "com.apple.finder")
            crossQueue.sync {}
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            precondition(crossPresented.count == 2, "A 迟到回调不得再次触发 onPresent 或覆盖 B")

            // A 回调已被吸收后，下一轮 C（groupB = [f2, f3]）恢复正常选区服务并准确绑定 groupB
            fakeNow = fakeNow.addingTimeInterval(0.1)
            crossCoord.invokeFromShortcut()
            crossQueue.sync {}
            precondition(servicePressCount == 2, "吸收迟到回调后新一轮 C 应恢复服务触发")
            crossCoord.deliverService(urls: [f2, f3], callerBundleId: "com.apple.finder")
            waitUntil(timeout: 2) { crossPresented.count == 3 }
            precondition(crossPresented[2].1.items.map(\.url.path) == [f2, f3].map(\.standardizedFileURL.path),
                         "恢复后的新一轮应准确绑定新选区 groupB，不残留旧选区 f1")

            // 场景 1F-2：A 尚未超时且已按服务时立刻调用菜单栏无服务呼出；A 迟到到达不得二次开窗；A 永不回调过期后可恢复
            crossPresented.removeAll()
            servicePressCount = 0
            crossCoord.invokeFromShortcut()
            crossQueue.sync {}
            precondition(servicePressCount == 1)
            crossCoord.invokeFromMenuBar()
            waitUntil(timeout: 2) { crossPresented.count == 1 }
            precondition(crossPresented[0].1.source == .finderDirectory)
            crossCoord.deliverService(urls: [f1], callerBundleId: "com.apple.finder")
            crossQueue.sync {}
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            precondition(crossPresented.count == 1, "菜单栏呼出后 A 的迟到回调不得二次开窗")

            // A 永不回调：超时后推进时钟超过 lateWindow（3s），直接从服务菜单呼出即可正常受理
            crossCoord.invokeFromShortcut()
            waitUntil(timeout: 2) { crossPresented.count == 2 }
            fakeNow = fakeNow.addingTimeInterval(4.0)
            crossCoord.deliverService(urls: [f2], callerBundleId: "com.apple.finder")
            waitUntil(timeout: 2) { crossPresented.count == 3 }
            precondition(crossPresented[2].1.items.map(\.url.path) == [f2.standardizedFileURL.path],
                         "迟到窗口过期后直接系统服务呼出应恢复正常选区绑定")
        }

        // 2. 控制器三层导航：访达入口 > zip、复用不串目标、快速换词后 ⌘K、右键非高亮行、两级返回、防连按与受理/失败反馈
        let actionConfig = SharedConfig(fileURL: root.appendingPathComponent("action-settings.plist"))
        actionConfig.fileSearchIndexEnabled = true
        actionConfig.favoriteDirectories = [destDir.path]
        let searchIndex = FileSearchIndexService(
            config: actionConfig,
            snapshotURL: root.appendingPathComponent("action-search.bin"),
            homePath: workDir.path,
            roots: [workDir.path],
            eventDebounceInterval: 0.05,
            eventStreamStarter: { _ in true }
        )
        searchIndex.start()
        waitUntil(timeout: 5) {
            if case .ready = searchIndex.state { return true }
            return false
        }

        let allFeatureIds = Set(MenuFeatureCatalog.all.map(\.id))
        let testTemplates = NewFileTemplateCatalog.builtInItems.filter { ["txt", "md"].contains($0.id) }
        var enabledIds = allFeatureIds
        var recordedRequests: [IPCRequest] = []
        var nextHandlerResponse: ((IPCRequest) -> IPCResponse)? = nil
        var delayExecution: DispatchSemaphore? = nil

        let executor = QuickSearchActionExecutor(
            config: actionConfig,
            snapshotProvider: {
                QuickSearchActionSnapshot(
                    enabledFeatureIds: enabledIds,
                    templates: testTemplates,
                    favorites: [.init(path: destDir.path, name: "Dest", isAvailable: true)],
                    cutQueueCount: 1,
                    undoTitle: "撤销复制"
                )
            },
            terminalBundleIdProvider: { "com.apple.Terminal" },
            isAccessibilityTrusted: { true },
            requestHandler: { req in
                if let sem = delayExecution {
                    _ = sem.wait(timeout: .now() + 2)
                }
                recordedRequests.append(req)
                if let custom = nextHandlerResponse {
                    return custom(req)
                }
                return IPCResponse(id: req.id, success: true, message: nil)
            }
        )

        let threeFilesContext = QuickSearchActionContext.selection([f1, f2, f3], source: .finderSelection)
        let panelController = QuickSearchController(
            finderContext: threeFilesContext,
            launchRound: 1,
            indexService: searchIndex,
            config: actionConfig,
            actionExecutor: executor
        )
        panelController.togglePin() // 固定面板便于连续验证三层状态和反馈

        // 2A. 访达入口输入 "> zip" → 仅压缩出现，连按两次只派发一次完整三文件请求
        panelController.updateQueryForTesting("> zip")
        waitUntil(timeout: 3) {
            panelController.currentLayerForTesting == .actions
                && panelController.filteredActionsForTesting.map(\.id) == [QuickSearchActionID.compressZip]
        }
        let gate = DispatchSemaphore(value: 0)
        delayExecution = gate
        panelController.submitCurrentLayerForTesting()
        panelController.submitCurrentLayerForTesting() // 执行中连按必须防重
        gate.signal()
        waitUntil(timeout: 3) { !panelController.isExecutingActionForTesting && recordedRequests.count == 1 }
        delayExecution = nil
        precondition(recordedRequests.count == 1, "连按应只派发一次压缩请求，实际：\(recordedRequests.count)")
        precondition(recordedRequests[0].action == "compressZip", "真实 action 应为 compressZip")
        precondition(recordedRequests[0].payload["items"]?.stringArrayValue == [f1, f2, f3].map(\.standardizedFileURL.path),
                     "压缩请求应包含完整有序的三文件路径")
        precondition(panelController.statusForTesting?.kind == .accepted,
                     "异步压缩应报告已受理而非提前报成功，实际：\(String(describing: panelController.statusForTesting))")

        // 模拟受理后后台任务失败的通知：面板应更新为失败状态
        NotificationCenter.default.post(
            name: RecentOperations.didFinishNotification,
            object: OperationRecord(kind: .compress, subject: "b.txt", failure: "磁盘已满")
        )
        waitUntil(timeout: 2) { panelController.statusForTesting?.kind == .failed }

        // 2B. 复用浮窗带新上下文 → 清空旧动作层且不串目标
        panelController.bringToFront(finderContext: .directory(workDir), launchRound: 2)
        precondition(panelController.currentLayerForTesting == .search, "新一轮唤起应回到搜索根层避免残留旧动作层")

        // 2C. 快速换词后立刻按 ⌘K → 等待新查询代次就绪后才锁定 photo.png
        panelController.updateQueryForTesting("photo", immediate: false)
        panelController.openActionsForCurrentSelection()
        waitUntil(timeout: 3) {
            panelController.currentLayerForTesting == .actions
                && panelController.activeContextForTesting.items.first?.url.lastPathComponent == "photo.png"
        }
        // 后台访达上下文更新不得覆盖 ⌘K 锁定的结果项
        panelController.updateFinderContext(threeFilesContext, forRound: 2)
        precondition(panelController.activeContextForTesting.items.first?.url.lastPathComponent == "photo.png",
                     "访达上下文更新不得覆盖 ⌘K 锁定的搜索结果")

        // 2D. 筛选转换 → ↩ 进二级格式选项 → Esc 退回一级保留筛选与选中 → Esc 退回搜索恢复原查询与选中项
        panelController.updateQueryForTesting("转换")
        precondition(panelController.filteredActionsForTesting.map(\.id) == [QuickSearchActionID.convertImage])
        panelController.submitCurrentLayerForTesting()
        precondition(panelController.currentLayerForTesting == .options(actionId: QuickSearchActionID.convertImage))
        precondition(panelController.filteredOptionsForTesting.map(\.id) == ["format.jpeg", "format.heic"],
                     "PNG 图片应列出 JPEG 与 HEIC 选项")

        // 同步返回失败时保持当前层、筛选和目标，不提前报成功
        nextHandlerResponse = { req in IPCResponse(id: req.id, success: false, message: "模拟图片转换拒绝") }
        panelController.submitCurrentLayerForTesting()
        waitUntil(timeout: 3) { !panelController.isExecutingActionForTesting && panelController.statusForTesting?.kind == .failed }
        precondition(panelController.currentLayerForTesting == .options(actionId: QuickSearchActionID.convertImage),
                     "执行失败后应停留在当前选项层以便用户修正")
        nextHandlerResponse = nil

        // 两级返回：先退回一级动作并保留筛选 "转换"，再退回搜索恢复 "photo"
        panelController.triggerEscapeForTesting()
        precondition(panelController.currentLayerForTesting == .actions && panelController.actionQueryForTesting == "转换",
                     "第一下 Esc 应退回动作层并保留原筛选词")
        panelController.triggerEscapeForTesting()
        precondition(panelController.currentLayerForTesting == .search && panelController.searchQueryForTesting == "photo",
                     "第二下 Esc 应退回搜索层并恢复原查询")

        // 2E. 右键非高亮行「更多动作…」→ 必须绑定被点行，退出后恢复原高亮
        panelController.updateQueryForTesting("txt", immediate: true)
        waitUntil(timeout: 3) { panelController.selectedSearchItemIdForTesting?.hasSuffix(".txt") == true }
        let originalSelectedId = panelController.selectedSearchItemIdForTesting
        let nonHighlighted = QuickSearchResultItem(
            path: img.path,
            name: img.lastPathComponent,
            displayParentPath: workDir.path,
            isDirectory: false,
            kind: .indexedMatch
        )
        precondition(originalSelectedId != nonHighlighted.id, "夹具应确保被点行与当前高亮行不同")
        panelController.enterActions(for: nonHighlighted)
        waitUntil(timeout: 3) {
            panelController.currentLayerForTesting == .actions
                && panelController.activeContextForTesting.items.first?.url.path == img.standardizedFileURL.path
        }
        panelController.triggerEscapeForTesting()
        precondition(panelController.currentLayerForTesting == .search
                     && panelController.selectedSearchItemIdForTesting == originalSelectedId,
                     "右键非高亮行返回后应恢复原本的高亮项")

        panelController.close(restoreFocus: false)
        searchIndex.prepareForTermination()

        // 3. 隔离目录文件安全、同名保护、历史与撤销验证（不触碰用户真实历史/撤销/剪切队列）
        let isolatedHistory = RecentOperations(capacity: 20, storageURL: nil)
        let isolatedUndo = UndoCenter(stateDirectory: undoDir)
        var safetyCalls = 0

        let fileSafetyExecutor = QuickSearchActionExecutor(
            config: actionConfig,
            snapshotProvider: {
                QuickSearchActionSnapshot(
                    enabledFeatureIds: enabledIds,
                    templates: testTemplates,
                    favorites: [.init(path: destDir.path, name: "Dest", isAvailable: true)]
                )
            },
            terminalBundleIdProvider: { "com.apple.Terminal" },
            isAccessibilityTrusted: { true },
            requestHandler: { req in
                safetyCalls += 1
                switch req.action {
                case "createFile":
                    guard let dir = req.payload["directory"]?.stringValue,
                          let base = req.payload["baseName"]?.stringValue,
                          let ext = req.payload["ext"]?.stringValue,
                          let content = req.payload["content"]?.stringValue else {
                        return IPCResponse(id: req.id, success: false, message: "参数缺失")
                    }
                    guard PathAccessPolicy.isAllowed(dir, role: .destination, home: root.path, temporaryDirectory: root.path) else {
                        return IPCResponse(id: req.id, success: false, message: "路径越界")
                    }
                    let dirURL = URL(fileURLWithPath: dir, isDirectory: true)
                    let target = UniqueName.fileURL(baseName: base, ext: ext, in: dirURL)
                    do {
                        try Data(content.utf8).write(to: target, options: .withoutOverwriting)
                        if let fp = FileFingerprint.capture(target) {
                            isolatedUndo.register(UndoRecord(kind: .createFile, name: target.lastPathComponent,
                                                             items: [.init(current: target, original: nil, fingerprint: fp)],
                                                             cutQueueBefore: nil, finderSnapshot: nil))
                        }
                        isolatedHistory.record(OperationRecord(kind: .createFile, subject: target.lastPathComponent,
                                                               results: [target], location: dirURL))
                        return IPCResponse(id: req.id, success: true, message: target.path)
                    } catch {
                        return IPCResponse(id: req.id, success: false, message: error.localizedDescription)
                    }
                case "transferItems":
                    guard let items = req.payload["items"]?.stringArrayValue,
                          let dest = req.payload["destination"]?.stringValue,
                          let modeRaw = req.payload["mode"]?.stringValue,
                          let mode = FileTransferCheck.Mode(rawValue: modeRaw) else {
                        return IPCResponse(id: req.id, success: false, message: "参数缺失")
                    }
                    guard items.allSatisfy({ PathAccessPolicy.isAllowed($0, role: .source, home: root.path, temporaryDirectory: root.path) }),
                          PathAccessPolicy.isAllowed(dest, role: .destination, home: root.path, temporaryDirectory: root.path) else {
                        return IPCResponse(id: req.id, success: false, message: "路径越界")
                    }
                    let destURL = URL(fileURLWithPath: dest, isDirectory: true)
                    let result = FileTransferBatch.execute(
                        sourcePaths: items,
                        destDir: destURL,
                        mode: mode,
                        missingSourceMessage: "missing",
                        destinationInsideSourceMessage: "inside"
                    )
                    guard result.firstError == nil, !result.done.isEmpty else {
                        return IPCResponse(id: req.id, success: false, message: result.firstError ?? "empty")
                    }
                    let undoItems = result.transferred.compactMap { pair -> UndoRecord.Item? in
                        FileFingerprint.capture(pair.current).map { UndoRecord.Item(current: pair.current, original: pair.original, fingerprint: $0) }
                    }
                    isolatedUndo.register(UndoRecord(kind: .move, name: destURL.lastPathComponent, items: undoItems,
                                                     cutQueueBefore: nil, finderSnapshot: nil))
                    isolatedHistory.record(OperationRecord(kind: .move, subject: destURL.lastPathComponent,
                                                           results: result.done, location: destURL))
                    return IPCResponse(id: req.id, success: true, message: nil)
                default:
                    return IPCResponse(id: req.id, success: false, message: "unsupported")
                }
            }
        )

        // 3A. 新建文件落盘、同名保护、历史与撤销
        var createOutcome1: QuickSearchExecutionOutcome?
        fileSafetyExecutor.execute(actionId: QuickSearchActionID.newFile, optionId: "template.txt",
                                   context: .directory(workDir)) { createOutcome1 = $0 }
        waitUntil(timeout: 2) { createOutcome1 != nil }
        if case .succeeded = createOutcome1 {} else { preconditionFailure("首次新建文件应成功") }
        let created1 = workDir.appendingPathComponent("untitled.txt")
        try Data("keep-me".utf8).write(to: created1)

        var createOutcome2: QuickSearchExecutionOutcome?
        fileSafetyExecutor.execute(actionId: QuickSearchActionID.newFile, optionId: "template.txt",
                                   context: .directory(workDir)) { createOutcome2 = $0 }
        waitUntil(timeout: 2) { createOutcome2 != nil }
        let created2 = workDir.appendingPathComponent("untitled 1.txt")
        precondition(fm.fileExists(atPath: created2.path), "同名保护应生成 untitled 1.txt 而不覆盖原文件")
        precondition((try? String(contentsOf: created1, encoding: .utf8)) == "keep-me", "原 untitled.txt 内容不得被覆盖")
        precondition(isolatedHistory.records.count == 2, "新建操作应写入隔离历史")
        if let undoRec = isolatedUndo.beginUndo() {
            let undoRes = UndoExecutor.run(undoRec, trash: { try fm.removeItem(at: $0) })
            isolatedUndo.endUndo()
            precondition(undoRes.skipped.isEmpty && !fm.fileExists(atPath: created2.path), "撤销应安全移除新建文件")
        } else {
            preconditionFailure("新建文件应登记可撤销记录")
        }

        // 3B. 移动到常用目录落盘、同名保护、历史与撤销回原位
        let moveSource = workDir.appendingPathComponent("move-me.txt")
        try Data("payload".utf8).write(to: moveSource)
        try Data("existing".utf8).write(to: destDir.appendingPathComponent("move-me.txt"))
        var moveOutcome: QuickSearchExecutionOutcome?
        fileSafetyExecutor.execute(
            actionId: QuickSearchActionID.moveTo,
            optionId: "favorite.\(QuickSearchActionCatalog.stableHash(destDir.path))",
            context: .selection([moveSource])
        ) { moveOutcome = $0 }
        waitUntil(timeout: 2) { moveOutcome != nil }
        if case .accepted = moveOutcome {} else { preconditionFailure("移动动作应被受理") }
        let movedCopy = destDir.appendingPathComponent("move-me 1.txt")
        precondition(!fm.fileExists(atPath: moveSource.path) && fm.fileExists(atPath: movedCopy.path),
                     "移动应落盘并保护目标目录同名文件")
        precondition((try? String(contentsOf: destDir.appendingPathComponent("move-me.txt"), encoding: .utf8)) == "existing",
                     "目标目录原有同名文件不得被覆盖")
        if let undoRec = isolatedUndo.beginUndo() {
            let undoRes = UndoExecutor.run(undoRec, trash: { try fm.removeItem(at: $0) })
            isolatedUndo.endUndo()
            precondition(undoRes.skipped.isEmpty && fm.fileExists(atPath: moveSource.path) && !fm.fileExists(atPath: movedCopy.path),
                         "撤销移动应将文件准确恢复到原位置")
        } else {
            preconditionFailure("移动应登记可撤销记录")
        }

        // 3C. 越界目录、目标移除与配置关停不写入
        let callsBeforeGuards = safetyCalls
        // 越界目录（/etc）
        var outOfBoundsOutcome: QuickSearchExecutionOutcome?
        fileSafetyExecutor.execute(actionId: QuickSearchActionID.newFile, optionId: "template.txt",
                                   context: .directory(URL(fileURLWithPath: "/etc", isDirectory: true))) { outOfBoundsOutcome = $0 }
        waitUntil(timeout: 2) { outOfBoundsOutcome != nil }
        if case .failed = outOfBoundsOutcome {} else { preconditionFailure("越界目录必须拒绝写入") }

        // 目标执行前移除 → 直接在复核阶段拦截，不调用 handler
        let vanished = workDir.appendingPathComponent("vanish.txt")
        try Data("bye".utf8).write(to: vanished)
        let vanishedContext = QuickSearchActionContext.selection([vanished])
        try fm.removeItem(at: vanished)
        let callsBeforeVanish = safetyCalls
        var vanishOutcome: QuickSearchExecutionOutcome?
        fileSafetyExecutor.execute(actionId: QuickSearchActionID.compressZip, optionId: nil,
                                   context: vanishedContext) { vanishOutcome = $0 }
        waitUntil(timeout: 2) { vanishOutcome != nil }
        if case .failed = vanishOutcome {} else { preconditionFailure("目标移除后必须安全失败") }
        precondition(safetyCalls == callsBeforeVanish, "目标已移除时不得下发底层请求")

        // 配置关停 → 直接在复核阶段拦截，不调用 handler
        enabledIds.remove(MenuFeatureCatalog.newFile)
        let callsBeforeDisabled = safetyCalls
        var disabledOutcome: QuickSearchExecutionOutcome?
        fileSafetyExecutor.execute(actionId: QuickSearchActionID.newFile, optionId: "template.txt",
                                   context: .directory(workDir)) { disabledOutcome = $0 }
        waitUntil(timeout: 2) { disabledOutcome != nil }
        if case .failed = disabledOutcome {} else { preconditionFailure("功能关停后必须安全失败") }
        precondition(safetyCalls == callsBeforeDisabled && callsBeforeGuards >= 0, "功能关停后不得下发底层请求")

        print("✓ 快速搜索上下文动作集成与隔离文件安全测试全部通过")
    }

    private static func testQuickSearchScopePreviewAndDrag(root: URL) throws {
        let fm = FileManager.default
        let base = root.appendingPathComponent("scope-preview-drag", isDirectory: true)
        let workspaceA = base.appendingPathComponent("WorkspaceA", isDirectory: true)
        let workspaceB = base.appendingPathComponent("WorkspaceB", isDirectory: true)
        let extVolume = base.appendingPathComponent("ExtDisk", isDirectory: true)
        let extRepo = extVolume.appendingPathComponent("Repo", isDirectory: true)
        let excludedSub = workspaceA.appendingPathComponent("SecretOut", isDirectory: true)
        let excludedByName = workspaceA.appendingPathComponent("build", isDirectory: true)
        let appBundle = workspaceA.appendingPathComponent("Sample.app", isDirectory: true)
        for dir in [workspaceA, workspaceB, extRepo, excludedSub, excludedByName, appBundle] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let fileA1 = workspaceA.appendingPathComponent("doc-alpha.md")
        let fileA2 = workspaceA.appendingPathComponent("doc-beta.txt")
        let fileB1 = workspaceB.appendingPathComponent("workb-only.swift")
        let fileExt = extRepo.appendingPathComponent("external-asset.png")
        let fileSecret = excludedSub.appendingPathComponent("secret-doc.txt")
        let fileBuild = excludedByName.appendingPathComponent("build-out.o")
        for f in [fileA1, fileA2, fileB1, fileExt, fileSecret, fileBuild] {
            try Data("payload".utf8).write(to: f)
        }

        // 1. FileSearchIndexService 动态范围、排除规则、连续配置合并、FSEvents 范围更新与外置卷离线/重挂/换盘
        let scopeConfig = SharedConfig(fileURL: base.appendingPathComponent("scope-settings.plist"))
        scopeConfig.fileSearchIndexEnabled = true
        scopeConfig.fileSearchIndexConfig = FileSearchIndexConfiguration(
            customRoots: [
                FileSearchIndexRoot(path: workspaceA.path),
                FileSearchIndexRoot(path: extRepo.path, volumeUUID: "UUID-EXT-DISK"),
            ],
            excludeRules: []
        )

        var extMounted = true
        var extUUID = "UUID-EXT-DISK"
        var watchedRootHistory: [[String]] = []
        let probeLock = NSLock()

        let dynamicService = FileSearchIndexService(
            config: scopeConfig,
            snapshotURL: base.appendingPathComponent("dynamic-scope.bin"),
            homePath: workspaceA.path,
            volumeProbe: { path in
                probeLock.lock()
                let mounted = extMounted
                let uuid = extUUID
                probeLock.unlock()
                if path == extRepo.path {
                    guard mounted else {
                        return FileSearchVolumeProbe(access: .missing, volumeUUID: nil, isRootVolume: false)
                    }
                    var st = stat()
                    let dev = lstat(path, &st) == 0 ? st.st_dev : 0
                    return FileSearchVolumeProbe(access: .directory(device: dev), volumeUUID: uuid, isRootVolume: false)
                }
                return FileSearchScopeResolver.systemProbe(at: path)
            },
            eventDebounceInterval: 0.05,
            fullRebuildDebounceInterval: 0.1,
            configDebounceInterval: 0.05,
            unmountRecoveryInterval: 0.2,
            eventStreamStarter: { _ in true },
            eventStreamRootsObserver: { roots in
                probeLock.lock()
                watchedRootHistory.append(roots)
                probeLock.unlock()
            }
        )

        dynamicService.start()
        waitUntil(timeout: 5) {
            if case .ready = dynamicService.state {
                return !dynamicService.search(query: "doc-alpha").isEmpty
                    && !dynamicService.search(query: "external-asset").isEmpty
            }
            return false
        }
        precondition(dynamicService.search(query: "workb-only").isEmpty, "未纳入范围的目录不应被搜到")

        // 连续快速修改配置（添加 WorkspaceB + 路径排除 SecretOut + 目录名排除 build）：防抖合并后一致生效
        dynamicService.addIndexRoots([FileSearchIndexRoot(path: workspaceB.path)])
        dynamicService.addExcludeRule(FileSearchExcludeRule(kind: .path, value: excludedSub.path)!)
        dynamicService.addExcludeRule(FileSearchExcludeRule(kind: .directoryName, value: "build")!)
        waitUntil(timeout: 5) {
            if case .ready = dynamicService.state {
                return !dynamicService.search(query: "workb-only").isEmpty
                    && dynamicService.search(query: "secret-doc").isEmpty
                    && dynamicService.search(query: "build-out").isEmpty
            }
            return false
        }
        probeLock.lock()
        let latestWatched = watchedRootHistory.last ?? []
        probeLock.unlock()
        precondition(latestWatched.contains(workspaceB.path), "配置更新后 FSEvents 监听范围必须同步包含新增目录")

        // 连续 willUnmount -> didUnmount：卸载前立即停止监听并原地裁剪外置卷（不阻塞推出、不触发全量重建），本机搜索全程可用
        let rebuildsBeforeUnmount = dynamicService.fullRebuildCountForTesting
        let reconcileBeforeWill = dynamicService.scopeReconcileCountForTesting
        dynamicService.handleVolumeEventForTesting(volumePath: extVolume.path, kind: .willUnmount)
        waitUntil(timeout: 5) {
            dynamicService.scopeReconcileCountForTesting > reconcileBeforeWill
                && dynamicService.search(query: "external-asset").isEmpty
                && dynamicService.rootStatuses[extRepo.path] == .unmounted
        }
        precondition(dynamicService.fullRebuildCountForTesting == rebuildsBeforeUnmount,
                     "willUnmount 应原地裁剪外置卷而非触发全量重建")
        precondition(!dynamicService.search(query: "doc-alpha").isEmpty,
                     "外置卷即将卸载时本机目录必须保持可搜")
        probeLock.lock()
        let watchedAfterWillUnmount = watchedRootHistory.last ?? []
        probeLock.unlock()
        precondition(!watchedAfterWillUnmount.contains(extRepo.path),
                     "willUnmount 后 FSEvents 必须立即释放正在推出的外置卷")

        probeLock.lock()
        extMounted = false
        probeLock.unlock()
        let reconcileBeforeDid = dynamicService.scopeReconcileCountForTesting
        dynamicService.handleVolumeEventForTesting(volumePath: extVolume.path, kind: .didUnmount)
        waitUntil(timeout: 5) {
            dynamicService.scopeReconcileCountForTesting > reconcileBeforeDid
        }
        precondition(dynamicService.fullRebuildCountForTesting == rebuildsBeforeUnmount,
                     "连续 willUnmount + didUnmount 不得重复触发全量重建")
        precondition(dynamicService.configuredRoots.contains(where: { $0.path == extRepo.path }),
                     "外置卷离线后必须保留用户配置")
        precondition(!dynamicService.search(query: "doc-alpha").isEmpty, "单个外置卷离线不得影响其他目录搜索")

        // 无关外置盘挂载/卸载不得触发范围重建
        let reconcileBeforeUnrelated = dynamicService.scopeReconcileCountForTesting
        dynamicService.handleVolumeEventForTesting(volumePath: base.appendingPathComponent("UnrelatedUSB").path, kind: .didMount)
        dynamicService.handleVolumeEventForTesting(volumePath: base.appendingPathComponent("UnrelatedUSB").path, kind: .didUnmount)
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        precondition(dynamicService.scopeReconcileCountForTesting == reconcileBeforeUnrelated
                     && dynamicService.fullRebuildCountForTesting == rebuildsBeforeUnmount,
                     "无关磁盘的挂载与卸载不得触发范围同步或重建")

        // 同路径挂载了另一块不同 UUID 的磁盘 -> 通过确定性 reconcile 计数确认本次事件真实执行完毕，且绝不误扫或误重建
        probeLock.lock()
        extMounted = true
        extUUID = "UUID-DIFFERENT-DISK"
        probeLock.unlock()
        let reconcileBeforeSwap = dynamicService.scopeReconcileCountForTesting
        dynamicService.handleVolumeEventForTesting(volumePath: extVolume.path, kind: .didMount)
        waitUntil(timeout: 5) {
            dynamicService.scopeReconcileCountForTesting > reconcileBeforeSwap
        }
        precondition(dynamicService.rootStatuses[extRepo.path] == .unmounted,
                     "不同 UUID 磁盘挂载在同路径时状态必须保持未挂载")
        precondition(dynamicService.search(query: "external-asset").isEmpty,
                     "不同 UUID 磁盘挂载在同路径时绝不得误扫")
        precondition(dynamicService.fullRebuildCountForTesting == rebuildsBeforeUnmount,
                     "换盘未命中有效范围时不得触发无意义全量重建")

        // 原磁盘重新挂载（UUID 匹配）-> 自动恢复索引
        probeLock.lock()
        extUUID = "UUID-EXT-DISK"
        probeLock.unlock()
        let reconcileBeforeRemount = dynamicService.scopeReconcileCountForTesting
        dynamicService.handleVolumeEventForTesting(volumePath: extVolume.path, kind: .didMount)
        waitUntil(timeout: 5) {
            if case .ready = dynamicService.state {
                return dynamicService.scopeReconcileCountForTesting > reconcileBeforeRemount
                    && !dynamicService.search(query: "external-asset").isEmpty
                    && dynamicService.rootStatuses[extRepo.path]?.isAvailable == true
            }
            return false
        }

        // 卸载被取消（仅收到 willUnmount，未收到 didUnmount 且磁盘仍挂载）-> 宽限期后自动恢复监听与索引
        let reconcileBeforeCancelUnmount = dynamicService.scopeReconcileCountForTesting
        dynamicService.handleVolumeEventForTesting(volumePath: extVolume.path, kind: .willUnmount)
        waitUntil(timeout: 5) {
            dynamicService.scopeReconcileCountForTesting > reconcileBeforeCancelUnmount
                && dynamicService.search(query: "external-asset").isEmpty
        }
        waitUntil(timeout: 5) {
            if case .ready = dynamicService.state {
                return !dynamicService.search(query: "external-asset").isEmpty
                    && dynamicService.rootStatuses[extRepo.path]?.isAvailable == true
            }
            return false
        }

        // 异常断开（仅收到 didUnmount，无前置 willUnmount）-> 原地裁剪外置卷，不触发全量重建，本机搜索持续可用
        let rebuildsBeforeAbrupt = dynamicService.fullRebuildCountForTesting
        let reconcileBeforeAbrupt = dynamicService.scopeReconcileCountForTesting
        probeLock.lock()
        extMounted = false
        probeLock.unlock()
        dynamicService.handleVolumeEventForTesting(volumePath: extVolume.path, kind: .didUnmount)
        waitUntil(timeout: 5) {
            dynamicService.scopeReconcileCountForTesting > reconcileBeforeAbrupt
                && dynamicService.search(query: "external-asset").isEmpty
        }
        precondition(dynamicService.fullRebuildCountForTesting == rebuildsBeforeAbrupt,
                     "异常断开外置卷应原地裁剪而非全量重建")
        precondition(!dynamicService.search(query: "doc-alpha").isEmpty,
                     "异常断开外置卷后本机目录必须保持可搜")

        // 恢复外置卷挂载供后续预览测试使用
        probeLock.lock()
        extMounted = true
        extUUID = "UUID-EXT-DISK"
        probeLock.unlock()
        let reconcileBeforeRestoreExt = dynamicService.scopeReconcileCountForTesting
        dynamicService.handleVolumeEventForTesting(volumePath: extVolume.path, kind: .didMount)
        waitUntil(timeout: 5) {
            if case .ready = dynamicService.state {
                return dynamicService.scopeReconcileCountForTesting > reconcileBeforeRestoreExt
                    && !dynamicService.search(query: "external-asset").isEmpty
            }
            return false
        }

        // 1B. Bug 3 回归：目录从不存在恢复为可用后，refreshRootStatuses 同步建立索引与监听；无变化时绝不重复重建
        let recoverDir = base.appendingPathComponent("RecoverLater", isDirectory: true)
        let recoverConfig = SharedConfig(fileURL: base.appendingPathComponent("recover-settings.plist"))
        recoverConfig.fileSearchIndexEnabled = true
        recoverConfig.fileSearchIndexConfig = FileSearchIndexConfiguration(
            customRoots: [FileSearchIndexRoot(path: recoverDir.path)],
            excludeRules: []
        )
        var recoverWatched: [[String]] = []
        let recoverService = FileSearchIndexService(
            config: recoverConfig,
            snapshotURL: base.appendingPathComponent("recover-scope.bin"),
            homePath: base.path,
            eventDebounceInterval: 0.05,
            fullRebuildDebounceInterval: 0.1,
            configDebounceInterval: 0.05,
            eventStreamStarter: { _ in true },
            eventStreamRootsObserver: { roots in
                probeLock.lock()
                recoverWatched.append(roots)
                probeLock.unlock()
            }
        )
        recoverService.start()
        waitUntil(timeout: 5) {
            if case .ready = recoverService.state {
                return recoverService.rootStatuses[recoverDir.path] == .missing
            }
            return false
        }
        precondition(recoverService.search(query: "recovered-needle").isEmpty)
        let rebuildsBeforeNoOpRefresh = recoverService.fullRebuildCountForTesting
        let reconcileBeforeNoOpRefresh = recoverService.scopeReconcileCountForTesting
        recoverService.refreshRootStatuses()
        waitUntil(timeout: 3) { recoverService.scopeReconcileCountForTesting > reconcileBeforeNoOpRefresh }
        precondition(recoverService.fullRebuildCountForTesting == rebuildsBeforeNoOpRefresh,
                     "目录持续不存在时刷新状态不得触发无意义重建")

        // 创建目录和文件后刷新状态 -> 必须实际建立索引并启动监听
        try fm.createDirectory(at: recoverDir, withIntermediateDirectories: true)
        let recoveredFile = recoverDir.appendingPathComponent("recovered-needle.txt")
        try Data("ok".utf8).write(to: recoveredFile)
        let reconcileBeforeRecover = recoverService.scopeReconcileCountForTesting
        recoverService.refreshRootStatuses()
        waitUntil(timeout: 5) {
            if case .ready = recoverService.state {
                return recoverService.scopeReconcileCountForTesting > reconcileBeforeRecover
                    && recoverService.rootStatuses[recoverDir.path]?.isAvailable == true
                    && !recoverService.search(query: "recovered-needle.txt").isEmpty
            }
            return false
        }
        probeLock.lock()
        let watchedAfterRecover = recoverWatched.last ?? []
        probeLock.unlock()
        precondition(watchedAfterRecover == [recoverDir.path], "目录恢复可用后必须同步启动 FSEvents 监听")

        // 再次刷新无范围变化 -> 不得重复重建
        let rebuildsAfterRecover = recoverService.fullRebuildCountForTesting
        let reconcileBeforeSteady = recoverService.scopeReconcileCountForTesting
        recoverService.refreshRootStatuses()
        waitUntil(timeout: 3) { recoverService.scopeReconcileCountForTesting > reconcileBeforeSteady }
        precondition(recoverService.fullRebuildCountForTesting == rebuildsAfterRecover,
                     "有效范围未变化时重复 refreshRootStatuses 不得反复重建")

        // 目录被移除后刷新状态 -> 旧结果必须及时清空
        try fm.removeItem(at: recoverDir)
        let reconcileBeforeDisappear = recoverService.scopeReconcileCountForTesting
        recoverService.refreshRootStatuses()
        waitUntil(timeout: 5) {
            recoverService.scopeReconcileCountForTesting > reconcileBeforeDisappear
                && recoverService.rootStatuses[recoverDir.path] == .missing
                && recoverService.search(query: "recovered-needle.txt").isEmpty
        }
        recoverService.prepareForTermination()

        // 1C. 并发一致性：快照恢复期间用户修改配置 + 后台目录探测不阻塞主线程且不覆盖恢复默认
        let raceSnapshotURL = base.appendingPathComponent("race-snapshot.bin")
        let raceConfig = SharedConfig(fileURL: base.appendingPathComponent("race-settings.plist"))
        raceConfig.fileSearchIndexEnabled = true
        raceConfig.fileSearchIndexConfig = FileSearchIndexConfiguration(
            customRoots: [FileSearchIndexRoot(path: workspaceA.path)],
            excludeRules: []
        )
        // 先生成一份只含 workspaceA 的有效磁盘快照
        guard let seedIndex = FileSearchIndex.build(roots: [workspaceA.path], home: workspaceA.path, includeHiddenDirectories: true) else {
            preconditionFailure("生成竞态测试种子快照失败")
        }
        try seedIndex.serialize(lastEventId: 123).write(to: raceSnapshotURL)

        let probeEntered = DispatchSemaphore(value: 0)
        let allowProbeContinue = DispatchSemaphore(value: 0)
        var delayedOnce = false
        let raceService = FileSearchIndexService(
            config: raceConfig,
            snapshotURL: raceSnapshotURL,
            homePath: workspaceA.path,
            volumeProbe: { path in
                probeLock.lock()
                let shouldDelay = !delayedOnce && path == workspaceA.path
                if shouldDelay { delayedOnce = true }
                probeLock.unlock()
                if shouldDelay {
                    probeEntered.signal()
                    precondition(allowProbeContinue.wait(timeout: .now() + 5) == .success, "等待 allowProbeContinue 超时")
                }
                return FileSearchScopeResolver.systemProbe(at: path)
            },
            eventDebounceInterval: 0.05,
            fullRebuildDebounceInterval: 0.1,
            configDebounceInterval: 0.05,
            eventStreamStarter: { _ in true }
        )
        raceService.start()
        precondition(probeEntered.wait(timeout: .now() + 5) == .success, "等待 probeEntered 超时")
        // 在旧快照恢复尚在进行时修改配置：追加 workspaceB 并排除 SecretOut
        raceService.addIndexRoots([FileSearchIndexRoot(path: workspaceB.path)])
        raceService.addExcludeRule(FileSearchExcludeRule(kind: .path, value: excludedSub.path)!)
        allowProbeContinue.signal()

        waitUntil(timeout: 5) {
            if case .ready = raceService.state {
                return !raceService.search(query: "workb-only").isEmpty
                    && raceService.search(query: "secret-doc").isEmpty
            }
            return false
        }

        // addIndexDirectories 在后台线程探测，且中途点击恢复默认不会被旧探测覆盖
        let slowProbeEntered = DispatchSemaphore(value: 0)
        let allowSlowProbe = DispatchSemaphore(value: 0)
        let bgConfig = SharedConfig(fileURL: base.appendingPathComponent("bg-probe-settings.plist"))
        bgConfig.fileSearchIndexEnabled = false
        bgConfig.fileSearchIndexConfig = FileSearchIndexConfiguration(customRoots: [FileSearchIndexRoot(path: workspaceA.path)])
        var bgProbeCalledOffMain = false
        let bgProbeService = FileSearchIndexService(
            config: bgConfig,
            snapshotURL: base.appendingPathComponent("bg-probe.bin"),
            homePath: workspaceA.path,
            volumeProbe: { path in
                if path == workspaceB.path {
                    bgProbeCalledOffMain = !Thread.isMainThread
                    slowProbeEntered.signal()
                    precondition(allowSlowProbe.wait(timeout: .now() + 5) == .success, "等待 allowSlowProbe 超时")
                }
                return FileSearchScopeResolver.systemProbe(at: path)
            },
            eventStreamStarter: { _ in true }
        )
        bgProbeService.addIndexDirectories([workspaceB])
        precondition(slowProbeEntered.wait(timeout: .now() + 5) == .success, "等待 slowProbeEntered 超时")
        bgProbeService.restoreDefaultIndexRoots()
        allowSlowProbe.signal()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        precondition(bgProbeCalledOffMain, "addIndexDirectories 必须在后台线程探测磁盘，不得阻塞主线程")
        precondition(bgProbeService.indexConfig.isUsingDefaultRoots, "慢速后台探测完成后不得覆盖用户刚执行的恢复默认范围")

        // 1D. 取消重建回归：
        // (a) performFullRebuild 在停止监听后中途被取消，后续 refreshRootStatuses 必须感知 needsFullRebuildPending 并补完重建与恢复监听；
        // (b) 移除排除规则触发全量重建途中被新增其他排除规则打断时，不得误判为可原地裁剪而永久丢失已解除排除的目录。
        let cancelRebuildConfig = SharedConfig(fileURL: base.appendingPathComponent("cancel-rebuild-settings.plist"))
        cancelRebuildConfig.fileSearchIndexEnabled = true
        let secretExcludeRule = FileSearchExcludeRule(kind: .path, value: excludedSub.path)!
        cancelRebuildConfig.fileSearchIndexConfig = FileSearchIndexConfiguration(
            customRoots: [FileSearchIndexRoot(path: workspaceA.path)],
            excludeRules: [secretExcludeRule]
        )
        let rebuildProbeEntered = DispatchSemaphore(value: 0)
        let allowRebuildProbe = DispatchSemaphore(value: 0)
        var armRebuildPause = false
        var cancelRebuildWatchStarts = 0
        let cancelRebuildService = FileSearchIndexService(
            config: cancelRebuildConfig,
            snapshotURL: base.appendingPathComponent("cancel-rebuild.bin"),
            homePath: workspaceA.path,
            volumeProbe: { path in
                probeLock.lock()
                let shouldPause = armRebuildPause && path == workspaceA.path
                if shouldPause { armRebuildPause = false }
                probeLock.unlock()
                if shouldPause {
                    rebuildProbeEntered.signal()
                    precondition(allowRebuildProbe.wait(timeout: .now() + 5) == .success, "等待 allowRebuildProbe 超时")
                }
                return FileSearchScopeResolver.systemProbe(at: path)
            },
            eventDebounceInterval: 0.05,
            fullRebuildDebounceInterval: 0.1,
            configDebounceInterval: 0.02,
            eventStreamStarter: { _ in
                probeLock.lock()
                cancelRebuildWatchStarts += 1
                probeLock.unlock()
                return true
            }
        )
        cancelRebuildService.start()
        waitUntil(timeout: 5) {
            if case .ready = cancelRebuildService.state {
                return !cancelRebuildService.search(query: "doc-alpha").isEmpty
                    && cancelRebuildService.search(query: "secret-doc").isEmpty
            }
            return false
        }
        // (a) 触发全量重建并在其停止旧 FSEvents 后暂停，随后由新增排除规则（原本可走原地裁剪）立即打断，
        // 验证服务感知 needsFullRebuildPending 后仍会补完重建并重启 FSEvents（绝不因误走原地裁剪而永久丢监听）
        probeLock.lock()
        let watchStartsBeforeCancel = cancelRebuildWatchStarts
        let rebuildsBeforeCancel = cancelRebuildService.fullRebuildCountForTesting
        armRebuildPause = true
        probeLock.unlock()
        cancelRebuildService.rebuildIndex()
        precondition(rebuildProbeEntered.wait(timeout: .now() + 5) == .success, "等待 rebuildProbeEntered 超时")
        let cancelTriggerRule = FileSearchExcludeRule(kind: .directoryName, value: "__cancel_trigger__")!
        cancelRebuildService.addExcludeRule(cancelTriggerRule)
        allowRebuildProbe.signal()
        waitUntil(timeout: 5) {
            probeLock.lock()
            let starts = cancelRebuildWatchStarts
            probeLock.unlock()
            if case .ready = cancelRebuildService.state {
                return starts > watchStartsBeforeCancel
                    && cancelRebuildService.fullRebuildCountForTesting > rebuildsBeforeCancel
                    && !cancelRebuildService.hasPendingFullRebuild
            }
            return false
        }

        // (b) 移除 SecretOut 排除规则后紧接着新增 build 排除规则（打断前一轮全量重建）
        cancelRebuildService.removeExcludeRule(id: secretExcludeRule.id)
        RunLoop.current.run(until: Date().addingTimeInterval(0.03))
        cancelRebuildService.addExcludeRule(FileSearchExcludeRule(kind: .directoryName, value: "build")!)
        waitUntil(timeout: 5) {
            if case .ready = cancelRebuildService.state {
                return !cancelRebuildService.search(query: "secret-doc").isEmpty
                    && cancelRebuildService.search(query: "build-out").isEmpty
            }
            return false
        }
        cancelRebuildService.prepareForTermination()

        // 快速连续启停后最终处于关闭态，旧 generation 不得复活索引
        raceService.setEnabled(false)
        raceService.setEnabled(true)
        raceService.setEnabled(false)
        waitUntil(timeout: 3) { raceService.state == .disabled }
        precondition(raceService.search(query: "doc-alpha").isEmpty, "快速连续启停后最终关闭态不得残留旧索引")
        raceService.prepareForTermination()
        bgProbeService.prepareForTermination()

        // 2. QuickSearchController 空格 Quick Look 预览全链路验证
        var previewLog: [String?] = []
        var closedPanel = false
        let searchCtrl = QuickSearchController(
            initialPath: "doc-",
            indexService: dynamicService,
            config: scopeConfig,
            onClose: { closedPanel = true }
        )
        searchCtrl.previewPresenterForTesting = { item in
            previewLog.append(item?.name)
            return item != nil
        }
        waitUntil(timeout: 5) { searchCtrl.selectedSearchItemIdForTesting != nil }

        // 2A. 初始编辑态（即使自动选中第一项）：按空格不拦截，正常用于输入多关键词
        precondition(searchCtrl.focusModeForTesting == .editing, "自动选中第一项后应保持编辑态")
        precondition(!searchCtrl.triggerSpaceKeyForTesting(), "编辑态按空格必须放行给输入框")
        precondition(previewLog.isEmpty)

        // 2B. 方向键导航后进入导航态：中文 IME 组合态、修饰键、按键自动重复不触发，无修饰空格触发预览
        searchCtrl.moveSelectionForTesting(delta: 1)
        precondition(searchCtrl.focusModeForTesting == .navigating)
        precondition(!searchCtrl.triggerSpaceKeyForTesting(hasMarkedText: true), "IME 组合态按空格不得触发预览")
        precondition(!searchCtrl.triggerSpaceKeyForTesting(modifiers: .command), "带修饰键空格不得触发预览")
        precondition(searchCtrl.triggerSpaceKeyForTesting(isRepeat: true) && !searchCtrl.isPreviewVisibleForTesting,
                     "导航态空格自动重复应吞掉而不打开预览")
        precondition(searchCtrl.triggerSpaceKeyForTesting(), "导航态按空格应打开 Quick Look 预览")
        precondition(searchCtrl.isPreviewVisibleForTesting && previewLog.count == 1 && previewLog.last ?? nil != nil)
        precondition(searchCtrl.triggerSpaceKeyForTesting(isRepeat: true) && searchCtrl.isPreviewVisibleForTesting,
                     "预览态空格自动重复不得反复关闭预览")
        let firstPreviewed = previewLog.last!

        // 2C. 预览期间上下切换结果 -> 同步更新预览内容
        searchCtrl.moveSelectionForTesting(delta: -1)
        precondition(searchCtrl.isPreviewVisibleForTesting && previewLog.count == 2 && previewLog.last! != firstPreviewed,
                     "预览期间方向键切换结果应同步刷新预览")

        // 2D. Esc 优先关闭预览且保留搜索窗口、查询词与选中项
        let selectedBeforeEsc = searchCtrl.selectedSearchItemIdForTesting
        searchCtrl.triggerEscapeForTesting()
        precondition(!searchCtrl.isPreviewVisibleForTesting, "Esc 应优先关闭预览")
        precondition(!closedPanel, "关闭预览后搜索窗口必须保留")
        precondition(searchCtrl.searchQueryForTesting == "doc-" && searchCtrl.selectedSearchItemIdForTesting == selectedBeforeEsc,
                     "关闭预览后必须保留查询词与选中项")

        // 2E. 预览期间后台刷新：若当前预览项仍有效则不得无意义重载；若目标失效则自动关闭预览
        let transientSub = workspaceA.appendingPathComponent("TransientPreview", isDirectory: true)
        try fm.createDirectory(at: transientSub, withIntermediateDirectories: true)
        let transientFile = transientSub.appendingPathComponent("preview-vanish-target.txt")
        let transientSibling = transientSub.appendingPathComponent("preview-sibling.txt")
        try Data("temp".utf8).write(to: transientFile)
        dynamicService.enqueueFSEventsForTesting(
            paths: [workspaceA.path],
            flags: [FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)],
            ids: [9001]
        )
        waitUntil(timeout: 5) { !dynamicService.search(query: "preview-vanish-target").isEmpty }
        searchCtrl.updateQueryForTesting("preview-", immediate: true)
        waitUntil(timeout: 3) { searchCtrl.selectedSearchItemIdForTesting == transientFile.path }
        searchCtrl.moveSelectionForTesting(delta: 0)
        precondition(searchCtrl.triggerSpaceKeyForTesting() && searchCtrl.isPreviewVisibleForTesting,
                     "应成功预览临时文件")
        let previewCountWhileValid = previewLog.count
        // 同目录新增兄弟文件触发后台刷新，原预览项仍存在且仍被选中 -> 预览保持打开且不触发冗余重载
        try Data("sib".utf8).write(to: transientSibling)
        dynamicService.enqueueFSEventsForTesting(
            paths: [transientSub.path],
            flags: [0],
            ids: [9002]
        )
        waitUntil(timeout: 5) {
            searchCtrl.searchItemsForTesting.contains(where: { $0.path == transientSibling.path })
        }
        precondition(searchCtrl.isPreviewVisibleForTesting
                     && searchCtrl.selectedSearchItemIdForTesting == transientFile.path
                     && previewLog.count == previewCountWhileValid,
                     "原预览项仍有效时后台索引刷新不得导致无意义预览重载")

        // 通过排除规则将正在预览的目录移出索引 -> 索引刷新后预览必须自动关闭
        let transientRule = FileSearchExcludeRule(kind: .path, value: transientSub.path)!
        dynamicService.addExcludeRule(transientRule)
        waitUntil(timeout: 5) {
            !searchCtrl.isPreviewVisibleForTesting && searchCtrl.searchItemsForTesting.isEmpty
        }
        precondition(previewLog.count == previewCountWhileValid + 1 && previewLog.last! == nil,
                     "预览目标被排除移出结果后必须同步关闭 Quick Look 预览")
        dynamicService.removeExcludeRule(id: transientRule.id)

        // 2F. 动作层返回时索引版本已变化 -> 不得恢复已排除的旧结果
        let actionTempSub = workspaceA.appendingPathComponent("ActionStaleCheck", isDirectory: true)
        try fm.createDirectory(at: actionTempSub, withIntermediateDirectories: true)
        let actionTempFile = actionTempSub.appendingPathComponent("doc-stale-check.txt")
        try Data("stale".utf8).write(to: actionTempFile)
        waitUntil(timeout: 5) {
            if case .ready = dynamicService.state {
                return !dynamicService.search(query: "doc-stale-check").isEmpty
            }
            return false
        }
        searchCtrl.updateQueryForTesting("doc-", immediate: true)
        waitUntil(timeout: 3) {
            searchCtrl.searchItemsForTesting.contains(where: { $0.path == actionTempFile.path })
        }
        searchCtrl.openActionsForCurrentSelection()
        waitUntil(timeout: 2) { searchCtrl.currentLayerForTesting == .actions }
        precondition(!searchCtrl.triggerSpaceKeyForTesting(), "动作层按空格绝不得触发文件预览")
        // 在动作层期间排除 ActionStaleCheck，使索引版本递增
        let revBeforeActionExclude = dynamicService.indexRevision
        let actionRule = FileSearchExcludeRule(kind: .path, value: actionTempSub.path)!
        dynamicService.addExcludeRule(actionRule)
        waitUntil(timeout: 5) {
            dynamicService.indexRevision != revBeforeActionExclude
                && dynamicService.search(query: "doc-stale-check").isEmpty
        }
        let scrollTokenBeforeReturn = searchCtrl.scrollRestoreTokenForTesting
        searchCtrl.triggerBackForTesting()
        precondition(searchCtrl.scrollRestoreTokenForTesting == scrollTokenBeforeReturn,
                     "索引变化触发异步重查时，不得在结果为空前提前消费 scrollRestoreToken")
        waitUntil(timeout: 3) {
            searchCtrl.currentLayerForTesting == .search
                && !searchCtrl.searchItemsForTesting.isEmpty
                && !searchCtrl.searchItemsForTesting.contains(where: { $0.path == actionTempFile.path })
                && searchCtrl.scrollRestoreTokenForTesting > scrollTokenBeforeReturn
        }
        precondition(searchCtrl.searchItemsForTesting.contains(where: { $0.path == fileA1.path }),
                     "从动作层返回重查后有效结果应保留，已排除项不得复活")

        // 2F-1. 动作层返回时的索引版本竞态：索引已提交变更但 250ms UI 防抖尚未刷新列表时立刻进入动作层 -> 返回后不得误复用旧列表
        let raceSub = workspaceA.appendingPathComponent("ActionRaceCheck", isDirectory: true)
        try fm.createDirectory(at: raceSub, withIntermediateDirectories: true)
        let raceFile = raceSub.appendingPathComponent("doc-race-check.txt")
        try Data("race".utf8).write(to: raceFile)
        dynamicService.enqueueFSEventsForTesting(
            paths: [workspaceA.path],
            flags: [FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)],
            ids: [9050]
        )
        waitUntil(timeout: 5) { !dynamicService.search(query: "doc-race-check").isEmpty }
        searchCtrl.updateQueryForTesting("doc-", immediate: true)
        waitUntil(timeout: 3) {
            searchCtrl.searchItemsForTesting.contains(where: { $0.path == raceFile.path })
        }
        let committedBeforeRace = dynamicService.currentCommittedRevision
        let raceRule = FileSearchExcludeRule(kind: .path, value: raceSub.path)!
        dynamicService.addExcludeRule(raceRule)
        // 仅等待后台索引完成提交（currentCommittedRevision 递增），赶在 250ms Combine 防抖刷新列表前立刻进入动作层
        waitUntil(timeout: 5) {
            dynamicService.currentCommittedRevision != committedBeforeRace
                && dynamicService.search(query: "doc-race-check").isEmpty
        }
        // 进入动作层并立刻返回：即使此时 UI 防抖尚未刷新，SavedSearchState 保存的是旧列表真实版本，返回必须触发重查
        searchCtrl.openActionsForCurrentSelection()
        waitUntil(timeout: 2) { searchCtrl.currentLayerForTesting == .actions }
        searchCtrl.triggerBackForTesting()
        waitUntil(timeout: 3) {
            searchCtrl.currentLayerForTesting == .search
                && !searchCtrl.searchItemsForTesting.isEmpty
                && !searchCtrl.searchItemsForTesting.contains(where: { $0.path == raceFile.path })
        }
        dynamicService.removeExcludeRule(id: raceRule.id)

        // 2F-2. 索引未变化时从动作层返回：复用结果且后续回车/⌘K/⌘C 不得因代次失步而永久卡死
        var interceptedCount = 0
        searchCtrl.actionInterceptorForTesting = { _, _ in interceptedCount += 1 }
        searchCtrl.openActionsForCurrentSelection()
        waitUntil(timeout: 2) { searchCtrl.currentLayerForTesting == .actions }
        searchCtrl.triggerBackForTesting()
        precondition(searchCtrl.currentLayerForTesting == .search && !searchCtrl.searchItemsForTesting.isEmpty)
        searchCtrl.submitCurrentSelection(openDirectly: false)
        precondition(interceptedCount == 1, "索引未变化从动作层返回后，按回车必须立即可执行而不得卡死")

        // 2G. 拖放期间异步查询完成不得替换当前列表，拖放取消后只刷新一次且不误触发打开；无待刷新的拖放取消后回车仍可用
        var interceptedAction = false
        searchCtrl.actionInterceptorForTesting = { _, _ in interceptedAction = true }
        let itemsBeforeDrag = searchCtrl.searchItemsForTesting
        precondition(!itemsBeforeDrag.isEmpty)

        // 无索引变化时的拖放取消：不触发打开，但之后按回车必须立刻响应（不得因代次失步卡死）
        searchCtrl.simulateDragBeganForTesting(itemsBeforeDrag[0])
        searchCtrl.simulateDragEndedForTesting(operation: [], droppedOutside: false)
        precondition(!interceptedAction && !closedPanel, "无刷新拖放取消后不得误触发打开")
        searchCtrl.submitCurrentSelection(openDirectly: false)
        precondition(interceptedAction, "无刷新拖放取消后，按回车必须立即可执行而不得卡死")
        interceptedAction = false

        searchCtrl.simulateDragBeganForTesting(itemsBeforeDrag[0])
        // 拖放期间触发索引变更与查询
        dynamicService.removeExcludeRule(id: actionRule.id)
        waitUntil(timeout: 5) {
            if case .ready = dynamicService.state {
                return !dynamicService.search(query: "doc-stale-check").isEmpty
            }
            return false
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        precondition(searchCtrl.searchItemsForTesting == itemsBeforeDrag,
                     "拖放进行期间不得替换正在拖动的结果列表")
        // 拖放取消（operation == []）-> 拖放结束后补做一次刷新，且不误触发打开或关闭窗口
        searchCtrl.simulateDragEndedForTesting(operation: [], droppedOutside: false)
        waitUntil(timeout: 3) {
            searchCtrl.searchItemsForTesting.contains(where: { $0.path == actionTempFile.path })
        }
        precondition(!interceptedAction && !closedPanel, "拖放取消后不得误触发打开操作或关闭面板")

        // 2G-2. 非文件模式（路径模式 .path 与常用目录模式 .favorites）拖放取消后恢复尚未完成的输入查询
        let favDir = base.appendingPathComponent("DragFavDir", isDirectory: true)
        try fm.createDirectory(at: favDir, withIntermediateDirectories: true)
        let favFile = favDir.appendingPathComponent("fav-inside.txt")
        try Data("fav".utf8).write(to: favFile)
        scopeConfig.favoriteDirectories = [favDir.path]
        let dragModeCtrl = QuickSearchController(
            initialPath: "doc-",
            indexService: dynamicService,
            config: scopeConfig
        )
        waitUntil(timeout: 3) { !dragModeCtrl.searchItemsForTesting.isEmpty }
        let fileRowForDrag = dragModeCtrl.searchItemsForTesting[0]

        // 路径模式：发起路径输入后立刻进入拖放（取消尚未应用的路径查询），拖放取消后必须恢复路径查询并支持回车/⌘K/⌘C
        dragModeCtrl.updateQueryForTesting(favDir.path + "/", immediate: false)
        dragModeCtrl.simulateDragBeganForTesting(fileRowForDrag)
        dragModeCtrl.simulateDragEndedForTesting(operation: [], droppedOutside: false)
        waitUntil(timeout: 3) {
            dragModeCtrl.searchItemsForTesting.contains(where: { $0.path == favFile.path })
        }
        var dragPathSubmitted = false
        dragModeCtrl.actionInterceptorForTesting = { _, _ in dragPathSubmitted = true }
        dragModeCtrl.submitCurrentSelection(openDirectly: false)
        precondition(dragPathSubmitted, "路径模式拖放取消恢复查询后，按回车必须立即可执行")

        // 常用目录模式：发起清空查询（切换至 .favorites）期间进入拖放，拖放取消后必须恢复常用目录结果
        let pathRowForDrag = dragModeCtrl.searchItemsForTesting[0]
        dragModeCtrl.updateQueryForTesting("", immediate: false)
        dragModeCtrl.simulateDragBeganForTesting(pathRowForDrag)
        dragModeCtrl.simulateDragEndedForTesting(operation: [], droppedOutside: false)
        waitUntil(timeout: 3) {
            dragModeCtrl.searchItemsForTesting.contains(where: { $0.path == favDir.path && $0.kind == .favorite })
        }
        let favRowForDrag = dragModeCtrl.searchItemsForTesting[0]
        // 在非文件模式下拖放期间触发索引变更，不得错误干扰常用目录结果；拖放取消后 ⌘K 与 ⌘C 均可用
        let revBeforeFavDrag = dynamicService.indexRevision
        dragModeCtrl.simulateDragBeganForTesting(favRowForDrag)
        let dummyRule = FileSearchExcludeRule(kind: .directoryName, value: "unused-fav-drag-rule")!
        dynamicService.addExcludeRule(dummyRule)
        waitUntil(timeout: 5) { dynamicService.indexRevision != revBeforeFavDrag }
        dragModeCtrl.simulateDragEndedForTesting(operation: [], droppedOutside: false)
        precondition(dragModeCtrl.searchItemsForTesting.contains(where: { $0.path == favDir.path }),
                     "常用目录模式拖放取消后列表应保持完好")
        let copyPB = NSPasteboard.withUniqueName()
        defer { copyPB.releaseGlobally() }
        precondition(dragModeCtrl.copyPath(favRowForDrag, to: copyPB), "拖放取消后复制路径必须正常可用")
        dragModeCtrl.openActionsForCurrentSelection()
        waitUntil(timeout: 2) { dragModeCtrl.currentLayerForTesting == .actions }
        dragModeCtrl.triggerBackForTesting()
        precondition(dragModeCtrl.currentLayerForTesting == .search, "拖放取消后 ⌘K 进入动作层并返回应正常")
        dynamicService.removeExcludeRule(id: dummyRule.id)
        dragModeCtrl.close(restoreFocus: false)

        // 2H. 无效/已删除文件安全降级
        let vanishedItem = QuickSearchResultItem(
            path: base.appendingPathComponent("vanished-preview.txt").path,
            name: "vanished-preview.txt",
            displayParentPath: base.path,
            isDirectory: false,
            kind: .indexedMatch
        )
        searchCtrl.openPreview(for: vanishedItem)
        precondition(!searchCtrl.isPreviewVisibleForTesting && searchCtrl.statusForTesting != nil,
                     "文件不存在时应安全降级并提示状态")

        searchCtrl.close(restoreFocus: false)
        dynamicService.prepareForTermination()

        // 3. 搜索结果原生拖放项构造、粘贴板写入与拖放源状态机校验
        let fileResult = QuickSearchResultItem(
            path: fileA1.path,
            name: fileA1.lastPathComponent,
            displayParentPath: workspaceA.path,
            isDirectory: false,
            kind: .indexedMatch
        )
        let dirResult = QuickSearchResultItem(
            path: workspaceB.path,
            name: workspaceB.lastPathComponent,
            displayParentPath: base.path,
            isDirectory: true,
            kind: .indexedMatch
        )
        let appResult = QuickSearchResultItem(
            path: appBundle.path,
            name: appBundle.lastPathComponent,
            displayParentPath: workspaceA.path,
            isDirectory: true,
            isPackage: true,
            kind: .indexedMatch
        )

        guard let fileDrag = QuickSearchResultDragNSView.makeDraggingItem(for: fileResult),
              let dirDrag = QuickSearchResultDragNSView.makeDraggingItem(for: dirResult),
              let appDrag = QuickSearchResultDragNSView.makeDraggingItem(for: appResult) else {
            preconditionFailure("有效文件、目录与应用包均应构造出 NSDraggingItem")
        }
        precondition(QuickSearchResultDragNSView.makeDraggingItem(for: vanishedItem) == nil,
                     "无效/不存在项不可拖放")

        // 验证拖拽视图取消/结束后的 stray mouseUp 不会误触发单击或双击打开
        let dragView = QuickSearchResultDragNSView(frame: NSRect(x: 0, y: 0, width: 200, height: 44))
        dragView.item = fileResult
        var dragViewClicked = false
        var dragViewOpened = false
        dragView.onSingleClick = { _ in dragViewClicked = true }
        dragView.onOpen = { _ in dragViewOpened = true }
        if let strayUp = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: NSPoint(x: 20, y: 20),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 2,
            pressure: 0
        ) {
            dragView.mouseUp(with: strayUp)
        }
        precondition(!dragViewClicked && !dragViewOpened, "未配对 mouseDown 或拖拽结束后的 mouseUp 绝不得误触发单击或打开")

        let dragPasteboard = NSPasteboard.withUniqueName()
        defer { dragPasteboard.releaseGlobally() }

        for (drag, expectedURL, expectedDir) in [
            (fileDrag, fileA1, false),
            (dirDrag, workspaceB, true),
            (appDrag, appBundle, true),
        ] {
            guard let writer = drag.item as? NSURL else {
                preconditionFailure("拖放项底层必须为真实 NSURL，不得退化为普通路径文本")
            }
            dragPasteboard.clearContents()
            precondition(dragPasteboard.writeObjects([writer]), "NSURL 应可写入拖拽粘贴板")
            let types = dragPasteboard.types ?? []
            precondition(types.contains(.fileURL), "拖拽粘贴板必须包含 .fileURL 类型：\(types)")
            let readURLs = (dragPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
            precondition(readURLs.count == 1 && readURLs[0].isFileURL && readURLs[0].path == expectedURL.path,
                         "拖拽读回 URL 必须精确匹配原文件：\(readURLs)")
            precondition(readURLs[0].hasDirectoryPath == expectedDir,
                         "文件与目录类型必须正确：\(readURLs[0])")
            let components = drag.imageComponents ?? []
            precondition(components.contains(where: { $0.key == .icon && $0.contents is NSImage }),
                         "原生拖拽反馈应包含 .icon 图像组件")
            precondition(components.contains(where: { $0.key == .label && $0.contents is NSImage }),
                         "原生拖拽反馈应包含 .label 文件名称图像组件")
        }

        // 4. 强分层（置顶 > 应用 > 可见文件 > 隐藏内容）、中文应用名/缩写、.app 回车直启与置顶交互检查
        let tierRoot = FileManager.default.temporaryDirectory.appendingPathComponent("fr-tier-test-\(UUID().uuidString)", isDirectory: true)
        let tierApps = tierRoot.appendingPathComponent("Applications", isDirectory: true)
        let tierDocs = tierRoot.appendingPathComponent("Documents", isDirectory: true)
        let tierCodex = tierRoot.appendingPathComponent(".codex/cache/chrome", isDirectory: true)
        let tierChromeApp = tierApps.appendingPathComponent("Google Chrome.app", isDirectory: true)
        let tierWeChatApp = tierApps.appendingPathComponent("WeChat.app", isDirectory: true)
        let tierWeChatZh = tierWeChatApp.appendingPathComponent("Contents/Resources/zh-Hans.lproj", isDirectory: true)
        for dir in [tierDocs, tierCodex, tierChromeApp, tierWeChatZh] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let tierChromePy = tierDocs.appendingPathComponent("chrome.py")
        let tierWeeklyZh = tierDocs.appendingPathComponent("2026周报.docx")
        try Data("py".utf8).write(to: tierChromePy)
        try Data("weekly".utf8).write(to: tierWeeklyZh)
        try Data("\"CFBundleDisplayName\" = \"微信\";\n".utf8).write(to: tierWeChatZh.appendingPathComponent("InfoPlist.strings"))
        defer { try? FileManager.default.removeItem(at: tierRoot) }

        let tierConfig = SharedConfig(fileURL: tierRoot.appendingPathComponent("settings.plist"))
        tierConfig.fileSearchIndexEnabled = true
        tierConfig.fileSearchIncludeHiddenDirs = true
        let tierIndexService = FileSearchIndexService(
            config: tierConfig,
            snapshotURL: tierRoot.appendingPathComponent("tier-index.bin"),
            homePath: tierRoot.path,
            roots: [tierRoot.path],
            eventDebounceInterval: 0.05,
            eventStreamStarter: { _ in true }
        )
        tierIndexService.start()
        waitUntil(timeout: 5) {
            if case .ready = tierIndexService.state { return true }
            return false
        }
        tierIndexService.refreshStandardAppsSyncForTesting()
        defer { tierIndexService.prepareForTermination() }

        let tierCtrl = QuickSearchController(
            initialPath: "chrome",
            indexService: tierIndexService,
            config: tierConfig
        )
        defer { tierCtrl.close(restoreFocus: false) }
        var tierActions: [(String, Bool)] = []
        tierCtrl.actionInterceptorForTesting = { item, openDirectly in
            tierActions.append((item.path, openDirectly))
        }
        waitUntil(timeout: 5) { tierCtrl.searchItemsForTesting.first?.path == tierChromeApp.path }
        tierCtrl.submitCurrentLayerForTesting(isCommand: false)
        tierCtrl.submitCurrentLayerForTesting(isCommand: true)
        waitUntil(timeout: 5) { tierActions.count == 2 }
        precondition(tierActions[0].1 == true, ".app 回车应直接打开应用")
        precondition(tierActions[1].1 == false, ".app ⌘↩ 应在访达中显示")

        // 显式扩展名 chrome.py 不触发 App Tier 1，且回车保持访达显示
        tierActions.removeAll()
        tierCtrl.updateQueryForTesting("chrome.py", immediate: true)
        waitUntil(timeout: 5) { tierCtrl.searchItemsForTesting.first?.path == tierChromePy.path }
        tierCtrl.submitCurrentLayerForTesting(isCommand: false)
        tierCtrl.submitCurrentLayerForTesting(isCommand: true)
        waitUntil(timeout: 5) { tierActions.count == 2 }
        precondition(tierActions[0].1 == false && tierActions[1].1 == true, "普通文件主/副提交行为应保持不变")

        // 中文名与首字母缩写直达（含中文应用拼音与中文文档拼音）
        tierCtrl.updateQueryForTesting("微信", immediate: true)
        waitUntil(timeout: 5) {
            tierCtrl.searchItemsForTesting.first?.path == tierWeChatApp.path
                && tierCtrl.searchItemsForTesting.first?.localizedDisplayName == "微信"
        }
        tierCtrl.updateQueryForTesting("wx", immediate: true)
        waitUntil(timeout: 5) { tierCtrl.searchItemsForTesting.first?.path == tierWeChatApp.path }
        tierCtrl.updateQueryForTesting("weixin", immediate: true)
        waitUntil(timeout: 5) { tierCtrl.searchItemsForTesting.first?.path == tierWeChatApp.path }
        tierCtrl.updateQueryForTesting("zb", immediate: true)
        waitUntil(timeout: 5) { tierCtrl.searchItemsForTesting.first?.path == tierWeeklyZh.path }
        tierCtrl.updateQueryForTesting("zhoubao", immediate: true)
        waitUntil(timeout: 5) { tierCtrl.searchItemsForTesting.first?.path == tierWeeklyZh.path }
        tierCtrl.updateQueryForTesting("gc", immediate: true)
        waitUntil(timeout: 5) { tierCtrl.searchItemsForTesting.first?.path == tierChromeApp.path }

        // 置顶 chrome.py -> 搜 chrome 时跃升至 Tier 0（Google Chrome.app 之前）-> 空输入也置顶 -> 取消置顶后恢复
        tierCtrl.updateQueryForTesting("chrome.py", immediate: true)
        waitUntil(timeout: 5) { tierCtrl.searchItemsForTesting.first?.path == tierChromePy.path }
        tierCtrl.togglePinSelectedItemForTesting()
        waitUntil(timeout: 5) { tierConfig.isQuickSearchPinnedPath(tierChromePy.path) }
        precondition(tierCtrl.statusForTesting?.message.contains("已置顶") == true)

        tierCtrl.updateQueryForTesting("chrome", immediate: true)
        waitUntil(timeout: 5) {
            tierCtrl.searchItemsForTesting.count >= 2
                && tierCtrl.searchItemsForTesting[0].path == tierChromePy.path
                && tierCtrl.searchItemsForTesting[0].isPinned
                && tierCtrl.searchItemsForTesting[1].path == tierChromeApp.path
        }

        tierCtrl.updateQueryForTesting("", immediate: true)
        waitUntil(timeout: 5) { tierCtrl.searchItemsForTesting.first?.path == tierChromePy.path }

        tierCtrl.togglePinnedItemForTesting(tierCtrl.searchItemsForTesting[0])
        waitUntil(timeout: 5) { !tierConfig.isQuickSearchPinnedPath(tierChromePy.path) }
        precondition(tierCtrl.statusForTesting?.message.contains("已取消置顶") == true)

        tierCtrl.updateQueryForTesting("chrome", immediate: true)
        waitUntil(timeout: 5) { tierCtrl.searchItemsForTesting.first?.path == tierChromeApp.path }
        print("✓ 快速搜索强分层、中文应用名/缩写、.app 回车直启与手动置顶集成检查通过")

        // 5. 第三轮 P0 索引一致性与并发回归测试（全部基于确定性信号量与真实临时目录）
        try testRound3IndexConsistencyAndConcurrency()
        try testIndexQueueOrderingAndShutdown()

        print("✓ 快速搜索自定义范围/排除/外置卷、Quick Look 预览交互与原生文件拖放集成测试全部通过")
    }

    private static func testStandardAppRefresh() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("fr-app-refresh-\(UUID().uuidString)", isDirectory: true)
        let home = root.appendingPathComponent("Home", isDirectory: true)
        let apps = home.appendingPathComponent("Applications", isDirectory: true)
        let app = apps.appendingPathComponent("Example.app", isDirectory: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let config = SharedConfig(fileURL: root.appendingPathComponent("settings.plist"))
        config.fileSearchIndexEnabled = false
        config.fileSearchIndexConfig = FileSearchIndexConfiguration(
            customRoots: nil, excludeRules: [FileSearchExcludeRule(kind: .path, value: apps.path)!]
        )
        let service = FileSearchIndexService(
            config: config, snapshotURL: root.appendingPathComponent("index.bin"),
            homePath: home.path, roots: [home.path]
        )
        service.start()
        defer { service.prepareForTermination() }
        waitUntil(timeout: 5) { service.indexRevision > 0 }

        let initial = service.indexRevision
        try fm.createDirectory(at: app, withIntermediateDirectories: true)
        waitUntil(timeout: 5) { service.indexRevision > initial && service.standardApps.map(\.path) == [app.path] }
        precondition(service.state == .disabled && service.search(query: "Example").isEmpty)

        service.setEnabled(true)
        waitUntil(timeout: 5) {
            if case .ready = service.state { return true }
            return false
        }
        precondition(service.search(query: "Example").isEmpty, "应用目录仍应在普通索引范围之外")
        let beforeRemoval = service.indexRevision
        try fm.removeItem(at: app)
        waitUntil(timeout: 5) { service.indexRevision > beforeRemoval && service.standardApps.isEmpty }
        print("✓ 关闭文件索引或排除应用目录时，安装和移除应用仍更新快速搜索")
    }

    /// 独立复现并验证第三轮 4 个 P0 索引一致性与并发 Bug：
    /// - Bug 1：配置变更与防抖期间不丢失已排队与新到达的 FSEvents 事件，且新排除规则立即阻断旧事件、快照恢复一致；
    /// - Bug 2：父根递归更新（MustScanSubDirs）不吞掉独立子根（Library 白名单显式根 / 模拟跨盘嵌套根）事件；
    /// - Bug 3：后台探测阻塞期间连续关闭/开启/关闭（及开启/关闭/开启），过期启动任务绝不覆盖最终用户操作；
    /// - Bug 4：监听启动中途或 ready 发布前发生有效范围不变的配置变更时，不卡死在 loadingCache 且正确恢复监听与状态。
    static func testRound3IndexConsistencyAndConcurrency() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("fr-round3-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        // MARK: Bug 1 — 修改索引配置期间不丢失正常 FSEvents 事件（含已排队、防抖中、新增/删除/重命名、新排除阻断与快照恢复）
        do {
            let home = base.appendingPathComponent("Bug1Home", isDirectory: true)
            let workspace = home.appendingPathComponent("Library/Workspace", isDirectory: true)
            let ignoredDir = workspace.appendingPathComponent("ignored", isDirectory: true)
            let docsDir = home.appendingPathComponent("Docs", isDirectory: true)
            for d in [workspace, ignoredDir, docsDir] {
                try fm.createDirectory(at: d, withIntermediateDirectories: true)
            }
            let deleteTarget = workspace.appendingPathComponent("to-delete.txt")
            let renameOld = workspace.appendingPathComponent("rename-old.txt")
            let renameNew = workspace.appendingPathComponent("rename-new.txt")
            try Data("del".utf8).write(to: deleteTarget)
            try Data("ren".utf8).write(to: renameOld)

            let cfgURL = base.appendingPathComponent("bug1-config.plist")
            let snapURL = base.appendingPathComponent("bug1-snapshot.bin")
            let cfg = SharedConfig(fileURL: cfgURL)
            cfg.fileSearchIndexEnabled = true
            cfg.fileSearchIncludeHiddenDirs = false
            cfg.fileSearchIndexConfig = FileSearchIndexConfiguration(
                customRoots: [
                    FileSearchIndexRoot(path: home.path),
                    FileSearchIndexRoot(path: workspace.path),
                ],
                excludeRules: []
            )

            var streamStarts = 0
            let service = FileSearchIndexService(
                config: cfg,
                snapshotURL: snapURL,
                homePath: home.path,
                eventDebounceInterval: 0.04,
                fullRebuildDebounceInterval: 0.2,
                configDebounceInterval: 0.15,
                eventStreamStarter: { _ in
                    streamStarts += 1
                    return true
                }
            )
            service.start()
            waitUntil(timeout: 5) {
                if case .ready = service.state {
                    return !service.search(query: "to-delete").isEmpty && !service.search(query: "rename-old").isEmpty
                }
                return false
            }
            let baseEventId = service.currentLastEventId == UInt64(kFSEventStreamEventIdSinceNow) ? 1000 : service.currentLastEventId

            // 1. 创建 pending.txt 并注入 Workspace 普通事件（尚在防抖队列中），同时在 ignored 中创建文件并排队
            let pendingFile = workspace.appendingPathComponent("pending.txt")
            let ignoredQueuedFile = ignoredDir.appendingPathComponent("queued-ignored.txt")
            try Data("pending".utf8).write(to: pendingFile)
            try Data("skip".utf8).write(to: ignoredQueuedFile)
            service.enqueueFSEventsForTesting(
                paths: [workspace.path, ignoredDir.path],
                flags: [0, 0],
                ids: [FSEventStreamEventId(baseEventId + 1), FSEventStreamEventId(baseEventId + 2)]
            )

            // 2. 立即添加目录名排除规则 ignored（触发 configDebounceInterval = 0.15）
            let reconcileBefore = service.scopeReconcileCountForTesting
            service.addExcludeRule(FileSearchExcludeRule(kind: .directoryName, value: "ignored")!)

            // 3. 在配置防抖期间执行新增 during.txt、删除 to-delete.txt、重命名 rename-old -> rename-new
            let duringFile = workspace.appendingPathComponent("during.txt")
            try Data("during".utf8).write(to: duringFile)
            try fm.removeItem(at: deleteTarget)
            try fm.moveItem(at: renameOld, to: renameNew)
            service.enqueueFSEventsForTesting(
                paths: [workspace.path, ignoredDir.path],
                flags: [0, 0],
                ids: [FSEventStreamEventId(baseEventId + 3), FSEventStreamEventId(baseEventId + 4)]
            )

            // 4. 等待本次 scope reconcile 真正完成
            waitUntil(timeout: 5) { service.scopeReconcileCountForTesting > reconcileBefore }

            // 5. 对 Home 注入一个事件编号更大的普通目录事件并等待 lastEventId 推进
            let trailingId = baseEventId + 10
            service.enqueueFSEventsForTesting(
                paths: [docsDir.path],
                flags: [0],
                ids: [FSEventStreamEventId(trailingId)]
            )
            waitUntil(timeout: 5) { service.currentLastEventId >= trailingId }

            precondition(service.search(query: "pending.txt").map(\.path) == [pendingFile.path],
                         "Bug 1 回归：配置修改前已排队的 pending.txt 不得丢失")
            precondition(service.search(query: "during.txt").map(\.path) == [duringFile.path],
                         "Bug 1 回归：配置防抖期间到达的 during.txt 不得丢失")
            precondition(service.search(query: "to-delete.txt").isEmpty,
                         "Bug 1 回归：配置防抖期间删除的文件必须同步移除")
            precondition(service.search(query: "rename-old.txt").isEmpty
                         && service.search(query: "rename-new.txt").map(\.path) == [renameNew.path],
                         "Bug 1 回归：配置防抖期间的重命名结果必须一致")
            precondition(service.search(query: "queued-ignored.txt").isEmpty,
                         "Bug 1 回归：新增排除规则后，已排队旧事件绝不得把被排除目录内容加入索引")

            // 6. 退出并重启恢复快照，验证快照与内存结果、排除规则和事件编号完全一致
            service.prepareForTermination()
            let restarted = FileSearchIndexService(
                config: cfg,
                snapshotURL: snapURL,
                homePath: home.path,
                eventDebounceInterval: 0.04,
                eventStreamStarter: { _ in true }
            )
            restarted.start()
            waitUntil(timeout: 5) {
                if case .ready = restarted.state { return true }
                return false
            }
            precondition(restarted.fullRebuildCountForTesting == 0, "Bug 1 快照应可无损恢复而无需全量重建")
            precondition(restarted.search(query: "pending.txt").map(\.path) == [pendingFile.path])
            precondition(restarted.search(query: "during.txt").map(\.path) == [duringFile.path])
            precondition(restarted.search(query: "rename-new.txt").map(\.path) == [renameNew.path])
            precondition(restarted.search(query: "to-delete.txt").isEmpty)
            precondition(restarted.search(query: "queued-ignored.txt").isEmpty)
            precondition(restarted.currentLastEventId >= trailingId)
            restarted.prepareForTermination()
        }

        // MARK: Bug 2 — 父根递归更新（MustScanSubDirs）不吞掉独立子根事件（含 Library 白名单子根与模拟跨盘嵌套根）
        do {
            let home = base.appendingPathComponent("Bug2Home", isDirectory: true)
            let workspace = home.appendingPathComponent("Library/Workspace", isDirectory: true)
            let nestedExt = home.appendingPathComponent("MountPoint", isDirectory: true)
            let docs = home.appendingPathComponent("Docs", isDirectory: true)
            for d in [workspace, nestedExt, docs] {
                try fm.createDirectory(at: d, withIntermediateDirectories: true)
            }

            var st = stat()
            precondition(lstat(home.path, &st) == 0)
            let realDev = st.st_dev
            let simulatedExtDev = realDev &+ 9

            let cfgURL = base.appendingPathComponent("bug2-config.plist")
            let snapURL = base.appendingPathComponent("bug2-snapshot.bin")
            let cfg = SharedConfig(fileURL: cfgURL)
            cfg.fileSearchIndexEnabled = true
            cfg.fileSearchIncludeHiddenDirs = false
            cfg.fileSearchIndexConfig = FileSearchIndexConfiguration(
                customRoots: [
                    FileSearchIndexRoot(path: home.path),
                    FileSearchIndexRoot(path: workspace.path),
                    FileSearchIndexRoot(path: nestedExt.path),
                ],
                excludeRules: []
            )

            // 为 MountPoint 模拟不同设备号以形成跨盘嵌套根，Home 与 Workspace 保持同设备（因 Library 白名单而独立）
            let service = FileSearchIndexService(
                config: cfg,
                snapshotURL: snapURL,
                homePath: home.path,
                volumeProbe: { path in
                    if path == nestedExt.path {
                        return FileSearchVolumeProbe(access: .directory(device: simulatedExtDev), volumeUUID: nil, isRootVolume: false)
                    }
                    return FileSearchScopeResolver.systemProbe(at: path)
                },
                eventDebounceInterval: 0.02,
                eventStreamStarter: { _ in true }
            )
            service.start()
            waitUntil(timeout: 5) {
                if case .ready = service.state { return true }
                return false
            }

            // 2A. 同一批注入：(Home, MustScanSubDirs) + (Workspace, normal)
            let combinedFile = workspace.appendingPathComponent("combined.txt")
            let docsFile = docs.appendingPathComponent("same-root-dedup.txt")
            try Data("c".utf8).write(to: combinedFile)
            try Data("d".utf8).write(to: docsFile)
            let mustScan = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)
            let id1 = (service.currentLastEventId == UInt64(kFSEventStreamEventIdSinceNow) ? 2000 : service.currentLastEventId) + 10
            service.enqueueFSEventsForTesting(
                paths: [home.path, workspace.path, docs.path],
                flags: [mustScan, 0, 0],
                ids: [FSEventStreamEventId(id1), FSEventStreamEventId(id1 + 1), FSEventStreamEventId(id1 + 2)]
            )
            waitUntil(timeout: 5) { service.currentLastEventId >= id1 + 2 }
            precondition(service.search(query: "combined.txt").map(\.path) == [combinedFile.path],
                         "Bug 2 回归：父根递归更新不得吞掉独立子根 Workspace 的普通更新事件")
            precondition(service.search(query: "same-root-dedup.txt").map(\.path) == [docsFile.path],
                         "Bug 2 回归：同根内递归去重后文件应准确命中且仅出现一次")

            // 2B. 父根递归事件 + 独立子根递归事件，且事件顺序互换（子在前、父在后）
            let deepSub = workspace.appendingPathComponent("Deep", isDirectory: true)
            try fm.createDirectory(at: deepSub, withIntermediateDirectories: true)
            let deepFile = deepSub.appendingPathComponent("combined-recursive.txt")
            try Data("r".utf8).write(to: deepFile)
            let id2 = id1 + 20
            service.enqueueFSEventsForTesting(
                paths: [workspace.path, home.path],
                flags: [mustScan, mustScan],
                ids: [FSEventStreamEventId(id2), FSEventStreamEventId(id2 + 1)]
            )
            waitUntil(timeout: 5) { service.currentLastEventId >= id2 + 1 }
            precondition(service.search(query: "combined-recursive.txt").map(\.path) == [deepFile.path],
                         "Bug 2 回归：父子均为递归事件且顺序互换时，独立子根更新仍必须生效")

            // 2C. 模拟跨盘嵌套根（使用真实设备号供 scanDirectoryUpdate lstat 通过，同时验证父根递归不吞掉嵌套子根）
            let crossServiceCfgURL = base.appendingPathComponent("bug2-cross-config.plist")
            let crossSnapURL = base.appendingPathComponent("bug2-cross-snapshot.bin")
            let crossCfg = SharedConfig(fileURL: crossServiceCfgURL)
            crossCfg.fileSearchIndexEnabled = true
            crossCfg.fileSearchIncludeHiddenDirs = false
            crossCfg.fileSearchIndexConfig = FileSearchIndexConfiguration(
                customRoots: [
                    FileSearchIndexRoot(path: home.path),
                    FileSearchIndexRoot(path: nestedExt.path),
                ],
                excludeRules: []
            )
            let crossService = FileSearchIndexService(
                config: crossCfg,
                snapshotURL: crossSnapURL,
                homePath: home.path,
                volumeProbe: { path in
                    // 父根模拟不同设备，子根保留真实设备号，使两者不被折叠且子根磁盘增量更新真实生效
                    if path == home.path {
                        return FileSearchVolumeProbe(access: .directory(device: simulatedExtDev), volumeUUID: nil, isRootVolume: true)
                    }
                    return FileSearchScopeResolver.systemProbe(at: path)
                },
                eventDebounceInterval: 0.02,
                eventStreamStarter: { _ in true }
            )
            crossService.start()
            waitUntil(timeout: 5) {
                if case .ready = crossService.state { return true }
                return false
            }
            let crossFile = nestedExt.appendingPathComponent("cross-device-child.txt")
            try Data("x".utf8).write(to: crossFile)
            let id3 = (crossService.currentLastEventId == UInt64(kFSEventStreamEventIdSinceNow) ? 3000 : crossService.currentLastEventId) + 10
            crossService.enqueueFSEventsForTesting(
                paths: [home.path, nestedExt.path],
                flags: [mustScan, 0],
                ids: [FSEventStreamEventId(id3), FSEventStreamEventId(id3 + 1)]
            )
            waitUntil(timeout: 5) { crossService.currentLastEventId >= id3 + 1 }
            precondition(crossService.search(query: "cross-device-child.txt").map(\.path) == [crossFile.path],
                         "Bug 2 回归：父根递归更新不得吞掉跨盘嵌套子根的增量更新")

            crossService.prepareForTermination()
            service.prepareForTermination()
        }

        // MARK: Bug 3 — 后台探测阻塞期间连续关闭/开启/关闭（及开启/关闭/开启），过期启动绝不覆盖最终状态
        do {
            let rootDir = base.appendingPathComponent("Bug3Root", isDirectory: true)
            try fm.createDirectory(at: rootDir, withIntermediateDirectories: true)
            let needle = rootDir.appendingPathComponent("needle.txt")
            try Data("needle".utf8).write(to: needle)

            let cfgURL = base.appendingPathComponent("bug3-config.plist")
            let snapURL = base.appendingPathComponent("bug3-snapshot.bin")
            let cfg = SharedConfig(fileURL: cfgURL)
            cfg.fileSearchIndexEnabled = true
            cfg.fileSearchIncludeHiddenDirs = false
            cfg.fileSearchIndexConfig = FileSearchIndexConfiguration(
                customRoots: [FileSearchIndexRoot(path: rootDir.path)],
                excludeRules: []
            )

            let probeLock = NSLock()
            var blockNextProbe = false
            let enteredProbe = DispatchSemaphore(value: 0)
            let releaseProbe = DispatchSemaphore(value: 0)

            let service = FileSearchIndexService(
                config: cfg,
                snapshotURL: snapURL,
                homePath: base.path,
                volumeProbe: { path in
                    probeLock.lock()
                    let shouldBlock = blockNextProbe
                    if shouldBlock { blockNextProbe = false }
                    probeLock.unlock()
                    if shouldBlock {
                        enteredProbe.signal()
                        precondition(releaseProbe.wait(timeout: .now() + 5) == .success, "测试信号量不应超时")
                    }
                    return FileSearchScopeResolver.systemProbe(at: path)
                },
                eventDebounceInterval: 0.02,
                eventStreamStarter: { _ in true }
            )
            service.start()
            waitUntil(timeout: 5) {
                if case .ready = service.state {
                    return !service.search(query: "needle").isEmpty && fm.fileExists(atPath: snapURL.path)
                }
                return false
            }

            // 3A. 阻塞后台 refreshRootStatuses -> 连续调用 setEnabled(false) -> setEnabled(true) -> setEnabled(false)
            probeLock.lock()
            blockNextProbe = true
            probeLock.unlock()
            service.refreshRootStatuses()
            precondition(enteredProbe.wait(timeout: .now() + 5) == .success, "应确定性进入被阻塞的后台目录探测")

            service.setEnabled(false)
            service.setEnabled(true)
            service.setEnabled(false)
            releaseProbe.signal()

            waitUntil(timeout: 5) {
                service.state == .disabled
                    && !service.isEnabled
                    && service.indexedCount == 0
                    && service.search(query: "needle").isEmpty
                    && !fm.fileExists(atPath: snapURL.path)
            }
            // 等待一小段确认没有过期排队任务延迟复活索引，同时注入旧 FSEvents 不得产生结果
            service.enqueueFSEventsForTesting(paths: [rootDir.path], flags: [0], ids: [9999])
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            precondition(!service.isEnabled && service.state == .disabled, "Bug 3 回归：最终关闭态不得被过期开启任务复活")
            precondition(service.search(query: "needle").isEmpty, "Bug 3 回归：禁用态搜索必须为空")
            precondition(service.indexedCount == 0 && !service.hasActiveEventStreamForTesting, "Bug 3 回归：禁用态内存计数与监听必须清空")
            precondition(!fm.fileExists(atPath: snapURL.path), "Bug 3 回归：禁用态磁盘快照必须删除")

            // 3B. 禁用态下阻塞后台探测 -> 连续 setEnabled(true) -> setEnabled(false) -> setEnabled(true)
            probeLock.lock()
            blockNextProbe = true
            probeLock.unlock()
            service.refreshRootStatuses()
            precondition(enteredProbe.wait(timeout: .now() + 5) == .success, "应进入第二次阻塞探测")

            service.setEnabled(true)
            service.setEnabled(false)
            service.setEnabled(true)
            releaseProbe.signal()

            waitUntil(timeout: 5) {
                if case .ready = service.state {
                    return service.isEnabled
                        && service.indexedCount > 0
                        && service.hasActiveEventStreamForTesting
                        && service.search(query: "needle").map(\.path) == [needle.path]
                }
                return false
            }
            // 最终开启态验证实时增量更新能力
            let liveAdded = rootDir.appendingPathComponent("after-re-enable.txt")
            try Data("ok".utf8).write(to: liveAdded)
            let nextId = (service.currentLastEventId == UInt64(kFSEventStreamEventIdSinceNow) ? 4000 : service.currentLastEventId) + 5
            service.enqueueFSEventsForTesting(paths: [rootDir.path], flags: [0], ids: [FSEventStreamEventId(nextId)])
            waitUntil(timeout: 5) { service.search(query: "after-re-enable").map(\.path) == [liveAdded.path] }

            // 3C. 快照已落盘，重启并在 boot 探测/恢复阶段中途关闭 -> 必须干净停在 disabled 并删除快照
            service.prepareForTermination()
            precondition(fm.fileExists(atPath: snapURL.path))
            let bootBlockService = FileSearchIndexService(
                config: cfg,
                snapshotURL: snapURL,
                homePath: base.path,
                volumeProbe: { path in
                    probeLock.lock()
                    let shouldBlock = blockNextProbe
                    if shouldBlock { blockNextProbe = false }
                    probeLock.unlock()
                    if shouldBlock {
                        enteredProbe.signal()
                        precondition(releaseProbe.wait(timeout: .now() + 5) == .success)
                    }
                    return FileSearchScopeResolver.systemProbe(at: path)
                },
                eventStreamStarter: { _ in true }
            )
            probeLock.lock()
            blockNextProbe = true
            probeLock.unlock()
            bootBlockService.start()
            precondition(enteredProbe.wait(timeout: .now() + 5) == .success)
            bootBlockService.setEnabled(false)
            releaseProbe.signal()
            waitUntil(timeout: 5) {
                bootBlockService.state == .disabled
                    && !bootBlockService.isEnabled
                    && bootBlockService.search(query: "needle").isEmpty
                    && !fm.fileExists(atPath: snapURL.path)
            }
            bootBlockService.prepareForTermination()
        }

        // MARK: Bug 4 — 监听启动中途或失败后发生有效范围不变的配置变更，不卡死在 loadingCache 并独立恢复监听与状态
        do {
            let home = base.appendingPathComponent("Bug4Home", isDirectory: true)
            let coveredSub = home.appendingPathComponent("Sub", isDirectory: true)
            try fm.createDirectory(at: coveredSub, withIntermediateDirectories: true)
            let needle = home.appendingPathComponent("needle.txt")
            try Data("n".utf8).write(to: needle)

            let cfgURL = base.appendingPathComponent("bug4-config.plist")
            let snapURL = base.appendingPathComponent("bug4-snapshot.bin")
            let cfg = SharedConfig(fileURL: cfgURL)
            cfg.fileSearchIndexEnabled = true
            cfg.fileSearchIncludeHiddenDirs = false
            cfg.fileSearchIndexConfig = FileSearchIndexConfiguration(
                customRoots: [FileSearchIndexRoot(path: home.path)],
                excludeRules: []
            )

            let starterLock = NSLock()
            var starterCalls = 0
            var shouldBlockFirstStart = true
            var starterResult = true
            let enteredFirstStart = DispatchSemaphore(value: 0)
            let releaseFirstStart = DispatchSemaphore(value: 0)

            let service = FileSearchIndexService(
                config: cfg,
                snapshotURL: snapURL,
                homePath: home.path,
                eventDebounceInterval: 0.02,
                configDebounceInterval: 0.04,
                eventStreamStarter: { _ in
                    starterLock.lock()
                    starterCalls += 1
                    let block = shouldBlockFirstStart
                    if block { shouldBlockFirstStart = false }
                    let ok = starterResult
                    starterLock.unlock()
                    if block {
                        enteredFirstStart.signal()
                        precondition(releaseFirstStart.wait(timeout: .now() + 5) == .success, "监听阻塞信号量不应超时")
                    }
                    return ok
                }
            )
            service.start()
            precondition(enteredFirstStart.wait(timeout: .now() + 5) == .success, "应暂停在首次监听流启动中")
            // 此时索引已经提交但 ready 尚未发布；添加已被 Home 覆盖的子目录 Home/Sub（有效范围不变）
            precondition(!service.search(query: "needle.txt").isEmpty, "进入首次监听启动时索引应已提交")
            let reconcileBefore = service.scopeReconcileCountForTesting
            service.addIndexRoots([FileSearchIndexRoot(path: coveredSub.path)])
            releaseFirstStart.signal()

            waitUntil(timeout: 5) {
                if case .ready(let count, _) = service.state {
                    return service.scopeReconcileCountForTesting > reconcileBefore
                        && count > 0
                        && service.indexedCount == count
                        && service.hasActiveEventStreamForTesting
                }
                return false
            }
            let callsAfterRecover = { () -> Int in
                starterLock.lock(); defer { starterLock.unlock() }; return starterCalls
            }()
            precondition(callsAfterRecover >= 2, "Bug 4 回归：旧监听被取消后，新任务必须重新建立监听而不是停留在无监听状态")
            precondition(service.fullRebuildCountForTesting == 1, "Bug 4 回归：已有索引可复用，不得触发多余的全量重建")

            // 恢复后注入新文件事件，验证实时监听真实生效
            let afterRecoverFile = home.appendingPathComponent("after-bug4-recover.txt")
            try Data("ok".utf8).write(to: afterRecoverFile)
            let revBeforeBug4Event = service.indexRevision
            let eventId1 = (service.currentLastEventId == UInt64(kFSEventStreamEventIdSinceNow) ? 5000 : service.currentLastEventId) + 5
            service.enqueueFSEventsForTesting(paths: [home.path], flags: [0], ids: [FSEventStreamEventId(eventId1)])
            waitUntil(timeout: 5) {
                service.search(query: "after-bug4-recover").map(\.path) == [afterRecoverFile.path]
                    && service.indexRevision > revBeforeBug4Event
            }

            // 4B. 有效范围与监听均完全健康时，重复刷新不得重启监听或无意义递增 indexRevision
            let callsBeforeHealthyRefresh = { () -> Int in
                starterLock.lock(); defer { starterLock.unlock() }; return starterCalls
            }()
            let revBeforeHealthyRefresh = service.indexRevision
            let reconcileBeforeHealthyRefresh = service.scopeReconcileCountForTesting
            service.refreshRootStatuses()
            waitUntil(timeout: 5) { service.scopeReconcileCountForTesting > reconcileBeforeHealthyRefresh }
            let callsAfterHealthyRefresh = { () -> Int in
                starterLock.lock(); defer { starterLock.unlock() }; return starterCalls
            }()
            precondition(callsAfterHealthyRefresh == callsBeforeHealthyRefresh, "监听健康时重复刷新不得重建监听流")
            precondition(service.indexRevision == revBeforeHealthyRefresh, "监听健康时重复刷新不得无意义递增 indexRevision")

            // 4C. 监听启动失败 -> 显示 watchFailed（不能伪装为 ready），随后监听恢复可用 -> refreshRootStatuses 恢复为 ready
            service.prepareForTermination()
            starterLock.lock()
            starterResult = false
            starterLock.unlock()
            let watchFailService = FileSearchIndexService(
                config: cfg,
                snapshotURL: snapURL,
                homePath: home.path,
                eventDebounceInterval: 0.02,
                eventStreamStarter: { _ in
                    starterLock.lock()
                    defer { starterLock.unlock() }
                    return starterResult
                }
            )
            watchFailService.start()
            waitUntil(timeout: 5) { watchFailService.state.isWatchFailed }
            precondition(!watchFailService.hasActiveEventStreamForTesting, "监听失败时不得伪装为已监听")

            starterLock.lock()
            starterResult = true
            starterLock.unlock()
            watchFailService.refreshRootStatuses()
            waitUntil(timeout: 5) {
                if case .ready = watchFailService.state {
                    return watchFailService.hasActiveEventStreamForTesting
                }
                return false
            }
            let afterWatchRecover = home.appendingPathComponent("after-watch-recover.txt")
            try Data("ok".utf8).write(to: afterWatchRecover)
            let eventId2 = (watchFailService.currentLastEventId == UInt64(kFSEventStreamEventIdSinceNow) ? 6000 : watchFailService.currentLastEventId) + 5
            watchFailService.enqueueFSEventsForTesting(paths: [home.path], flags: [0], ids: [FSEventStreamEventId(eventId2)])
            waitUntil(timeout: 5) { watchFailService.search(query: "after-watch-recover").map(\.path) == [afterWatchRecover.path] }
            watchFailService.prepareForTermination()
        }

        print("✓ 第三轮 4 个 P0 索引一致性与并发回归测试全部通过")
    }

    private static func testIndexQueueOrderingAndShutdown() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("fr-index-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: base) }
        let home = base.appendingPathComponent("Home")
        let first = home.appendingPathComponent("First")
        let second = home.appendingPathComponent("Second")
        let other = base.appendingPathComponent("Other")
        let extra = base.appendingPathComponent("Extra")
        for dir in [first, second, other, extra] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let config = SharedConfig(fileURL: base.appendingPathComponent("settings.plist"))
        config.fileSearchIndexEnabled = false
        config.fileSearchIncludeHiddenDirs = false
        config.fileSearchIndexConfig = .init(customRoots: [home, other, extra].map { .init(path: $0.path) })
        let snapshot = base.appendingPathComponent("index.bin")
        let arm = DispatchSemaphore(value: 0)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let service = FileSearchIndexService(
            config: config, snapshotURL: snapshot, homePath: home.path,
            volumeProbe: { path in
                if arm.wait(timeout: .now()) == .success {
                    entered.signal()
                    precondition(release.wait(timeout: .now() + 5) == .success, "后台探测未获放行")
                }
                return FileSearchScopeResolver.systemProbe(at: path)
            },
            eventDebounceInterval: 0, fullRebuildDebounceInterval: 0.3,
            configDebounceInterval: 0, eventStreamStarter: { _ in true }
        )
        func pauseDuringProbe(_ action: () -> Void) {
            arm.signal()
            action()
            precondition(entered.wait(timeout: .now() + 5) == .success, "未进入后台探测")
        }
        service.start()
        waitUntil(timeout: 5) { service.scopeReconcileCountForTesting > 0 }

        // 启动任务尚未执行就被新配置取代，界面开关和后续刷新仍须生效。
        pauseDuringProbe { service.refreshRootStatuses() }
        service.setEnabled(true)
        service.addExcludeRule(FileSearchExcludeRule(kind: .directoryName, value: "ignored")!)
        release.signal()
        waitUntil(timeout: 5) {
            guard case .ready = service.state else { return false }
            return service.isEnabled && service.hasActiveEventStreamForTesting
        }

        // 第一批已触发立即处理，第二批随后到达。移除无关根导致切流时，两批都必须保留。
        let before = service.currentLastEventId
        let next = before == UInt64(kFSEventStreamEventIdSinceNow) ? 1000 : before + 1
        let reconciles = service.scopeReconcileCountForTesting
        pauseDuringProbe { service.removeIndexRoot(path: other.path) }
        for (i, dir) in [first, second].enumerated() {
            try Data().write(to: dir.appendingPathComponent("queued-\(i).txt"))
            service.enqueueFSEventsForTesting(paths: [dir.path], flags: [0], ids: [next + UInt64(i)])
        }
        precondition(service.currentLastEventId == before)
        release.signal()
        waitUntil(timeout: 5) { service.scopeReconcileCountForTesting > reconciles }
        precondition(service.currentLastEventId == next + 1 && service.search(query: "queued-").count == 2)
        let saved = FileSearchIndex.deserialize(
            data: try Data(contentsOf: snapshot), expectedRoots: [home.path, extra.path],
            home: home.path, customExcludedDirectoryNames: ["ignored"]
        )
        precondition(saved?.lastEventId == next + 1 && saved?.index.search(query: "queued-").count == 2)

        // 读失败不能确认这一批事件，切换监听流也不能取消已安排的补扫。
        let loop = home.appendingPathComponent("loop")
        try fm.createSymbolicLink(at: loop, withDestinationURL: loop)
        let rebuilds = service.fullRebuildCountForTesting
        try Data().write(to: home.appendingPathComponent("rescan.txt"))
        pauseDuringProbe { service.removeIndexRoot(path: extra.path) }
        service.enqueueFSEventsForTesting(paths: [loop.appendingPathComponent("child").path], flags: [0], ids: [next + 2])
        release.signal()
        waitUntil(timeout: 5) { service.hasPendingFullRebuild && !fm.fileExists(atPath: snapshot.path) }
        precondition(service.currentLastEventId == next + 1)
        waitUntil(timeout: 5) {
            service.fullRebuildCountForTesting > rebuilds && !service.hasPendingFullRebuild
                && service.hasActiveEventStreamForTesting && !service.search(query: "rescan").isEmpty
        }

        let moved = base.appendingPathComponent("Offline")
        try fm.moveItem(at: home, to: moved)
        service.refreshRootStatuses()
        waitUntil(timeout: 5) { service.rootStatuses[home.path] == .missing && service.search(query: "queued-").isEmpty }
        try fm.moveItem(at: moved, to: home)
        service.refreshRootStatuses()
        waitUntil(timeout: 5) { service.hasActiveEventStreamForTesting && service.search(query: "queued-").count == 2 }

        // 退出同步清理时，关闭任务仍在探测之后排队。
        precondition(fm.fileExists(atPath: snapshot.path))
        pauseDuringProbe { service.refreshRootStatuses() }
        service.setEnabled(false)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { release.signal() }
        service.prepareForTermination()
        precondition(!fm.fileExists(atPath: snapshot.path) && service.search(query: "queued-").isEmpty)
        precondition(!service.hasActiveEventStreamForTesting)
        print("✓ 索引启停、切换监听、扫描失败恢复与退出清理通过")
    }

    static func testFileDialogQuickSearchMode() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("finderright-dialog-qs-\(UUID().uuidString)", isDirectory: true)
        let docs = base.appendingPathComponent("Docs", isDirectory: true)
        let apps = base.appendingPathComponent("Applications", isDirectory: true)
        let file = docs.appendingPathComponent("budget-2026.pdf")
        let fakeApp = apps.appendingPathComponent("DemoNotes.app", isDirectory: true)
        try fm.createDirectory(at: docs, withIntermediateDirectories: true)
        try fm.createDirectory(at: fakeApp, withIntermediateDirectories: true)
        try Data("pdf".utf8).write(to: file)
        defer { try? fm.removeItem(at: base) }

        let config = SharedConfig(fileURL: base.appendingPathComponent("config.plist"))
        config.favoriteDirectories = [docs.path]
        let snapshot = base.appendingPathComponent("index.bin")
        let service = FileSearchIndexService(
            config: config,
            snapshotURL: snapshot,
            homePath: base.path,
            roots: [base.path],
            eventDebounceInterval: 0,
            fullRebuildDebounceInterval: 0,
            configDebounceInterval: 0,
            eventStreamStarter: { _ in true }
        )
        service.start()
        service.setEnabled(true)
        let deadline = Date(timeIntervalSinceNow: 5)
        while Date() < deadline {
            if case .ready = service.state, !service.search(query: "budget-2026").isEmpty { break }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        precondition(!service.search(query: "budget-2026").isEmpty, "索引应包含测试文档")

        // 1. 打开窗口模式：禁止固定、禁止动作层、过滤 .app；回车选中文件，⌘↩ 跳父目录。
        var pickedOpen: FileDialogNavigation.Target?
        var cancelledOpen = 0
        let openTarget = FileDialogQuickSearchTarget(
            kind: .open,
            appName: "Preview",
            select: { pickedOpen = $0 },
            cancel: { cancelledOpen += 1 }
        )
        let openController = QuickSearchController(
            dialogTarget: openTarget,
            indexService: service,
            config: config,
            homeCache: QuickSearchHomeCache(config: config, indexService: service)
        )
        precondition(openController.isDialogModeForTesting, "应处于文件对话框定位模式")
        openController.togglePin()
        precondition(!openController.isPinned, "对话框模式下禁止固定快速搜索窗口")
        openController.updateQueryForTesting(">zip", immediate: true)
        precondition(openController.currentLayerForTesting == QuickSearchLayer.search, "对话框模式下输入 > 不得切入动作层")
        openController.openActionsForCurrentSelection()
        precondition(openController.currentLayerForTesting == QuickSearchLayer.search, "对话框模式下 ⌘K 不得切入动作层")

        openController.updateQueryForTesting("DemoNotes", immediate: true)
        let appWait = Date(timeIntervalSinceNow: 2)
        while Date() < appWait && openController.searchQueryForTesting != "DemoNotes" {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
        precondition(openController.searchItemsForTesting.allSatisfy { !$0.isApplication }, "对话框模式下应过滤 .app 应用结果")

        openController.updateQueryForTesting("budget-2026", immediate: true)
        let fileWait = Date(timeIntervalSinceNow: 2)
        while Date() < fileWait && !openController.searchItemsForTesting.contains(where: { $0.path == file.path }) {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        precondition(openController.searchItemsForTesting.contains(where: { $0.path == file.path }), "对话框模式应能搜到测试文件")
        openController.selectSearchItemForTesting(file.path)
        openController.submitCurrentLayerForTesting(isCommand: false)
        precondition(pickedOpen == .file(file.standardizedFileURL), "打开窗口回车选文件应回调 .file，实际：\(String(describing: pickedOpen))")
        precondition(cancelledOpen == 0, "选中并跳转后不应再触发 cancel")

        // 2. 打开窗口按 ⌘↩ 仅跳转到所在父目录。
        var pickedParent: FileDialogNavigation.Target?
        let parentController = QuickSearchController(
            initialPath: "budget-2026",
            dialogTarget: FileDialogQuickSearchTarget(kind: .open, appName: "Preview", select: { pickedParent = $0 }, cancel: {}),
            indexService: service,
            config: config,
            homeCache: QuickSearchHomeCache(config: config, indexService: service)
        )
        let parentWait = Date(timeIntervalSinceNow: 2)
        while Date() < parentWait && !parentController.searchItemsForTesting.contains(where: { $0.path == file.path }) {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        parentController.selectSearchItemForTesting(file.path)
        parentController.submitCurrentLayerForTesting(isCommand: true)
        precondition(pickedParent == .directory(docs.standardizedFileURL), "打开窗口按 ⌘↩ 应仅跳转所在父目录")

        // 3. 保存窗口模式：选文件安全跳父目录；切回常规搜索后恢复动作层与固定能力。
        var pickedSave: FileDialogNavigation.Target?
        let saveController = QuickSearchController(
            initialPath: "budget-2026",
            dialogTarget: FileDialogQuickSearchTarget(kind: .save, appName: "TextEdit", select: { pickedSave = $0 }, cancel: {}),
            indexService: service,
            config: config,
            homeCache: QuickSearchHomeCache(config: config, indexService: service)
        )
        let saveWait = Date(timeIntervalSinceNow: 2)
        while Date() < saveWait && !saveController.searchItemsForTesting.contains(where: { $0.path == file.path }) {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        saveController.selectSearchItemForTesting(file.path)
        saveController.submitCurrentLayerForTesting(isCommand: false)
        precondition(pickedSave == .directory(docs.standardizedFileURL), "保存窗口选文件应安全跳到所在父目录")

        // 4. 切回常规搜索恢复受限能力，关闭未选时触发 cancel。
        var cancelledExit = 0
        let exitController = QuickSearchController(
            dialogTarget: FileDialogQuickSearchTarget(kind: .open, appName: "Preview", select: { _ in }, cancel: { cancelledExit += 1 }),
            indexService: service,
            config: config,
            homeCache: QuickSearchHomeCache(config: config, indexService: service)
        )
        exitController.exitDialogModeForTesting()
        precondition(!exitController.isDialogModeForTesting && cancelledExit == 1, "切回常规搜索应解除对话框绑定并回调 cancel")
        exitController.togglePin()
        precondition(exitController.isPinned, "切回常规搜索后应恢复固定能力")
        exitController.updateQueryForTesting(">", immediate: true)
        precondition(exitController.currentLayerForTesting == QuickSearchLayer.actions, "切回常规搜索后应恢复 > 动作层")
        exitController.close(restoreFocus: false)

        var cancelledClose = 0
        let closeController = QuickSearchController(
            dialogTarget: FileDialogQuickSearchTarget(kind: .open, appName: "Preview", select: { _ in }, cancel: { cancelledClose += 1 }),
            indexService: service,
            config: config,
            homeCache: QuickSearchHomeCache(config: config, indexService: service)
        )
        closeController.close(restoreFocus: false)
        precondition(cancelledClose == 1, "直接关闭对话框定位模式应触发 cancel")

        service.prepareForTermination()
        print("✓ 文件对话框联动快速搜索模式及功能限制通过")
    }

    static func canRegister(_ shortcut: ActionShortcut,
                            carbonModifiers: UInt32 = UInt32(cmdKey | controlKey | optionKey | shiftKey)) -> Bool {
        let chord = FinderShortcutInterceptor.chord(for: shortcut)!
        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(chord.keyCode), carbonModifiers,
                                        EventHotKeyID(signature: 0x54455354, id: 3), GetApplicationEventTarget(),
                                        OptionBits(kEventHotKeyExclusive), &reference)
        if let reference { UnregisterEventHotKey(reference) }
        return status == noErr
    }
}
