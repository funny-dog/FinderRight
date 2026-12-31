import AppKit
import Foundation
import FinderRightKit

// MARK: - 无头测试 Stub（仅满足被测视图模型与诊断模块编译，不操作真实窗口或系统状态）

final class FinderRightService {
    static let jobs = BackgroundJobs()
    static var diskUsageCacheRevision: UInt64 = 1
    static var recordedBreakdowns = 0

    static func currentDiskUsageCacheRevision() -> UInt64 {
        diskUsageCacheRevision
    }

    static func recordDiskUsageBreakdown(
        _ breakdown: DiskUsageBreakdown,
        rootStamp: DiskUsageStamp?,
        since startRevision: UInt64
    ) {
        recordedBreakdowns += 1
    }

    static func runGuarded(on queue: DispatchQueue, work: @escaping () -> Void) -> Bool {
        jobs.run(on: queue, work)
    }

    static var simulatedExit = false

    static func reportExitInProgress() {}

    func applyBatchRename(_ entries: [BatchRenameEntry], completion: @escaping (BatchRenameResult?) -> Void) {
        if Self.simulatedExit {
            completion(nil)
            return
        }
        completion(BatchRenameResult())
    }
}

final class UpdateChecker {
    static let shared = UpdateChecker()
    var currentAppVersion = "1.14.0"
    var currentStatus: UpdateCheckStatus = .idle
}

enum AccessibilityChecker {
    static var granted = true
    static func check() -> Bool { granted }
}

enum FullDiskAccessChecker {
    static var granted = false
    static func check() -> Bool { granted }
}

enum FinderExtensionChecker {
    static var enabled = true
    static func check() -> Bool { enabled }
}

enum PreviewExtensionManager {
    static let markdownIdentifier = "com.finderright.app.markdown"
    static var conflicts: [String] = []
    static func isEnabled(_ identifier: String = "com.finderright.app.preview") throws -> Bool { true }
    static func markdownConflicts() -> [String] { conflicts }
}

// MARK: - 回归检查

@main
struct ToolViewChecks {
    static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FinderRight-tool-views-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try testLineCountModel(root: root)
        try testDiskUsageModel(root: root)
        try testBatchRenameModel(root: root)
        try testCommandExecution(root: root)
        testDiagnosticsReport()

        precondition(FinderRightService.jobs.waitUntilIdle(timeout: 2), "后台任务应完成清理")
        print("✓ 工具窗口与诊断逻辑检查通过（LineCount / DiskUsage / BatchRename / CommandOutput / DiagnosticsReport）")
    }

    private static func testLineCountModel(root: URL) throws {
        let dir = root.appendingPathComponent("line-count", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "import Foundation\nlet x = 1\n".write(to: dir.appendingPathComponent("Main.swift"), atomically: true, encoding: .utf8)
        try "# comment\nprint(1)\n".write(to: dir.appendingPathComponent("run.py"), atomically: true, encoding: .utf8)

        let model = LineCountModel()
        model.open(at: dir)
        waitUntil(timeout: 5) { !model.isLoading }

        precondition(model.errorMessage == nil, "有效目录不应报错误")
        precondition(model.result?.totalFiles == 2, "应统计 2 个代码文件")
        precondition(model.result?.languages.count == 2, "应识别 2 种语言")

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        model.copyTable(to: pb)
        precondition(model.copiedFeedback, "复制表格后应触发反馈标记")
        let copied = pb.string(forType: .string) ?? ""
        precondition(copied.contains("Language") && copied.contains("Swift") && copied.contains("Python") && copied.contains("SUM:"),
                     "剪贴板表格格式应完整")

        let missing = root.appendingPathComponent("missing-line-count")
        model.open(at: missing)
        waitUntil(timeout: 5) { !model.isLoading }
        precondition(model.errorMessage != nil && model.result == nil, "不存在路径应清除旧结果并报错")

        model.cancel()
        precondition(!model.isLoading)
    }

    private static func testDiskUsageModel(root: URL) throws {
        let dir = root.appendingPathComponent("disk-usage", isDirectory: true)
        let sub = dir.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data(repeating: 65, count: 4096).write(to: dir.appendingPathComponent("big.bin"))
        try Data(repeating: 66, count: 512).write(to: sub.appendingPathComponent("small.bin"))

        FinderRightService.recordedBreakdowns = 0
        let sharedCache = DiskUsageBreakdownCache()
        let model = DiskUsageModel(breakdownCache: sharedCache)
        model.open(at: dir)
        waitUntil(timeout: 5) { !model.isLoading }

        precondition(model.error == nil, "有效目录磁盘统计不应报错")
        precondition(!model.canGoBack, "初始根目录不应显示返回上一级")
        precondition(model.breakdown?.items.count == 2, "应包含 2 个直接子项")
        precondition(model.volumeInfo != nil, "应读取到卷容量信息")
        precondition(FinderRightService.recordedBreakdowns >= 1, "应回填磁盘缓存")
        guard let initialDirUpdatedAt = model.lastUpdatedAt else {
            preconditionFailure("扫描完成后应记录上次刷新时间")
        }

        model.enterDirectory(sub)
        waitUntil(timeout: 5) { !model.isLoading }
        precondition(model.canGoBack && model.targetURL == sub, "进入子目录后应记录上一级")
        precondition(model.breakdown?.items.count == 1, "子目录应包含 1 个子项")

        // 返回上一级应直接命中会话缓存，不重新扫描并保留原刷新时间
        let recordedBeforeBack = FinderRightService.recordedBreakdowns
        model.goBack()
        precondition(!model.isLoading, "返回已查看的根目录应命中缓存秒开")
        precondition(!model.canGoBack && model.targetURL == dir, "返回上一级后应回到根目录")
        precondition(model.breakdown?.items.count == 2, "回到根目录应恢复 2 个子项")
        precondition(model.lastUpdatedAt == initialDirUpdatedAt, "命中缓存应保留上次刷新时间")
        precondition(FinderRightService.recordedBreakdowns == recordedBeforeBack, "命中缓存不应触发重新扫描")

        // 关闭窗口后重新打开同一目录同样应复用会话缓存
        let reopened = DiskUsageModel(breakdownCache: sharedCache)
        reopened.open(at: dir)
        precondition(!reopened.isLoading && reopened.breakdown?.items.count == 2, "重开同一目录应复用会话缓存")
        precondition(reopened.lastUpdatedAt == initialDirUpdatedAt, "重开同一目录应保留原刷新时间")

        // 手动刷新应绕过缓存强制重新扫描并更新刷新时间
        try Data(repeating: 67, count: 1024).write(to: dir.appendingPathComponent("extra.bin"))
        model.refresh()
        waitUntil(timeout: 5) { !model.isLoading }
        guard let refreshedAt = model.lastUpdatedAt else {
            preconditionFailure("刷新完成后应更新上次刷新时间")
        }
        precondition(refreshedAt >= initialDirUpdatedAt, "刷新后时间不应早于上一次")
        precondition(model.breakdown?.items.count == 3, "手动刷新应反映目录最新文件")

        // 目录被删除后再次打开应自动失效缓存并报错
        let ephemeral = root.appendingPathComponent("ephemeral-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: ephemeral, withIntermediateDirectories: true)
        model.open(at: ephemeral)
        waitUntil(timeout: 5) { !model.isLoading }
        precondition(model.error == nil && sharedCache.entry(for: ephemeral) != nil, "临时目录扫描后应进入缓存")
        try FileManager.default.removeItem(at: ephemeral)
        model.open(at: ephemeral)
        waitUntil(timeout: 5) { !model.isLoading }
        precondition(model.error != nil && sharedCache.entry(for: ephemeral) == nil, "目录删除后再次打开应清理缓存并报错")

        // 缓存双重上限（目录数 + 总条目数）LRU 淘汰验证
        let cappedCache = DiskUsageBreakdownCache(maxDirectories: 2, maxTotalItems: 4)
        func makeBreakdown(name: String, itemCount: Int) -> DiskUsageBreakdown {
            let folder = root.appendingPathComponent("cache-\(name)", isDirectory: true)
            let items = (0..<itemCount).map { idx in
                DiskUsageItem(name: "f\(idx)", path: folder.appendingPathComponent("f\(idx)").path, isDirectory: false, bytes: 100, totalBytes: Int64(itemCount * 100))
            }
            return DiskUsageBreakdown(directoryURL: folder, totalBytes: Int64(itemCount * 100), items: items, directDirectoryCount: 0, directFileCount: itemCount)
        }
        let b1 = makeBreakdown(name: "one", itemCount: 2)
        let b2 = makeBreakdown(name: "two", itemCount: 2)
        let b3 = makeBreakdown(name: "three", itemCount: 2)
        let bHuge = makeBreakdown(name: "huge", itemCount: 5)
        cappedCache.store(b1, updatedAt: Date())
        cappedCache.store(b2, updatedAt: Date())
        _ = cappedCache.entry(for: b1.directoryURL) // 访问 b1，使 b2 成为最久未用
        cappedCache.store(b3, updatedAt: Date())
        precondition(cappedCache.entry(for: b1.directoryURL) != nil && cappedCache.entry(for: b3.directoryURL) != nil,
                     "最近访问与最新写入的目录应保留在缓存中")
        precondition(cappedCache.entry(for: b2.directoryURL) == nil, "超过目录上限时应淘汰最久未用的目录")
        cappedCache.store(bHuge, updatedAt: Date())
        precondition(cappedCache.entry(for: bHuge.directoryURL) == nil, "单个超过条目上限的超巨目录不应进入缓存")

        model.open(at: dir)
        precondition(!model.isLoading && model.breakdown?.items.count == 3, "重新打开已刷新目录应复用最新缓存")

        // 更新时间格式化：1 小时内显示相对时间，超过 1 小时按当天/跨天同年/跨年显示时刻
        var utcCalendar = Calendar(identifier: .gregorian)
        let utc = TimeZone(secondsFromGMT: 0)!
        utcCalendar.timeZone = utc
        let refNow = utcCalendar.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 20, minute: 30, second: 0))!
        let justNow = refNow.addingTimeInterval(-35)
        let fiveMinutesAgo = refNow.addingTimeInterval(-5 * 60 - 12)
        let sameDay = utcCalendar.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 9, minute: 5, second: 42))!
        let prevDay = utcCalendar.date(from: DateComponents(year: 2026, month: 12, day: 30, hour: 18, minute: 12, second: 7))!
        let prevYear = utcCalendar.date(from: DateComponents(year: 2025, month: 12, day: 31, hour: 23, minute: 59, second: 59))!
        precondition(
            DiskUsageModel.formattedUpdateLabel(justNow, relativeTo: refNow, calendar: utcCalendar, timeZone: utc) == "刚刚更新",
            "1 分钟内应显示刚刚更新"
        )
        precondition(
            DiskUsageModel.formattedUpdateLabel(fiveMinutesAgo, relativeTo: refNow, calendar: utcCalendar, timeZone: utc) == "5 分钟前更新",
            "1 小时内应显示多少分钟前更新"
        )
        precondition(
            DiskUsageModel.formattedUpdateLabel(sameDay, relativeTo: refNow, calendar: utcCalendar, timeZone: utc) == "更新于 09:05",
            "当天超过 1 小时应仅显示时分"
        )
        precondition(
            DiskUsageModel.formattedUpdateLabel(prevDay, relativeTo: refNow, calendar: utcCalendar, timeZone: utc) == "更新于 12-30 18:12",
            "跨天同年应显示月日与时分"
        )
        precondition(
            DiskUsageModel.formattedUpdateLabel(prevYear, relativeTo: refNow, calendar: utcCalendar, timeZone: utc) == "更新于 2025-12-31 23:59",
            "跨年应显示完整年月日与时分"
        )
        precondition(
            DiskUsageModel.formattedFullUpdateTime(sameDay, calendar: utcCalendar, timeZone: utc) == "2026-12-31 09:05:42",
            "完整提示时间应精确到秒"
        )

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        model.copyPath(to: pb)
        precondition(pb.string(forType: .string) == dir.path, "复制路径应写入独立剪贴板")
        precondition(model.copiedFeedback, "复制路径应触发反馈标记")

        model.open(at: root.appendingPathComponent("missing-disk-usage"))
        waitUntil(timeout: 5) { !model.isLoading }
        precondition(model.error != nil, "不存在路径应报错")
        precondition(model.lastUpdatedAt == nil, "扫描失败时不应保留上次刷新时间")

        model.cancel()
        precondition(model.lastUpdatedAt == nil, "cancel 应清除上次刷新时间")

        // 流式增量回归：慢子目录未完时先显示已完成项与 pending、终态后迟到批次不覆盖、切换目录/取消不写缓存
        let streamDir = root.appendingPathComponent("disk-usage-stream", isDirectory: true)
        let otherDir = root.appendingPathComponent("disk-usage-other", isDirectory: true)
        try FileManager.default.createDirectory(at: streamDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 4096).write(to: otherDir.appendingPathComponent("o.bin"))

        let streamModel = DiskUsageModel(breakdownCache: DiskUsageBreakdownCache())
        streamModel.progressMergeInterval = 0
        let enteredSlow = DispatchSemaphore(value: 0)
        let releaseSlow = DispatchSemaphore(value: 0)
        var capturedProgressCallback: ((DiskUsageProgress) -> Void)?
        FinderRightService.recordedBreakdowns = 0
        let slowPending = DiskUsageProgress.PendingDirectory(name: "slow", path: streamDir.appendingPathComponent("slow").path)
        let fastFile = DiskUsageItem(name: "flat.bin", path: streamDir.appendingPathComponent("flat.bin").path, isDirectory: false, bytes: 4096, totalBytes: 0)
        let finalSlow = DiskUsageItem(name: "slow", path: slowPending.path, isDirectory: true, bytes: 8192, totalBytes: 12288)
        let finalFast = DiskUsageItem(name: "flat.bin", path: fastFile.path, isDirectory: false, bytes: 4096, totalBytes: 12288)
        let expectedFinal = DiskUsageBreakdown(directoryURL: streamDir, totalBytes: 12288, items: [finalSlow, finalFast], directDirectoryCount: 1, directFileCount: 1)

        streamModel.scannerForTesting = { url, isCancelled, onProgress in
            if url == streamDir {
                capturedProgressCallback = onProgress
                // 1) 仅有慢子目录时先报进行中对象
                onProgress(DiskUsageProgress(
                    directoryURL: url,
                    completedItems: [],
                    pendingDirectories: [slowPending],
                    accumulatedBytes: 0,
                    discoveredDirectoryCount: 1,
                    discoveredFileCount: 0,
                    isDirectoryEnumerationFinished: false
                ))
                // 1.5) 慢子目录扫描中回报部分字节（2048 -> 4096）
                onProgress(DiskUsageProgress(
                    directoryURL: url,
                    completedItems: [],
                    pendingDirectories: [slowPending],
                    accumulatedBytes: 2048,
                    discoveredDirectoryCount: 1,
                    discoveredFileCount: 0,
                    isDirectoryEnumerationFinished: false,
                    pendingDirectoryBytes: [slowPending.path: 2048]
                ))
                // 2) 平铺文件批次到达（4096）+ 慢子目录涨到 4096，实时总计 8192
                onProgress(DiskUsageProgress(
                    directoryURL: url,
                    completedItems: [fastFile],
                    pendingDirectories: [slowPending],
                    accumulatedBytes: 8192,
                    discoveredDirectoryCount: 1,
                    discoveredFileCount: 1,
                    isDirectoryEnumerationFinished: true,
                    pendingDirectoryBytes: [slowPending.path: 4096]
                ))
                enteredSlow.signal()
                _ = releaseSlow.wait(timeout: .now() + 5)
                if isCancelled() { return nil }
                return expectedFinal
            }
            return DiskUsage.inspectDirectChildren(at: url, isCancelled: isCancelled, onProgress: onProgress)
        }

        streamModel.open(at: streamDir)
        precondition(enteredSlow.wait(timeout: .now() + 5) == .success)
        waitUntil(timeout: 3) {
            streamModel.isLoading && streamModel.partialItems.count == 1
                && streamModel.pendingDirectories.count == 1
                && streamModel.pendingDirectories[0].path == slowPending.path
                && streamModel.pendingDirectories[0].partialBytes == 4096
                && streamModel.latestGrowingPendingPaths.contains(slowPending.path)
                && streamModel.accumulatedBytes == 8192
        }
        precondition(streamModel.breakdown == nil, "未完成前不应产出终态 breakdown")
        precondition(streamModel.lastUpdatedAt == nil, "扫描期间不应提前记录刷新时间")
        precondition(FinderRightService.recordedBreakdowns == 0, "中间态绝不能写入缓存")

        releaseSlow.signal()
        waitUntil(timeout: 3) { !streamModel.isLoading && streamModel.breakdown == expectedFinal }
        precondition(streamModel.lastUpdatedAt != nil, "扫描完成后应记录刷新时间")
        precondition(FinderRightService.recordedBreakdowns == 1, "终态应只写入缓存一次")

        // 终态后模拟迟到增量批次：不得覆盖终态
        capturedProgressCallback?(DiskUsageProgress(
            directoryURL: streamDir,
            completedItems: [fastFile],
            pendingDirectories: [slowPending],
            accumulatedBytes: 4096,
            discoveredDirectoryCount: 1,
            discoveredFileCount: 1,
            isDirectoryEnumerationFinished: false
        ))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        precondition(!streamModel.isLoading && streamModel.breakdown == expectedFinal && streamModel.partialItems.isEmpty,
                     "终态后的迟到增量批次不得覆盖终态")

        // 刷新进行中切换目录后旧扫描取消，不得写缓存或覆盖新目录
        let recordedBeforeSwitch = FinderRightService.recordedBreakdowns
        streamModel.refresh()
        precondition(enteredSlow.wait(timeout: .now() + 5) == .success)
        streamModel.open(at: otherDir)
        releaseSlow.signal()
        waitUntil(timeout: 3) { !streamModel.isLoading && streamModel.targetURL == otherDir && streamModel.breakdown?.items.count == 1 }
        precondition(FinderRightService.recordedBreakdowns == recordedBeforeSwitch + 1, "被切换取消的旧扫描不得写入缓存")
        streamModel.cancel()

        // 同一轮两条进度反序到达：不丢唯一完成项、不重复、累计字节与枚举完成标记不倒退、已完成目录不复活为待处理
        let reorderModel = DiskUsageModel(breakdownCache: DiskUsageBreakdownCache())
        reorderModel.progressMergeInterval = 0
        let dirAURL = streamDir.appendingPathComponent("dir-a", isDirectory: true)
        let dirBURL = streamDir.appendingPathComponent("dir-b", isDirectory: true)
        let file1URL = streamDir.appendingPathComponent("file-1.bin")
        let dirAPending = DiskUsageProgress.PendingDirectory(name: "dir-a", path: dirAURL.path)
        let dirBPending = DiskUsageProgress.PendingDirectory(name: "dir-b", path: dirBURL.path)
        let dirAItem = DiskUsageItem(name: "dir-a", path: dirAURL.path, isDirectory: true, bytes: 8192, totalBytes: 0)
        let file1Item = DiskUsageItem(name: "file-1.bin", path: file1URL.path, isDirectory: false, bytes: 4096, totalBytes: 0)
        let reorderGate = DispatchSemaphore(value: 0)
        let releaseReorder = DispatchSemaphore(value: 0)
        let reorderFinal = DiskUsageBreakdown(
            directoryURL: streamDir,
            totalBytes: 12288,
            items: [
                DiskUsageItem(name: "dir-a", path: dirAURL.path, isDirectory: true, bytes: 8192, totalBytes: 12288),
                DiskUsageItem(name: "file-1.bin", path: file1URL.path, isDirectory: false, bytes: 4096, totalBytes: 12288),
            ],
            directDirectoryCount: 2,
            directFileCount: 1
        )
        reorderModel.scannerForTesting = { url, isCancelled, onProgress in
            // 1. 先发送较新进度（sequence=2）：dir-a 已完成、只剩 dir-b 待处理、累计 12KB、枚举已完成
            onProgress(DiskUsageProgress(
                directoryURL: url,
                completedItems: [dirAItem],
                pendingDirectories: [dirBPending],
                accumulatedBytes: 12288,
                discoveredDirectoryCount: 2,
                discoveredFileCount: 1,
                isDirectoryEnumerationFinished: true,
                sequence: 2
            ))
            // 2. 反序后到较旧进度（sequence=1）：携带唯一完成项 file-1.bin，但旧快照中 dir-a 仍待处理、字节 4KB、枚举未完成
            onProgress(DiskUsageProgress(
                directoryURL: url,
                completedItems: [file1Item],
                pendingDirectories: [dirAPending, dirBPending],
                accumulatedBytes: 4096,
                discoveredDirectoryCount: 2,
                discoveredFileCount: 1,
                isDirectoryEnumerationFinished: false,
                sequence: 1
            ))
            // 3. 再次重复发送已见项 + 增量模式乱序到达已完成的 dir-a：不得重复、不得复活 dir-a
            onProgress(DiskUsageProgress(
                directoryURL: url,
                completedItems: [dirAItem],
                pendingDirectories: [],
                accumulatedBytes: 8192,
                discoveredDirectoryCount: 2,
                discoveredFileCount: 1,
                isDirectoryEnumerationFinished: false,
                sequence: 3,
                addedPendingDirectories: [dirAPending, dirBPending],
                finishedDirectoryPaths: [],
                usesIncrementalPending: true
            ))
            reorderGate.signal()
            _ = releaseReorder.wait(timeout: .now() + 5)
            if isCancelled() { return nil }
            return reorderFinal
        }

        reorderModel.open(at: streamDir)
        precondition(reorderGate.wait(timeout: .now() + 3) == .success)
        waitUntil(timeout: 3) {
            reorderModel.partialItems.count == 2
                && reorderModel.accumulatedBytes == 12288
                && reorderModel.isDirectoryEnumerationFinished
        }
        precondition(Set(reorderModel.partialItems.map(\.path)) == Set([dirAURL.path, file1URL.path]),
                     "反序旧快照携带的唯一完成项 file-1.bin 必须保留且不可重复")
        precondition(reorderModel.pendingDirectories == [dirBPending],
                     "已完成的 dir-a 绝不可被反序旧快照或增量包重新变回待处理，实际：\(reorderModel.pendingDirectories)")
        precondition(reorderModel.accumulatedBytes == 12288, "累计字节绝不可倒退")
        precondition(reorderModel.isDirectoryEnumerationFinished, "枚举完成标记绝不可倒退回 false")

        releaseReorder.signal()
        waitUntil(timeout: 3) { !reorderModel.isLoading && reorderModel.breakdown == reorderFinal }
        reorderModel.cancel()
    }

    private static func testBatchRenameModel(root: URL) throws {
        let dir = root.appendingPathComponent("rename", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let alpha = dir.appendingPathComponent("Alpha_01.txt")
        let beta = dir.appendingPathComponent("Beta_02.txt")
        try Data().write(to: alpha)
        try Data().write(to: beta)

        precondition(BatchRenameModel.Mode.allCases.count == 5)
        let model = BatchRenameModel()
        model.items = [alpha, beta]

        model.mode = .replace
        model.find = "_"
        model.replacement = "-"
        model.isRegex = false
        precondition(model.entries.map(\.newName) == ["Alpha-01.txt", "Beta-02.txt"])

        model.isRegex = true
        model.find = "[unclosed"
        precondition(model.rule.isInvalid, "非法正则应触发无效提示")
        model.find = "([A-Za-z]+)_(\\d+)"
        model.replacement = "$1#$2"
        precondition(!model.rule.isInvalid && model.entries.map(\.newName) == ["Alpha#01.txt", "Beta#02.txt"])

        model.mode = .affix
        model.prefix = "pre_"
        model.suffix = "_suf"
        precondition(model.entries.map(\.newName) == ["pre_Alpha_01_suf.txt", "pre_Beta_02_suf.txt"])

        model.mode = .sequence
        model.sequenceText = "doc-"
        model.start = "5"
        model.digits = "0"
        precondition(model.entries.map(\.newName) == ["doc-5.txt", "doc-6.txt"], "位数下限应夹紧为 1")
        model.digits = "99"
        precondition(model.entries.map(\.newName) == ["doc-00000005.txt", "doc-00000006.txt"], "位数上限应夹紧为 8")

        model.mode = .date
        model.dateFormat = "yyyy"
        model.dateAtStart = true
        let startNames = model.entries.map(\.newName)
        precondition(startNames[0].hasSuffix(" Alpha_01.txt"))
        model.dateAtStart = false
        let endNames = model.entries.map(\.newName)
        precondition(endNames[0].hasPrefix("Alpha_01 ") && endNames[0].hasSuffix(".txt"))

        model.mode = .letterCase
        model.letterCase = .upper
        precondition(model.entries.map(\.newName) == ["ALPHA_01.txt", "BETA_02.txt"])
        model.letterCase = .lower
        precondition(model.entries.map(\.newName) == ["alpha_01.txt", "beta_02.txt"])
        model.letterCase = .capitalized
        precondition(model.entries.map(\.newName) == ["Alpha_01.txt", "Beta_02.txt"])

        let service = FinderRightService()
        FinderRightService.simulatedExit = true
        var exitResult: BatchRenameResult? = BatchRenameResult()
        service.applyBatchRename(model.entries) { exitResult = $0 }
        precondition(exitResult == nil, "退出拦截时应回调 nil 以免误关重命名窗口")
        FinderRightService.simulatedExit = false

        // 日期规则生成预览后，外部修改文件修改时间：点击执行必须刷新预览并停止本次执行，再次点击才放行
        let oldDate = Date(timeIntervalSince1970: 1_700_000_000) // 2023-11-14
        let newDate = Date(timeIntervalSince1970: 1_735_689_600) // 2025-01-01
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: alpha.path)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: beta.path)
        let dateModel = BatchRenameModel()
        dateModel.items = [alpha, beta]
        dateModel.mode = .date
        dateModel.dateFormat = "yyyy-MM-dd"
        dateModel.dateAtStart = true
        let previewBeforeChange = dateModel.entries.map(\.newName)
        precondition(previewBeforeChange[0].hasPrefix("2023-11-"), "初始预览应使用旧修改日期：\(previewBeforeChange)")

        // 外部修改文件时间
        try FileManager.default.setAttributes([.modificationDate: newDate], ofItemAtPath: alpha.path)
        var firstDecision: BatchRenameModel.RealtimeApplyDecision?
        dateModel.buildRealtimePlanForApply { firstDecision = $0 }
        let deadline1 = Date(timeIntervalSinceNow: 5)
        while firstDecision == nil && Date() < deadline1 {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        guard case .previewChangedOrBlocked(let refreshed) = firstDecision else {
            preconditionFailure("外部修改文件时间导致计划变化时应刷新预览并停止本次执行，实际：\(String(describing: firstDecision))")
        }
        precondition(refreshed[0].newName != previewBeforeChange[0] && dateModel.entries == refreshed,
                     "预览应已更新为最新日期名称：\(refreshed.map(\.newName))")

        // 用户看到新预览后再次点击执行（磁盘未再变更）：应直接放行 .apply
        var secondDecision: BatchRenameModel.RealtimeApplyDecision?
        dateModel.buildRealtimePlanForApply { secondDecision = $0 }
        let deadline2 = Date(timeIntervalSinceNow: 5)
        while secondDecision == nil && Date() < deadline2 {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        guard case .apply(let confirmedEntries) = secondDecision else {
            preconditionFailure("用户确认刷新后的预览后再次执行应返回 .apply，实际：\(String(describing: secondDecision))")
        }
        precondition(confirmedEntries == refreshed)

        // 字符级 Diff 缓存与快速改规则（大批量异步防抖）只反映最新规则，未变化行不计算 diff，展开详情可用
        let manyDir = root.appendingPathComponent("rename-many-diff", isDirectory: true)
        try FileManager.default.createDirectory(at: manyDir, withIntermediateDirectories: true)
        var manyItems: [URL] = []
        for i in 1...95 {
            let fileURL = manyDir.appendingPathComponent(String(format: "project_2025_doc_%03d.txt", i))
            try Data().write(to: fileURL)
            manyItems.append(fileURL)
        }
        let diffModel = BatchRenameModel()
        diffModel.items = manyItems
        waitUntil(timeout: 3) { !diffModel.isPreviewUpdating && diffModel.entries.count == 95 }
        precondition(diffModel.diff(for: diffModel.entries[0]) == nil, "未变化行不应产生字符级 diff")

        // 快速连续修改规则，只应展示最后一次规则对应的差异
        diffModel.mode = .replace
        diffModel.find = "2025"
        diffModel.replacement = "2024"
        diffModel.replacement = "2026"
        waitUntil(timeout: 3) { !diffModel.isPreviewUpdating && diffModel.entries.first?.newName == "project_2026_doc_001.txt" }
        guard let latestDiff = diffModel.diff(for: diffModel.entries[0]) else {
            preconditionFailure("有变化行应返回字符级 diff")
        }
        precondition(latestDiff.oldSegments.contains(.init(text: "5", kind: .removed))
                     && latestDiff.newSegments.contains(.init(text: "6", kind: .added))
                     && latestDiff.oldSegments.map(\.text).joined() == "project_2025_doc_001.txt"
                     && latestDiff.newSegments.map(\.text).joined() == "project_2026_doc_001.txt",
                     "快速改规则后只应显示最新规则对应的字符级 diff")

        diffModel.toggleExpanded(for: diffModel.entries[0])
        precondition(diffModel.expandedSourcePath == diffModel.entries[0].source.path)
        diffModel.toggleExpanded(for: diffModel.entries[0])
        precondition(diffModel.expandedSourcePath == nil)
    }

    private static func testCommandExecution(root: URL) throws {
        let idleExec = CommandExecution()
        precondition(idleExec.isRunning && !idleExec.isStopping)
        idleExec.isRunning = false
        idleExec.stop()
        precondition(!idleExec.isStopping, "未运行状态下 stop 不应置位 isStopping")

        let execution = CommandExecution()
        var finishedResult: DeveloperCommandRunner.Result?
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            finishedResult = try? execution.runner.run(script: "sleep 5", items: [], directory: root)
            done.signal()
        }
        Thread.sleep(forTimeInterval: 0.1)
        execution.stop()
        precondition(execution.isStopping, "运行中调用 stop 应置位 isStopping")
        precondition(done.wait(timeout: .now() + 2) == .success, "停止自定义命令应在 2 秒内结束")
        precondition(finishedResult?.cancelled == true, "已停止命令应返回 cancelled == true")

        let command = DeveloperCommand(name: "上传文件", script: "echo ok", isSilent: true)
        let okExec = CommandExecution()
        okExec.status = 0
        if case .success(let msg) = CustomCommandController.silentOutcome(for: command, execution: okExec) {
            precondition(msg.contains("上传文件"))
        } else {
            preconditionFailure("退出码 0 应返回 .success")
        }

        let failExec = CommandExecution()
        failExec.status = 7
        if case .failure(let msg) = CustomCommandController.silentOutcome(for: command, execution: failExec) {
            precondition(msg.contains("上传文件") && msg.contains("7"))
        } else {
            preconditionFailure("非 0 退出码应返回 .failure")
        }

        let errExec = CommandExecution()
        errExec.error = "launch failed"
        if case .failure(let msg) = CustomCommandController.silentOutcome(for: command, execution: errExec) {
            precondition(msg.contains("上传文件"))
        } else {
            preconditionFailure("启动异常应返回 .failure")
        }

        let cancelledExec = CommandExecution()
        cancelledExec.cancelled = true
        precondition(CustomCommandController.silentOutcome(for: command, execution: cancelledExec) == .cancelled)

        let okHistory = CustomCommandController.historyRecord(for: command, execution: okExec, directory: root)
        precondition(okHistory.kind == .customCommand && okHistory.succeeded && okHistory.subject == "上传文件" && okHistory.location == root)

        let failOutputExec = CommandExecution()
        failOutputExec.status = 2
        failOutputExec.output = "\nfirst error line\nsecond error line\n"
        let failHistory = CustomCommandController.historyRecord(for: command, execution: failOutputExec, directory: root)
        precondition(failHistory.kind == .customCommand && !failHistory.succeeded && !failHistory.cancelled)
        precondition((failHistory.failure ?? "").contains("2") && (failHistory.failure ?? "").contains("first error line"))

        let errHistory = CustomCommandController.historyRecord(for: command, execution: errExec, directory: root)
        precondition(errHistory.kind == .customCommand && errHistory.failure == "launch failed")

        let cancelHistory = CustomCommandController.historyRecord(for: command, execution: cancelledExec, directory: root)
        precondition(cancelHistory.kind == .customCommand && cancelHistory.cancelled && cancelHistory.failure == nil)
    }

    private static func testDiagnosticsReport() {
        UpdateChecker.shared.currentAppVersion = "1.14.0"
        UpdateChecker.shared.currentStatus = .failed("boom at /Users/tester/secret.zip\nsecond line")
        PreviewExtensionManager.conflicts = ["QLMarkdown"]

        let sections = DiagnosticsReport.sections()
        precondition(sections.version.contains("FinderRight 1.14.0"))
        precondition(sections.system.count >= 2 && sections.system.allSatisfy { !$0.isEmpty })
        precondition(sections.state.contains { $0.contains("QLMarkdown") })
        precondition(sections.failures.contains { line in
            !line.contains("/Users/tester") && !line.contains("\n") && line.contains("~/secret.zip")
        }, "诊断失败原因必须脱敏路径并压成单行")

        let plain = DiagnosticsReport.text(sections)
        precondition(!plain.isEmpty && plain.contains("FinderRight 1.14.0"))

        let bugURL = DiagnosticsReport.bugReportURL(sections)
        let featureURL = DiagnosticsReport.featureRequestURL()
        precondition(bugURL.scheme == "https" && featureURL.scheme == "https")
        let query = bugURL.query ?? ""
        precondition(query.contains("template=") && query.contains("version=") && query.contains("logs="))
    }

    private static func waitUntil(timeout: TimeInterval, condition: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        precondition(condition(), "异步状态未在超时时间内完成")
    }
}
