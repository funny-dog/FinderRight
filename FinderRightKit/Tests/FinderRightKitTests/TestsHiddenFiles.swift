import Foundation
import Darwin
import FinderRightKit

enum HiddenFilesTests {
    static func run() {

        // MARK: - 配置与策略

        runTest("选中项隐藏：配置默认关闭、持久化、保留旧顺序且不注册服务") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }

            let feature = MenuFeatureCatalog.feature(forId: MenuFeatureCatalog.hideItems)
            try assertTrue(feature != nil, "应存在 hideItems 功能定义")
            try assertTrue(feature!.serviceDeclarations.isEmpty, "不应注册系统服务")
            try assertTrue(MenuFeatureCatalog.disabledByDefault.contains(MenuFeatureCatalog.hideItems))
            try assertTrue(!MenuFeatureCatalog.developerFeatureIds.contains(MenuFeatureCatalog.hideItems))
            try assertTrue(IPCPathPolicy.requiresWhitelist(action: "setItemsHidden"))
            try assertEqual(IPCPathPolicy.role(action: "setItemsHidden", key: "items"), .source)

            let configURL = dir.appendingPathComponent("settings.plist")
            let config = SharedConfig(fileURL: configURL)
            try assertTrue(!config.isActionEnabled(MenuFeatureCatalog.hideItems), "默认应关闭")
            config.setActionEnabled(MenuFeatureCatalog.hideItems, enabled: true)
            try assertTrue(SharedConfig(fileURL: configURL).isActionEnabled(MenuFeatureCatalog.hideItems), "重启后应保留")

            // 旧顺序（含关闭项）中缺失新功能时，不打乱原有相对顺序。
            let oldRegular = MenuFeatureCatalog.regular.map(\.id)
                .filter { $0 != MenuFeatureCatalog.hideItems }
                .reversed()
            let oldArray = Array(oldRegular)
            let normalized = MenuFeatureCatalog.normalizedOrder(oldArray, defaults: MenuFeatureCatalog.regular.map(\.id))
            try assertEqual(normalized.filter { $0 != MenuFeatureCatalog.hideItems }, oldArray)
            try assertTrue(normalized.contains(MenuFeatureCatalog.hideItems))
            let batchIndex = normalized.firstIndex(of: MenuFeatureCatalog.batchRename)!
            try assertEqual(normalized[batchIndex + 1], MenuFeatureCatalog.hideItems)

            // 仅出现在文件操作分组一次。
            let fileGroupCount = MenuSettingsGroup.allCases
                .flatMap(\.features)
                .filter { $0.id == MenuFeatureCatalog.hideItems }
                .count
            try assertEqual(fileGroupCount, 1)
        }

        // MARK: - 菜单规则与边界

        runTest("选中项隐藏：菜单树覆盖全部场景、开关组合与预览") {
            typealias C = MenuFeatureCatalog

            func build(
                location: MenuTargetLocation = .items,
                selection: SelectionKind = .singleFile(isTextEligible: true, isArchive: false),
                hideOn: Bool = true,
                toggleOn: Bool = true,
                allowsSource: Bool = true,
                state: SelectionHiddenState = .allVisible
            ) -> [MenuDataNode] {
                var enabled = Set<String>()
                if hideOn { enabled.insert(C.hideItems) }
                if toggleOn { enabled.insert(C.toggleHidden) }
                return MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
                    location: location,
                    selection: selection,
                    enabledFeatureIds: enabled,
                    allowsSelectionSource: allowsSource,
                    selectionHiddenState: state
                ))
            }

            // 空白、侧边栏、容器残留选区、策略拒绝、无可处理项 → 不显示新动作。
            try assertTrue(!build(location: .container, selection: .empty).contains { $0.id == C.hideItems })
            try assertTrue(!build(location: .sidebar, selection: .singleFolder).contains { $0.id == C.hideItems })
            try assertTrue(!build(location: .container, selection: .singleFolder).contains { $0.id == C.hideItems })
            try assertTrue(!build(allowsSource: false).contains { $0.id == C.hideItems })
            try assertTrue(!build(state: .none).contains { $0.id == C.hideItems })

            // allVisible / mixed → 隐藏
            for s in [SelectionHiddenState.allVisible, .mixed] {
                let node = build(state: s).first { $0.id == C.hideItems }!
                try assertEqual(node.titleKey, "隐藏")
                if case .action(let aid, _) = node.kind {
                    try assertEqual(aid, "hideSelectedItems")
                } else {
                    throw TestFailure(message: "期望单项动作")
                }
            }

            // allHidden → 取消隐藏
            let unhideNode = build(state: .allHidden).first { $0.id == C.hideItems }!
            try assertEqual(unhideNode.titleKey, "取消隐藏")
            if case .action(let aid, _) = unhideNode.kind {
                try assertEqual(aid, "unhideSelectedItems")
            } else {
                throw TestFailure(message: "期望取消隐藏动作")
            }

            // uncertain → 双选项子菜单
            let subNode = build(state: .uncertain).first { $0.id == C.hideItems }!
            try assertEqual(subNode.titleKey, "隐藏与取消隐藏")
            if case .submenu(let children) = subNode.kind {
                try assertEqual(children.map(\.titleKey), ["隐藏", "取消隐藏"])
            } else {
                throw TestFailure(message: "期望子菜单")
            }

            // 两个开关四种组合
            try assertEqual(build(location: .items, hideOn: false, toggleOn: false).map(\.id), [])
            try assertEqual(build(location: .container, selection: .empty, hideOn: false, toggleOn: true).map(\.id), [C.toggleHidden])
            try assertEqual(build(location: .items, hideOn: true, toggleOn: false).map(\.id), [C.hideItems])
            try assertEqual(build(location: .container, selection: .empty, hideOn: true, toggleOn: true).map(\.id), [C.toggleHidden])

            // 场景预览不访问真实文件
            let textPreview = MenuPreviewScene.text.nodes(enabled: [C.hideItems], order: C.regular.map(\.id), hasPrinter: false)
            try assertEqual(textPreview.map(\.id), [C.hideItems])
            try assertEqual(textPreview.first?.titleKey, "隐藏")
            let emptyPreview = MenuPreviewScene.empty.nodes(enabled: [C.hideItems], order: C.regular.map(\.id), hasPrinter: false)
            try assertTrue(emptyPreview.isEmpty)
        }

        runTest("选中项隐藏：50 与 51 项边界、点号排除与不可读回退") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }

            let visible = dir.appendingPathComponent("visible.txt")
            let hidden = dir.appendingPathComponent("hidden.txt")
            let dot = dir.appendingPathComponent(".env")
            let link = dir.appendingPathComponent("link.txt")
            try Data("a".utf8).write(to: visible)
            try Data("b".utf8).write(to: hidden)
            try Data("c".utf8).write(to: dot)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: visible)
            _ = ItemVisibility.applyHiddenFlag(at: hidden.path, hidden: true)

            try assertEqual(ItemVisibility.inspectSelectionState(urls: [dot, link]), .none)
            try assertEqual(ItemVisibility.inspectSelectionState(urls: [dot, hidden]), .allHidden)
            try assertEqual(ItemVisibility.inspectSelectionState(urls: [dot, visible]), .allVisible)
            try assertEqual(ItemVisibility.inspectSelectionState(urls: [visible, hidden]), .mixed)
            try assertEqual(ItemVisibility.inspectSelectionState(urls: [visible, dir.appendingPathComponent("missing")]), .uncertain)

            var probeCalls = 0
            let fifty = (0..<50).map { dir.appendingPathComponent("f\($0).txt") }
            let fiftyState = ItemVisibility.inspectSelectionState(urls: fifty) { _ in
                probeCalls += 1
                return .visible
            }
            try assertEqual(fiftyState, .allVisible)
            try assertEqual(probeCalls, 50)

            probeCalls = 0
            let fiftyOne = (0..<51).map { dir.appendingPathComponent("f\($0).txt") }
            let fiftyOneState = ItemVisibility.inspectSelectionState(urls: fiftyOne) { _ in
                probeCalls += 1
                return .visible
            }
            try assertEqual(fiftyOneState, .uncertain)
            try assertEqual(probeCalls, 0, "超过 50 项时不应逐项读取属性")
        }

        // MARK: - 底层文件操作

        runTest("选中项隐藏：保留其他 flags、目录不改子项、跳过链接和硬链接") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }

            let file = dir.appendingPathComponent("report.txt")
            try Data("hello".utf8).write(to: file)
            var st = stat()
            try assertEqual(lstat(file.path, &st), 0)
            try assertEqual(chflags(file.path, st.st_flags | UInt32(UF_NODUMP)), 0)

            let folder = dir.appendingPathComponent("sub", isDirectory: true)
            let child = folder.appendingPathComponent("inside.txt")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("inside".utf8).write(to: child)

            let dot = dir.appendingPathComponent(".secret")
            try Data("dot".utf8).write(to: dot)

            let symlink = dir.appendingPathComponent("alias.txt")
            try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: file)

            let hardOrig = dir.appendingPathComponent("hard-a.txt")
            let hardLink = dir.appendingPathComponent("hard-b.txt")
            try Data("shared".utf8).write(to: hardOrig)
            try assertEqual(link(hardOrig.path, hardLink.path), 0)

            let store = HiddenFileStore(fileURL: dir.appendingPathComponent("hidden-files.json"))
            let coord = HiddenFilesCoordinator(store: store, isPathAllowed: { _ in true })

            let outcome = coord.hideItems(rawPaths: [file.path, file.path, folder.path, dot.path, symlink.path, hardOrig.path])
            try assertEqual(outcome.changed, 2, "只应隐藏普通文件和目录本身")
            try assertEqual(outcome.skipped, 3, "点号、符号链接与多硬链接应跳过")
            try assertEqual(outcome.failed, 0)

            var fileStat = stat()
            try assertEqual(lstat(file.path, &fileStat), 0)
            try assertTrue((fileStat.st_flags & UInt32(UF_HIDDEN)) != 0)
            try assertTrue((fileStat.st_flags & UInt32(UF_NODUMP)) != 0, "必须保留 UF_NODUMP 等其他标记")

            var folderStat = stat()
            var childStat = stat()
            try assertEqual(lstat(folder.path, &folderStat), 0)
            try assertEqual(lstat(child.path, &childStat), 0)
            try assertTrue((folderStat.st_flags & UInt32(UF_HIDDEN)) != 0)
            try assertTrue((childStat.st_flags & UInt32(UF_HIDDEN)) == 0, "隐藏目录不能改动子项")

            // 重复隐藏应幂等跳过，不新增记录
            let second = coord.hideItems(rawPaths: [file.path])
            try assertEqual(second.changed, 0)
            try assertEqual(second.skipped, 1)
            try assertEqual(try store.readAll().count, 2)
        }

        runTest("选中项隐藏：混选不接管原有隐藏项，非法请求与受保护路径整批拒绝") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }

            let visible = dir.appendingPathComponent("visible.txt")
            let preHidden = dir.appendingPathComponent("pre-hidden.txt")
            let forbidden = dir.appendingPathComponent("forbidden.txt")
            try Data("v".utf8).write(to: visible)
            try Data("h".utf8).write(to: preHidden)
            try Data("f".utf8).write(to: forbidden)
            _ = ItemVisibility.applyHiddenFlag(at: preHidden.path, hidden: true)

            let store = HiddenFileStore(fileURL: dir.appendingPathComponent("hidden-files.json"))
            let coord = HiddenFilesCoordinator(store: store, isPathAllowed: { !$0.hasSuffix("forbidden.txt") })

            // 非法路径校验
            try assertTrue(!ItemVisibility.validateRawPaths([]))
            try assertTrue(!ItemVisibility.validateRawPaths(["relative/path.txt"]))
            try assertTrue(!ItemVisibility.validateRawPaths(["/tmp/bad\0name"]))
            try assertTrue(ItemVisibility.validateRawPaths([visible.path]))

            // 整批含受保护路径 → 整批拒绝，零写入
            let denied = coord.hideItems(rawPaths: [visible.path, forbidden.path])
            try assertEqual(denied.changed, 0)
            try assertEqual(try store.readAll().count, 0)
            try assertTrue(ItemVisibility.isConfirmedVisible(at: visible.path, expectedIdentity: {
                guard case .eligible(let s) = ItemVisibility.inspectForExecution(at: visible.path) else { fatalError() }
                return s.identity
            }()))

            // 混选隐藏 → 仅隐藏并记录 visible，不接管 preHidden
            let mixed = coord.hideItems(rawPaths: [visible.path, preHidden.path])
            try assertEqual(mixed.changed, 1)
            try assertEqual(mixed.skipped, 1)
            let records = try store.readAll()
            try assertEqual(records.count, 1)
            try assertEqual(records[0].name, "visible.txt")
        }

        // MARK: - 找回列表与身份校验

        runTest("选中项隐藏：同卷移动改名可找回，同名替换不接管且不改替代文件") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }

            let original = dir.appendingPathComponent("doc.txt")
            try Data("original".utf8).write(to: original)

            let store = HiddenFileStore(fileURL: dir.appendingPathComponent("hidden-files.json"))
            let coord = HiddenFilesCoordinator(store: store, isPathAllowed: { _ in true })
            try assertEqual(coord.hideItems(rawPaths: [original.path]).changed, 1)
            let recordId = try store.readAll()[0].id

            // 同卷移动并改名
            let movedDir = dir.appendingPathComponent("moved", isDirectory: true)
            try FileManager.default.createDirectory(at: movedDir, withIntermediateDirectories: true)
            let moved = movedDir.appendingPathComponent("doc-renamed.txt")
            try FileManager.default.moveItem(at: original, to: moved)

            guard case .loaded(let afterMove) = coord.refreshList(),
                  let item = afterMove.first else {
                throw TestFailure(message: "刷新应找回已移动文件")
            }
            if case .available(let url) = item.status {
                try assertEqual(ItemVisibility.canonicalEntryPath(url.path), ItemVisibility.canonicalEntryPath(moved.path))
                try assertEqual(item.record.name, "doc-renamed.txt")
            } else {
                throw TestFailure(message: "期望 available 状态，实际 \(item.status)")
            }

            // 模拟点击前被同名文件替换：移除 moved，放一个新文件到该路径
            try FileManager.default.removeItem(at: moved)
            try Data("impostor".utf8).write(to: moved)
            _ = ItemVisibility.applyHiddenFlag(at: moved.path, hidden: true)

            let unhideResult = coord.unhideRecord(id: recordId)
            guard case .failed = unhideResult else {
                throw TestFailure(message: "同名替换后必须拒绝恢复")
            }
            var impStat = stat()
            try assertEqual(lstat(moved.path, &impStat), 0)
            try assertTrue((impStat.st_flags & UInt32(UF_HIDDEN)) != 0, "绝不能修改替代文件的隐藏标记")
            try assertEqual(try store.readAll().count, 1, "失败必须保留原记录")
        }

        runTest("选中项隐藏：外部取消隐藏自动清理，废纸篓/点号名/书签失败均正确处理") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }

            let extUnhide = dir.appendingPathComponent("ext.txt")
            let renamedDot = dir.appendingPathComponent("normal.txt")
            let noBookmark = dir.appendingPathComponent("nobm.txt")
            let trashed = dir.appendingPathComponent("trashed.txt")
            for u in [extUnhide, renamedDot, noBookmark, trashed] {
                try Data("x".utf8).write(to: u)
            }

            let store = HiddenFileStore(fileURL: dir.appendingPathComponent("hidden-files.json"))
            var shouldFailBookmark = false
            let coord = HiddenFilesCoordinator(
                store: store,
                isPathAllowed: { _ in true },
                bookmarkCreator: { url in
                    if shouldFailBookmark { throw NSError(domain: "test", code: 1) }
                    return try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
                },
                trashChecker: { $0.lastPathComponent == "trashed.txt" }
            )

            try assertEqual(coord.hideItems(rawPaths: [extUnhide.path, renamedDot.path, trashed.path]).changed, 3)

            shouldFailBookmark = true
            let bmOutcome = coord.hideItems(rawPaths: [noBookmark.path])
            try assertEqual(bmOutcome.changed, 1)
            try assertEqual(bmOutcome.bookmarkFailedCount, 1, "书签创建失败仍可保存并隐藏")

            // 外部取消隐藏 extUnhide
            _ = ItemVisibility.applyHiddenFlag(at: extUnhide.path, hidden: false)
            // 改名为点号文件
            try FileManager.default.moveItem(at: renamedDot, to: dir.appendingPathComponent(".normal.txt"))

            guard case .loaded(let items) = coord.refreshList() else {
                throw TestFailure(message: "刷新应成功")
            }
            let byName = Dictionary(uniqueKeysWithValues: items.map { ($0.record.name, $0.status) })
            try assertNil(byName["ext.txt"], "外部取消隐藏的记录应被自动移除")
            guard case .unavailable(.dotName) = byName["normal.txt"] else {
                throw TestFailure(message: "改为点号名后应标为不可用(.dotName)")
            }
            guard case .unavailable(.inTrash) = byName["trashed.txt"] else {
                throw TestFailure(message: "废纸篓项应标为不可用(.inTrash)")
            }
            guard case .available = byName["nobm.txt"] else {
                throw TestFailure(message: "无书签项仍可按路径+身份定位并恢复")
            }
        }

        // MARK: - 异常恢复与损坏保护

        runTest("选中项隐藏：记录库损坏时不新增隐藏、不覆盖原文件，但右键可恢复外部隐藏项") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }

            let storeURL = dir.appendingPathComponent("hidden-files.json")
            let corruptPayload = Data("{not valid json".utf8)
            try corruptPayload.write(to: storeURL)

            let visible = dir.appendingPathComponent("vis.txt")
            let hidden = dir.appendingPathComponent("hid.txt")
            try Data("v".utf8).write(to: visible)
            try Data("h".utf8).write(to: hidden)
            _ = ItemVisibility.applyHiddenFlag(at: hidden.path, hidden: true)

            let store = HiddenFileStore(fileURL: storeURL)
            let coord = HiddenFilesCoordinator(store: store, isPathAllowed: { _ in true })

            let hideOutcome = coord.hideItems(rawPaths: [visible.path])
            try assertEqual(hideOutcome.changed, 0)
            try assertEqual(hideOutcome.storageError, .storageCorrupted)
            try assertEqual(try Data(contentsOf: storeURL), corruptPayload, "不能覆盖损坏的记录文件")

            guard case .eligible(let visSnap) = ItemVisibility.inspectForExecution(at: visible.path) else {
                throw TestFailure(message: "期望可检查 visible")
            }
            try assertTrue(ItemVisibility.isConfirmedVisible(at: visible.path, expectedIdentity: visSnap.identity))

            // 损坏库状态下仍允许右键恢复已隐藏文件
            let unhideOutcome = coord.unhideItems(rawPaths: [hidden.path])
            try assertEqual(unhideOutcome.changed, 1)
            try assertEqual(try Data(contentsOf: storeURL), corruptPayload, "右键恢复也不应覆盖损坏文件")
            var st = stat()
            try assertEqual(lstat(hidden.path, &st), 0)
            try assertTrue((st.st_flags & UInt32(UF_HIDDEN)) == 0)
        }

        runTest("选中项隐藏：部分写入失败回滚预存记录，中断后刷新可自愈") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }

            let a = dir.appendingPathComponent("a.txt")
            let b = dir.appendingPathComponent("b.txt")
            try Data("a".utf8).write(to: a)
            try Data("b".utf8).write(to: b)

            let store = HiddenFileStore(fileURL: dir.appendingPathComponent("hidden-files.json"))
            // 1. 模拟 b 写入失败：b 仍可见应回滚记录，a 已隐藏保留记录
            let partialCoord = HiddenFilesCoordinator(
                store: store,
                isPathAllowed: { _ in true },
                flagWriter: { path, hidden, expected in
                    if path.hasSuffix("b.txt") && hidden {
                        return .failed(.permissionDenied)
                    }
                    return ItemVisibility.applyHiddenFlag(at: path, hidden: hidden, expectedIdentity: expected)
                }
            )
            let partial = partialCoord.hideItems(rawPaths: [a.path, b.path])
            try assertEqual(partial.changed, 1)
            try assertEqual(partial.failed, 1)
            let afterPartial = try store.readAll()
            try assertEqual(afterPartial.map(\.name), ["a.txt"], "确认仍可见的失败项应清掉预存记录")

            // 2. 模拟保存后、改标记前中断：c 仍可见，重启刷新应清理其记录
            let c = dir.appendingPathComponent("c.txt")
            try Data("c".utf8).write(to: c)
            let interruptedCoord = HiddenFilesCoordinator(
                store: store,
                isPathAllowed: { _ in true },
                flagWriter: { path, hidden, expected in
                    if path.hasSuffix("c.txt") {
                        return .failed(.posix(EIO))
                    }
                    return ItemVisibility.applyHiddenFlag(at: path, hidden: hidden, expectedIdentity: expected)
                }
            )
            _ = interruptedCoord.hideItems(rawPaths: [c.path])
            // 即使记录残留，重启刷新也能识别 c 已可见并清理，同时保留真正隐藏的 a
            guard case .loaded(let refreshed) = HiddenFilesCoordinator(store: store, isPathAllowed: { _ in true }).refreshList() else {
                throw TestFailure(message: "刷新应成功")
            }
            try assertEqual(refreshed.map(\.record.name), ["a.txt"])
        }

        runTest("选中项隐藏：右键取消隐藏仅按身份删除记录，不误删同路径新文件") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }

            let target = dir.appendingPathComponent("item.txt")
            try Data("old".utf8).write(to: target)
            let store = HiddenFileStore(fileURL: dir.appendingPathComponent("hidden-files.json"))
            let coord = HiddenFilesCoordinator(store: store, isPathAllowed: { _ in true })
            try assertEqual(coord.hideItems(rawPaths: [target.path]).changed, 1)

            // 将原文件挪走并隐藏，再在原路径创建同名的已隐藏新文件
            let moved = dir.appendingPathComponent("item-moved.txt")
            try FileManager.default.moveItem(at: target, to: moved)
            try Data("new".utf8).write(to: target)
            _ = ItemVisibility.applyHiddenFlag(at: target.path, hidden: true)

            // 右键取消隐藏原路径的新文件 → 新文件恢复可见，但原文件记录必须保留
            try assertEqual(coord.unhideItems(rawPaths: [target.path]).changed, 1)
            try assertEqual(try store.readAll().count, 1, "不能按路径误删不同身份的原文件记录")
        }
    }
}
