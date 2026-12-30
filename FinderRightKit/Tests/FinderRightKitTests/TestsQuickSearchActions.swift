import Foundation
import FinderRightKit

enum QuickSearchActionTests {
    private static func snapshot(enabled: [String]? = nil, favorites: [QuickSearchActionSnapshot.Favorite] = [],
                                 cut: Int = 0, undo: String? = nil) -> QuickSearchActionSnapshot {
        let all = Set(MenuFeatureCatalog.all.map(\.id))
        let templates = NewFileTemplateCatalog.builtInItems.filter { ["txt", "md", "docx"].contains($0.id) }
        return QuickSearchActionSnapshot(enabledFeatureIds: enabled.map(Set.init) ?? all, templates: templates,
                                         favorites: favorites, cutQueueCount: cut, undoTitle: undo)
    }

    private static func ids(_ actions: [QuickSearchAvailableAction]) -> [String] { actions.map(\.id) }

    private static func file(_ dir: URL, _ name: String, _ text: String = "hi") throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    static func run() {
        runTest("快速搜索动作：仅输入开头的 > 切模式，去掉前缀与两侧空白") {
            try assertEqual(QuickSearchActionQuery.filterText(from: ">"), "")
            try assertEqual(QuickSearchActionQuery.filterText(from: ">  zip  "), "zip")
            try assertEqual(QuickSearchActionQuery.filterText(from: ">终端"), "终端")
            try assertNil(QuickSearchActionQuery.filterText(from: "a>b"), "中间的 > 不切模式")
            try assertNil(QuickSearchActionQuery.filterText(from: " >zip"), "前导空白不算开头")
            try assertNil(QuickSearchActionQuery.filterText(from: "~/a>b"))
        }

        runTest("快速搜索动作：访达三选中文件——压缩只出现一次且带完整有序路径") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let urls = try ["b.txt", "a.txt", "c.txt"].map { try file(dir, $0) }
            let context = QuickSearchActionContext.selection(urls)
            let actions = QuickSearchActionCatalog.available(context: context, snapshot: snapshot())
            let zip = QuickSearchActionCatalog.filter(actions, text: "zip")
            try assertEqual(ids(zip), [QuickSearchActionID.compressZip])
            guard case .success(let plan) = QuickSearchActionCatalog.plan(
                actionId: QuickSearchActionID.compressZip, optionId: nil, context: context, snapshot: snapshot(), terminalBundleId: "t")
            else { throw TestFailure(message: "计划失败") }
            try assertEqual(plan.requests.count, 1)
            try assertEqual(plan.requests[0].action, "compressZip")
            try assertEqual(plan.requests[0].payload["items"], .stringArray(urls.map { $0.standardizedFileURL.path }))
            try assertEqual(context.summary, .multiple(count: 3, names: "b.txt、a.txt、c.txt"))
        }

        runTest("快速搜索动作：中英文别名都能命中，精确优先于前缀与包含，同分保持配置顺序") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let context = QuickSearchActionContext.directory(dir)
            let actions = QuickSearchActionCatalog.available(context: context, snapshot: snapshot())
            try assertEqual(ids(QuickSearchActionCatalog.filter(actions, text: "终端")).first, QuickSearchActionID.openTerminal)
            try assertEqual(ids(QuickSearchActionCatalog.filter(actions, text: "TERMINAL")).first, QuickSearchActionID.openTerminal)
            try assertEqual(ids(QuickSearchActionCatalog.filter(actions, text: "shell")).first, QuickSearchActionID.openTerminal)
            try assertTrue(ids(QuickSearchActionCatalog.filter(actions, text: "git")).contains(QuickSearchActionID.gitStatus))
            try assertEqual(ids(QuickSearchActionCatalog.filter(actions, text: "open terminal")), [QuickSearchActionID.openTerminal], "多词都要命中")
            try assertEqual(ids(QuickSearchActionCatalog.filter(actions, text: "")), ids(actions), "空筛选列出全部")
            try assertEqual(ids(QuickSearchActionCatalog.filter(actions, text: "不存在的词")), [])
            // 精确 > 前缀 > 包含；同分稳定
            let ranked = QuickSearchActionQuery.rank(["xxcopy", "copyx", "copy", "copyy"], filter: "copy") { [$0] }
            try assertEqual(ranked, ["copy", "copyx", "copyy", "xxcopy"])
        }

        runTest("快速搜索动作：功能关闭后别名也无法触发，开发者总开关关闭时 Git 与哈希不出现") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let url = try file(dir, "a.txt")
            let off = snapshot(enabled: [MenuFeatureCatalog.newFile])
            let context = QuickSearchActionContext.selection([url])
            let actions = QuickSearchActionCatalog.available(context: context, snapshot: off)
            try assertEqual(ids(QuickSearchActionCatalog.filter(actions, text: "终端")), [])
            try assertEqual(ids(QuickSearchActionCatalog.filter(actions, text: "zip")), [])
            let plan = QuickSearchActionCatalog.plan(actionId: QuickSearchActionID.openTerminal, optionId: nil,
                                                      context: context, snapshot: off, terminalBundleId: "t")
            try assertTrue(plan == .failure(.unavailable), "执行前复核：关闭的功能不可执行")
            let config = SharedConfig.shared
            let before = config.developerToolsEnabled
            defer { config.developerToolsEnabled = before }
            config.developerToolsEnabled = false
            try assertTrue(!config.isActionEnabled(MenuFeatureCatalog.gitStatus))
        }

        runTest("快速搜索动作：无目标与访达容器不同——容器只能新建与开终端，不能压缩移动") {
            let none = QuickSearchActionCatalog.available(context: .none, snapshot: snapshot(cut: 2, undo: "撤销移动"))
            try assertEqual(Set(ids(none)), [QuickSearchActionID.toggleHidden, QuickSearchActionID.undo, QuickSearchActionID.cutQueue])
            try assertEqual(QuickSearchActionContext.none.summary, .none)
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let container = QuickSearchActionContext.directory(dir)
            let actions = ids(QuickSearchActionCatalog.available(context: container, snapshot: snapshot(favorites: [
                .init(path: dir.path, name: "d", isAvailable: true)])))
            try assertTrue(actions.contains(QuickSearchActionID.newFile) && actions.contains(QuickSearchActionID.openTerminal))
            for forbidden in [QuickSearchActionID.compressZip, QuickSearchActionID.moveTo, QuickSearchActionID.copyTo, QuickSearchActionID.decompress] {
                try assertTrue(!actions.contains(forbidden), "容器不能当作已选项目：\(forbidden)")
            }
            try assertTrue(QuickSearchActionContext.resolving.isResolving)
            try assertEqual(ids(QuickSearchActionCatalog.available(context: .resolving, snapshot: snapshot())), [], "解析中不提交文件动作")
        }

        runTest("快速搜索动作：单个文件夹既是操作对象也是新建容器；多选跨目录没有工作目录") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let folder = root.appendingPathComponent("F", isDirectory: true)
            let other = root.appendingPathComponent("G", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            let single = QuickSearchActionContext.selection([folder], source: .result)
            try assertEqual(single.workingDirectory?.path, folder.standardizedFileURL.path)
            let a = try file(folder, "a.txt"), b = try file(other, "b.txt")
            let cross = QuickSearchActionContext.selection([a, b])
            try assertNil(cross.workingDirectory, "跨目录不擅自取第一项的父目录")
            let crossIds = ids(QuickSearchActionCatalog.available(context: cross, snapshot: snapshot()))
            try assertTrue(!crossIds.contains(QuickSearchActionID.openTerminal) && !crossIds.contains(QuickSearchActionID.newFile))
            let same = QuickSearchActionContext.selection([a, try file(folder, "c.txt")])
            try assertEqual(same.workingDirectory?.path, folder.standardizedFileURL.path)
        }

        runTest("快速搜索动作：文本、图片、压缩包、混选与包/符号链接的适用性") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let text = try file(dir, "a.txt")
            let png = try file(dir, "p.png", "x")
            let zip = try file(dir, "z.zip", "x")
            let all = snapshot()
            func available(_ urls: [URL]) -> Set<String> {
                Set(ids(QuickSearchActionCatalog.available(context: .selection(urls), snapshot: all)))
            }
            try assertTrue(available([text]).contains(QuickSearchActionID.copyFileContent))
            try assertTrue(!available([png]).contains(QuickSearchActionID.copyFileContent))
            try assertTrue(!available([zip]).contains(QuickSearchActionID.copyFileContent))
            try assertTrue(!available([text, png]).contains(QuickSearchActionID.copyFileContent), "多选不复制内容")
            try assertTrue(available([png]).isSuperset(of: [QuickSearchActionID.convertImage, QuickSearchActionID.scaleImage]))
            try assertTrue(!available([png, text]).contains(QuickSearchActionID.convertImage), "混选非图片不放行")
            try assertTrue(available([zip]).contains(QuickSearchActionID.decompress))
            try assertTrue(!available([zip, text]).contains(QuickSearchActionID.decompress), "混选不静默只解压一部分")
            let package = dir.appendingPathComponent("My.app", isDirectory: true)
            try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
            let link = dir.appendingPathComponent("link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dir)
            let packageItem = QuickSearchTargetItem.resolve(package, textMaxBytes: 1024)
            try assertEqual(packageItem.kind, .package)
            let linkContext = QuickSearchActionContext.selection([link])
            try assertEqual(linkContext.items.first?.kind, .file, "目录符号链接不是文件夹")
            try assertEqual(linkContext.workingDirectory?.path, dir.standardizedFileURL.path, "符号链接取其所在目录而非目标")
            let imageFormats = QuickSearchActionCatalog.available(context: .selection([png]), snapshot: all)
                .first { $0.id == QuickSearchActionID.convertImage }?.options.map(\.id) ?? []
            try assertEqual(imageFormats, ["format.jpeg", "format.heic"], "png 源不再列出 png")
        }

        runTest("快速搜索动作：二级选项——模板、常用目录、哈希、缩放；空选项隐藏父动作") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let dest = dir.appendingPathComponent("Dest", isDirectory: true)
            try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            let source = try file(dir, "s.txt")
            let favorites: [QuickSearchActionSnapshot.Favorite] = [
                .init(path: dest.path, name: "Dest", isAvailable: true),
                .init(path: dir.path, name: "Here", isAvailable: true),
                .init(path: "/nonexistent-favorite", name: "Gone", isAvailable: false),
            ]
            let snap = snapshot(favorites: favorites)
            let context = QuickSearchActionContext.selection([source])
            let move = QuickSearchActionCatalog.available(context: context, snapshot: snap).first { $0.id == QuickSearchActionID.moveTo }
            try assertEqual(move?.options.map(\.isEnabled), [true, false, false, true], "已在目录与不可用目录被禁用，选择其他文件夹始终可用")
            let copy = QuickSearchActionCatalog.available(context: context, snapshot: snap).first { $0.id == QuickSearchActionID.copyTo }
            try assertEqual(copy?.options.map(\.isEnabled), [true, true, false, true])
            try assertTrue(move?.options[0].id == "favorite.\(QuickSearchActionCatalog.stableHash(dest.path))")
            try assertEqual(move?.options[0].subtitle, dest.path)
            try assertEqual(move?.options.last?.id, "favorite.chooseOther")
            let noFavorites = QuickSearchActionCatalog.available(context: context, snapshot: snapshot())
            let moveNoFav = noFavorites.first { $0.id == QuickSearchActionID.moveTo }
            try assertEqual(moveNoFav?.options.map(\.id), ["favorite.chooseOther"], "没有常用目录仍提供选择其他文件夹")
            guard case .success(let chooseOtherPlan) = QuickSearchActionCatalog.plan(
                actionId: QuickSearchActionID.copyTo, optionId: "favorite.chooseOther",
                context: context, snapshot: snapshot(), terminalBundleId: "t")
            else { throw TestFailure(message: "选择其他文件夹计划失败") }
            try assertEqual(chooseOtherPlan.requests[0].action, "chooseTransferDestination")
            try assertEqual(chooseOtherPlan.requests[0].payload["mode"], .string("copy"))
            try assertEqual(chooseOtherPlan.requests[0].payload["items"], .stringArray([source.standardizedFileURL.path]))
            let move2 = QuickSearchActionCatalog.plan(actionId: QuickSearchActionID.moveTo, optionId: "favorite.\(QuickSearchActionCatalog.stableHash(dest.path))",
                                                      context: context, snapshot: snap, terminalBundleId: "t")
            guard case .success(let plan) = move2 else { throw TestFailure(message: "移动计划失败") }
            try assertEqual(plan.requests[0].action, "transferItems")
            try assertEqual(plan.requests[0].payload["mode"], .string("move"))
            try assertEqual(plan.requests[0].payload["destination"], .string(dest.path))
            try assertEqual(plan.requests[0].payload["items"], .stringArray([source.standardizedFileURL.path]))
            // 禁用 / 缺失 / 缺选项
            let disabled = QuickSearchActionCatalog.plan(actionId: QuickSearchActionID.moveTo, optionId: "favorite.\(QuickSearchActionCatalog.stableHash(dir.path))",
                                                         context: context, snapshot: snap, terminalBundleId: "t")
            try assertTrue(disabled == .failure(.optionUnavailable))
            try assertTrue(QuickSearchActionCatalog.plan(actionId: QuickSearchActionID.moveTo, optionId: nil, context: context,
                                                          snapshot: snap, terminalBundleId: "t") == .failure(.optionRequired))
            // 新建文件模板
            let folderContext = QuickSearchActionContext.directory(dir)
            let templates = QuickSearchActionCatalog.available(context: folderContext, snapshot: snap).first { $0.id == QuickSearchActionID.newFile }
            try assertEqual(templates?.options.map(\.id), ["template.txt", "template.md", "template.docx"])
            guard case .success(let create) = QuickSearchActionCatalog.plan(
                actionId: QuickSearchActionID.newFile, optionId: "template.md", context: folderContext, snapshot: snap, terminalBundleId: "t")
            else { throw TestFailure(message: "新建计划失败") }
            try assertEqual(create.requests[0].action, "createFile")
            try assertEqual(create.requests[0].payload["ext"], .string("md"))
            try assertEqual(create.requests[0].payload["directory"], .string(dir.standardizedFileURL.path))
            guard case .success(let office) = QuickSearchActionCatalog.plan(
                actionId: QuickSearchActionID.newFile, optionId: "template.docx", context: folderContext, snapshot: snap, terminalBundleId: "t")
            else { throw TestFailure(message: "Office 新建计划失败") }
            try assertEqual(office.requests[0].payload["template"], .string("docx"))
            // 重排后同一个 ID 仍指向同一模板
            var reordered = snap
            reordered.templates.reverse()
            guard case .success(let again) = QuickSearchActionCatalog.plan(
                actionId: QuickSearchActionID.newFile, optionId: "template.md", context: folderContext, snapshot: reordered, terminalBundleId: "t")
            else { throw TestFailure(message: "重排后计划失败") }
            try assertEqual(again.requests[0].payload["ext"], .string("md"))
            // 模板被隐藏后失效
            var hidden = snap
            hidden.templates.removeAll { $0.id == "md" }
            try assertTrue(QuickSearchActionCatalog.plan(actionId: QuickSearchActionID.newFile, optionId: "template.md",
                                                          context: folderContext, snapshot: hidden, terminalBundleId: "t") == .failure(.optionUnavailable))
            // 哈希与缩放
            guard case .success(let hash) = QuickSearchActionCatalog.plan(
                actionId: QuickSearchActionID.copyFileHash, optionId: "hash.sha256", context: context, snapshot: snap, terminalBundleId: "t")
            else { throw TestFailure(message: "哈希计划失败") }
            try assertEqual(hash.requests[0].payload["algorithm"], .string("sha256"))
        }

        runTest("快速搜索动作：终端、Git、撤销、隐藏文件与剪切队列的请求") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let snap = snapshot(cut: 3, undo: "撤销复制")
            let context = QuickSearchActionContext.directory(dir)
            func request(_ id: String) -> (String, [String: AnyJSONValue])? {
                guard case .success(let plan) = QuickSearchActionCatalog.plan(
                    actionId: id, optionId: nil, context: context, snapshot: snap, terminalBundleId: "com.test.term") else { return nil }
                return (plan.requests[0].action, plan.requests[0].payload)
            }
            let terminal = request(QuickSearchActionID.openTerminal)
            try assertEqual(terminal?.0, "openTerminal")
            try assertEqual(terminal?.1["bundleId"], .string("com.test.term"))
            try assertEqual(terminal?.1["directory"], .string(dir.standardizedFileURL.path))
            try assertEqual(request(QuickSearchActionID.gitStatus)?.0, "gitStatus")
            try assertEqual(request(QuickSearchActionID.undo)?.0, "undoLast")
            try assertEqual(request(QuickSearchActionID.toggleHidden)?.0, "toggleHiddenFiles")
            try assertEqual(request(QuickSearchActionID.cutQueue)?.0, "showCutQueueDetail")
            // 撤销无记录、队列为空时隐藏
            let empty = ids(QuickSearchActionCatalog.available(context: .none, snapshot: snapshot()))
            try assertTrue(!empty.contains(QuickSearchActionID.undo) && !empty.contains(QuickSearchActionID.cutQueue))
        }

        runTest("快速搜索动作：目标消失后执行前复核失败，不会落到相邻项") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let url = try file(dir, "gone.txt")
            let context = QuickSearchActionContext.selection([url])
            try FileManager.default.removeItem(at: url)
            let refreshed = context.refreshed()
            try assertEqual(refreshed.items.first?.kind, .missing)
            try assertTrue(QuickSearchActionCatalog.plan(actionId: QuickSearchActionID.compressZip, optionId: nil, context: refreshed,
                                                          snapshot: snapshot(), terminalBundleId: "t") == .failure(.unavailable))
            try assertEqual(QuickSearchActionContext.selection([URL(string: "https://example.com/a")!]), .none, "非文件 URL 被拒绝")
            let flood = (0...QuickSearchActionContext.maxItems).map { URL(fileURLWithPath: "/tmp/f\($0)") }
            try assertEqual(QuickSearchActionContext.selection(flood), .none, "数量超限整体拒绝")
            let dup = QuickSearchActionContext.selection([dir, dir])
            try assertEqual(dup.items.count, 1, "重复项去重")
        }

        runTest("快速搜索动作：AXDocument 目录解析（编码、空格、中文、无效值）") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let folder = root.appendingPathComponent("测试 目录", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let document = folder.absoluteString
            try assertTrue(document.contains("%"), "夹具应含百分号编码")
            try assertEqual(QuickSearchContextParser.directory(fromDocument: document)?.standardizedFileURL.path, folder.standardizedFileURL.path)
            let plain = try file(root, "f.txt")
            try assertNil(QuickSearchContextParser.directory(fromDocument: plain.absoluteString), "文件不是目录")
            try assertNil(QuickSearchContextParser.directory(fromDocument: "x-finder://recents"), "虚拟位置")
            try assertNil(QuickSearchContextParser.directory(fromDocument: nil))
            try assertNil(QuickSearchContextParser.directory(fromDocument: root.appendingPathComponent("missing").absoluteString))
        }

        runTest("快速搜索动作：一次呼出只有一个确定目标，回调迟到与重复回调被忽略") {
            let coordinator = QuickSearchLaunchCoordinator(lateWindow: 3)
            let t0 = Date()
            // 正常：服务及时回调
            guard case .waitForService(let r1) = coordinator.beginLaunch(wantsService: true, now: t0) else {
                throw TestFailure(message: "预期进入 waitForService")
            }
            _ = coordinator.claimServiceTrigger(round: r1)
            try assertEqual(coordinator.deliverService(now: t0), .present(round: r1))
            try assertEqual(coordinator.deliverService(now: t0), .present(round: coordinator.currentRound), "没有等待轮次时是直接服务调用，开新一轮")
            // 超时回退后回调迟到
            guard case .waitForService(let r2) = coordinator.beginLaunch(wantsService: true, now: t0) else {
                throw TestFailure(message: "预期进入 waitForService")
            }
            _ = coordinator.claimServiceTrigger(round: r2)
            try assertTrue(coordinator.fallback(round: r2, serviceMayStillFire: true, now: t0))
            try assertTrue(!coordinator.fallback(round: r2, serviceMayStillFire: true, now: t0), "同一轮只回退一次")
            try assertEqual(coordinator.deliverService(now: t0.addingTimeInterval(1)), .ignoreLate)
            // 回调已处理后，回退不再展示
            guard case .waitForService(let r3) = coordinator.beginLaunch(wantsService: true, now: t0) else {
                throw TestFailure(message: "预期进入 waitForService")
            }
            _ = coordinator.claimServiceTrigger(round: r3)
            try assertEqual(coordinator.deliverService(now: t0), .present(round: r3))
            try assertTrue(!coordinator.fallback(round: r3, serviceMayStillFire: true, now: t0))
            // 新一轮清除旧的迟到窗口；按下失败不开迟到窗口
            guard case .waitForService(let r4) = coordinator.beginLaunch(wantsService: true, now: t0) else {
                throw TestFailure(message: "预期进入 waitForService")
            }
            _ = coordinator.fallback(round: r4, serviceMayStillFire: false, now: t0)
            if case .present = coordinator.deliverService(now: t0.addingTimeInterval(0.5)) {} else { throw TestFailure(message: "按下失败后的直接服务调用应受理") }
            // 过期的迟到窗口不再吞回调
            guard case .waitForService(let r5) = coordinator.beginLaunch(wantsService: true, now: t0) else {
                throw TestFailure(message: "预期进入 waitForService")
            }
            _ = coordinator.claimServiceTrigger(round: r5)
            _ = coordinator.fallback(round: r5, serviceMayStillFire: true, now: t0)
            if case .present = coordinator.deliverService(now: t0.addingTimeInterval(10)) {} else { throw TestFailure(message: "过期后应受理") }
        }

        runTest("快速搜索动作：跨轮次服务迟到与并发歧义绝不把旧选区绑给新一轮") {
            let t0 = Date()

            // 上一轮尚未超时时，新一轮在途请求先到，旧等待轮次立即失效但保留其已触发服务的迟到吸收窗口
            do {
                let c = QuickSearchLaunchCoordinator(lateWindow: 3)
                try assertEqual(c.beginLaunch(wantsService: true, now: t0), .waitForService(round: 1))
                try assertTrue(c.claimServiceTrigger(round: 1))
                try assertTrue(c.fallback(round: 1, serviceMayStillFire: true, now: t0.addingTimeInterval(0.3)))

                // A 超时后立刻呼出 B：禁止再发服务，直接安全回退到容器
                let launchB = c.beginLaunch(wantsService: true, now: t0.addingTimeInterval(0.31))
                try assertEqual(launchB, .fallbackToDirectory(round: 2, ambiguousInFlightService: true))
                // A 0.1s 后迟到到达：被忽略且吸收，不覆盖 B
                try assertEqual(c.deliverService(now: t0.addingTimeInterval(0.41)), .ignoreLate)
                try assertEqual(c.currentRound, 2)
                // A 已被吸收，下一轮 C 立刻恢复正常服务等待
                let launchC = c.beginLaunch(wantsService: true, now: t0.addingTimeInterval(0.45))
                try assertEqual(launchC, .waitForService(round: 3))
                try assertTrue(c.claimServiceTrigger(round: 3))
                try assertEqual(c.deliverService(now: t0.addingTimeInterval(0.5)), .present(round: 3))
            }

            // 3. A 尚未超时（已按服务）就再次呼出 B；若 A 永不回调，过期后自动恢复
            do {
                let c = QuickSearchLaunchCoordinator(lateWindow: 3)
                try assertEqual(c.beginLaunch(wantsService: true, now: t0), .waitForService(round: 1))
                try assertTrue(c.claimServiceTrigger(round: 1))
                // 尚未超时即呼出 B
                let launchB = c.beginLaunch(wantsService: true, now: t0.addingTimeInterval(0.05))
                try assertEqual(launchB, .fallbackToDirectory(round: 2, ambiguousInFlightService: true))
                try assertTrue(!c.fallback(round: 1, serviceMayStillFire: true, now: t0.addingTimeInterval(0.3)),
                               "被 B 取代的 A 超时回调不应再触发旧回退")
                // A 永不回调，超过 lateWindow 后恢复正常
                let launchC = c.beginLaunch(wantsService: true, now: t0.addingTimeInterval(4.0))
                try assertEqual(launchC, .waitForService(round: 3))
            }

            // 4. A 尚未真正按菜单就被 B 取代：claimServiceTrigger 返回 false，零多余请求且不污染 B
            do {
                let c = QuickSearchLaunchCoordinator(lateWindow: 3)
                try assertEqual(c.beginLaunch(wantsService: true, now: t0), .waitForService(round: 1))
                // A 还没 claim 就来了 B
                try assertEqual(c.beginLaunch(wantsService: true, now: t0.addingTimeInterval(0.01)), .waitForService(round: 2))
                try assertTrue(!c.claimServiceTrigger(round: 1), "已被取代的 A 不得再按系统服务")
                try assertTrue(c.claimServiceTrigger(round: 2))
                try assertEqual(c.deliverService(now: t0.addingTimeInterval(0.05)), .present(round: 2))
            }

            // 5. 无服务的菜单栏 / 全局呼出介入后，A 迟到回调被忽略，不二次开窗
            do {
                let c = QuickSearchLaunchCoordinator(lateWindow: 3)
                try assertEqual(c.beginLaunch(wantsService: true, now: t0), .waitForService(round: 1))
                try assertTrue(c.claimServiceTrigger(round: 1))
                let menuLaunch = c.beginLaunch(wantsService: false, now: t0.addingTimeInterval(0.05))
                try assertEqual(menuLaunch, .fallbackToDirectory(round: 2, ambiguousInFlightService: false))
                try assertEqual(c.deliverService(now: t0.addingTimeInterval(0.15)), .ignoreLate)
                try assertEqual(c.currentRound, 2)
                // 吸收后，直接通过系统服务菜单呼出可正常开启第 3 轮
                try assertEqual(c.deliverService(now: t0.addingTimeInterval(0.2)), .present(round: 3))
            }
        }
    }
}
