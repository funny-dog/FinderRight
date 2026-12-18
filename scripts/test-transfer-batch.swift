import Foundation
import Combine
import FinderRightKit

// MARK: - 无头集成测试 Stub（仅满足被测服务编译，不触碰真实系统状态、全局剪贴板或桌面窗口）

enum FinderUndoMenu {
    static func snapshot() -> FinderUndoSnapshot? { nil }
}

final class CutQueueStore {
    func write(_ paths: [String]) throws {}
}

enum CutQueueChangeNotifier {
    static func post() {}
}

final class FinderShortcutInterceptor {
    static let shared = FinderShortcutInterceptor()
    func mirrorCutQueue(_ paths: [String]) {}
}

final class FinderRightService {
    static let transferQueue = DispatchQueue(label: "com.finderright.test.transfer", qos: .userInitiated)
    static let archiveQueue = DispatchQueue(label: "com.finderright.test.archive", qos: .utility)
    static let cutPasteQueue = DispatchQueue(label: "com.finderright.test.cutpaste", qos: .userInitiated)
    static let backgroundJobs = BackgroundJobs()

    let cutQueue = CutQueueStore()

    static func runGuarded(on queue: DispatchQueue, work: @escaping () -> Void) -> Bool {
        backgroundJobs.run(on: queue, work)
    }

    static func exitInProgressResponse(_ req: IPCRequest) -> IPCResponse {
        IPCResponse(id: req.id, success: false, message: "FinderRight 正在退出，请稍后重试")
    }

    static func scheduleRemovalCheck() {}

    static func subject(forPaths paths: [String]) -> String {
        if paths.count == 1, let only = paths.first {
            return URL(fileURLWithPath: only).lastPathComponent
        }
        return "\(paths.count) 个项目"
    }

    func serviceLog(_ message: String) {}
}

// MARK: - 断言与等待辅助

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
    guard condition() else {
        fputs("✗ 断言失败（line \(line)）: \(message)\n", stderr)
        exit(1)
    }
}

private func pumpMain(timeout: TimeInterval = 5.0, until condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }
    expect(condition(), "等待条件超时")
}

// MARK: - 主应用批量传输集成回归检查

@main
struct TransferBatchIntegrationChecks {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FinderRight-transfer-integration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try testConcurrentQueueCancelSecondBatchAndIdempotence(root: root)
        try testHiddenPanelCompletesAndToastSuppression(root: root)
        try testBatchLockedUndoNeverUndoesNewerIdenticalBatch(root: root)
        try testRejectedEnqueueAndUndoStartFailureNeverDeadlocks(root: root)
        try testSelectionPreservedOnAutoRevealAndEscapeSafety(root: root)
        try testAllMissingAndAllSkippedRecordHistoryWithoutOverwritingUndo(root: root)
        try testSingleLargeFileMidCopyCancelAndDecompressCancel(root: root)

        print("✓ 批量传输与解压主应用集成检查全部通过")
    }

    /// 场景 1：两个批次并发入队，取消排队中的第 2 批（不排在 transferQueue 后面）-> 零写入；第 1 批正常完成；重复取消幂等。
    private static func testConcurrentQueueCancelSecondBatchAndIdempotence(root: URL) throws {
        let envDir = root.appendingPathComponent("case1", isDirectory: true)
        let src1 = envDir.appendingPathComponent("src1", isDirectory: true)
        let src2 = envDir.appendingPathComponent("src2", isDirectory: true)
        let dst = envDir.appendingPathComponent("dst", isDirectory: true)
        let stateDir = envDir.appendingPathComponent("state", isDirectory: true)
        for d in [src1, src2, dst, stateDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let b1f1 = src1.appendingPathComponent("b1_1.txt")
        let b1f2 = src1.appendingPathComponent("b1_2.txt")
        let b2f1 = src2.appendingPathComponent("b2_1.txt")
        let b2f2 = src2.appendingPathComponent("b2_2.txt")
        for f in [b1f1, b1f2, b2f1, b2f2] {
            try Data("hello".utf8).write(to: f)
        }

        let queue = DispatchQueue(label: "test.transfer.case1", qos: .userInitiated)
        let undoCenter = UndoCenter(stateDirectory: stateDir)
        let recent = RecentOperations(capacity: 20, storageURL: nil)

        let batch1Started = DispatchSemaphore(value: 0)
        let releaseBatch1 = DispatchSemaphore(value: 0)

        let manager = TransferBatchManager(
            transferQueue: queue,
            undoCenter: undoCenter,
            recentOperations: recent,
            revealDelay: 10.0,
            runGuarded: { q, work in q.async(execute: work); return true },
            captureFingerprint: { url in
                if url.lastPathComponent == "b1_1.txt" {
                    batch1Started.signal()
                    releaseBatch1.wait()
                }
                return FileFingerprint.capture(url)
            },
            finderSnapshotProvider: { nil },
            scheduleRemovalCheck: {},
            onToast: { _, _ in },
            onWarningToast: { _ in },
            logHandler: { _ in }
        )

        guard let id1 = manager.enqueue(sourcePaths: [b1f1.path, b1f2.path], destDir: dst, mode: .copy),
              let id2 = manager.enqueue(sourcePaths: [b2f1.path, b2f2.path], destDir: dst, mode: .copy) else {
            expect(false, "入队不应失败")
            return
        }

        // 等批次 1 卡在第一项的指纹采集中（说明 transferQueue 正在忙，批次 2 在排队）
        expect(batch1Started.wait(timeout: .now() + 3) == .success, "批次 1 应已开始执行")

        // 从主线程立刻取消排队中的批次 2（必须立刻生效，不得阻塞等 transferQueue）
        expect(manager.requestCancel(batchId: id2), "排队中取消应返回 true")
        expect(!manager.requestCancel(batchId: id2), "重复取消应幂等返回 false")

        pumpMain {
            manager.task(for: id2)?.phase == .cancelled
        }
        let task2 = manager.task(for: id2)!
        expect(task2.notStartedCount == 2, "排队取消的批次 2 应全部为未开始")
        expect(task2.completedCount == 0, "排队取消的批次 2 不应有已完成项")
        expect(!FileManager.default.fileExists(atPath: dst.appendingPathComponent("b2_1.txt").path), "批次 2 应零磁盘写入")
        expect(!FileManager.default.fileExists(atPath: dst.appendingPathComponent("b2_2.txt").path), "批次 2 应零磁盘写入")

        // 放行批次 1，验证批次 1 正常完成
        releaseBatch1.signal()
        pumpMain {
            manager.task(for: id1)?.phase == .completed
        }

        let task1 = manager.task(for: id1)!
        expect(task1.completedCount == 2, "批次 1 应完成 2 项")
        expect(task1.undoState == .available(count: 2), "批次 1 应可撤销 2 项")
        expect(recent.records.count == 2, "两批次应各记 1 条历史记录，实际 \(recent.records.count)")
        expect(!manager.requestCancel(batchId: id1), "已完成批次迟到的取消请求必须忽略")
        expect(manager.task(for: id1)?.phase == .completed, "已完成批次绝不可被改为已取消")
    }

    /// 场景 2：窗口隐藏时后台照常完成、登记一次撤销并放行 Toast；面板可见时抑制重复 Toast。
    private static func testHiddenPanelCompletesAndToastSuppression(root: URL) throws {
        let envDir = root.appendingPathComponent("case2", isDirectory: true)
        let src = envDir.appendingPathComponent("src", isDirectory: true)
        let dst = envDir.appendingPathComponent("dst", isDirectory: true)
        let stateDir = envDir.appendingPathComponent("state", isDirectory: true)
        for d in [src, dst, stateDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        let file = src.appendingPathComponent("doc.txt")
        try Data("content".utf8).write(to: file)

        let queue = DispatchQueue(label: "test.transfer.case2", qos: .userInitiated)
        let undoCenter = UndoCenter(stateDirectory: stateDir)
        let recent = RecentOperations(capacity: 20, storageURL: nil)

        let manager = TransferBatchManager(
            transferQueue: queue,
            undoCenter: undoCenter,
            recentOperations: recent,
            revealDelay: 10.0,
            runGuarded: { q, work in q.async(execute: work); return true },
            finderSnapshotProvider: { nil },
            scheduleRemovalCheck: {},
            onToast: { _, _ in },
            onWarningToast: { _ in },
            logHandler: { _ in }
        )

        guard let id = manager.enqueue(sourcePaths: [file.path], destDir: dst, mode: .move) else {
            expect(false, "入队不应失败")
            return
        }

        pumpMain {
            manager.task(for: id)?.phase == .completed
        }

        expect(recent.records.count == 1, "应写入 1 条历史记录")
        expect(undoCenter.current?.batchId == id, "应登记对应批次的撤销记录")
        let record = recent.records[0]
        expect(!manager.shouldSuppressToast(for: record), "面板隐藏时不应抑制 Toast")
        manager.setPanelVisible(true)
        expect(manager.shouldSuppressToast(for: record), "面板可见且正展示该批次时应抑制重复 Toast")
    }

    /// 场景 3：同类型同目标同项数的批次 A 与批次 B 连续完成，点旧批次 A 的撤销按钮绝不误撤销新批次 B。
    private static func testBatchLockedUndoNeverUndoesNewerIdenticalBatch(root: URL) throws {
        let envDir = root.appendingPathComponent("case3", isDirectory: true)
        let srcA = envDir.appendingPathComponent("srcA", isDirectory: true)
        let srcB = envDir.appendingPathComponent("srcB", isDirectory: true)
        let dst = envDir.appendingPathComponent("dst", isDirectory: true)
        let trash = envDir.appendingPathComponent("trash", isDirectory: true)
        let stateDir = envDir.appendingPathComponent("state", isDirectory: true)
        for d in [srcA, srcB, dst, trash, stateDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let fileA = srcA.appendingPathComponent("a.txt")
        let fileB = srcB.appendingPathComponent("b.txt")
        try Data("A".utf8).write(to: fileA)
        try Data("B".utf8).write(to: fileB)

        let queue = DispatchQueue(label: "test.transfer.case3", qos: .userInitiated)
        let undoCenter = UndoCenter(stateDirectory: stateDir)
        let recent = RecentOperations(capacity: 20, storageURL: nil)

        var toasts: [(String, ClipboardToast.Style)] = []
        let manager = TransferBatchManager(
            transferQueue: queue,
            undoCenter: undoCenter,
            recentOperations: recent,
            revealDelay: 10.0,
            runGuarded: { q, work in q.async(execute: work); return true },
            finderSnapshotProvider: { nil },
            scheduleRemovalCheck: {},
            trashItem: { url in
                try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
            },
            onToast: { msg, style in toasts.append((msg, style)) },
            onWarningToast: { _ in },
            logHandler: { _ in }
        )

        let idA = manager.enqueue(sourcePaths: [fileA.path], destDir: dst, mode: .copy)!
        pumpMain { manager.task(for: idA)?.phase == .completed }

        let idB = manager.enqueue(sourcePaths: [fileB.path], destDir: dst, mode: .copy)!
        pumpMain { manager.task(for: idB)?.phase == .completed }

        // A 应已失去撤销权，B 拥有当前撤销权
        expect(manager.task(for: idA)?.undoState == .replacedOrUnavailable, "旧批次 A 的撤销状态应刷新为已被替换")
        expect(manager.task(for: idB)?.undoState == .available(count: 1), "新批次 B 应可撤销 1 项")

        // 即使强行触发旧批次 A 的撤销，也必须拒绝且绝不触碰批次 B 的文件与撤销记录
        var undoADone = false
        var undoAOutcome: UndoOutcome? = UndoOutcome()
        manager.undoBatch(batchId: idA) { outcome in
            undoAOutcome = outcome
            undoADone = true
        }
        pumpMain { undoADone }
        expect(undoAOutcome == nil, "旧批次 A 不应执行任何撤销")
        expect(FileManager.default.fileExists(atPath: dst.appendingPathComponent("b.txt").path), "新批次 B 的产物必须完好无损")
        expect(undoCenter.current?.batchId == idB, "UndoCenter 中 B 的记录绝不可被破坏")

        // 撤销新批次 B 应成功将 b.txt 送进临时 trash
        var undoBDone = false
        var undoBOutcome: UndoOutcome?
        manager.undoBatch(batchId: idB) { outcome in
            undoBOutcome = outcome
            undoBDone = true
        }
        pumpMain { undoBDone }
        expect(undoBOutcome?.status == .success, "批次 B 应撤销成功")
        expect(!FileManager.default.fileExists(atPath: dst.appendingPathComponent("b.txt").path), "b.txt 应已从目标目录移除")
        expect(FileManager.default.fileExists(atPath: trash.appendingPathComponent("b.txt").path), "b.txt 应已进入废纸篓")
        expect(!toasts.isEmpty, "应给出撤销结果反馈")
    }

    /// 场景 4：拒绝受理（退出中）不留排队任务；撤销提交遭拒时不卡死 undoing 状态。
    private static func testRejectedEnqueueAndUndoStartFailureNeverDeadlocks(root: URL) throws {
        let envDir = root.appendingPathComponent("case4", isDirectory: true)
        let src = envDir.appendingPathComponent("src", isDirectory: true)
        let dst = envDir.appendingPathComponent("dst", isDirectory: true)
        let stateDir = envDir.appendingPathComponent("state", isDirectory: true)
        for d in [src, dst, stateDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        let file = src.appendingPathComponent("x.txt")
        try Data("x".utf8).write(to: file)

        let queue = DispatchQueue(label: "test.transfer.case4", qos: .userInitiated)
        let undoCenter = UndoCenter(stateDirectory: stateDir)
        let recent = RecentOperations(capacity: 20, storageURL: nil)

        var accepting = false
        let manager = TransferBatchManager(
            transferQueue: queue,
            undoCenter: undoCenter,
            recentOperations: recent,
            revealDelay: 10.0,
            runGuarded: { q, work in
                guard accepting else { return false }
                q.async(execute: work)
                return true
            },
            finderSnapshotProvider: { nil },
            scheduleRemovalCheck: {},
            onToast: { _, _ in },
            onWarningToast: { _ in },
            logHandler: { _ in }
        )

        // 退出中拒绝入队：必须返回 nil 且不残留任何任务
        expect(manager.enqueue(sourcePaths: [file.path], destDir: dst, mode: .copy) == nil, "拒绝受理时 enqueue 应返回 nil")
        expect(manager.tasks.isEmpty, "拒绝受理不应留下排队任务")

        // 正常执行完成后，在撤销提交时模拟进入退出 -> 必须安全回退且不卡死 undoing
        accepting = true
        let id = manager.enqueue(sourcePaths: [file.path], destDir: dst, mode: .copy)!
        pumpMain { manager.task(for: id)?.phase == .completed }

        accepting = false
        var finished = false
        manager.undoBatch(batchId: id) { _ in finished = true }
        pumpMain { finished }

        expect(undoCenter.batchUndoAvailability(for: id) == .available(count: 1),
               "撤销提交被拒后绝不能把 undoing 卡死为 true，应恢复为可用")
    }

    /// 场景 5：打开 A 时 B 入队并触发自动显示，绝不抢走 A 的选中；Esc 仅取消 A 不取消 B；
    /// 已完成 A 查看中入队 C 也不抢选中；清理 A 后无效选中时 Esc 绝不悄悄取消其他活动任务。
    private static func testSelectionPreservedOnAutoRevealAndEscapeSafety(root: URL) throws {
        let envDir = root.appendingPathComponent("case5", isDirectory: true)
        let srcA = envDir.appendingPathComponent("srcA", isDirectory: true)
        let srcB = envDir.appendingPathComponent("srcB", isDirectory: true)
        let srcC = envDir.appendingPathComponent("srcC", isDirectory: true)
        let dst = envDir.appendingPathComponent("dst", isDirectory: true)
        let stateDir = envDir.appendingPathComponent("state", isDirectory: true)
        for d in [srcA, srcB, srcC, dst, stateDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let a1 = srcA.appendingPathComponent("a1.txt")
        let a2 = srcA.appendingPathComponent("a2.txt")
        let b1 = srcB.appendingPathComponent("b1.txt")
        let b2 = srcB.appendingPathComponent("b2.txt")
        let c1 = srcC.appendingPathComponent("c1.txt")
        for f in [a1, a2, b1, b2, c1] { try Data("payload".utf8).write(to: f) }

        let queue = DispatchQueue(label: "test.transfer.case5", qos: .userInitiated)
        let undoCenter = UndoCenter(stateDirectory: stateDir)
        let recent = RecentOperations(capacity: 20, storageURL: nil)

        let aFirstEntered = DispatchSemaphore(value: 0)
        let releaseA = DispatchSemaphore(value: 0)
        let bFirstEntered = DispatchSemaphore(value: 0)
        let releaseB = DispatchSemaphore(value: 0)

        let manager = TransferBatchManager(
            transferQueue: queue,
            undoCenter: undoCenter,
            recentOperations: recent,
            revealDelay: 0.02,
            runGuarded: { q, work in q.async(execute: work); return true },
            captureFingerprint: { url in
                if url.lastPathComponent == "a1.txt" {
                    aFirstEntered.signal()
                    _ = releaseA.wait(timeout: .now() + 5)
                } else if url.lastPathComponent == "b1.txt" {
                    bFirstEntered.signal()
                    _ = releaseB.wait(timeout: .now() + 5)
                }
                return FileFingerprint.capture(url)
            },
            finderSnapshotProvider: { nil },
            scheduleRemovalCheck: {},
            onToast: { _, _ in },
            onWarningToast: { _ in },
            logHandler: { _ in }
        )

        var autoRevealedIds: [UUID] = []
        manager.onAutoReveal = { batchId in
            autoRevealedIds.append(batchId)
            manager.applySelectionForAutoReveal(batchId)
            manager.setPanelVisible(true)
        }

        // 1. A 入队并开始执行，自动弹出并选中 A
        let idA = manager.enqueue(sourcePaths: [a1.path, a2.path], destDir: dst, mode: .copy)!
        expect(aFirstEntered.wait(timeout: .now() + 3) == .success, "A 应开始执行第一项")
        pumpMain { manager.isPanelCurrentlyVisible && manager.selectedTaskId == idA }

        // 2. B 入队并触发自动显示：因为面板可见且用户正在查看 A，必须保持选中 A
        let idB = manager.enqueue(sourcePaths: [b1.path, b2.path], destDir: dst, mode: .copy)!
        pumpMain { autoRevealedIds.contains(idB) }
        expect(manager.selectedTaskId == idA, "B 自动显示绝不可抢走正在查看的 A 的选中状态")

        // 3. 在面板按 Esc：取消只送给 A，B 绝对未收到取消
        expect(manager.cancelSelectedTaskOnEscape(), "选中可取消的 A 时按 Esc 应取消 A")
        pumpMain { manager.task(for: idA)?.phase == .cancelling }
        expect(manager.task(for: idB)?.phase == .queued, "B 必须仍处于排队中，绝不可被误取消")

        // 放行 A（完成第一项后停止，第二项未开始）
        releaseA.signal()
        pumpMain { manager.task(for: idA)?.phase == .cancelled }
        expect(bFirstEntered.wait(timeout: .now() + 3) == .success, "A 取消结束后 B 应开始执行")
        expect(manager.selectedTaskId == idA, "A 结束后仍停留在用户正在查看的 A")

        // 4. 在面板打开并查看已结束的 A 时，新批次 C 入队并触发自动展示，仍不可抢走 A 的选中
        let idC = manager.enqueue(sourcePaths: [c1.path], destDir: dst, mode: .copy)!
        pumpMain { autoRevealedIds.contains(idC) }
        expect(manager.selectedTaskId == idA, "查看已完成/已取消批次 A 时，新入队 C 不得抢走选中")

        // 5. 跨批次 Toast 抑制：面板正显示 A，因此抑制 A 的 Toast，但不抑制 B 或其他批次
        if let recA = recent.records.first(where: { manager.batchId(for: $0.id) == idA }) {
            expect(manager.shouldSuppressToast(for: recA), "正展示 A 时应抑制 A 的重复 Toast")
        } else {
            expect(false, "A 取消后应已写入操作历史")
        }

        // 6. 清理已结束的 A：当前选择变 nil，按 Esc 绝不可悄悄改为取消正在运行的 B 或排队的 C
        manager.clearFinishedTasks()
        pumpMain { manager.task(for: idA) == nil }
        expect(manager.selectedTaskId == nil && manager.selectedTask == nil, "清理当前查看批次后应清空选中")
        expect(!manager.cancelSelectedTaskOnEscape(), "无有效选中时按 Esc 必须返回 false（仅隐藏），禁止悄悄取消 B 或 C")
        expect(manager.task(for: idB)?.phase == .running, "B 不得被误取消")
        expect(manager.task(for: idC)?.phase == .queued, "C 不得被误取消")

        // 7. 用户主动切到 B，然后隐藏面板，验证 B 和 C 在面板隐藏后照常完成且不抑制 Toast
        manager.applySelectionForUserOpen(selecting: idB)
        expect(manager.selectedTaskId == idB, "用户显式选择应正确切到 B")
        manager.setPanelVisible(false)
        releaseB.signal()
        pumpMain {
            manager.task(for: idB)?.phase == .completed && manager.task(for: idC)?.phase == .completed
        }
        let recB = recent.records.first(where: { manager.batchId(for: $0.id) == idB })!
        let recC = recent.records.first(where: { manager.batchId(for: $0.id) == idC })!
        expect(!manager.shouldSuppressToast(for: recB), "关闭面板后 B 完成不应被抑制 Toast")

        // 面板重新打开并显式查看 B 时：抑制 B，但不抑制 C（不同批次）
        manager.setPanelVisible(true)
        manager.applySelectionForUserOpen(selecting: idB)
        expect(manager.shouldSuppressToast(for: recB), "查看 B 时抑制 B")
        expect(!manager.shouldSuppressToast(for: recC), "查看 B 时绝不可抑制 C 的通知反馈")
    }

    /// 场景 6：全源缺失与全已在目标目录均写入恰好一条最终历史，不误报成功移动，且不覆盖旧撤销记录。
    private static func testAllMissingAndAllSkippedRecordHistoryWithoutOverwritingUndo(root: URL) throws {
        let envDir = root.appendingPathComponent("case6", isDirectory: true)
        let dst = envDir.appendingPathComponent("dst", isDirectory: true)
        let stateDir = envDir.appendingPathComponent("state", isDirectory: true)
        for d in [dst, stateDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let existingInDst = dst.appendingPathComponent("already.txt")
        let priorFile = dst.appendingPathComponent("prior.txt")
        try Data("here".utf8).write(to: existingInDst)
        try Data("prior".utf8).write(to: priorFile)

        let queue = DispatchQueue(label: "test.transfer.case6", qos: .userInitiated)
        let undoCenter = UndoCenter(stateDirectory: stateDir)
        let recent = RecentOperations(capacity: 20, storageURL: nil)

        // 先放一条既有撤销记录，验证全缺失与全跳过绝不覆盖它
        let priorBatchId = UUID()
        let priorFP = FileFingerprint.capture(priorFile)!
        let priorUndo = UndoRecord(
            kind: .copy,
            name: dst.lastPathComponent,
            items: [.init(current: priorFile, original: nil, fingerprint: priorFP)],
            cutQueueBefore: nil,
            finderSnapshot: nil,
            batchId: priorBatchId
        )
        undoCenter.register(priorUndo)

        let manager = TransferBatchManager(
            transferQueue: queue,
            undoCenter: undoCenter,
            recentOperations: recent,
            revealDelay: 10.0,
            runGuarded: { q, work in q.async(execute: work); return true },
            finderSnapshotProvider: { nil },
            scheduleRemovalCheck: {},
            onToast: { _, _ in },
            onWarningToast: { _ in },
            logHandler: { _ in }
        )

        // 1. 全部源缺失
        let missing1 = envDir.appendingPathComponent("missing1.txt")
        let missing2 = envDir.appendingPathComponent("missing2.txt")
        let missingBatchId = manager.enqueue(sourcePaths: [missing1.path, missing2.path], destDir: dst, mode: .move)!
        pumpMain { manager.task(for: missingBatchId)?.phase == .failed }

        expect(recent.records.count == 1, "全部源缺失应写入 1 条历史记录")
        let missingRec = recent.records[0]
        expect(!missingRec.succeeded && !missingRec.cancelled && missingRec.results.isEmpty && missingRec.failure != nil,
               "全部源缺失历史应为失败且无结果文件")
        expect(OperationHistoryPresentation.transferSuccessMessage(missingRec) == nil, "全缺失绝不可生成成功提示")
        expect(undoCenter.current == priorUndo, "全缺失不得覆盖旧撤销记录")

        // 2. 全部已在目标目录（move）
        let skippedBatchId = manager.enqueue(sourcePaths: [existingInDst.path], destDir: dst, mode: .move)!
        pumpMain { manager.task(for: skippedBatchId)?.phase == .completed }

        expect(recent.records.count == 2, "全部跳过应写入 1 条历史记录（累计 2 条）")
        let skippedRec = recent.records.first(where: { manager.batchId(for: $0.id) == skippedBatchId })!
        expect(skippedRec.failure == nil && !skippedRec.cancelled && skippedRec.results.isEmpty,
               "全部跳过不应伪造结果文件或错误失败")
        expect(skippedRec.note != nil && !(skippedRec.note ?? "").isEmpty, "全部跳过历史应包含实际跳过说明")
        expect(OperationHistoryPresentation.transferSuccessMessage(skippedRec) == nil,
               "全部跳过绝不可提示成功移动了文件")
        expect(OperationHistoryPresentation.transferSkippedMessage(skippedRec) == skippedRec.note,
               "全部跳过应通过专用跳过提示反馈")
        expect(undoCenter.current == priorUndo, "全部跳过不得覆盖旧撤销记录")

        // 3. 验证两项间隙（currentIndex == nil）不误判为最后一项
        var gapTask = TransferBatchTask(
            id: UUID(),
            mode: .copy,
            destination: dst,
            sourcePaths: [existingInDst.path, priorFile.path],
            subject: "2 个项目",
            createdAt: Date(),
            phase: .running,
            processedCount: 1,
            totalCount: 2,
            completedCount: 1,
            failedCount: 0,
            skippedCount: 0,
            notStartedCount: 1,
            currentIndex: nil,
            currentSourcePath: nil,
            itemResults: [],
            undoableCount: 1,
            fingerprintFailedCount: 0,
            undoState: .available(count: 1),
            cancelHint: nil,
            errorMessage: nil,
            operationRecordId: nil,
            finishedAt: nil
        )
        expect(!gapTask.isLastItemRunning && gapTask.canRequestCancel, "两项间隙最后一项未开始时仍可取消")
        gapTask.currentIndex = 1
        expect(gapTask.isLastItemRunning && gapTask.canRequestCancel, "最后一项运行中也允许中途取消")
    }

    /// 场景 7：单大文件复制允许中途取消并上报字节进度；解压中途取消终止子进程并清理暂存目录，
    /// 区分加密包密码取消与解压中途取消，且操作历史正确记为已取消而非失败。
    private static func testSingleLargeFileMidCopyCancelAndDecompressCancel(root: URL) throws {
        let envDir = root.appendingPathComponent("case7", isDirectory: true)
        let src = envDir.appendingPathComponent("src", isDirectory: true)
        let dst = envDir.appendingPathComponent("dst", isDirectory: true)
        let stateDir = envDir.appendingPathComponent("state", isDirectory: true)
        let regDir = envDir.appendingPathComponent("reg", isDirectory: true)
        for d in [src, dst, stateDir, regDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        // 1. 单个大文件复制：单批仅 1 项也允许中途取消
        let bigFile = src.appendingPathComponent("big.bin")
        let payload = Data(repeating: 0x5A, count: 512 * 1024)
        try payload.write(to: bigFile)

        let transferQueue = DispatchQueue(label: "test.transfer.case7.transfer", qos: .userInitiated)
        let archiveQueue = DispatchQueue(label: "test.transfer.case7.archive", qos: .utility)
        let undoCenter = UndoCenter(stateDirectory: stateDir)
        let recent = RecentOperations(capacity: 20, storageURL: nil)
        let registry = ScratchDirectoryRegistry(registryDirectory: regDir)

        let toolStarted = DispatchSemaphore(value: 0)
        var capturedScratchDir: URL?

        let manager = TransferBatchManager(
            transferQueue: transferQueue,
            archiveQueue: archiveQueue,
            undoCenter: undoCenter,
            recentOperations: recent,
            scratchRegistry: registry,
            chunkSize: 4 * 1024,
            revealDelay: 10.0,
            progressThrottleInterval: 0.0,
            runGuarded: { q, work in q.async(execute: work); return true },
            runArchiveTool: { command, token in
                if let outDir = command.currentDirectoryURL {
                    capturedScratchDir = outDir.deletingLastPathComponent()
                    try Data("partial-data".utf8).write(to: outDir.appendingPathComponent("partial.dat"))
                }
                toolStarted.signal()
                return try ProcessRunner.run(
                    executableURL: URL(fileURLWithPath: "/bin/sleep"),
                    arguments: ["10"],
                    currentDirectoryURL: command.currentDirectoryURL,
                    cancellationToken: token
                )
            },
            finderSnapshotProvider: { nil },
            scheduleRemovalCheck: {},
            onToast: { _, _ in },
            onWarningToast: { _ in },
            logHandler: { _ in }
        )

        // 验证单文件任务处于 running 时 canRequestCancel == true
        let singleRunningTask = TransferBatchTask(
            id: UUID(),
            mode: .copy,
            destination: dst,
            sourcePaths: [bigFile.path],
            subject: "big.bin",
            createdAt: Date(),
            phase: .running,
            processedCount: 0,
            totalCount: 1,
            completedCount: 0,
            failedCount: 0,
            skippedCount: 0,
            notStartedCount: 0,
            currentIndex: 0,
            currentSourcePath: bigFile.path,
            currentItemBytes: FileTransferByteProgress(completedBytes: 64 * 1024, totalBytes: 512 * 1024),
            itemResults: [],
            undoableCount: 0,
            fingerprintFailedCount: 0,
            undoState: .none,
            cancelHint: nil,
            errorMessage: nil,
            operationRecordId: nil,
            finishedAt: nil
        )
        expect(singleRunningTask.isLastItemRunning && singleRunningTask.canRequestCancel, "单文件任务进行中必须允许中途取消")

        // 2. 解压中途取消：启动真实 sleep 子进程模拟大包解压 -> 立即取消 -> 子进程终止且清理暂存目录
        let archiveDir = envDir.appendingPathComponent("archives", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        let archiveURL = archiveDir.appendingPathComponent("huge.tar.gz")
        try Data("stub".utf8).write(to: archiveURL)

        let decompressId = manager.enqueueDecompress(archiveURL: archiveURL)!
        expect(toolStarted.wait(timeout: .now() + 3) == .success, "解压子进程应已启动")
        pumpMain { manager.task(for: decompressId)?.phase == .running }
        expect(manager.task(for: decompressId)?.canRequestCancel == true, "解压进行中必须支持取消")

        expect(manager.requestCancel(batchId: decompressId), "解压中途请求取消应返回 true")
        pumpMain { manager.task(for: decompressId)?.phase == .cancelled }

        let cancelledDecompress = manager.task(for: decompressId)!
        expect(cancelledDecompress.decompressCancellationReason == .userInterrupted, "应识别为解压中途取消")
        expect(cancelledDecompress.cancelledCount == 1, "应统计为 1 项已取消")
        if let scratch = capturedScratchDir {
            expect(!FileManager.default.fileExists(atPath: scratch.path), "取消后暂存目录必须已删除")
        } else {
            expect(false, "应观测到暂存目录创建")
        }
        expect(!FileManager.default.fileExists(atPath: regDir.appendingPathComponent(ScratchDirectoryRegistry.fileName).path),
               "暂存登记表应已清空")
        let archiveContents = try FileManager.default.contentsOfDirectory(atPath: archiveDir.path)
        expect(archiveContents == ["huge.tar.gz"], "解压目录不应残留半成品")

        let decompressRec = recent.records.first(where: { manager.batchId(for: $0.id) == decompressId })!
        expect(decompressRec.kind == .decompress && decompressRec.cancelled && decompressRec.failure == nil,
               "解压中途取消应在历史中记为已取消而非失败")
        expect(!manager.isPasswordPromptCancellation(for: decompressRec.id),
               "解压中途取消不应被误判为密码框取消")

        // 3. 加密压缩包在密码框中点取消：区分于解压中途取消
        let encDir = envDir.appendingPathComponent("encrypted", isDirectory: true)
        try FileManager.default.createDirectory(at: encDir, withIntermediateDirectories: true)
        let plainFile = encDir.appendingPathComponent("doc.txt")
        try Data("secret".utf8).write(to: plainFile)
        let encryptedZip = encDir.appendingPathComponent("locked.zip")
        let zipOut = try ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/zip"),
            arguments: ["-j", "-P", "pw123", encryptedZip.path, plainFile.path]
        )
        expect(zipOut.status == 0, "构造测试加密 zip 失败：\(zipOut.stderr)")
        try FileManager.default.removeItem(at: plainFile)

        let promptCancelId = manager.enqueueDecompress(
            archiveURL: encryptedZip,
            askPassword: { _, _ in nil }
        )!
        pumpMain { manager.task(for: promptCancelId)?.phase == .cancelled }
        let promptTask = manager.task(for: promptCancelId)!
        expect(promptTask.decompressCancellationReason == .passwordPrompt, "密码框取消应明确标记为 .passwordPrompt")
        let promptRec = recent.records.first(where: { manager.batchId(for: $0.id) == promptCancelId })!
        expect(promptRec.cancelled && promptRec.failure == nil, "密码框取消也应记为已取消而非失败")
        expect(manager.isPasswordPromptCancellation(for: promptRec.id), "应识别为密码框取消以便静默不弹多余 Toast")
        let encContents = try FileManager.default.contentsOfDirectory(atPath: encDir.path)
        expect(encContents == ["locked.zip"], "密码取消后不应残留暂存目录")

        // 4. 真实入队单个大文件复制并验证字节进度上报与中途取消清理（单批 1 项，结合 Combine 确定性触发）
        let copyDst = envDir.appendingPathComponent("copy-dst", isDirectory: true)
        try FileManager.default.createDirectory(at: copyDst, withIntermediateDirectories: true)
        let largePayload = Data(repeating: 0x3C, count: 32 * 1024 * 1024)
        let largeSource = src.appendingPathComponent("large-copy.bin")
        try largePayload.write(to: largeSource)

        var triggeredMidCancel = false
        var sawByteProgress = false
        var singleCopyId: UUID?
        let cancellable = manager.$tasks.sink { taskList in
            guard let id = singleCopyId,
                  !triggeredMidCancel,
                  let task = taskList.first(where: { $0.id == id }),
                  task.phase == .running,
                  let bytes = task.currentItemBytes,
                  bytes.completedBytes > 0,
                  let total = bytes.totalBytes,
                  bytes.completedBytes < total else { return }
            sawByteProgress = true
            expect(task.canRequestCancel, "单文件进行中必须可取消")
            triggeredMidCancel = manager.requestCancel(batchId: id)
        }
        defer { cancellable.cancel() }

        singleCopyId = manager.enqueue(sourcePaths: [largeSource.path], destDir: copyDst, mode: .copy)!
        pumpMain {
            guard let id = singleCopyId, let t = manager.task(for: id) else { return false }
            return !t.phase.isActive
        }
        expect(sawByteProgress, "单大文件复制必须上报真实字节进度")
        expect(triggeredMidCancel, "单大文件复制中途取消必须确定性触发")
        let cancelledCopy = manager.task(for: singleCopyId!)!
        expect(cancelledCopy.phase == .cancelled, "单文件复制取消后终态应为 .cancelled")
        expect(cancelledCopy.cancelledCount == 1 && cancelledCopy.completedCount == 0, "单文件取消后应统计为 1 项已取消")
        let copyDstContents = try FileManager.default.contentsOfDirectory(atPath: copyDst.path)
        expect(copyDstContents.isEmpty, "单文件复制取消后目标目录必须无半成品残留")
        expect(FileManager.default.fileExists(atPath: largeSource.path), "源文件必须保持完好")
    }
}
