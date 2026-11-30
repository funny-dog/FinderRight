import AppKit

@main
struct TransientWindowChecks {
    static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        guard let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first else {
            preconditionFailure("找不到访达进程")
        }
        let current = NSRunningApplication.current
        precondition(finder.processIdentifier != current.processIdentifier)

        var frontmost: NSRunningApplication? = finder
        var previousApplicationIsRunning = true
        var alwaysShowDockIcon = true
        var visibleStandardWindows: Set<ObjectIdentifier> = []
        var visibleTransientWindows: Set<ObjectIdentifier> = []
        var scheduled: [() -> Void] = []
        var activations: [pid_t] = []
        var shownTransientWindows: [ObjectIdentifier] = []
        var accessoryReturns = 0
        var frontmostChecks = 0

        var environment = TransientWindowManager.Environment()
        environment.frontmostApplication = {
            frontmostChecks += 1
            return frontmost
        }
        environment.show = { shownTransientWindows.append(ObjectIdentifier($0)) }
        environment.isWindowVisible = {
            visibleStandardWindows.contains(ObjectIdentifier($0))
                || visibleTransientWindows.contains(ObjectIdentifier($0))
        }
        environment.hasVisibleStandardWindow = { closing in
            !visibleStandardWindows.subtracting(closing).isEmpty
        }
        environment.alwaysShowDockIcon = { alwaysShowDockIcon }
        environment.previousApplicationIsRunning = { _ in previousApplicationIsRunning }
        environment.activate = { activations.append($0.processIdentifier) }
        environment.returnToAccessory = { accessoryReturns += 1 }
        // 测试不进入真实 RunLoop，也不显示窗口，只在模拟 AppKit 完成关闭后执行回调。
        environment.schedule = { scheduled.append($0) }
        environment.afterReturnToAccessory = { scheduled.append($0) }
        let manager = TransientWindowManager(environment: environment)

        func makeWindow() -> NSWindow {
            NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
                     styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        }
        func present(
            _ window: NSWindow,
            openedFromExternalApplication: Bool = true,
            countsAsStandardWindow: Bool = true
        ) {
            manager.present(window, openedFromExternalApplication: openedFromExternalApplication)
            if countsAsStandardWindow {
                visibleStandardWindows.insert(ObjectIdentifier(window))
            } else {
                visibleTransientWindows.insert(ObjectIdentifier(window))
            }
            frontmost = current // 模拟产品的 NSApp.activate，测试本身不激活任何应用
        }
        func presentStandard(_ window: NSWindow) {
            manager.registerStandardWindow(window)
            visibleStandardWindows.insert(ObjectIdentifier(window))
            frontmost = current
        }
        func close(_ window: NSWindow) {
            manager.windowWillClose(window)
            visibleStandardWindows.remove(ObjectIdentifier(window))
            visibleTransientWindows.remove(ObjectIdentifier(window))
        }
        func drain() {
            while !scheduled.isEmpty { scheduled.removeFirst()() }
        }
        func reset() {
            activations.removeAll()
            shownTransientWindows.removeAll()
            accessoryReturns = 0
            frontmostChecks = 0
            frontmost = current
            previousApplicationIsRunning = true
            alwaysShowDockIcon = true
        }

        let queue = makeWindow()
        frontmost = finder
        present(queue)
        // 再次显示同一个窗口不能丢失最初的前台来源。
        manager.recordPresentation(of: queue)
        close(queue)
        drain()
        precondition(activations == [finder.processIdentifier], "常驻 Dock 时也应把焦点交还访达")
        precondition(accessoryReturns == 0, "用户要求常驻 Dock 时不能切回 accessory")
        print("✓ 剪切队列类窗口关闭后交还焦点，常驻 Dock 保持不变")

        reset()
        let backgroundSettings = makeWindow()
        frontmost = finder
        presentStandard(backgroundSettings)
        // 设置窗口保持打开，但用户已经切回访达，再从访达打开 FRTransientPanel（不激活宿主 App，前台仍是访达）。
        frontmost = finder
        present(queue)
        frontmost = finder
        close(queue)
        drain()
        precondition(activations == [finder.processIdentifier],
                     "后台仍有设置窗口且访达在前台时，外部唤起的工具面板关闭后应归还访达焦点")
        precondition(accessoryReturns == 0, "设置窗口仍可见时不能切回 accessory")
        close(backgroundSettings)
        drain()
        print("✓ 后台仍有设置窗口时，从访达唤起的工具面板关闭后归还访达焦点")

        reset()
        // 场景 A：先由外部面板建立 lastExternalApplication，再打开设置（前台为本应用），随后即使误以外部入口打开面板再关闭，也不得把访达拉到设置前面。
        frontmost = finder
        present(queue)
        close(queue)
        drain()
        activations.removeAll()
        frontmost = finder
        presentStandard(backgroundSettings)
        frontmost = current
        present(queue) // 此时 hasVisibleStandardWindow == true 且 frontmost == current
        alwaysShowDockIcon = false
        close(queue)
        drain()
        precondition(activations.isEmpty && accessoryReturns == 0,
                     "设置窗口在前台时关闭工具面板不得把外部应用拉回来盖住设置")
        close(backgroundSettings)
        drain()
        print("✓ 设置窗口在前台时打开并关闭工具面板，不拉回外部应用盖住设置")

        reset()
        // 场景 B：先从访达打开剪贴板，再打开设置窗口，随后关闭剪贴板，设置窗口应继续留在前台。
        frontmost = finder
        present(queue, countsAsStandardWindow: false)
        frontmost = finder
        presentStandard(backgroundSettings)
        alwaysShowDockIcon = false
        frontmost = current
        close(queue)
        drain()
        precondition(activations.isEmpty && accessoryReturns == 0,
                     "先开剪贴板再开设置后关闭剪贴板，设置窗口应继续留在前台")
        close(backgroundSettings)
        drain()
        print("✓ 先开剪贴板再开设置后关闭剪贴板，设置窗口保持前台不消失")

        reset()
        frontmost = finder
        present(queue)
        alwaysShowDockIcon = false
        close(queue)
        drain()
        precondition(activations == [finder.processIdentifier] && accessoryReturns == 1,
                     "最后一个窗口关闭后应恢复来源应用和 accessory")
        print("✓ 最后一个临时窗口关闭后恢复后台")

        reset()
        let settings = makeWindow()
        frontmost = finder
        presentStandard(settings)
        alwaysShowDockIcon = false
        frontmostChecks = 0
        close(settings)
        drain()
        precondition(activations.isEmpty && accessoryReturns == 1,
                     "单独关闭设置窗口只切回 accessory，不拉回旧应用")
        precondition(frontmostChecks == 0, "纯标准窗口单独关闭时不应无意义检查前台应用")
        print("✓ 单独关闭设置窗口不查前台且不拉回旧应用")

        reset()
        frontmost = finder
        presentStandard(settings)
        present(queue, openedFromExternalApplication: false) // 从已在前台的设置页内部打开
        alwaysShowDockIcon = false
        close(queue)
        drain()
        precondition(activations.isEmpty && accessoryReturns == 0,
                     "设置仍可见时不能交还焦点或隐藏窗口")
        close(settings)
        drain()
        precondition(activations.isEmpty && accessoryReturns == 1,
                     "设置页内部工具关闭后再关设置窗口，不再拉回打开设置前的旧访达")
        print("✓ 设置窗口保持打开时不受临时窗口关闭影响")

        reset()
        frontmost = finder
        present(queue)
        let otherApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first
        frontmost = otherApp // 用户已将前台切换到其他无关应用
        alwaysShowDockIcon = false
        close(queue)
        drain()
        precondition(activations.isEmpty, "用户已切换应用时不能抢回焦点")
        precondition(accessoryReturns == 1, "不抢焦点也应恢复后台 Dock 策略")
        print("✓ 用户已切换前台应用时不抢焦点")

        reset()
        frontmost = finder
        present(queue)
        // 模拟 FRTransientPanel：系统前台应用依然是访达，但 App 处于活跃交互状态
        frontmost = finder
        close(queue)
        drain()
        precondition(activations == [finder.processIdentifier], "FRTransientPanel 关闭后必须显式激活访达以恢复窗口焦点")
        print("✓ FRTransientPanel 关闭后重新激活来源应用")

        reset()
        frontmost = finder
        present(queue)
        previousApplicationIsRunning = false
        close(queue)
        drain()
        precondition(activations.isEmpty && accessoryReturns == 0,
                     "来源应用已退出时不能激活失效目标")
        print("✓ 来源应用已退出时安全跳过")

        reset()
        let second = makeWindow()
        frontmost = finder
        present(queue)
        present(second)
        close(queue)
        drain()
        precondition(activations.isEmpty && accessoryReturns == 0,
                     "关闭一个临时窗口不能影响另一个可见窗口")
        alwaysShowDockIcon = false
        close(second)
        drain()
        precondition(activations == [finder.processIdentifier] && accessoryReturns == 1,
                     "最后一个临时窗口应使用同一会话的来源")
        print("✓ 多个临时窗口按最后一个关闭窗口统一结算")

        reset()
        frontmost = finder
        present(queue)
        present(second)
        close(queue)
        close(second)
        drain()
        precondition(activations == [finder.processIdentifier], "连续关闭不能把焦点恢复两次")
        print("✓ 同一批窗口关闭只恢复一次前台来源")

        reset()
        frontmost = finder
        present(queue)
        close(queue)
        present(queue) // 旧关闭回调执行前已重新打开
        drain()
        precondition(activations.isEmpty && accessoryReturns == 0,
                     "关闭后马上重开的窗口不能被旧回调隐藏或切走焦点")
        close(queue)
        drain()
        precondition(activations == [finder.processIdentifier],
                     "重新打开后的关闭仍应恢复正确来源")
        print("✓ 旧关闭回调不影响重新打开的窗口")

        reset()
        frontmost = finder
        present(queue)
        close(queue)
        drain()
        activations.removeAll()
        // IPC 或系统可能先把 FinderRight 激活，显示窗口时 frontmost 已经是自己。
        frontmost = current
        present(queue)
        close(queue)
        drain()
        precondition(activations == [finder.processIdentifier],
                     "显示前已被激活时，也应恢复最近一次外部前台应用")
        print("✓ 提前激活不会丢失外部前台来源")

        reset()
        let unmanagedMenuWindow = makeWindow()
        alwaysShowDockIcon = false
        // 未受管窗口（如状态栏菜单 NSPopupMenuWindow）从未调用过 present 或 recordPresentation
        manager.windowWillClose(unmanagedMenuWindow)
        precondition(scheduled.isEmpty, "未受管窗口关闭时不应调度 processClosedWindows")
        drain()
        precondition(accessoryReturns == 0 && activations.isEmpty,
                     "未受管窗口（如状态栏菜单）关闭时不能误切回 accessory 或抢交焦点")
        print("✓ 未受管系统内部窗口（如菜单弹窗）关闭被安全忽略")

        // 1. 后台已有多个可见临时面板（不计入标准窗口），打开并关闭设置窗口时全部按顺序留在最前
        reset()
        let diskUsagePanel = makeWindow()
        let extraPanel = makeWindow()
        frontmost = finder
        present(diskUsagePanel, countsAsStandardWindow: false)
        present(extraPanel, countsAsStandardWindow: false)
        frontmost = finder
        presentStandard(settings)
        alwaysShowDockIcon = false
        frontmost = current
        shownTransientWindows.removeAll()
        close(settings)
        drain()
        precondition(activations.isEmpty, "仍有未关闭的临时面板时，关闭设置窗口不应激活来源应用将其盖住")
        precondition(accessoryReturns == 1, "关闭最后一个标准窗口时仍应切回 accessory")
        precondition(
            shownTransientWindows == [
                ObjectIdentifier(diskUsagePanel), ObjectIdentifier(extraPanel),
                ObjectIdentifier(diskUsagePanel), ObjectIdentifier(extraPanel)
            ],
            "切回 accessory 前后应把所有未关闭的临时面板按展示顺序留在最前")
        close(extraPanel)
        close(diskUsagePanel)
        drain()
        print("✓ 存在多个未关闭临时面板时关闭设置窗口，全部面板按顺序留在最前")

        // 2. 同场景但用户已主动切换到其他应用，不应把残留临时面板弹到其他应用前面
        reset()
        frontmost = finder
        present(diskUsagePanel, countsAsStandardWindow: false)
        frontmost = finder
        presentStandard(settings)
        alwaysShowDockIcon = false
        frontmost = otherApp
        shownTransientWindows.removeAll()
        close(settings)
        drain()
        precondition(activations.isEmpty, "用户已切到其他应用时不应激活来源应用")
        precondition(accessoryReturns == 1, "仍应切回 accessory")
        precondition(shownTransientWindows.isEmpty, "用户已切到其他应用时不应把临时面板弹到其他应用前面")
        close(diskUsagePanel)
        drain()
        print("✓ 用户已切走应用时关闭设置窗口，不把后台临时面板强行弹到最前")

        // 3. afterReturnToAccessory 触发前部分或全部临时面板已关闭，或设置窗口已重开
        reset()
        frontmost = finder
        present(diskUsagePanel, countsAsStandardWindow: false)
        present(extraPanel, countsAsStandardWindow: false)
        presentStandard(settings)
        alwaysShowDockIcon = false
        frontmost = current
        shownTransientWindows.removeAll()
        close(settings)
        precondition(scheduled.count == 1)
        scheduled.removeFirst()() // processClosedWindows
        precondition(shownTransientWindows == [ObjectIdentifier(diskUsagePanel), ObjectIdentifier(extraPanel)])
        precondition(scheduled.count == 1)
        close(extraPanel) // 在延迟回调触发前关掉其中一个
        scheduled.removeFirst()() // 触发 afterReturnToAccessory 回调
        precondition(
            shownTransientWindows == [
                ObjectIdentifier(diskUsagePanel), ObjectIdentifier(extraPanel),
                ObjectIdentifier(diskUsagePanel)
            ],
            "延迟回调前关闭了其中一个临时面板时，仅把仍可见的面板置前")
        close(diskUsagePanel)
        drain()

        reset()
        frontmost = finder
        present(diskUsagePanel, countsAsStandardWindow: false)
        presentStandard(settings)
        alwaysShowDockIcon = false
        frontmost = current
        shownTransientWindows.removeAll()
        close(settings)
        precondition(scheduled.count == 1)
        scheduled.removeFirst()() // processClosedWindows
        precondition(shownTransientWindows == [ObjectIdentifier(diskUsagePanel)])
        precondition(scheduled.count == 1)
        close(diskUsagePanel) // 全部关掉
        scheduled.removeFirst()()
        precondition(shownTransientWindows == [ObjectIdentifier(diskUsagePanel)],
                     "延迟回调前临时面板已全部关闭时不得再次 show")
        drain()

        reset()
        frontmost = finder
        present(diskUsagePanel, countsAsStandardWindow: false)
        presentStandard(settings)
        alwaysShowDockIcon = false
        frontmost = current
        shownTransientWindows.removeAll()
        close(settings)
        precondition(scheduled.count == 1)
        scheduled.removeFirst()() // processClosedWindows
        precondition(shownTransientWindows == [ObjectIdentifier(diskUsagePanel)])
        precondition(scheduled.count == 1)
        presentStandard(settings) // 在延迟回调触发前重开设置窗口
        scheduled.removeFirst()()
        precondition(shownTransientWindows == [ObjectIdentifier(diskUsagePanel)],
                     "延迟回调前设置窗口已重新打开时不得把临时面板盖回最前")
        close(settings)
        close(diskUsagePanel)
        drain()
        print("✓ 延迟补置前前移条件变化（部分关闭、全关、设置重开）时处理正确")

        // 4. 同时打开两个真实临时面板（都不计入标准窗口），关闭其中一个时保留另一个在最前；全关后恢复来源
        reset()
        let secondPanel = makeWindow()
        frontmost = finder
        present(diskUsagePanel, countsAsStandardWindow: false)
        present(secondPanel, countsAsStandardWindow: false)
        alwaysShowDockIcon = false
        shownTransientWindows.removeAll()
        close(secondPanel)
        drain()
        precondition(activations.isEmpty, "还有另一个可见临时面板时不应激活来源应用")
        precondition(shownTransientWindows == [ObjectIdentifier(diskUsagePanel), ObjectIdentifier(diskUsagePanel)],
                     "关闭一个临时面板后应把另一个临时面板保持在最前")
        close(diskUsagePanel)
        drain()
        precondition(activations == [finder.processIdentifier] && accessoryReturns == 2,
                     "关闭最后一个临时面板后应正常恢复来源应用")
        print("✓ 多临时面板场景按展示顺序保留在前并在全关后恢复来源")

        // 5. 纯决策兜底：有可见临时面板且无标准窗口时，不恢复来源应用且保留临时面板在最前
        let keepTransientDecision = WindowActivationPolicy.decision(
            currentApplicationPID: current.processIdentifier,
            previousApplicationPID: finder.processIdentifier,
            frontmostApplicationPID: current.processIdentifier,
            hasVisibleStandardWindow: false,
            hasVisibleTransientWindow: true,
            openedFromExternalApplication: false,
            previousApplicationIsRunning: true,
            alwaysShowDockIcon: false)
        precondition(keepTransientDecision.restoreApplicationPID == nil
                     && keepTransientDecision.shouldReturnToAccessory
                     && keepTransientDecision.shouldKeepTransientWindowsFront)
        print("✓ WindowActivationPolicy.decision 正确决策保留可见临时面板在最前")

        // 6. 置顶浮动面板（如置顶剪贴板）常驻可见时，不阻断其他工具窗口归还访达焦点，也不在关闭设置时抢焦
        reset()
        let pinnedClipboard = makeWindow()
        pinnedClipboard.level = .floating
        frontmost = finder
        present(pinnedClipboard, countsAsStandardWindow: false)
        frontmost = finder
        present(diskUsagePanel, countsAsStandardWindow: false)
        frontmost = finder
        alwaysShowDockIcon = false
        shownTransientWindows.removeAll()
        close(diskUsagePanel)
        drain()
        precondition(activations == [finder.processIdentifier],
                     "置顶剪贴板常驻可见时，关闭其他工具窗口仍应把焦点还给访达")
        precondition(shownTransientWindows.isEmpty, "不得把焦点抢给置顶剪贴板")

        activations.removeAll()
        accessoryReturns = 0
        frontmost = finder
        presentStandard(settings)
        alwaysShowDockIcon = false
        frontmost = current
        shownTransientWindows.removeAll()
        close(settings)
        drain()
        precondition(activations.isEmpty && accessoryReturns == 1,
                     "仅置顶剪贴板存在时关闭设置应切回 accessory 且不拉回旧应用")
        precondition(shownTransientWindows.isEmpty, "仅置顶剪贴板存在时不得强行将其置前抢焦")

        activations.removeAll()
        accessoryReturns = 0
        frontmost = finder
        present(diskUsagePanel, countsAsStandardWindow: false)
        frontmost = finder
        presentStandard(settings)
        alwaysShowDockIcon = false
        frontmost = current
        shownTransientWindows.removeAll()
        close(settings)
        drain()
        precondition(activations.isEmpty && accessoryReturns == 1,
                     "同时存在置顶剪贴板与普通工具窗口时关闭设置不应拉回来源应用")
        precondition(shownTransientWindows == [ObjectIdentifier(diskUsagePanel), ObjectIdentifier(diskUsagePanel)],
                     "仅应置前普通层级工具窗口，不把置顶剪贴板拉进焦序")
        close(diskUsagePanel)
        close(pinnedClipboard)
        drain()
        print("✓ 置顶浮动面板（如置顶剪贴板）不阻塞焦点归还也不抢占设置关闭焦序")

        // 纯决策兜底：没有可靠的前台应用信息时，即便 App 自报 active 也不能随便激活来源。
        let decision = WindowActivationPolicy.decision(
            currentApplicationPID: current.processIdentifier,
            previousApplicationPID: finder.processIdentifier,
            frontmostApplicationPID: nil,
            hasVisibleStandardWindow: false,
            openedFromExternalApplication: false,
            previousApplicationIsRunning: true,
            alwaysShowDockIcon: false)
        precondition(decision.restoreApplicationPID == nil && decision.shouldReturnToAccessory)
        print("✓ 前台状态不明时不恢复错误应用")

        // 验证 FRTransientPanel 属性：带 nonactivatingPanel、hidesOnDeactivate 为 false、isFloatingPanel 为 false
        let panel = FRTransientPanel(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            minSize: CGSize(width: 300, height: 200))
        precondition(panel.styleMask.contains(.nonactivatingPanel), "临时面板必须包含 nonactivatingPanel 样式以防激活整个应用")
        precondition(!panel.hidesOnDeactivate, "切换前台应用时临时面板不应自动隐藏")
        precondition(!panel.isFloatingPanel, "临时面板不应死死置顶所有应用")
        precondition(panel.minSize.width >= 300 && panel.minSize.height >= 200, "最小尺寸计算必须正确")
        print("✓ FRTransientPanel 样式与生命周期配置检查通过")

        // 7. FRTransientPanel 关闭进入延迟结算缓存期间应立即释放 frameAutosaveName，避免同拍重建冲突
        let autosaveKey = "testPanel-\(UUID().uuidString)"
        let fullAutosaveName = "FRTransientPanel.\(autosaveKey)"
        let defaultsFrameKey = "NSWindow Frame \(fullAutosaveName)"
        defer { UserDefaults.standard.removeObject(forKey: defaultsFrameKey) }

        let firstPanel = FRTransientPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 320),
            minSize: CGSize(width: 300, height: 200),
            autosaveKey: autosaveKey)
        precondition(firstPanel.frameAutosaveName == fullAutosaveName)
        firstPanel.setFrameOrigin(NSPoint(x: 180, y: 180))
        reset()
        frontmost = finder
        present(firstPanel, countsAsStandardWindow: false)
        close(firstPanel)
        precondition(firstPanel.frameAutosaveName.isEmpty,
                     "FRTransientPanel 关闭进入延迟结算时应立即释放 frameAutosaveName")

        let recreatedPanel = FRTransientPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 320),
            minSize: CGSize(width: 300, height: 200),
            autosaveKey: autosaveKey)
        precondition(recreatedPanel.frameAutosaveName == fullAutosaveName,
                     "同拍重建同名面板应能立即重新占用 frameAutosaveName")
        present(recreatedPanel, countsAsStandardWindow: false)
        close(recreatedPanel)
        drain()
        precondition(recreatedPanel.frameAutosaveName.isEmpty)
        print("✓ FRTransientPanel 关闭立即释放保存名，同拍重建不丢失位置记忆")

        precondition(visibleStandardWindows.isEmpty && visibleTransientWindows.isEmpty && scheduled.isEmpty)
        print("PASS: 临时窗口激活与关闭时序检查通过")
    }
}
