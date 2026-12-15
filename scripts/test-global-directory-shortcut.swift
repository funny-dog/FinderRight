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
        let delegate = AppDelegate()
        weak var releasedController: QuickSearchController?
        autoreleasepool {
            delegate.openGoToDirectory(initialPath: "/")
            precondition(application.modalCalls == 0 && NSApp.modalWindow == nil, "快速搜索不能进入后台模态循环")
            guard let controller = delegate.quickSearchController else { preconditionFailure("非模态搜索面板应保持可用") }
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
        }
        precondition(releasedController == nil, "关闭后不能因闭包引用而泄漏")
        autoreleasepool {
            delegate.openGoToDirectory()
            guard let reopened = delegate.quickSearchController else { preconditionFailure("再次唤起应创建搜索面板") }
            releasedController = reopened
            precondition(!reopened.isPinned, "关闭后再次打开应恢复为非固定状态")
            reopened.windowWillClose(Notification(name: NSWindow.willCloseNotification))
            precondition(delegate.quickSearchController == nil, "再次取消后应清除搜索面板状态")
        }
        precondition(releasedController == nil, "再次关闭后不能因闭包引用而泄漏")
        precondition(application.attentionRequests == 0, "显示快速搜索面板不应请求 Dock 提醒")
        print("✓ 快速搜索面板：非模态、重复唤起、取消清理与释放检查通过")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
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
        precondition(!controller.isEnabled && controller.errorMessage != nil, "未设置组合时不能开启")
        config.setShortcut(first, forActionId: action)
        controller.setEnabled(true)
        precondition(controller.isEnabled && controller.errorMessage == nil, "注册失败：\(controller.errorMessage ?? "")")
        precondition(!canRegister(first), "应已独占注册全局热键")
        controller.refresh()
        precondition(controller.isEnabled, "重复刷新不应与自己冲突")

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
        precondition(!controller.isEnabled && !config.globalOpenPathShortcut && controller.errorMessage != nil,
                     "已被注册时保持关闭并给出错误")
        UnregisterEventHotKey(occupied!)

        config.setShortcut(ActionShortcut(key: " ", modifiers: Int(NSEvent.ModifierFlags.command.rawValue)), forActionId: action)
        controller.setEnabled(true)
        precondition(!controller.isEnabled && controller.errorMessage != nil, "系统组合不能全局注册")
        config.setShortcut(first, forActionId: action)
        controller.setEnabled(true)
        config.setShortcut(nil, forActionId: action)
        controller.refresh()
        precondition(!controller.isEnabled && canRegister(first), "清除组合时关闭全局入口")
        print("✓ 全局打开路径：默认关闭、事件派发、重复刷新、录制暂停、改键、关闭、冲突和清除检查通过")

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
        try testQuickSearchContextualActions(root: directory)
    }

    private static func waitUntil(timeout: TimeInterval, condition: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        precondition(condition(), "异步状态未在超时时间内完成")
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
