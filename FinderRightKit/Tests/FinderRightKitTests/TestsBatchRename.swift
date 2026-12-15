import Foundation
import FinderRightKit

private final class FailingMoveFileManager: FileManager {
    var failMove: ((URL, URL) -> Error?)?
    var beforeMove: ((URL, URL) -> Void)?

    override func moveItem(at srcURL: URL, to dstURL: URL) throws {
        beforeMove?(srcURL, dstURL)
        if let err = failMove?(srcURL, dstURL) {
            throw err
        }
        try super.moveItem(at: srcURL, to: dstURL)
    }
}

// 批量重命名与撤销、批量移动/复制
enum BatchRenameTests {
    static func run() {
        runTest("批量重命名：替换、前后缀、序号按规则生成新名称且保留扩展名") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let urls = ["a2.txt", "a10.txt"].map { dir.appendingPathComponent($0) }
            for url in urls { try Data().write(to: url) }
            func names(_ rule: BatchRenameRule) -> [String] { BatchRename.plan(items: urls, rule: rule).map(\.newName) }
            try assertEqual(names(.replace(find: "a", with: "b", regex: false)), ["b2.txt", "b10.txt"])
            try assertEqual(names(.replace(find: "(\\d+)", with: "[$1]", regex: true)), ["a[2].txt", "a[10].txt"])
            try assertEqual(names(.affix(prefix: "x-", suffix: "-y")), ["x-a2-y.txt", "x-a10-y.txt"])
            try assertEqual(names(.letterCase(.upper)), ["A2.txt", "A10.txt"])
            try assertEqual(names(.sequence(text: "p", start: 1, digits: 3)), ["p001.txt", "p002.txt"])
        }

        runTest("批量重命名：重名、已存在与非法名称标出问题且不可执行") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let urls = ["a.txt", "b.txt", "keep.txt"].map { dir.appendingPathComponent($0) }
            for url in urls { try Data().write(to: url) }
            let same = BatchRename.plan(items: Array(urls.prefix(2)), rule: .sequence(text: "", start: 1, digits: 0))
            try assertTrue(same.allSatisfy { $0.problem == nil })
            let dup = BatchRename.plan(items: Array(urls.prefix(2)), rule: .replace(find: "[ab]", with: "z", regex: true))
            try assertTrue(dup.allSatisfy { $0.problem == .duplicate && !$0.isReady })
            let exists = BatchRename.plan(items: [urls[0]], rule: .replace(find: "a", with: "keep", regex: false))
            try assertEqual(exists[0].problem, .exists)
            let invalid = BatchRename.plan(items: [urls[0]], rule: .replace(find: "a", with: "/", regex: false))
            try assertEqual(invalid[0].problem, .invalidName)
        }

        runTest("批量重命名：不同目录下同名文件不误判为冲突并可各自重命名") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let dirA = root.appendingPathComponent("A", isDirectory: true)
            let dirB = root.appendingPathComponent("B", isDirectory: true)
            try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
            let aFile = dirA.appendingPathComponent("foo.txt")
            let bFile = dirB.appendingPathComponent("foo.txt")
            try Data("A".utf8).write(to: aFile)
            try Data("B".utf8).write(to: bFile)

            let plan = BatchRename.plan(items: [aFile, bFile], rule: .replace(find: "foo", with: "bar", regex: false))
            try assertTrue(plan.allSatisfy { $0.problem == nil && $0.isReady }, "不同目录同名不应冲突：\(plan)")
            let result = BatchRename.apply(plan)
            try assertTrue(result.failures.isEmpty)
            try assertEqual(try String(contentsOf: dirA.appendingPathComponent("bar.txt")), "A")
            try assertEqual(try String(contentsOf: dirB.appendingPathComponent("bar.txt")), "B")
        }

        runTest("批量重命名：同时选择父目录与子文件不遗留隐藏临时文件且可完整撤销") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let parent = root.appendingPathComponent("folder", isDirectory: true)
            let sub = parent.appendingPathComponent("sub", isDirectory: true)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            let childA = parent.appendingPathComponent("a.txt")
            let childDeep = sub.appendingPathComponent("b.txt")
            try Data("childA".utf8).write(to: childA)
            try Data("childDeep".utf8).write(to: childDeep)

            // 故意让子文件排在父目录之前（按名称 a.txt < b.txt < folder < sub）
            let plan = BatchRename.plan(items: [parent, sub, childA, childDeep], rule: .affix(prefix: "new-", suffix: ""))
            let result = BatchRename.apply(plan)
            try assertTrue(result.failures.isEmpty, "父子同选重命名不应失败：\(result.failures)")
            try assertEqual(result.renamed.count, 4)

            let newParent = root.appendingPathComponent("new-folder")
            let newSub = newParent.appendingPathComponent("new-sub")
            let newChildA = newParent.appendingPathComponent("new-a.txt")
            let newChildDeep = newSub.appendingPathComponent("new-b.txt")
            try assertEqual(try String(contentsOf: newChildA), "childA")
            try assertEqual(try String(contentsOf: newChildDeep), "childDeep")

            // 不应存在任何残留隐藏临时文件
            for dir in [root, newParent, newSub] {
                let entries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
                try assertTrue(!entries.contains { $0.hasPrefix(".finderright-rename-") }, "残留临时文件：\(entries)")
            }

            // 结果中的每个 to 路径都应可取指纹并完整撤销
            let undoItems = try result.renamed.map { pair -> UndoRecord.Item in
                guard let fp = FileFingerprint.capture(pair.to) else {
                    throw TestFailure(message: "重命名后路径不存在：\(pair.to.path)")
                }
                return UndoRecord.Item(current: pair.to, original: pair.from, fingerprint: fp)
            }
            let record = UndoRecord(kind: .rename, name: "", items: undoItems, cutQueueBefore: nil, finderSnapshot: nil)
            let outcome = UndoExecutor.run(record, trash: { _ in throw TestFailure(message: "不应进废纸篓") })
            try assertEqual(outcome.status, .success, "父子同选重命名应完整撤销：\(outcome.skipped)")
            try assertEqual(try String(contentsOf: childA), "childA")
            try assertEqual(try String(contentsOf: childDeep), "childDeep")
        }

        runTest("批量重命名：同级首尾相接父目录与其子项不发生连锁路径错位") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let d1 = root.appendingPathComponent("1", isDirectory: true)
            let d2 = root.appendingPathComponent("2", isDirectory: true)
            try FileManager.default.createDirectory(at: d1, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: d2, withIntermediateDirectories: true)
            let f1 = d1.appendingPathComponent("x.txt")
            let f2 = d2.appendingPathComponent("y.txt")
            try Data("from1".utf8).write(to: f1)
            try Data("from2".utf8).write(to: f2)

            let entries = [
                BatchRenameEntry(source: d1, newName: "2", problem: nil),
                BatchRenameEntry(source: d2, newName: "3", problem: nil),
                BatchRenameEntry(source: f1, newName: "x2.txt", problem: nil),
                BatchRenameEntry(source: f2, newName: "y2.txt", problem: nil),
            ]
            let result = BatchRename.apply(entries)
            try assertTrue(result.failures.isEmpty)
            let byFrom = Dictionary(uniqueKeysWithValues: result.renamed.map { ($0.from.standardizedFileURL.path, $0.to.standardizedFileURL.path) })
            try assertEqual(byFrom[f1.standardizedFileURL.path], root.appendingPathComponent("2/x2.txt").standardizedFileURL.path)
            try assertEqual(byFrom[f2.standardizedFileURL.path], root.appendingPathComponent("3/y2.txt").standardizedFileURL.path)
        }

        runTest("批量重命名：首尾相接与环形重命名均可完整撤销，外部占用时拒绝覆盖") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let f1 = dir.appendingPathComponent("1.txt")
            let f2 = dir.appendingPathComponent("2.txt")
            let f3 = dir.appendingPathComponent("3.txt")
            try Data("one".utf8).write(to: f1)
            try Data("two".utf8).write(to: f2)
            try Data("three".utf8).write(to: f3)

            // 1. 逆序首尾相接：2->1, 3->2, 1->4 容易暴露顺序撤销卡死在 originalOccupied
            let chainEntries = [
                BatchRenameEntry(source: f2, newName: "1.txt", problem: nil),
                BatchRenameEntry(source: f3, newName: "2.txt", problem: nil),
                BatchRenameEntry(source: f1, newName: "4.txt", problem: nil),
            ]
            let chainResult = BatchRename.apply(chainEntries)
            try assertTrue(chainResult.failures.isEmpty)
            try assertEqual(try String(contentsOf: f1), "two")
            try assertEqual(try String(contentsOf: f2), "three")
            try assertEqual(try String(contentsOf: dir.appendingPathComponent("4.txt")), "one")

            let chainUndoItems = chainResult.renamed.compactMap { pair in
                FileFingerprint.capture(pair.to).map { UndoRecord.Item(current: pair.to, original: pair.from, fingerprint: $0) }
            }
            let chainOutcome = UndoExecutor.run(
                UndoRecord(kind: .rename, name: "", items: chainUndoItems, cutQueueBefore: nil, finderSnapshot: nil),
                trash: { _ in throw TestFailure(message: "不应进废纸篓") }
            )
            try assertEqual(chainOutcome.status, .success, "首尾相接链式重命名应完整撤销：\(chainOutcome.skipped)")
            try assertEqual(try String(contentsOf: f1), "one")
            try assertEqual(try String(contentsOf: f2), "two")
            try assertEqual(try String(contentsOf: f3), "three")

            // 2. 环形互换：1.txt <-> 2.txt
            let swapEntries = [
                BatchRenameEntry(source: f1, newName: "2.txt", problem: nil),
                BatchRenameEntry(source: f2, newName: "1.txt", problem: nil),
            ]
            let swapResult = BatchRename.apply(swapEntries)
            try assertTrue(swapResult.failures.isEmpty)
            try assertEqual(try String(contentsOf: f1), "two")
            try assertEqual(try String(contentsOf: f2), "one")

            let swapUndoItems = swapResult.renamed.compactMap { pair in
                FileFingerprint.capture(pair.to).map { UndoRecord.Item(current: pair.to, original: pair.from, fingerprint: $0) }
            }
            let swapOutcome = UndoExecutor.run(
                UndoRecord(kind: .rename, name: "", items: swapUndoItems, cutQueueBefore: nil, finderSnapshot: nil),
                trash: { _ in throw TestFailure(message: "不应进废纸篓") }
            )
            try assertEqual(swapOutcome.status, .success, "环形互换重命名应完整撤销：\(swapOutcome.skipped)")
            try assertEqual(try String(contentsOf: f1), "one")
            try assertEqual(try String(contentsOf: f2), "two")

            // 3. 链条末端被外部文件占用时：两项都应安全跳过，不覆盖外部文件
            let shiftPlan = BatchRename.plan(items: [f1, f2], rule: .sequence(text: "", start: 2, digits: 0))
            // 此时 f1(1.txt)->2.txt, f2(2.txt)->3.txt 会冲突因为 3.txt 已存在，先删除 3.txt
            try FileManager.default.removeItem(at: f3)
            let shiftPlan2 = BatchRename.plan(items: [f1, f2], rule: .sequence(text: "", start: 2, digits: 0))
            let shiftResult = BatchRename.apply(shiftPlan2)
            try assertTrue(shiftResult.failures.isEmpty)
            let shiftUndoItems = shiftResult.renamed.compactMap { pair in
                FileFingerprint.capture(pair.to).map { UndoRecord.Item(current: pair.to, original: pair.from, fingerprint: $0) }
            }
            // 在 1.txt 位置写入外部文件阻塞链条末端
            try Data("intruder".utf8).write(to: f1)
            let blockedOutcome = UndoExecutor.run(
                UndoRecord(kind: .rename, name: "", items: shiftUndoItems, cutQueueBefore: nil, finderSnapshot: nil),
                trash: { _ in }
            )
            try assertEqual(blockedOutcome.status, .failure)
            try assertEqual(blockedOutcome.skipped.count, 2)
            try assertTrue(blockedOutcome.skipped.allSatisfy { $0.reason == .originalOccupied })
            try assertEqual(try String(contentsOf: f1), "intruder", "绝不能覆盖外部文件")
            _ = shiftPlan
        }

        runTest("批量重命名：仅修改文件名大小写时可正常改名并完整撤销") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let lower = dir.appendingPathComponent("helloWorld.txt")
            try Data("case-content".utf8).write(to: lower)

            let plan = BatchRename.plan(items: [lower], rule: .letterCase(.upper))
            try assertEqual(plan.count, 1)
            try assertNil(plan[0].problem)
            try assertEqual(plan[0].newName, "HELLOWORLD.txt")

            let result = BatchRename.apply(plan)
            try assertTrue(result.failures.isEmpty)
            let namesAfterRename = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            try assertEqual(namesAfterRename, ["HELLOWORLD.txt"])

            let upper = result.renamed[0].to
            guard let fp = FileFingerprint.capture(upper) else {
                throw TestFailure(message: "未能获取改名后指纹")
            }
            let record = UndoRecord(
                kind: .rename,
                name: "",
                items: [UndoRecord.Item(current: upper, original: lower, fingerprint: fp)],
                cutQueueBefore: nil,
                finderSnapshot: nil
            )
            let outcome = UndoExecutor.run(record, trash: { _ in throw TestFailure(message: "不应进废纸篓") })
            try assertEqual(outcome.status, .success, "仅改大小写应可撤销：\(outcome.skipped)")
            let namesAfterUndo = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            try assertEqual(namesAfterUndo, ["helloWorld.txt"])
            try assertEqual(try String(contentsOf: lower), "case-content")
        }

        runTest("批量重命名：异常回滚绝不覆盖占用文件，且不静默忽略恢复失败") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }

            // 场景 A：Phase 2 失败且原位置已被其他文件占领 -> 回滚到可见编号名，不覆盖占领文件
            let srcA = dir.appendingPathComponent("report.txt")
            try Data("original-A".utf8).write(to: srcA)
            let fmA = FailingMoveFileManager()
            fmA.failMove = { src, dst in
                if src.lastPathComponent.hasPrefix(".finderright-rename-") && dst.lastPathComponent == "renamed.txt" {
                    // 模拟原位置被外部文件占领
                    try? Data("occupier".utf8).write(to: srcA)
                    return NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES), userInfo: [NSLocalizedDescriptionKey: "模拟提交失败"])
                }
                return nil
            }
            let resA = BatchRename.apply([BatchRenameEntry(source: srcA, newName: "renamed.txt", problem: nil)], fileManager: fmA)
            try assertEqual(resA.renamed.count, 0)
            try assertEqual(resA.failures.count, 1)
            try assertEqual(try String(contentsOf: srcA), "occupier", "不能覆盖原位置的新文件")
            let restoredA = dir.appendingPathComponent("report 1.txt")
            try assertEqual(try String(contentsOf: restoredA), "original-A", "原文件应安全恢复为可见编号名")
            try assertTrue(resA.failures[0].reason.contains("report 1.txt"), "失败详情应告知恢复后的文件名：\(resA.failures[0].reason)")

            // 场景 B：Phase 2 失败且回滚也失败 -> 不静默忽略，报告恢复失败与完整临时文件路径，且文件内容完整保留
            let srcB = dir.appendingPathComponent("note.txt")
            try Data("original-B".utf8).write(to: srcB)
            let fmB = FailingMoveFileManager()
            fmB.failMove = { src, _ in
                if src.lastPathComponent.hasPrefix(".finderright-rename-") {
                    return NSError(domain: NSPOSIXErrorDomain, code: Int(EIO), userInfo: [NSLocalizedDescriptionKey: "模拟磁盘错误"])
                }
                return nil
            }
            let resB = BatchRename.apply([BatchRenameEntry(source: srcB, newName: "note-new.txt", problem: nil)], fileManager: fmB)
            try assertEqual(resB.failures.count, 1)
            try assertTrue(resB.failures[0].reason.contains("恢复失败")
                           && resB.failures[0].reason.contains(".finderright-rename-")
                           && resB.failures[0].reason.contains("⇧⌘."),
                           "恢复失败不能被静默忽略，且应告知临时路径与恢复提示：\(resB.failures[0].reason)")
            guard let leftoverB = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                .first(where: { $0.lastPathComponent.hasPrefix(".finderright-rename-") }) else {
                throw TestFailure(message: "回滚失败时隐藏临时文件应保留在磁盘")
            }
            try assertEqual(try String(contentsOf: leftoverB), "original-B", "临时文件内容不得丢失")

            // 场景 C：UndoExecutor 两阶段撤销提交失败且回滚失败时返回结构化 .rollbackFailed 并保留临时文件
            let srcC = dir.appendingPathComponent("CASE.txt")
            let origC = dir.appendingPathComponent("case.txt")
            try Data("undo-C".utf8).write(to: srcC)
            guard let fpC = FileFingerprint.capture(srcC) else { throw TestFailure(message: "指纹获取失败") }
            let fmC = FailingMoveFileManager()
            fmC.failMove = { src, _ in
                if src.lastPathComponent.hasPrefix(".finderright-undo-") {
                    return NSError(domain: NSPOSIXErrorDomain, code: Int(EIO), userInfo: [NSLocalizedDescriptionKey: "模拟撤销失败"])
                }
                return nil
            }
            let undoResC = UndoExecutor.run(
                UndoRecord(kind: .rename, name: "", items: [UndoRecord.Item(current: srcC, original: origC, fingerprint: fpC)],
                           cutQueueBefore: nil, finderSnapshot: nil),
                fileManager: fmC,
                trash: { _ in }
            )
            try assertEqual(undoResC.status, .failure)
            if case .rollbackFailed(_, _, let tempURL) = undoResC.skipped.first?.reason {
                try assertTrue(tempURL.lastPathComponent.hasPrefix(".finderright-undo-"), "应记录实际隐藏临时路径：\(tempURL.path)")
                try assertEqual(try String(contentsOf: tempURL), "undo-C", "回滚失败的临时文件内容应完好")
            } else {
                throw TestFailure(message: "应返回 .rollbackFailed，实际：\(undoResC.skipped)")
            }
        }

        runTest("撤销重命名：父目录指纹变化且原位置新建同名目录时，子文件绝不移入错误目录") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let fm = FileManager.default

            // 1. 同时重命名父目录、子目录及子文件
            let parent = root.appendingPathComponent("folder", isDirectory: true)
            let sub = parent.appendingPathComponent("sub", isDirectory: true)
            try fm.createDirectory(at: sub, withIntermediateDirectories: true)
            let childA = parent.appendingPathComponent("a.txt")
            let childB = sub.appendingPathComponent("b.txt")
            try Data("child-a".utf8).write(to: childA)
            try Data("child-b".utf8).write(to: childB)

            let plan = BatchRename.plan(items: [parent, sub, childA, childB], rule: .affix(prefix: "new-", suffix: ""))
            let renameResult = BatchRename.apply(plan)
            try assertTrue(renameResult.failures.isEmpty)
            try assertEqual(renameResult.renamed.count, 4)

            let undoItems = try renameResult.renamed.map { pair -> UndoRecord.Item in
                guard let fp = FileFingerprint.capture(pair.to) else {
                    throw TestFailure(message: "缺少重命名后项：\(pair.to.path)")
                }
                return UndoRecord.Item(current: pair.to, original: pair.from, fingerprint: fp)
            }
            let record = UndoRecord(kind: .rename, name: "", items: undoItems, cutQueueBefore: nil, finderSnapshot: nil)

            // 2. 在改名后的父目录中新增文件，使其指纹发生变化
            let newParent = root.appendingPathComponent("new-folder", isDirectory: true)
            let extra = newParent.appendingPathComponent("extra.txt")
            try Data("new-file".utf8).write(to: extra)

            // 3. 在原位置创建一个同名的新目录（及同名子目录）
            try fm.createDirectory(at: sub, withIntermediateDirectories: true)
            let stranger = parent.appendingPathComponent("stranger.txt")
            try Data("stranger".utf8).write(to: stranger)

            // 4. 执行撤销：父目录因指纹变化跳过，子目录与子文件均不得移入新建同名目录
            let outcome = UndoExecutor.run(record, trash: { _ in throw TestFailure(message: "不应进废纸篓") })
            try assertEqual(outcome.status, .failure)
            try assertTrue(outcome.undone.isEmpty, "父目录无法恢复时不应撤销任何子项：\(outcome.undone)")
            try assertEqual(outcome.skipped.count, 4)
            try assertEqual(outcome.skipped.first, UndoOutcome.Skip(name: "new-folder", reason: .modified))

            // 校验实际文件位置与内容：原改名后的文件原封不动，新建目录未被污染
            let newChildA = newParent.appendingPathComponent("new-a.txt")
            let newChildB = newParent.appendingPathComponent("new-sub/new-b.txt")
            try assertEqual(try String(contentsOf: newChildA), "child-a")
            try assertEqual(try String(contentsOf: newChildB), "child-b")
            try assertEqual(try String(contentsOf: extra), "new-file")
            try assertTrue(!fm.fileExists(atPath: childA.path), "子文件绝不能被移入新建的同名目录")
            try assertTrue(!fm.fileExists(atPath: childB.path), "深层子文件绝不能被移入新建的同名子目录")
            try assertEqual(try String(contentsOf: stranger), "stranger")

            // 5. 扁平移动变体（Dest/folder 与 Dest/a.txt 的 original 分别为 folder 与 folder/a.txt）：同样不能误入新建 folder
            let flatRoot = makeTempDirectory()
            defer { try? fm.removeItem(at: flatRoot) }
            let origDir = flatRoot.appendingPathComponent("proj", isDirectory: true)
            let destDir = flatRoot.appendingPathComponent("Dest", isDirectory: true)
            let movedDir = destDir.appendingPathComponent("proj", isDirectory: true)
            let movedFile = destDir.appendingPathComponent("doc.txt")
            try fm.createDirectory(at: movedDir, withIntermediateDirectories: true)
            try Data("doc-content".utf8).write(to: movedFile)
            guard let dirFp = FileFingerprint.capture(movedDir),
                  let fileFp = FileFingerprint.capture(movedFile) else {
                throw TestFailure(message: "指纹获取失败")
            }
            // 修改已移动的目录指纹，并在原位置新建同名目录
            try Data("changed".utf8).write(to: movedDir.appendingPathComponent("added.txt"))
            try fm.createDirectory(at: origDir, withIntermediateDirectories: true)

            let flatRecord = UndoRecord(
                kind: .move,
                name: "Dest",
                items: [
                    UndoRecord.Item(current: movedFile, original: origDir.appendingPathComponent("doc.txt"), fingerprint: fileFp),
                    UndoRecord.Item(current: movedDir, original: origDir, fingerprint: dirFp),
                ],
                cutQueueBefore: nil,
                finderSnapshot: nil
            )
            let flatOutcome = UndoExecutor.run(flatRecord, trash: { _ in })
            try assertEqual(flatOutcome.status, .failure)
            try assertTrue(flatOutcome.undone.isEmpty)
            try assertEqual(try String(contentsOf: movedFile), "doc-content", "子文件应保留在 Dest 中")
            try assertTrue(!fm.fileExists(atPath: origDir.appendingPathComponent("doc.txt").path), "不能误移入新建目录")
        }

        runTest("撤销异常：批量撤销中回滚失败与异地恢复不被普通失败掩盖且明确告知路径与恢复方式") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }

            // 项 0：普通失败（操作后被修改），故意排在最前
            let firstCurr = dir.appendingPathComponent("first-new.txt")
            let firstOrig = dir.appendingPathComponent("first.txt")
            try Data("v1".utf8).write(to: firstCurr)
            guard let firstFp = FileFingerprint.capture(firstCurr) else { throw TestFailure(message: "指纹失败") }
            try Data("v1-modified".utf8).write(to: firstCurr)

            // 项 1、项 2：两阶段撤销提交失败且回滚也失败，遗留隐藏临时文件
            let secondCurr = dir.appendingPathComponent("SECOND.txt")
            let secondOrig = dir.appendingPathComponent("second.txt")
            let thirdCurr = dir.appendingPathComponent("THIRD.txt")
            let thirdOrig = dir.appendingPathComponent("third.txt")
            try Data("secret-2".utf8).write(to: secondCurr)
            try Data("secret-3".utf8).write(to: thirdCurr)
            guard let secondFp = FileFingerprint.capture(secondCurr),
                  let thirdFp = FileFingerprint.capture(thirdCurr) else { throw TestFailure(message: "指纹失败") }

            // 项 3：提交失败且原位置被占用，回滚到可见编号名且不覆盖占用文件
            let fourthCurr = dir.appendingPathComponent("FOURTH.txt")
            let fourthOrig = dir.appendingPathComponent("fourth.txt")
            try Data("secret-4".utf8).write(to: fourthCurr)
            guard let fourthFp = FileFingerprint.capture(fourthCurr) else { throw TestFailure(message: "指纹失败") }

            var fourthTempName: String?
            let mockFM = FailingMoveFileManager()
            mockFM.beforeMove = { src, dst in
                if src.lastPathComponent == "FOURTH.txt" && dst.lastPathComponent.hasPrefix(".finderright-undo-") {
                    fourthTempName = dst.lastPathComponent
                }
            }
            mockFM.failMove = { src, dst in
                if let name = fourthTempName, src.lastPathComponent == name && dst.lastPathComponent == "fourth.txt" {
                    try? Data("occupier-4".utf8).write(to: fourthCurr)
                    return NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES), userInfo: [NSLocalizedDescriptionKey: "模拟权限失败"])
                }
                if src.lastPathComponent.hasPrefix(".finderright-undo-"), src.lastPathComponent != fourthTempName {
                    return NSError(domain: NSPOSIXErrorDomain, code: Int(EIO), userInfo: [NSLocalizedDescriptionKey: "模拟磁盘错误"])
                }
                return nil
            }

            let record = UndoRecord(
                kind: .rename,
                name: "",
                items: [
                    UndoRecord.Item(current: firstCurr, original: firstOrig, fingerprint: firstFp),
                    UndoRecord.Item(current: secondCurr, original: secondOrig, fingerprint: secondFp),
                    UndoRecord.Item(current: thirdCurr, original: thirdOrig, fingerprint: thirdFp),
                    UndoRecord.Item(current: fourthCurr, original: fourthOrig, fingerprint: fourthFp),
                ],
                cutQueueBefore: nil,
                finderSnapshot: nil
            )
            let outcome = UndoExecutor.run(record, fileManager: mockFM, trash: { _ in })
            try assertEqual(outcome.status, .failure)
            try assertEqual(outcome.skipped.count, 4)

            // 校验实际文件与内容：临时文件完好保留，占用文件未被覆盖，异地恢复文件完好
            guard case .rollbackFailed(_, _, let temp2) = outcome.skipped[1].reason,
                  case .rollbackFailed(_, _, let temp3) = outcome.skipped[2].reason,
                  case .restoredToAlternate(_, let restored4) = outcome.skipped[3].reason else {
                throw TestFailure(message: "跳过原因未正确区分严重级别：\(outcome.skipped)")
            }
            try assertEqual(try String(contentsOf: temp2), "secret-2", "项 1 临时文件内容应完好")
            try assertEqual(try String(contentsOf: temp3), "secret-3", "项 2 临时文件内容应完好")
            try assertEqual(try String(contentsOf: fourthCurr), "occupier-4", "绝不能覆盖占位的外部文件")
            try assertEqual(try String(contentsOf: restored4), "secret-4", "项 3 应安全恢复到可见编号名")
            try assertEqual(outcome.primaryRecoveryLocation?.standardizedFileURL, dir.standardizedFileURL)

            // 校验中文提示：不被第 0 项普通 .modified 掩盖，展示实际路径与恢复提示
            let id: (String) -> String = { $0 }
            let zhFeedback = UndoText.feedback(for: record, outcome: outcome, localize: id)
            try assertTrue(zhFeedback.contains("SECOND.txt") && zhFeedback.contains(temp2.path) && zhFeedback.contains("⇧⌘."),
                           "提示必须优先展示回滚失败的实际路径与恢复方式：\(zhFeedback)")
            try assertTrue(zhFeedback.contains("另有 1 项恢复失败"), "多项回滚失败应明确提示查看操作历史：\(zhFeedback)")
            try assertTrue(!zhFeedback.hasPrefix("无法撤销：“first-new.txt”"), "普通失败不能掩盖回滚失败：\(zhFeedback)")

            // 校验操作历史完整详情：保留所有临时路径与异地恢复路径，且按严重程度降序排列
            guard let zhDetails = UndoText.failureDetails(for: record, outcome: outcome, localize: id) else {
                throw TestFailure(message: "操作历史失败详情不应为空")
            }
            try assertTrue(zhDetails.contains(temp2.path) && zhDetails.contains(temp3.path) && zhDetails.contains(restored4.path),
                           "操作历史应保留全部遗留文件与异地恢复路径：\(zhDetails)")
            let lines = zhDetails.split(separator: "\n").map(String.init)
            try assertEqual(lines.count, 5, "首行摘要 + 4 条明细：\(lines)")
            try assertTrue(lines[1].contains("SECOND.txt") && lines[2].contains("THIRD.txt")
                           && lines[3].contains("FOURTH.txt") && lines[4].contains("first-new.txt"),
                           "明细应按回滚失败 > 异地恢复 > 普通跳过排序：\(lines)")

            // 校验操作历史摘要页直接露出遗留文件路径，而不是退回通用错误文案
            let opRecord = OperationRecord(kind: .undo, subject: "批量重命名（4 项）", failure: zhDetails, location: outcome.primaryRecoveryLocation)
            let summary = OperationHistoryPresentation.failureSummary(opRecord)
            try assertTrue(summary.contains(temp2.path) && summary.contains("⇧⌘."),
                           "操作历史摘要应直接提示遗留文件路径与恢复方法：\(summary)")

            // 校验英文文案同样优先暴露回滚失败路径与恢复方式
            let enMap: [String: String] = [
                "无法撤销：%@": "Couldn’t undo: %@",
                "“%@”：%@": "“%@”: %@",
                "“%@”在操作后被修改": "“%@” was changed afterwards",
                "%@（原位置已被占用，文件已安全恢复到“%@”）": "%1$@ (original location was occupied; file was safely restored to “%2$@”)",
                "%@（恢复失败：%@；文件暂存于隐藏临时路径“%@”，请在访达按 ⇧⌘. 显示隐藏文件后手动改回原名）": "%1$@ (rollback failed: %2$@; file remains at hidden temporary path “%3$@” — press ⇧⌘. in Finder to show hidden files and rename it manually)",
                "等 %d 项（另有 %d 项恢复失败，请查看操作历史）": " and %1$d more (%2$d more failed to roll back — see Operation History for full paths)",
                "等 %d 项": " and %d more",
            ]
            let enFeedback = UndoText.feedback(for: record, outcome: outcome, localize: { enMap[$0] ?? $0 })
            try assertTrue(enFeedback.contains("rollback failed") && enFeedback.contains(temp2.path) && enFeedback.contains("⇧⌘."),
                           "英文提示应完整展示回滚失败路径与恢复方式：\(enFeedback)")

            // 校验仅有「普通失败 + 异地恢复」时，也优先展示异地恢复而非普通失败
            let relocatedOnlyOutcome = UndoOutcome(skipped: [outcome.skipped[0], outcome.skipped[3]])
            let relocatedFeedback = UndoText.feedback(for: record, outcome: relocatedOnlyOutcome, localize: id)
            try assertTrue(relocatedFeedback.contains("FOURTH.txt") && relocatedFeedback.contains(restored4.path),
                           "异地恢复应优先于普通失败展示：\(relocatedFeedback)")
        }

        runTest("批量重命名：子文件回滚失败或异地恢复后父目录改名成功，失败详情路径同步指向新父目录") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let fm = FileManager.default

            let parent = root.appendingPathComponent("folder", isDirectory: true)
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            let childTemp = parent.appendingPathComponent("a.txt")
            let childReloc = parent.appendingPathComponent("b.txt")
            try Data("secret-temp".utf8).write(to: childTemp)
            try Data("secret-reloc".utf8).write(to: childReloc)

            var tempAName: String?
            var tempBName: String?
            let mockFM = FailingMoveFileManager()
            mockFM.beforeMove = { src, dst in
                if src.lastPathComponent == "a.txt" && dst.lastPathComponent.hasPrefix(".finderright-rename-") {
                    tempAName = dst.lastPathComponent
                } else if src.lastPathComponent == "b.txt" && dst.lastPathComponent.hasPrefix(".finderright-rename-") {
                    tempBName = dst.lastPathComponent
                }
            }
            mockFM.failMove = { src, dst in
                if let name = tempAName, src.lastPathComponent == name {
                    // 子文件 a.txt 提交与回滚均失败，滞留隐藏临时文件
                    return NSError(domain: NSPOSIXErrorDomain, code: Int(EIO), userInfo: [NSLocalizedDescriptionKey: "模拟磁盘错误"])
                }
                if let name = tempBName, src.lastPathComponent == name && dst.lastPathComponent == "new-b.txt" {
                    // 子文件 b.txt 提交失败且原名被占用，回滚到备用编号名 b 1.txt
                    try? Data("occupier-b".utf8).write(to: childReloc)
                    return NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES), userInfo: [NSLocalizedDescriptionKey: "模拟提交失败"])
                }
                return nil
            }

            let plan = BatchRename.plan(items: [parent, childTemp, childReloc], rule: .affix(prefix: "new-", suffix: ""))
            let result = BatchRename.apply(plan, fileManager: mockFM)

            let newParent = root.appendingPathComponent("new-folder", isDirectory: true)
            try assertEqual(result.renamed.count, 1)
            try assertEqual(result.renamed[0].to.standardizedFileURL.path, newParent.standardizedFileURL.path)
            try assertEqual(result.failures.count, 2)

            guard let actualTempAName = tempAName else {
                throw TestFailure(message: "未捕获到子文件 a.txt 的临时文件名")
            }
            let expectedTempAPath = newParent.appendingPathComponent(actualTempAName).standardizedFileURL
            let expectedRelocBPath = newParent.appendingPathComponent("b 1.txt").standardizedFileURL
            let staleTempAPath = parent.appendingPathComponent(actualTempAName).standardizedFileURL.path
            let staleRelocBPath = parent.appendingPathComponent("b 1.txt").standardizedFileURL.path

            guard let failA = result.failures.first(where: { $0.name == "a.txt" }),
                  let failB = result.failures.first(where: { $0.name == "b.txt" }) else {
                throw TestFailure(message: "缺少预期失败项：\(result.failures)")
            }
            try assertTrue(failA.reason.contains(expectedTempAPath.path) && !failA.reason.contains(staleTempAPath),
                           "子文件隐藏临时路径应更新为新父目录：\(failA.reason)")
            try assertTrue(failB.reason.contains(expectedRelocBPath.path) && !failB.reason.contains(staleRelocBPath),
                           "子文件备用恢复路径应更新为新父目录：\(failB.reason)")

            // 验证最终磁盘文件存在性与内容完全一致
            try assertTrue(fm.fileExists(atPath: expectedTempAPath.path), "新父目录下的隐藏临时文件应存在")
            try assertEqual(try String(contentsOf: expectedTempAPath), "secret-temp")
            try assertTrue(fm.fileExists(atPath: expectedRelocBPath.path), "新父目录下的备用恢复文件应存在")
            try assertEqual(try String(contentsOf: expectedRelocBPath), "secret-reloc")
            try assertEqual(try String(contentsOf: newParent.appendingPathComponent("b.txt")), "occupier-b", "占用文件不得被覆盖")
        }

        runTest("批量重命名：子文件改名成功后父目录回滚到备用编号名，子项 result.renamed.to 与磁盘实际路径一致") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let fm = FileManager.default

            let parent = root.appendingPathComponent("folder", isDirectory: true)
            let sub = parent.appendingPathComponent("sub", isDirectory: true)
            try fm.createDirectory(at: sub, withIntermediateDirectories: true)
            let childA = parent.appendingPathComponent("a.txt")
            let childB = sub.appendingPathComponent("b.txt")
            try Data("child-ok".utf8).write(to: childA)
            try Data("grandchild-ok".utf8).write(to: childB)

            var parentTempName: String?
            let mockFM = FailingMoveFileManager()
            mockFM.beforeMove = { src, dst in
                if src.lastPathComponent == "folder" && dst.lastPathComponent.hasPrefix(".finderright-rename-") {
                    parentTempName = dst.lastPathComponent
                }
            }
            mockFM.failMove = { src, dst in
                if let name = parentTempName, src.lastPathComponent == name && dst.lastPathComponent == "new-folder" {
                    // 父目录提交失败且原目录名被外部文件占用，迫使父目录回滚到备用编号名 folder 1
                    try? Data("occupier-folder".utf8).write(to: parent)
                    return NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES), userInfo: [NSLocalizedDescriptionKey: "模拟父目录提交失败"])
                }
                return nil
            }

            let plan = BatchRename.plan(items: [parent, sub, childA, childB], rule: .affix(prefix: "new-", suffix: ""))
            let result = BatchRename.apply(plan, fileManager: mockFM)

            let relocatedParent = root.appendingPathComponent("folder 1", isDirectory: true)
            let expectedSub = relocatedParent.appendingPathComponent("new-sub", isDirectory: true)
            let expectedA = relocatedParent.appendingPathComponent("new-a.txt")
            let expectedB = expectedSub.appendingPathComponent("new-b.txt")

            try assertEqual(result.failures.count, 1)
            try assertEqual(result.failures[0].name, "folder")
            try assertTrue(result.failures[0].reason.contains(relocatedParent.standardizedFileURL.path),
                           "父目录失败详情应告知备用恢复路径：\(result.failures[0].reason)")

            try assertEqual(result.renamed.count, 3)
            let byFrom = Dictionary(uniqueKeysWithValues: result.renamed.map {
                ($0.from.standardizedFileURL.path, $0.to.standardizedFileURL.path)
            })
            try assertEqual(byFrom[childA.standardizedFileURL.path], expectedA.standardizedFileURL.path)
            try assertEqual(byFrom[sub.standardizedFileURL.path], expectedSub.standardizedFileURL.path)
            try assertEqual(byFrom[childB.standardizedFileURL.path], expectedB.standardizedFileURL.path)

            // 验证磁盘存在性、指纹可捕获（撤销登记有效）及文件内容完好
            for pair in result.renamed {
                try assertTrue(fm.fileExists(atPath: pair.to.path), "返回路径必须在磁盘上存在：\(pair.to.path)")
                try assertTrue(FileFingerprint.capture(pair.to) != nil, "返回路径必须可正常采集指纹：\(pair.to.path)")
            }
            try assertEqual(try String(contentsOf: expectedA), "child-ok")
            try assertEqual(try String(contentsOf: expectedB), "grandchild-ok")
            try assertEqual(try String(contentsOf: parent), "occupier-folder", "占位的外部文件绝不能被覆盖")
        }

        runTest("撤销重命名：父目录回滚到备用编号名且原位置被外部同名目录占用时，撤销在备用目录内恢复原名而不移入外部目录") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let fm = FileManager.default

            // 场景 1：外层目录 outer 改名失败且原位置被外部新建目录 outer 占用，回滚到 outer 1；内层子目录与子文件均改名成功
            let outer = root.appendingPathComponent("outer", isDirectory: true)
            let sub = outer.appendingPathComponent("sub", isDirectory: true)
            try fm.createDirectory(at: sub, withIntermediateDirectories: true)
            let innerFile = outer.appendingPathComponent("inner.txt")
            let deepFile = sub.appendingPathComponent("deep.txt")
            try Data("inner-content".utf8).write(to: innerFile)
            try Data("deep-content".utf8).write(to: deepFile)

            var outerTempName: String?
            let mockFM1 = FailingMoveFileManager()
            mockFM1.beforeMove = { src, dst in
                if src.lastPathComponent == "outer" && dst.lastPathComponent.hasPrefix(".finderright-rename-") {
                    outerTempName = dst.lastPathComponent
                }
            }
            mockFM1.failMove = { src, dst in
                if let name = outerTempName, src.lastPathComponent == name && dst.lastPathComponent == "new-outer" {
                    // 外部在原位置新建同名目录 outer 并放入无关文件
                    try? fm.createDirectory(at: outer, withIntermediateDirectories: true)
                    try? Data("stranger-outer".utf8).write(to: outer.appendingPathComponent("stranger.txt"))
                    return NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES), userInfo: [NSLocalizedDescriptionKey: "模拟父目录改名失败"])
                }
                return nil
            }

            let plan1 = BatchRename.plan(items: [outer, sub, innerFile, deepFile], rule: .affix(prefix: "new-", suffix: ""))
            let res1 = BatchRename.apply(plan1, fileManager: mockFM1)
            let outer1 = root.appendingPathComponent("outer 1", isDirectory: true)

            try assertEqual(res1.failures.count, 1)
            try assertEqual(res1.renamed.count, 3)

            // 区分原始路径 from、当前磁盘路径 to 与撤销恢复目标 undoOriginal
            let byFrom1 = Dictionary(uniqueKeysWithValues: res1.renamed.map { ($0.from.standardizedFileURL.path, $0) })
            try assertEqual(byFrom1[innerFile.standardizedFileURL.path]?.to.standardizedFileURL.path,
                            outer1.appendingPathComponent("new-inner.txt").standardizedFileURL.path)
            try assertEqual(byFrom1[innerFile.standardizedFileURL.path]?.undoOriginal.standardizedFileURL.path,
                            outer1.appendingPathComponent("inner.txt").standardizedFileURL.path)
            try assertEqual(byFrom1[sub.standardizedFileURL.path]?.undoOriginal.standardizedFileURL.path,
                            outer1.appendingPathComponent("sub").standardizedFileURL.path)
            try assertEqual(byFrom1[deepFile.standardizedFileURL.path]?.undoOriginal.standardizedFileURL.path,
                            outer1.appendingPathComponent("sub/deep.txt").standardizedFileURL.path)

            // 按 FinderRightService 撤销登记方式构造 UndoRecord 并实际执行 UndoExecutor
            let undoItems1 = try res1.renamed.map { pair -> UndoRecord.Item in
                guard let fp = FileFingerprint.capture(pair.to) else {
                    throw TestFailure(message: "无法采集重命名后指纹：\(pair.to.path)")
                }
                return UndoRecord.Item(current: pair.to, original: pair.undoOriginal, fingerprint: fp)
            }
            let undoOutcome1 = UndoExecutor.run(
                UndoRecord(kind: .rename, name: "", items: undoItems1, cutQueueBefore: nil, finderSnapshot: nil),
                trash: { _ in throw TestFailure(message: "不应进废纸篓") }
            )
            try assertEqual(undoOutcome1.status, .success, "撤销应在 outer 1 内成功恢复原文件名：\(undoOutcome1.skipped)")
            try assertEqual(try String(contentsOf: outer1.appendingPathComponent("inner.txt")), "inner-content")
            try assertEqual(try String(contentsOf: outer1.appendingPathComponent("sub/deep.txt")), "deep-content")
            try assertTrue(!fm.fileExists(atPath: outer1.appendingPathComponent("new-inner.txt").path))
            try assertTrue(!fm.fileExists(atPath: outer1.appendingPathComponent("new-sub").path))
            // 外部新建的同名目录 outer 必须完全不受影响
            try assertEqual(try fm.contentsOfDirectory(atPath: outer.path), ["stranger.txt"])
            try assertEqual(try String(contentsOf: outer.appendingPathComponent("stranger.txt")), "stranger-outer")

            // 场景 2：多层混合嵌套 —— 外层 grand 改名成功、中间层 mid 改名失败并被外部同名目录占用而回滚到 mid 1、最内层 leaf.txt 改名成功
            let root2 = makeTempDirectory()
            defer { try? fm.removeItem(at: root2) }
            let grand = root2.appendingPathComponent("grand", isDirectory: true)
            let mid = grand.appendingPathComponent("mid", isDirectory: true)
            try fm.createDirectory(at: mid, withIntermediateDirectories: true)
            let leaf = mid.appendingPathComponent("leaf.txt")
            try Data("leaf-content".utf8).write(to: leaf)

            var midTempName: String?
            let mockFM2 = FailingMoveFileManager()
            mockFM2.beforeMove = { src, dst in
                if src.lastPathComponent == "mid" && dst.lastPathComponent.hasPrefix(".finderright-rename-") {
                    midTempName = dst.lastPathComponent
                }
            }
            mockFM2.failMove = { src, dst in
                if let name = midTempName, src.lastPathComponent == name && dst.lastPathComponent == "new-mid" {
                    try? fm.createDirectory(at: mid, withIntermediateDirectories: true)
                    try? Data("stranger-mid".utf8).write(to: mid.appendingPathComponent("stranger-mid.txt"))
                    return NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES), userInfo: [NSLocalizedDescriptionKey: "模拟中间目录改名失败"])
                }
                return nil
            }

            let plan2 = BatchRename.plan(items: [grand, mid, leaf], rule: .affix(prefix: "new-", suffix: ""))
            let res2 = BatchRename.apply(plan2, fileManager: mockFM2)
            try assertEqual(res2.failures.count, 1)
            try assertEqual(res2.renamed.count, 2) // grand 与 leaf 成功

            let undoItems2 = try res2.renamed.map { pair -> UndoRecord.Item in
                guard let fp = FileFingerprint.capture(pair.to) else {
                    throw TestFailure(message: "无法采集指纹：\(pair.to.path)")
                }
                return UndoRecord.Item(current: pair.to, original: pair.undoOriginal, fingerprint: fp)
            }
            let undoOutcome2 = UndoExecutor.run(
                UndoRecord(kind: .rename, name: "", items: undoItems2, cutQueueBefore: nil, finderSnapshot: nil),
                trash: { _ in throw TestFailure(message: "不应进废纸篓") }
            )
            try assertEqual(undoOutcome2.status, .success, "多层混合嵌套撤销应恢复 grand 并在 mid 1 内恢复 leaf.txt：\(undoOutcome2.skipped)")
            let restoredLeaf = grand.appendingPathComponent("mid 1/leaf.txt")
            try assertEqual(try String(contentsOf: restoredLeaf), "leaf-content")
            try assertTrue(!fm.fileExists(atPath: grand.appendingPathComponent("mid 1/new-leaf.txt").path))
            try assertTrue(!fm.fileExists(atPath: root2.appendingPathComponent("new-grand").path))
            // 外部占位的 grand/mid 必须完好且未混入 leaf.txt
            try assertEqual(try fm.contentsOfDirectory(atPath: mid.path), ["stranger-mid.txt"])
            try assertEqual(try String(contentsOf: mid.appendingPathComponent("stranger-mid.txt")), "stranger-mid")
        }

        runTest("批量重命名：序号起始值接近 Int.max 或负数时不溢出崩溃") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let urls = ["a.txt", "b.txt", "c.txt"].map { dir.appendingPathComponent($0) }
            for url in urls { try Data().write(to: url) }

            let overflowPlan = BatchRename.plan(items: urls, rule: .sequence(text: "n-", start: Int.max, digits: 0))
            try assertEqual(
                overflowPlan.map(\.newName),
                ["n-9223372036854775807.txt", "n-9223372036854775808.txt", "n-9223372036854775809.txt"]
            )
            try assertTrue(overflowPlan.allSatisfy { $0.problem == nil })

            let negPlan = BatchRename.plan(items: urls, rule: .sequence(text: "k", start: -1, digits: 3))
            try assertEqual(negPlan.map(\.newName), ["k-001.txt", "k000.txt", "k001.txt"])

            let hugeDigitsPlan = BatchRename.plan(items: [urls[0]], rule: .sequence(text: "", start: 1, digits: Int.max))
            try assertEqual(hugeDigitsPlan[0].problem, .invalidName, "超大位数应标为非法名称而非内存爆炸")
        }

        runTest("批量重命名：普通带点目录保留全名，文件包保留扩展名") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let folder = dir.appendingPathComponent("v1.0")
            let bundle = dir.appendingPathComponent("Demo.app")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
            let planned = BatchRename.plan(items: [folder, bundle], rule: .affix(prefix: "", suffix: "-new"))
            let bySource = Dictionary(uniqueKeysWithValues: planned.map { ($0.source.lastPathComponent, $0.newName) })
            try assertEqual(bySource["v1.0"], "v1.0-new")
            try assertEqual(bySource["Demo.app"], "Demo-new.app")
        }

        runTest("文件传输：批量移动/复制部分源文件不存在时计入失败而不记为全部成功") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let srcDir = root.appendingPathComponent("src", isDirectory: true)
            let dstDir = root.appendingPathComponent("dst", isDirectory: true)
            try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)

            let existing = srcDir.appendingPathComponent("ok.txt")
            let missing = srcDir.appendingPathComponent("gone.txt")
            try Data("hello".utf8).write(to: existing)

            // 1. 批量复制：1 存在 + 1 不存在
            let copyRes = FileTransferBatch.execute(
                sourcePaths: [existing.path, missing.path],
                destDir: dstDir,
                mode: .copy,
                missingSourceMessage: "源文件不存在",
                destinationInsideSourceMessage: "不能放进它自身内部"
            )
            try assertEqual(copyRes.done.count, 1)
            try assertEqual(copyRes.failed, 1)
            try assertEqual(copyRes.missing, 1)
            try assertEqual(copyRes.firstError, "源文件不存在")
            try assertTrue(!copyRes.allSourcesMissing(totalCount: 2))

            // 2. 批量移动：1 存在 + 1 不存在
            let moveRes = FileTransferBatch.execute(
                sourcePaths: [existing.path, missing.path],
                destDir: dstDir,
                mode: .move,
                missingSourceMessage: "源文件不存在",
                destinationInsideSourceMessage: "不能放进它自身内部"
            )
            try assertEqual(moveRes.done.count, 1)
            try assertEqual(moveRes.failed, 1)
            try assertEqual(moveRes.missing, 1)
            try assertEqual(moveRes.firstError, "源文件不存在")
            try assertTrue(!moveRes.allSourcesMissing(totalCount: 2))

            // 3. 全部源文件不存在
            let allMissing = FileTransferBatch.execute(
                sourcePaths: [missing.path],
                destDir: dstDir,
                mode: .move,
                missingSourceMessage: "源文件不存在",
                destinationInsideSourceMessage: "不能放进它自身内部"
            )
            try assertTrue(allMissing.allSourcesMissing(totalCount: 1))

            // 4. 悬空符号链接仍按存在处理，可正常移动
            let danglingLink = srcDir.appendingPathComponent("dangling")
            try FileManager.default.createSymbolicLink(atPath: danglingLink.path, withDestinationPath: "/nonexistent/target")
            let linkRes = FileTransferBatch.execute(
                sourcePaths: [danglingLink.path],
                destDir: dstDir,
                mode: .move,
                missingSourceMessage: "源文件不存在",
                destinationInsideSourceMessage: "不能放进它自身内部"
            )
            try assertEqual(linkRes.done.count, 1)
            try assertEqual(linkRes.failed, 0)
            try assertTrue(UniqueName.itemExists(atPath: dstDir.appendingPathComponent("dangling").path))
        }

        runTest("批量重命名：预计算上下文复用、取消中断与实时磁盘冲突检查一致") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let f1 = dir.appendingPathComponent("a2.txt")
            let f2 = dir.appendingPathComponent("a10.txt")
            let folder = dir.appendingPathComponent("v1.0", isDirectory: true)
            try Data("1".utf8).write(to: f1)
            try Data("2".utf8).write(to: f2)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

            let items = [f2, folder, f1]
            let prepared = BatchRename.prepare(items: items)
            let rules: [BatchRenameRule] = [
                .replace(find: "a", with: "b", regex: false),
                .affix(prefix: "pre-", suffix: "-suf"),
                .sequence(text: "item-", start: 1, digits: 3),
                .date(format: "yyyy-MM-dd", atStart: true),
                .letterCase(.upper),
            ]
            for rule in rules {
                let fromPrepared = BatchRename.plan(prepared: prepared, rule: rule)
                let direct = BatchRename.plan(items: items, rule: rule)
                try assertEqual(fromPrepared, direct, "预计算上下文结果应与直接 plan 完全一致")
            }

            try assertNil(BatchRename.plan(prepared: prepared, rule: .affix(prefix: "x-", suffix: ""), isCancelled: { true }))

            // prepare 之后磁盘新增同名文件：复用 prepared 仍应实时检测到 .exists 冲突
            try Data("external".utf8).write(to: dir.appendingPathComponent("b2.txt"))
            let withConflict = BatchRename.plan(prepared: prepared, rule: .replace(find: "a", with: "b", regex: false))
            let b2Entry = withConflict?.first(where: { $0.source == f1 })
            try assertEqual(b2Entry?.problem, .exists, "prepare 后新增的外部同名文件应实时检出 .exists 冲突")
        }

        runTest("批量重命名：字符级 Diff 覆盖无改动、插入删除、大小写、序号、多处分离替换、重复字符与多字形簇") {
            func verifyInvariants(_ oldName: String, _ newName: String) throws -> BatchRenameNameDiff {
                let diff = BatchRename.diff(oldName: oldName, newName: newName)
                try assertEqual(diff.oldSegments.map(\.text).joined(), oldName, "旧名片段应精确拼回原名")
                try assertEqual(diff.newSegments.map(\.text).joined(), newName, "新名片段应精确拼回新名")
                try assertTrue(diff.oldSegments.allSatisfy { $0.kind != .added }, "旧名侧不应含新增片段")
                try assertTrue(diff.newSegments.allSatisfy { $0.kind != .removed }, "新名侧不应含删除片段")
                return diff
            }

            // 1. 无改动
            let same = try verifyInvariants("report.pdf", "report.pdf")
            try assertEqual(same.oldSegments, [.init(text: "report.pdf", kind: .unchanged)])
            try assertEqual(same.newSegments, [.init(text: "report.pdf", kind: .unchanged)])

            // 2. 纯插入与纯删除
            let inserted = try verifyInvariants("photo.jpg", "2026_photo_final.jpg")
            try assertEqual(inserted.oldSegments, [.init(text: "photo.jpg", kind: .unchanged)])
            try assertEqual(inserted.newSegments, [
                .init(text: "2026_", kind: .added),
                .init(text: "photo", kind: .unchanged),
                .init(text: "_final", kind: .added),
                .init(text: ".jpg", kind: .unchanged),
            ])
            let deleted = try verifyInvariants("draft_report_old.txt", "report.txt")
            try assertEqual(deleted.oldSegments, [
                .init(text: "draft_", kind: .removed),
                .init(text: "report", kind: .unchanged),
                .init(text: "_old", kind: .removed),
                .init(text: ".txt", kind: .unchanged),
            ])
            try assertEqual(deleted.newSegments, [.init(text: "report.txt", kind: .unchanged)])

            // 3. 多处分离变更之间保留未修改文字（不能把整个中间段标亮）
            let multi = try verifyInvariants("archive.2025.old.tar.gz", "archive.2026.new.tar.gz")
            try assertEqual(multi.oldSegments, [
                .init(text: "archive.202", kind: .unchanged),
                .init(text: "5", kind: .removed),
                .init(text: ".", kind: .unchanged),
                .init(text: "old", kind: .removed),
                .init(text: ".tar.gz", kind: .unchanged),
            ])
            try assertEqual(multi.newSegments, [
                .init(text: "archive.202", kind: .unchanged),
                .init(text: "6", kind: .added),
                .init(text: ".", kind: .unchanged),
                .init(text: "new", kind: .added),
                .init(text: ".tar.gz", kind: .unchanged),
            ])
            let multiWord = try verifyInvariants("report_2025_client_draft.pdf", "report_2026_client_final.pdf")
            try assertTrue(multiWord.oldSegments.contains(.init(text: "_client_", kind: .unchanged)),
                           "两处分离变更之间未修改的单词应保持 unchanged")

            // 4. 大小写与序号
            let letterCase = try verifyInvariants("Alpha_01.txt", "alpha_01.txt")
            try assertEqual(letterCase.oldSegments, [
                .init(text: "A", kind: .removed),
                .init(text: "lpha_01.txt", kind: .unchanged),
            ])
            try assertEqual(letterCase.newSegments, [
                .init(text: "a", kind: .added),
                .init(text: "lpha_01.txt", kind: .unchanged),
            ])
            _ = try verifyInvariants("IMG_9981.HEIC", "trip_001.HEIC")

            // 5. 重复字符对齐确定性
            let rep1 = try verifyInvariants("aaabaaa.txt", "aabaa.txt")
            let rep2 = BatchRename.diff(oldName: "aaabaaa.txt", newName: "aabaa.txt")
            try assertEqual(rep1, rep2, "重复字符对齐结果必须确定一致")
            try assertTrue(rep1.oldSegments.contains(.init(text: "b", kind: .unchanged)))

            // 6. 中文、组合音标与家庭 emoji（完整 Character 字形簇不被拆断）
            let cn = try verifyInvariants("产品设计稿_第一版.sketch", "产品设计稿_定稿版.sketch")
            try assertTrue(cn.oldSegments.contains(.init(text: "产品设计稿_", kind: .unchanged)))
            try assertTrue(cn.oldSegments.contains(.init(text: "第一", kind: .removed)))
            try assertTrue(cn.newSegments.contains(.init(text: "定稿", kind: .added)))

            let combiningOld = "cafe\u{0301}_draft.txt"
            let combiningNew = "cafe\u{0301}_final.txt"
            let combiningDiff = try verifyInvariants(combiningOld, combiningNew)
            try assertTrue(combiningDiff.oldSegments.first == .init(text: "cafe\u{0301}_", kind: .unchanged),
                           "组合音标 e+◌́ 应作为完整字形簇保持未变")

            let emojiOld = "合影_👨‍👩‍👧‍👦_2025.png"
            let emojiNew = "合影_👨‍👩‍👧‍👦_2026.png"
            let emojiDiff = try verifyInvariants(emojiOld, emojiNew)
            try assertTrue(emojiDiff.oldSegments.first == .init(text: "合影_👨‍👩‍👧‍👦_202", kind: .unchanged),
                           "家庭 emoji 应作为单个完整 Character 保持未变")
            try assertTrue(emojiDiff.oldSegments.contains(.init(text: "5", kind: .removed)))
            try assertTrue(emojiDiff.newSegments.contains(.init(text: "6", kind: .added)))
        }

        runTest("撤销指纹：大目录批量采集与流式早退校验覆盖符号链接、增删改及浅指纹拒绝") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let fm = FileManager.default

            let tree = root.appendingPathComponent("tree", isDirectory: true)
            let sub = tree.appendingPathComponent("sub", isDirectory: true)
            try fm.createDirectory(at: sub, withIntermediateDirectories: true)
            let f1 = tree.appendingPathComponent("one.txt")
            let f2 = sub.appendingPathComponent("two.txt")
            let link = tree.appendingPathComponent("link-one")
            let dangling = tree.appendingPathComponent("dangling-link")
            try Data("hello".utf8).write(to: f1)
            try Data("world".utf8).write(to: f2)
            try fm.createSymbolicLink(at: link, withDestinationURL: f1)
            try fm.createSymbolicLink(atPath: dangling.path, withDestinationPath: "/nonexistent-fr-target")

            guard let fp = FileFingerprint.capture(tree) else {
                throw TestFailure(message: "目录树指纹采集失败")
            }
            try assertEqual(fp.validateOnDisk(at: tree), .matched, "未变更目录树应流式校验通过")

            // 浅指纹（目录 descendants 为 nil）不得误判为匹配
            guard let shallow = FileFingerprint.captureIdentity(tree) else {
                throw TestFailure(message: "浅指纹采集失败")
            }
            try assertEqual(shallow.validateOnDisk(at: tree), .modified, "浅目录指纹应被拒绝")

            // 修改深层文件内容 -> .modified
            try Data("world-edited".utf8).write(to: f2)
            try assertEqual(fp.validateOnDisk(at: tree), .modified, "深层文件修改应检出 .modified")

            // 重新采样后新增子文件 -> .modified
            guard let fp2 = FileFingerprint.capture(tree) else { throw TestFailure(message: "重采失败") }
            try assertEqual(fp2.validateOnDisk(at: tree), .matched)
            let extra = sub.appendingPathComponent("extra.txt")
            try Data("x".utf8).write(to: extra)
            try assertEqual(fp2.validateOnDisk(at: tree), .modified, "新增子文件应检出 .modified")

            // 删除新增文件恢复原状后删掉原文件 -> .modified
            try fm.removeItem(at: extra)
            try fm.removeItem(at: f1)
            try assertEqual(fp2.validateOnDisk(at: tree), .modified, "缺失子文件应检出 .modified")

            // 整个目录移除 -> .missing
            try fm.removeItem(at: tree)
            try assertEqual(fp2.validateOnDisk(at: tree), .missing, "已删目录应返回 .missing")
        }

        runTest("撤销指纹：不支持 getattrlistbulk 时的兼容回退路径与无权限目录安全拒绝") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let fm = FileManager.default

            let tree = root.appendingPathComponent("compat-tree", isDirectory: true)
            let sub = tree.appendingPathComponent("nested", isDirectory: true)
            try fm.createDirectory(at: sub, withIntermediateDirectories: true)
            let f1 = tree.appendingPathComponent("alpha.txt")
            let f2 = sub.appendingPathComponent("beta.txt")
            let link = tree.appendingPathComponent("sym")
            let dangling = tree.appendingPathComponent("dangling")
            try Data("hello".utf8).write(to: f1)
            try Data("world".utf8).write(to: f2)
            try fm.createSymbolicLink(at: link, withDestinationURL: f1)
            try fm.createSymbolicLink(atPath: dangling.path, withDestinationPath: "/nonexistent-compat-target")

            guard let bulkFP = FileFingerprint.capture(tree),
                  let compatFP = FileFingerprint.captureUsingCompatibleFallback(tree) else {
                throw TestFailure(message: "快路径与兼容回退路径均应成功采集")
            }
            try assertEqual(compatFP, bulkFP, "兼容回退路径采集结果必须与 getattrlistbulk 快路径完全一致")
            try assertEqual(compatFP.validateOnDiskUsingCompatibleFallback(at: tree), .matched)
            try assertEqual(bulkFP.validateOnDiskUsingCompatibleFallback(at: tree), .matched)

            // 兼容路径下修改深层文件应立即检出 .modified
            try Data("changed".utf8).write(to: f2)
            try assertEqual(compatFP.validateOnDiskUsingCompatibleFallback(at: tree), .modified)

            // 不可读子目录（无权限）：采集必须返回 nil，流式校验必须拒绝（.modified）
            guard let refreshed = FileFingerprint.captureUsingCompatibleFallback(tree) else {
                throw TestFailure(message: "重采失败")
            }
            try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: sub.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sub.path) }
            try assertNil(FileFingerprint.capture(tree), "无权限子目录快路径必须拒绝采集")
            try assertNil(FileFingerprint.captureUsingCompatibleFallback(tree), "无权限子目录兼容回退必须拒绝采集")
            try assertEqual(refreshed.validateOnDisk(at: tree), .modified, "无权限子目录快路径校验必须拒绝撤销")
            try assertEqual(refreshed.validateOnDiskUsingCompatibleFallback(at: tree), .modified, "无权限子目录兼容回退校验必须拒绝撤销")
        }
    }
}
