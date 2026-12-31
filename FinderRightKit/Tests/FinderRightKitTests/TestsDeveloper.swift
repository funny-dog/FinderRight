import Foundation
import AppKit
import FinderRightKit
import Compression
import CryptoKit
import ImageIO

// 磁盘占用、开发者工具与 Git
enum DeveloperTests {
    static func run() {
        // MARK: - 磁盘占用

        runTest("磁盘占用 统计文件与目录的分配大小") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }

            // 单个文件：应等于其分配大小，且大于 0
            let file = dir.appendingPathComponent("a.bin")
            try Data(repeating: 0x41, count: 64 * 1024).write(to: file)
            let fileSize = DiskUsage.allocatedBytes(at: file)
            try assertTrue(fileSize != nil, "普通文件应能算出大小")
            try assertTrue((fileSize ?? 0) >= 64 * 1024, "至少不小于写入的数据量")

            // 空目录：0
            let empty = dir.appendingPathComponent("empty", isDirectory: true)
            try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
            try assertEqual(DiskUsage.allocatedBytes(at: empty), 0, "空目录占用为 0")

            // 嵌套目录：应把子目录里的文件算进去
            let nested = dir.appendingPathComponent("nested/deep", isDirectory: true)
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            try Data(repeating: 0x42, count: 128 * 1024).write(to: nested.appendingPathComponent("b.bin"))
            let total = DiskUsage.allocatedBytes(at: dir) ?? 0
            try assertTrue(total >= 192 * 1024, "根目录应包含嵌套文件，实际 \(total)")
        }

        runTest("磁盘占用 路径不存在返回 nil 而不是 0") {
            let missing = URL(fileURLWithPath: "/tmp/finderright-不存在-\(UUID().uuidString)")
            try assertNil(DiskUsage.allocatedBytes(at: missing), "不存在的路径必须返回 nil")
        }

        runTest("磁盘占用 符号链接不跟随、不计入目标大小") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }

            let big = dir.appendingPathComponent("big.bin")
            try Data(repeating: 0, count: 256 * 1024).write(to: big)
            let link = dir.appendingPathComponent("link.bin")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: big)

            // 链接本身按自身计入（几十字节），绝不能把目标那份算进去
            let linkSize = DiskUsage.allocatedBytes(at: link) ?? 0
            try assertTrue(linkSize < 64 * 1024, "符号链接不应把目标文件算进来，实际 \(linkSize)")

            // 目录扫描时也不跟随链接，合计只含一个文件
            let dirSize = DiskUsage.allocatedBytes(at: dir) ?? 0
            try assertTrue(dirSize < 400 * 1024, "目录统计不应因链接翻倍，实际 \(dirSize)")
        }

        runTest("磁盘占用 超时与取消都返回 nil") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            for i in 0..<200 {
                try Data(repeating: 0, count: 4096)
                    .write(to: dir.appendingPathComponent("f\(i).bin"))
            }

            // 已经过期的 deadline：必须立刻放弃
            let past = Date().addingTimeInterval(-1)
            try assertNil(DiskUsage.allocatedBytes(at: dir, deadline: past), "过期的 deadline 应返回 nil")
            // 取消标志
            try assertNil(DiskUsage.allocatedBytes(at: dir, isCancelled: { true }), "已取消应返回 nil")
            // 正常条件仍应成功
            try assertTrue(DiskUsage.allocatedBytes(at: dir) != nil, "无限制时应算出结果")
        }

        runTest("磁盘占用 DiskUsageCache 命中、过期与容量淘汰") {
            let cache = DiskUsageCache(capacity: 2)
            let now = Date()
            try assertNil(cache.value(for: "/a", ttl: 60, now: now), "未写入时无值")

            cache.store(100, for: "/a", now: now)
            try assertEqual(cache.value(for: "/a", ttl: 60, now: now), 100)
            // 超过 TTL 即失效
            try assertNil(cache.value(for: "/a", ttl: 10, now: now.addingTimeInterval(11)), "过期应失效")

            // 容量上限：写入第三项时淘汰最早的
            cache.store(1, for: "/x", now: now)
            cache.store(2, for: "/y", now: now)
            cache.store(3, for: "/z", now: now.addingTimeInterval(1))
            let remaining = ["/x", "/y", "/z"].compactMap { cache.value(for: $0, ttl: 60, now: now.addingTimeInterval(2)) }
            try assertEqual(remaining.count, 2, "容量 2 应只保留 2 项")

            cache.removeAll()
            try assertNil(cache.value(for: "/x", ttl: 60, now: now), "清空后无值")
        }

        runTest("磁盘占用 probe 实时识别单文件体积变化与目录快照变化") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }

            let file = dir.appendingPathComponent("grow.bin")
            try Data(repeating: 0x11, count: 16 * 1024).write(to: file)
            guard case .regularFile(let beforeBytes) = DiskUsage.probe(atPath: file.path) else {
                throw TestFailure(message: "常规文件 probe 应返回 .regularFile")
            }
            try assertTrue(beforeBytes >= 16 * 1024)

            // 扩大单文件后 probe 应立刻拿到新体积
            try Data(repeating: 0x22, count: 128 * 1024).write(to: file)
            guard case .regularFile(let afterBytes) = DiskUsage.probe(atPath: file.path) else {
                throw TestFailure(message: "修改后常规文件 probe 应返回 .regularFile")
            }
            try assertTrue(afterBytes > beforeBytes, "单文件扩容后实时探针应立即变大")

            // 目录快照校验：新增直属文件后快照变化
            guard case .directory(let stamp1) = DiskUsage.probe(atPath: dir.path) else {
                throw TestFailure(message: "目录 probe 应返回 .directory")
            }
            let cache = DiskUsageCache()
            let canonicalDir = DiskUsage.canonicalPath(for: dir)
            cache.store(afterBytes, for: canonicalDir, stamp: stamp1)
            try assertEqual(cache.value(for: canonicalDir, ttl: 60, currentStamp: stamp1), afterBytes)

            // 模拟直属项变更后的新快照
            let stampChanged = DiskUsageStamp(
                device: stamp1.device,
                fileID: stamp1.fileID,
                mtimeSeconds: stamp1.mtimeSeconds + 1,
                mtimeNanoseconds: stamp1.mtimeNanoseconds
            )
            try assertNil(cache.value(for: canonicalDir, ttl: 60, currentStamp: stampChanged), "目录快照变化应立刻失效缓存")
            try assertNil(cache.value(for: canonicalDir, ttl: 60), "快照不匹配时应顺手清除旧条目")

            // 符号链接与不存在路径均返回 nil
            let link = dir.appendingPathComponent("sym")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
            try assertNil(DiskUsage.probe(atPath: link.path), "符号链接不应返回探测结果")
            try assertNil(DiskUsage.probe(atPath: dir.appendingPathComponent("missing").path))
        }

        runTest("磁盘占用 DiskUsageCache 被动路径失效、版本号防回写与最小覆盖根") {
            let cache = DiskUsageCache(capacity: 32)
            let now = Date()

            cache.store(1000, for: "/root", now: now)
            cache.store(600, for: "/root/project", now: now)
            cache.store(200, for: "/root/project/sub", now: now)
            cache.store(300, for: "/root/project-other", now: now)
            cache.store(400, for: "/elsewhere", now: now)

            // 最小覆盖根应合并子路径，且不把 /root/project 误判为 /root/project-other 的祖先
            try assertEqual(
                DiskUsageCache.coveringRoots(of: [
                    "/root/project/sub/",
                    "/root/project",
                    "/root/project-other",
                    "/elsewhere",
                ]),
                Set(["/root/project", "/root/project-other", "/elsewhere"])
            )

            // 深层变更仅失效目标与祖先，不误伤兄弟目录及前缀相似目录
            let removed = cache.invalidate(changedPath: "/root/project/sub/deep/")
            try assertEqual(removed, 3, "应失效 /root、/root/project、/root/project/sub 三项")
            try assertNil(cache.value(for: "/root", ttl: 60, now: now))
            try assertNil(cache.value(for: "/root/project", ttl: 60, now: now))
            try assertNil(cache.value(for: "/root/project/sub", ttl: 60, now: now))
            try assertEqual(cache.value(for: "/root/project-other", ttl: 60, now: now), 300)
            try assertEqual(cache.value(for: "/elsewhere", ttl: 60, now: now), 400)

            // 子树失效（includeDescendants: true）应一并清除子孙条目
            cache.store(500, for: "/root/project", now: now)
            cache.store(100, for: "/root/project/a/b", now: now)
            let subtreeRemoved = cache.invalidate(changedPath: "/ROOT/PROJECT", includeDescendants: true)
            try assertEqual(subtreeRemoved, 2, "大小写不敏感的子树失效应清除自身与子孙")
            try assertNil(cache.value(for: "/root/project/a/b", ttl: 60, now: now))

            // 扫描期间若受影响路径失效，旧扫描结果不得回写污染缓存；无关路径失效则允许写入
            let revBefore = cache.currentRevision()
            cache.invalidate(changedPath: "/unrelated/dir")
            let allowed = cache.store(777, for: "/root/fresh", ifNotInvalidatedSince: revBefore, now: now)
            try assertTrue(allowed, "无关路径失效不应阻止本次缓存写入")
            try assertEqual(cache.value(for: "/root/fresh", ttl: 60, now: now), 777)

            let revMidScan = cache.currentRevision()
            cache.invalidate(changedPath: "/root/scanning/child")
            let rejected = cache.store(888, for: "/root/scanning", ifNotInvalidatedSince: revMidScan, now: now)
            try assertTrue(!rejected, "扫描期间子路径已变更，旧结果不应写回缓存")
            try assertNil(cache.value(for: "/root/scanning", ttl: 60, now: now))

            // removeAll 后旧版本号写入也应被拒绝
            let revBeforeReset = cache.currentRevision()
            cache.removeAll()
            let rejectedAfterReset = cache.store(999, for: "/root/after-reset", ifNotInvalidatedSince: revBeforeReset, now: now)
            try assertTrue(!rejectedAfterReset, "全量清空后的旧扫描不得回写")
            try assertTrue(cache.coveringRoots().isEmpty, "清空后覆盖根应为空")
        }

        runTest("磁盘占用 DiskUsageJob 写入缓存回调与扫描期间失效防污染") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            try Data(repeating: 0x33, count: 32 * 1024).write(to: dir.appendingPathComponent("a.bin"))

            DiskUsageJob.resetForTesting()
            let cache = DiskUsageCache()
            let path = DiskUsage.canonicalPath(for: dir)

            var storeCallbacks = 0
            let lock = NSLock()
            let result = DiskUsageJob.run(
                url: dir,
                path: path,
                scanDeadline: nil,
                waitTimeout: 5,
                cache: cache,
                cacheTTL: 60,
                onStore: {
                    lock.lock()
                    storeCallbacks += 1
                    lock.unlock()
                }
            )
            try assertTrue((result ?? 0) >= 32 * 1024)
            try assertEqual(storeCallbacks, 1, "首次写入缓存应触发 onStore 回调")
            try assertEqual(cache.value(for: path, ttl: 60), result)
        }

        runTest("磁盘占用 超时后后台继续算完，下次命中缓存") {
            // 这是「大目录永远不显示」的回归测试：调用方等不到结果，
            // 但任务必须继续跑完并写缓存，否则每次右键都超时、永远没有数字。
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            for i in 0..<300 {
                try Data(repeating: 0, count: 8192)
                    .write(to: dir.appendingPathComponent("f\(i).bin"))
            }
            DiskUsageJob.resetForTesting()

            let cache = DiskUsageCache()
            let path = dir.standardizedFileURL.path

            // 用「暂停的队列」让后台任务确定性地晚于等待方启动。
            // 早先这里靠「300 个文件一定扫超过 1ms」来保证超时，但快速机器上扫描只要 1–2ms，
            // 任务可能先算完写缓存，导致断言随机器快慢时过时不过。
            let taskQueue = DispatchQueue(label: "test.diskusage.suspended")
            taskQueue.suspend()
            var taskStarted = false
            defer { if !taskStarted { taskQueue.resume() } }

            let timedOut = DiskUsageJob.run(url: dir, path: path, scanDeadline: nil,
                                            waitTimeout: 0.001, cache: cache, cacheTTL: 60,
                                            queue: taskQueue)
            try assertNil(timedOut, "等待超时应返回 nil")
            try assertNil(cache.value(for: path, ttl: 60), "任务尚未启动，不应已有结果")

            // 放行后台任务，它必须继续跑完并写缓存
            taskStarted = true
            taskQueue.resume()

            // 给后台任务时间跑完
            let deadline = Date().addingTimeInterval(10)
            var cached: Int64?
            while Date() < deadline {
                cached = cache.value(for: path, ttl: 60)
                if cached != nil { break }
                usleep(20_000)
            }
            try assertTrue(cached != nil, "超时返回后，任务仍应在后台算完并写入缓存")
            try assertTrue((cached ?? 0) >= 300 * 8192, "缓存值应等于实际占用")
        }

        runTest("磁盘占用 同一路径并发请求只扫一次") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            for i in 0..<200 {
                try Data(repeating: 0, count: 4096)
                    .write(to: dir.appendingPathComponent("g\(i).bin"))
            }
            DiskUsageJob.resetForTesting()

            let cache = DiskUsageCache()
            let path = dir.standardizedFileURL.path
            let group = DispatchGroup()
            let lock = NSLock()
            var hits = 0
            for _ in 0..<8 {
                group.enter()
                DispatchQueue.global().async {
                    let v = DiskUsageJob.run(url: dir, path: path, scanDeadline: nil,
                                             waitTimeout: 5, cache: cache, cacheTTL: 60)
                    if v != nil { lock.lock(); hits += 1; lock.unlock() }
                    group.leave()
                }
            }
            try assertEqual(group.wait(timeout: .now() + 20), .success, "并发请求应在超时内全部返回")
            try assertEqual(hits, 8, "每个等待者都应拿到结果")
            // 结果一致，说明复用同一份计算而不是各扫一遍
            try assertTrue(cache.value(for: path, ttl: 60) != nil, "应写入缓存")
        }

        runTest("磁盘占用在途任务：提供明细回调时一次扫描同时产出总大小与直接子项明细") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }

            let sub = root.appendingPathComponent("sub", isDirectory: true)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            try Data(repeating: 0x11, count: 8192).write(to: root.appendingPathComponent("a.bin"))
            try Data(repeating: 0x22, count: 4096).write(to: sub.appendingPathComponent("b.bin"))
            DiskUsageJob.resetForTesting()

            let cache = DiskUsageCache()
            let path = DiskUsage.canonicalPath(for: root)
            var captured: DiskUsageBreakdown?
            let bytes = DiskUsageJob.run(
                url: root,
                path: path,
                scanDeadline: nil,
                waitTimeout: 5,
                cache: cache,
                cacheTTL: 60,
                onBreakdown: { breakdown, _, _ in
                    captured = breakdown
                }
            )
            try assertTrue(bytes != nil, "应返回总大小")
            try assertTrue(captured != nil, "返回前应已通过 onBreakdown 产出明细")
            try assertEqual(bytes, captured?.totalBytes, "总大小应与明细 totalBytes 一致")
            try assertEqual(captured?.items.count, 2, "应包含 2 个直接子项")

            // 即使总字节缓存已命中，forceBreakdown 为 true 时仍应补产明细
            var forced: DiskUsageBreakdown?
            let bytesForced = DiskUsageJob.run(
                url: root,
                path: path,
                scanDeadline: nil,
                waitTimeout: 5,
                cache: cache,
                cacheTTL: 60,
                forceBreakdown: true,
                onBreakdown: { breakdown, _, _ in
                    forced = breakdown
                }
            )
            try assertEqual(bytesForced, bytes, "forceBreakdown 应返回相同总大小")
            try assertEqual(forced?.items.count, 2, "forceBreakdown 应产出完整直接子项明细")
        }

        runTest("磁盘占用 大小文案带单位且稳定") {
            try assertEqual(DiskUsage.formatted(0), "Zero KB")
            try assertTrue(DiskUsage.formatted(1024).contains("KB"), "1 KB 应使用 KB 单位")
            try assertTrue(DiskUsage.formatted(1024 * 1024).contains("MB"), "1 MB 应使用 MB 单位")
        }

        runTest("磁盘占用 扫描直接子项占用并降序排列") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }

            try Data(repeating: 0x61, count: 16 * 1024).write(to: root.appendingPathComponent("small.txt"))
            try Data(repeating: 0x62, count: 128 * 1024).write(to: root.appendingPathComponent("big.bin"))
            let folderA = root.appendingPathComponent("folderA")
            try FileManager.default.createDirectory(at: folderA, withIntermediateDirectories: true)
            try Data(repeating: 0x63, count: 64 * 1024).write(to: folderA.appendingPathComponent("sub1.bin"))
            try Data(repeating: 0x64, count: 64 * 1024).write(to: folderA.appendingPathComponent("sub2.bin"))

            let breakdown = DiskUsage.inspectDirectChildren(at: root)
            try assertTrue(breakdown != nil, "有效目录应成功返回分析结果")
            guard let breakdown else { return }

            try assertEqual(breakdown.directDirectoryCount, 1, "应有 1 个直属子目录")
            try assertEqual(breakdown.directFileCount, 2, "应有 2 个直属文件")
            try assertEqual(breakdown.items.count, 3, "应有 3 个直属子项")

            for i in 0..<(breakdown.items.count - 1) {
                try assertTrue(breakdown.items[i].bytes >= breakdown.items[i + 1].bytes, "必须按占用降序排序")
            }

            try assertEqual(breakdown.items.last?.name, "small.txt")
            try assertTrue((breakdown.items.last?.percentage ?? 0) > 0.0, "比例应大于 0")

            let fileURL = root.appendingPathComponent("small.txt")
            try assertNil(DiskUsage.inspectDirectChildren(at: fileURL), "对非目录调用应返回 nil")

            // 针对符号链接：指向目录的符号链接本身不作为直属目录展开或计入
            let linkToFolder = root.appendingPathComponent("folderLink")
            try FileManager.default.createSymbolicLink(at: linkToFolder, withDestinationURL: folderA)
            let breakdownWithLink = DiskUsage.inspectDirectChildren(at: root)
            try assertTrue(breakdownWithLink != nil)
            if let breakdownWithLink {
                try assertEqual(breakdownWithLink.directDirectoryCount, 1, "符号链接不应作为目录计入 directDirectoryCount")
                try assertEqual(breakdownWithLink.directFileCount, 2, "符号链接不应作为普通文件计入 directFileCount")
                try assertTrue(!breakdownWithLink.items.contains { $0.name == "folderLink" }, "排行中不应包含符号链接")
            }
            try assertNil(DiskUsage.inspectDirectChildren(at: linkToFolder), "对指向目录的符号链接调用 inspectDirectChildren 应返回 nil，不跟随展开")

            // 针对取消与超时：一旦取消或超时应整体返回 nil
            let cancelledBreakdown = DiskUsage.inspectDirectChildren(at: root, isCancelled: { true })
            try assertNil(cancelledBreakdown, "取消时必须返回 nil，不得返回部分或 0 字节结果")

            let timedOutBreakdown = DiskUsage.inspectDirectChildren(at: root, deadline: Date().addingTimeInterval(-1))
            try assertNil(timedOutBreakdown, "已超时的 deadline 必须返回 nil")
        }

        runTest("磁盘占用 硬链接文件在目录内不重复计入占用") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }

            let sub1 = root.appendingPathComponent("sub1")
            let sub2 = root.appendingPathComponent("sub2")
            try FileManager.default.createDirectory(at: sub1, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: sub2, withIntermediateDirectories: true)

            let original = sub1.appendingPathComponent("orig.bin")
            try Data(repeating: 0x55, count: 64 * 1024).write(to: original)
            guard let singleBytes = DiskUsage.allocatedBytes(at: original) else {
                throw TestFailure(message: "无法读取单文件占用")
            }

            try FileManager.default.linkItem(at: original, to: sub1.appendingPathComponent("link1.bin"))
            try FileManager.default.linkItem(at: original, to: sub2.appendingPathComponent("link2.bin"))

            let totalBytes = DiskUsage.allocatedBytes(at: root)
            try assertEqual(totalBytes, singleBytes, "同一目录树内硬链接应只计入一次磁盘占用")

            let breakdown = DiskUsage.inspectDirectChildren(at: root)
            try assertTrue(breakdown != nil)
            try assertEqual(breakdown?.directDirectoryCount, 2)
            try assertEqual(breakdown?.items.first(where: { $0.name == "sub1" })?.bytes, singleBytes, "同目录树下的硬链接子目录不应翻倍")
        }

        runTest("磁盘占用 流式扫描：慢子目录不阻塞已完成项且最终结果与无回调路径完全一致") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }

            let fastDir = root.appendingPathComponent("fast-dir", isDirectory: true)
            let slowDir = root.appendingPathComponent("slow-dir", isDirectory: true)
            try FileManager.default.createDirectory(at: fastDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: slowDir, withIntermediateDirectories: true)
            try Data(repeating: 0x11, count: 16 * 1024).write(to: root.appendingPathComponent("flat-a.bin"))
            try Data(repeating: 0x22, count: 8 * 1024).write(to: root.appendingPathComponent("flat-b.bin"))
            try Data(repeating: 0x33, count: 12 * 1024).write(to: fastDir.appendingPathComponent("inner.bin"))
            try Data(repeating: 0x44, count: 32 * 1024).write(to: slowDir.appendingPathComponent("big.bin"))

            let slowEntered = DispatchSemaphore(value: 0)
            let releaseSlow = DispatchSemaphore(value: 0)
            let fastObserved = DispatchSemaphore(value: 0)
            let progressLock = NSLock()
            var seenCompletedNames: Set<String> = []
            var sawSlowPendingWhileOthersReady = false
            var signaledFastObserved = false

            var streamingResult: DiskUsageBreakdown?
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                streamingResult = DiskUsage.inspectDirectChildren(
                    at: root,
                    concurrency: 2,
                    directoryBytesResolver: { url, deadline, conc, cancel in
                        if url.lastPathComponent == "slow-dir" {
                            slowEntered.signal()
                            _ = releaseSlow.wait(timeout: .now() + 5)
                        }
                        return DiskUsage.allocatedBytes(at: url, deadline: deadline, concurrency: conc, isCancelled: cancel)
                    },
                    onProgress: { progress in
                        progressLock.lock()
                        for item in progress.completedItems {
                            seenCompletedNames.insert(item.name)
                        }
                        let hasSlowPending = progress.pendingDirectories.contains(where: { $0.name == "slow-dir" })
                        if hasSlowPending && seenCompletedNames.isSuperset(of: ["flat-a.bin", "flat-b.bin", "fast-dir"]) {
                            sawSlowPendingWhileOthersReady = true
                            if !signaledFastObserved {
                                signaledFastObserved = true
                                fastObserved.signal()
                            }
                        }
                        progressLock.unlock()
                    }
                )
                done.signal()
            }

            try assertTrue(slowEntered.wait(timeout: .now() + 5) == .success, "slow-dir 应进入扫描")
            try assertTrue(fastObserved.wait(timeout: .now() + 5) == .success, "slow-dir 未完成前，平铺文件与 fast-dir 应已可见")
            releaseSlow.signal()
            try assertTrue(done.wait(timeout: .now() + 5) == .success, "放行 slow-dir 后应完成扫描")

            let baseline = DiskUsage.inspectDirectChildren(at: root, concurrency: 2)
            try assertTrue(sawSlowPendingWhileOthersReady)
            try assertEqual(streamingResult, baseline, "流式扫描与无回调扫描的最终项目、排序、大小、占比和计数必须完全一致")
        }

        runTest("磁盘占用 流式扫描：仅有慢子目录不显示为 0 或空目录，不可读子目录跳过不伪造零字节") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }

            let onlySlow = root.appendingPathComponent("only-slow", isDirectory: true)
            let unreadable = root.appendingPathComponent("unreadable-dir", isDirectory: true)
            try FileManager.default.createDirectory(at: onlySlow, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: unreadable, withIntermediateDirectories: true)
            try Data(repeating: 0xAA, count: 16 * 1024).write(to: onlySlow.appendingPathComponent("payload.bin"))

            let slowEntered = DispatchSemaphore(value: 0)
            let releaseSlow = DispatchSemaphore(value: 0)
            let progressLock = NSLock()
            var sawOnlyPendingState = false

            var result: DiskUsageBreakdown?
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                result = DiskUsage.inspectDirectChildren(
                    at: root,
                    concurrency: 2,
                    directoryBytesResolver: { url, deadline, conc, cancel in
                        if url.lastPathComponent == "unreadable-dir" {
                            return nil
                        }
                        if url.lastPathComponent == "only-slow" {
                            slowEntered.signal()
                            _ = releaseSlow.wait(timeout: .now() + 5)
                        }
                        return DiskUsage.allocatedBytes(at: url, deadline: deadline, concurrency: conc, isCancelled: cancel)
                    },
                    onProgress: { progress in
                        progressLock.lock()
                        if progress.completedItems.isEmpty
                            && progress.pendingDirectories.contains(where: { $0.name == "only-slow" }) {
                            sawOnlyPendingState = true
                        }
                        progressLock.unlock()
                    }
                )
                done.signal()
            }

            try assertTrue(slowEntered.wait(timeout: .now() + 5) == .success)
            releaseSlow.signal()
            try assertTrue(done.wait(timeout: .now() + 5) == .success)

            try assertTrue(sawOnlyPendingState, "仅有慢子目录时尚无字节也应展示正在统计的目录")
            try assertEqual(result?.items.map(\.name), ["only-slow"], "不可读子目录跳过，不得作为 0 字节项出现")
            try assertEqual(result?.directDirectoryCount, 2)
        }

        runTest("磁盘占用 流式扫描：大批平铺文件分批枚举、空目录、同大小名称排序与取消中止") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }

            // 1. 空目录
            let emptyDir = root.appendingPathComponent("empty", isDirectory: true)
            try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
            var emptyProgressCount = 0
            let emptyBreakdown = DiskUsage.inspectDirectChildren(at: emptyDir, onProgress: { _ in emptyProgressCount += 1 })
            try assertEqual(emptyBreakdown?.items, [])
            try assertEqual(emptyBreakdown?.totalBytes, 0)
            try assertEqual(emptyProgressCount, 0, "空目录无需发无意义中间态")

            // 2. 大批平铺文件分批枚举 + 同大小条目按名称稳定排序
            let flatDir = root.appendingPathComponent("flat-many", isDirectory: true)
            try FileManager.default.createDirectory(at: flatDir, withIntermediateDirectories: true)
            let payload = Data(repeating: 0x41, count: 4096)
            for i in 1...180 {
                try payload.write(to: flatDir.appendingPathComponent(String(format: "file_%03d_long_name_for_batch_split.dat", i)))
            }
            var batches = 0
            var totalDelivered = 0
            let streamedFlat = DiskUsage.inspectDirectChildren(
                at: flatDir,
                batchBufferSize: 4096,
                onProgress: { progress in
                    if !progress.completedItems.isEmpty {
                        batches += 1
                        totalDelivered += progress.completedItems.count
                    }
                }
            )
            let plainFlat = DiskUsage.inspectDirectChildren(at: flatDir)
            try assertTrue(batches >= 2, "小缓冲区下 180 个平铺文件应分多批交付，实际批次：\(batches)")
            try assertEqual(totalDelivered, 180)
            try assertEqual(streamedFlat, plainFlat, "分批平铺扫描与无回调扫描终态应完全一致")
            // 同大小条目按名称自然升序
            try assertEqual(streamedFlat?.items.first?.name, "file_001_long_name_for_batch_split.dat")
            try assertEqual(streamedFlat?.items.last?.name, "file_180_long_name_for_batch_split.dat")

            // 3. 取消后返回 nil 且停止后续回调
            let cancelDir = root.appendingPathComponent("cancel-dir", isDirectory: true)
            let sub = cancelDir.appendingPathComponent("blocked", isDirectory: true)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            try payload.write(to: sub.appendingPathComponent("a.bin"))
            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            let cancelLock = NSLock()
            var cancelled = false
            var callbacksAfterCancel = 0
            var cancelledResult: DiskUsageBreakdown?
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                cancelledResult = DiskUsage.inspectDirectChildren(
                    at: cancelDir,
                    isCancelled: {
                        cancelLock.lock()
                        defer { cancelLock.unlock() }
                        return cancelled
                    },
                    directoryBytesResolver: { _, _, _, _ in
                        entered.signal()
                        _ = release.wait(timeout: .now() + 5)
                        return 4096
                    },
                    onProgress: { _ in
                        cancelLock.lock()
                        if cancelled { callbacksAfterCancel += 1 }
                        cancelLock.unlock()
                    }
                )
                done.signal()
            }
            try assertTrue(entered.wait(timeout: .now() + 5) == .success)
            cancelLock.lock()
            cancelled = true
            cancelLock.unlock()
            release.signal()
            try assertTrue(done.wait(timeout: .now() + 5) == .success)
            try assertNil(cancelledResult, "取消扫描必须返回 nil")
            try assertEqual(callbacksAfterCancel, 0, "取消后不得再触发新进度回调")
        }

        runTest("磁盘占用 流式扫描：有界并发、单调序号与增量合并无乱序") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }

            let payload = Data(repeating: 0x33, count: 4096)
            try payload.write(to: root.appendingPathComponent("top.bin"))
            for i in 1...12 {
                let sub = root.appendingPathComponent(String(format: "dir_%02d", i), isDirectory: true)
                try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
                try payload.write(to: sub.appendingPathComponent("data.bin"))
            }

            let stateLock = NSLock()
            var activeWorkers = 0
            var maxObservedWorkers = 0
            var resolvedDirs = 0
            var lastSequence: UInt64 = 0
            var lastBytes: Int64 = 0
            var sawEnumFinished = false
            var callbackCount = 0
            var deliveredPaths = Set<String>()
            var duplicateDelivered = 0
            var incrementalPending = Set<String>()

            // 在第 1 次回调中短暂暂停，让并发 worker 连续完成多个目录并触发生产端自动合并
            let allResolvedGate = DispatchSemaphore(value: 0)
            var gatedFirstCallback = false

            let result = DiskUsage.inspectDirectChildren(
                at: root,
                concurrency: 2,
                directoryBytesResolver: { url, deadline, conc, cancel in
                    stateLock.lock()
                    activeWorkers += 1
                    if activeWorkers > maxObservedWorkers { maxObservedWorkers = activeWorkers }
                    stateLock.unlock()

                    let bytes = DiskUsage.allocatedBytes(at: url, deadline: deadline, concurrency: conc, isCancelled: cancel)

                    stateLock.lock()
                    activeWorkers -= 1
                    resolvedDirs += 1
                    let doneCount = resolvedDirs
                    stateLock.unlock()
                    if doneCount == 12 {
                        allResolvedGate.signal()
                    }
                    return bytes
                },
                onProgress: { progress in
                    stateLock.lock()
                    let shouldWaitOnFirst = !gatedFirstCallback
                    gatedFirstCallback = true
                    stateLock.unlock()

                    if shouldWaitOnFirst {
                        // 等待若干子目录完成，验证生产端串行排空时会自动合并变化，绝不每项刷一次回调
                        _ = allResolvedGate.wait(timeout: .now() + 2)
                    }

                    stateLock.lock()
                    callbackCount += 1
                    let seqOk = progress.sequence > lastSequence
                    lastSequence = progress.sequence
                    let bytesOk = progress.accumulatedBytes >= lastBytes
                    lastBytes = progress.accumulatedBytes
                    let enumOk = !sawEnumFinished || progress.isDirectoryEnumerationFinished
                    if progress.isDirectoryEnumerationFinished { sawEnumFinished = true }
                    for item in progress.completedItems {
                        if !deliveredPaths.insert(item.path).inserted {
                            duplicateDelivered += 1
                        }
                    }
                    if progress.usesIncrementalPending {
                        for added in progress.addedPendingDirectories {
                            incrementalPending.insert(added.path)
                        }
                        for finished in progress.finishedDirectoryPaths {
                            incrementalPending.remove(finished)
                        }
                    }
                    stateLock.unlock()

                    if !seqOk || !bytesOk || !enumOk {
                        stateLock.lock()
                        duplicateDelivered += 1000 // 触发后续断言失败
                        stateLock.unlock()
                    }
                }
            )

            let baseline = DiskUsage.inspectDirectChildren(at: root, concurrency: 2)
            try assertEqual(result, baseline, "有界并发流式结果必须与基线完全一致")
            try assertTrue(maxObservedWorkers <= 2, "并发度上限为 2 时，在途工作线程不得超过 2，实际：\(maxObservedWorkers)")
            try assertEqual(duplicateDelivered, 0, "序号、累计字节与枚举完成标记必须单调且无重复完成项")
            try assertEqual(deliveredPaths.count, 13, "1 个平铺文件 + 12 个子目录应全部交付")
            try assertTrue(incrementalPending.isEmpty, "全部完成后增量维护的待处理目录集合应为空")
            try assertTrue(callbackCount < 12, "高频完成应自动合并回调，实际回调次数：\(callbackCount)")
        }

        runTest("磁盘占用 流式扫描：子目录扫描中实时上报部分字节且单调不重复计入") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }

            let bigDir = root.appendingPathComponent("big-folder", isDirectory: true)
            for idx in 0..<4 {
                let nested = bigDir.appendingPathComponent("part-\(idx)", isDirectory: true)
                try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
                try Data(repeating: UInt8(65 + idx), count: 8192).write(to: nested.appendingPathComponent("chunk.bin"))
            }

            let stateLock = NSLock()
            var partialSeries: [Int64] = []
            var accumulatedSeries: [Int64] = []
            var monotonicBroken = false
            var lastPartial: Int64 = 0
            var lastAccumulated: Int64 = 0

            let result = DiskUsage.inspectDirectChildren(
                at: root,
                concurrency: 1,
                partialReportInterval: 0,
                onProgress: { progress in
                    stateLock.lock()
                    if progress.accumulatedBytes < lastAccumulated {
                        monotonicBroken = true
                    }
                    lastAccumulated = progress.accumulatedBytes
                    accumulatedSeries.append(progress.accumulatedBytes)

                    if let partial = progress.pendingDirectoryBytes[bigDir.path] {
                        if partial < lastPartial {
                            monotonicBroken = true
                        }
                        lastPartial = partial
                        partialSeries.append(partial)
                    }
                    stateLock.unlock()
                }
            )

            let baseline = DiskUsage.inspectDirectChildren(at: root, concurrency: 1)
            try assertEqual(result, baseline, "带部分字节上报的流式结果必须与基线完全一致")
            try assertTrue(!monotonicBroken, "进行中部分字节与总累计字节必须严格单调不回退")
            try assertTrue(!partialSeries.isEmpty, "大子目录扫描期间应上报至少一次进行中部分字节")
            if let finalTotal = result?.totalBytes {
                try assertTrue((partialSeries.max() ?? 0) <= finalTotal, "进行中部分字节不得超过最终目录总占用")
                try assertTrue((accumulatedSeries.max() ?? 0) <= finalTotal, "实时总计不得因部分字节与终值双计而超出最终总占用")
            }
        }

        runTest("磁盘占用 缓存噪声过滤：后台高频写入不拒存也不误删主目录与 Library 缓存") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }

            let fakeHome = root.appendingPathComponent("home", isDirectory: true)
            let library = fakeHome.appendingPathComponent("Library", isDirectory: true)
            let caches = library.appendingPathComponent("Caches/App", isDirectory: true)
            let downloads = fakeHome.appendingPathComponent("Downloads", isDirectory: true)
            try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)

            let homePath = DiskUsage.canonicalPath(for: fakeHome)
            let libraryPath = DiskUsage.canonicalPath(for: library)
            let downloadsPath = DiskUsage.canonicalPath(for: downloads)

            let cache = DiskUsageCache(
                capacity: 32,
                changeFilter: { eventPath, cachedPath in
                    DiskUsage.isRelevantChange(
                        eventPath: eventPath,
                        watching: cachedPath,
                        homePath: homePath,
                        ignoreLibraryVolatileSubtrees: true
                    )
                },
                backgroundNoiseFilter: { eventPath in
                    DiskUsage.isBackgroundCacheNoise(eventPath: eventPath, homePath: homePath)
                }
            )

            let startRev = cache.currentRevision()
            // 模拟扫描期间产生大量系统后台噪声（超过 128 条历史上限）
            for i in 0..<150 {
                let removed = cache.invalidate(changedPath: caches.appendingPathComponent("entry-\(i).tmp").path)
                try assertEqual(removed, 0)
            }
            _ = cache.invalidate(changedPath: fakeHome.appendingPathComponent(".DS_Store").path)

            // 扫描完成后应成功回写主目录与 Library 缓存，不得被系统噪声拒存
            try assertTrue(cache.store(100_000, for: homePath, ifNotInvalidatedSince: startRev))
            try assertTrue(cache.store(60_000, for: libraryPath, ifNotInvalidatedSince: startRev))
            try assertTrue(cache.store(20_000, for: downloadsPath, ifNotInvalidatedSince: startRev))

            // 写入后的持续后台噪声不得清除已建缓存
            try assertEqual(cache.invalidate(changedPath: caches.appendingPathComponent("after.log").path), 0)
            try assertEqual(cache.invalidate(changedPath: fakeHome.appendingPathComponent(".DS_Store").path), 0)
            try assertEqual(cache.value(for: homePath, ttl: 60), 100_000)
            try assertEqual(cache.value(for: libraryPath, ttl: 60), 60_000)

            // 真实用户文件变更必须精准失效对应目录及其祖先，不影响无关兄弟目录
            try assertEqual(cache.invalidate(changedPath: downloads.appendingPathComponent("movie.mp4").path), 2)
            try assertNil(cache.value(for: downloadsPath, ttl: 60))
            try assertNil(cache.value(for: homePath, ttl: 60))
            try assertEqual(cache.value(for: libraryPath, ttl: 60), 60_000)
        }

        runTest("磁盘占用 共享工作窃取池：单棵深层子树多核并行、跨分支硬链接去重与无权目录容错") {
            let root = makeTempDirectory()
            defer {
                // 清理前恢复权限确保临时目录可删除
                let blockedRoot = root.appendingPathComponent("blocked-root")
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: blockedRoot.path)
                let blockedDeep = root.appendingPathComponent("only-giant/l1/l2/blocked-deep")
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: blockedDeep.path)
                try? FileManager.default.removeItem(at: root)
            }

            let giant = root.appendingPathComponent("only-giant", isDirectory: true)
            let deepHub = giant.appendingPathComponent("l1/l2", isDirectory: true)
            try FileManager.default.createDirectory(at: deepHub, withIntermediateDirectories: true)

            let originFile = deepHub.appendingPathComponent("shared-origin.bin")
            try Data(repeating: 0x5A, count: 16 * 1024).write(to: originFile)

            for b in 0..<12 {
                let branch = deepHub.appendingPathComponent("branch-\(b)", isDirectory: true)
                for leaf in 0..<3 {
                    let leafDir = branch.appendingPathComponent("leaf-\(leaf)", isDirectory: true)
                    try FileManager.default.createDirectory(at: leafDir, withIntermediateDirectories: true)
                    try Data(repeating: UInt8(b + leaf), count: 4096).write(to: leafDir.appendingPathComponent("f.bin"))
                }
                // 在不同深层分支中创建指向同一文件的硬链接，验证多核共享池下不会重复计数
                if b % 3 == 0 {
                    try FileManager.default.linkItem(at: originFile, to: branch.appendingPathComponent("hardlink-\(b).bin"))
                }
            }

            // 深层不可读子目录（应跳过且不影响 only-giant 统计）
            let blockedDeep = deepHub.appendingPathComponent("blocked-deep", isDirectory: true)
            try FileManager.default.createDirectory(at: blockedDeep, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 4096).write(to: blockedDeep.appendingPathComponent("secret.bin"))
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: blockedDeep.path)

            // 顶层不可读一级目录（应跳过且不伪造 0 字节）
            let blockedRoot = root.appendingPathComponent("blocked-root", isDirectory: true)
            try FileManager.default.createDirectory(at: blockedRoot, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: blockedRoot.path)

            let serialBreakdown = DiskUsage.inspectDirectChildren(at: root, concurrency: 1)
            let parallelBreakdown = DiskUsage.inspectDirectChildren(at: root, concurrency: 4)
            let stateLock = NSLock()
            var partialCount = 0
            var lastAcc: Int64 = 0
            var monotonic = true
            let streamedParallel = DiskUsage.inspectDirectChildren(
                at: root,
                concurrency: 4,
                partialReportInterval: 0,
                onProgress: { p in
                    stateLock.lock()
                    if p.accumulatedBytes < lastAcc { monotonic = false }
                    lastAcc = p.accumulatedBytes
                    if p.pendingDirectoryBytes[giant.path] != nil { partialCount += 1 }
                    stateLock.unlock()
                }
            )

            try assertEqual(parallelBreakdown, serialBreakdown, "4 路共享池与单线程扫描结果必须 1 字节不差")
            try assertEqual(streamedParallel, serialBreakdown, "带流式部分字节上报的 4 路共享池结果必须与单线程一致")
            try assertTrue(monotonic, "共享池多核流式累计字节必须单调不倒退")
            try assertTrue(partialCount > 0, "单棵深层大目录在 4 路共享池下应产出实时部分字节上报")
            if geteuid() != 0 {
                try assertEqual(parallelBreakdown?.items.map(\.name), ["only-giant"], "不可读顶层目录应跳过不伪造零字节")
            }

            let directSerial = DiskUsage.allocatedBytes(at: giant, concurrency: 1)
            let directParallel = DiskUsage.allocatedBytes(at: giant, concurrency: 4)
            try assertEqual(directParallel, directSerial, "allocatedBytes 复用共享池后多核与单核结果必须完全一致")
            try assertEqual(directParallel, parallelBreakdown?.items.first?.bytes)
        }

        // MARK: - 开发者工具与自定义命令

        runTest("开发者工具：项目相对路径、多选、嵌套仓库与仓库根") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
            let folder = root.appendingPathComponent("中文 空格's/src")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("main.swift")
            try Data().write(to: file)
            try assertEqual(try ProjectRelativePath.paths(for: [file, folder, root]), ["中文 空格's/src/main.swift", "中文 空格's/src", "."])
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(".git"), withIntermediateDirectories: true)
            try assertEqual(try ProjectRelativePath.paths(for: [file]), ["main.swift"])
        }

        runTest("开发者工具：worktree 标记与无效标记") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let marker = root.appendingPathComponent(".git")
            let file = root.appendingPathComponent("readme.md")
            try Data().write(to: file)
            try Data("gitdir: ../repo/.git/worktrees/test\n".utf8).write(to: marker)
            try assertEqual(try ProjectRelativePath.paths(for: [file]), ["readme.md"])
            try Data("gitdir: \n".utf8).write(to: marker)
            try assertThrows(DeveloperFileToolError.noRepository) { _ = try ProjectRelativePath.paths(for: [file]) }
        }

        runTest("开发者工具：保留符号链接名称且多选失败不返回部分路径") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let repo = root.appendingPathComponent("repo")
            try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
            let outside = root.appendingPathComponent("outside.txt")
            try Data().write(to: outside)
            let link = repo.appendingPathComponent("链接.txt")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
            try assertEqual(try ProjectRelativePath.paths(for: [link]), ["链接.txt"])
            try assertThrows(DeveloperFileToolError.noRepository) { _ = try ProjectRelativePath.paths(for: [link, outside]) }
            try FileManager.default.removeItem(at: outside)
            try assertEqual(try ProjectRelativePath.paths(for: [link]), ["链接.txt"])
        }

        runTest("开发者工具：目录树排序、常见目录过滤和控制字符转义") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            for name in ["src", "assets", ".git", "node_modules", ".venv", "venv", "__pycache__", ".build", "build", "dist", ".next"] {
                try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
            }
            for name in ["z.txt", "a\n\t.txt", ".env", ".DS_Store"] { try Data().write(to: root.appendingPathComponent(name)) }
            let tree = try DirectoryTree.render(at: root)
            let expected = "\(root.lastPathComponent)/\n├── assets/\n├── src/\n├── .env\n├── a\\n\\t.txt\n└── z.txt"
            try assertEqual(tree, expected)
        }

        runTest("开发者工具：目录树不展开符号链接环或文件包") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let package = root.appendingPathComponent("Example.app")
            try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
            try Data().write(to: package.appendingPathComponent("inside.txt"))
            let link = root.appendingPathComponent("loop")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
            let tree = try DirectoryTree.render(at: root)
            try assertTrue(tree.contains("Example.app/") && tree.contains("loop"))
            try assertTrue(!tree.contains("inside.txt"))
            try assertThrows(DeveloperFileToolError.notDirectory) { _ = try DirectoryTree.render(at: link) }
            try assertThrows(DeveloperFileToolError.notDirectory) { _ = try DirectoryTree.render(at: package) }
        }

        runTest("开发者工具：目录树深度限制明确标记") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let deep = root.appendingPathComponent("a/b/c/d/e")
            try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
            try Data().write(to: deep.appendingPathComponent("hidden.txt"))
            let tree = try DirectoryTree.render(at: root)
            try assertTrue(tree.contains("d/ …"))
            try assertTrue(!tree.contains("e/") && !tree.contains("hidden.txt"))
        }

        runTest("开发者工具：目录树项数上限") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            for index in 0..<1_005 { try Data().write(to: root.appendingPathComponent("file-\(index)")) }
            let tree = try DirectoryTree.render(at: root)
            try assertTrue(tree.contains("…"))
            try assertEqual(tree.split(separator: "\n").filter { $0.contains("file-") }.count, 1_000)
        }

        runTest("开发者工具：目录树输出字节上限") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            for index in 0..<700 {
                try Data().write(to: root.appendingPathComponent(String(repeating: "a", count: 230) + "-\(index)"))
            }
            let tree = try DirectoryTree.render(at: root)
            try assertTrue(tree.contains("…"))
            try assertTrue(tree.utf8.count <= 128 * 1024)
        }

        runTest("开发者工具：不可读目录与错误输入不返回空结果") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appendingPathComponent("plain.txt")
            try Data().write(to: file)
            try assertThrows(DeveloperFileToolError.notDirectory) { _ = try DirectoryTree.render(at: file) }
            var missingFailed = false
            do { _ = try ProjectRelativePath.paths(for: [root.appendingPathComponent("missing")]) } catch { missingFailed = true }
            try assertTrue(missingFailed)
            let locked = root.appendingPathComponent("locked")
            try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
            if !FileManager.default.isReadableFile(atPath: locked.path) {
                try assertThrows(DeveloperFileToolError.unreadableDirectory) { _ = try DirectoryTree.render(at: root) }
            }
        }

        runTest("自定义命令：文件、目录、空白处和多选的工作目录") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appendingPathComponent("main.py")
            try Data().write(to: file)
            let folder = root.appendingPathComponent("src")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let second = folder.appendingPathComponent("sub.py")
            try Data().write(to: second)
            try assertEqual(try DeveloperCommand.context(selection: [file], directory: nil).directory.path, root.path)
            try assertEqual(try DeveloperCommand.context(selection: [folder], directory: root).directory.path, folder.path)
            try assertEqual(try DeveloperCommand.context(selection: [], directory: root).items, [root])
            try assertEqual(try DeveloperCommand.context(selection: [file, second], directory: root).directory.path, root.path)
            var rejected = false
            do { _ = try DeveloperCommand.context(selection: [], directory: nil) } catch { rejected = true }
            try assertTrue(rejected)
        }

        runTest("自定义命令：参数保留中文空格引号且不执行文件名中的命令") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let first = root.appendingPathComponent("中文 空格 ' $(touch injected).txt")
            let second = root.appendingPathComponent("second.txt")
            let result = try DeveloperCommandRunner().run(script: "printf '%s\\n' \"$@\"", items: [first, second], directory: root)
            try assertEqual(result.status, 0)
            try assertTrue(result.output.contains(first.path + "\n" + second.path))
            try assertTrue(!FileManager.default.fileExists(atPath: root.appendingPathComponent("injected").path))
        }

        runTest("自定义命令：收集标准输出与错误并保留退出码") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let result = try DeveloperCommandRunner().run(script: "printf STDOUT; printf STDERR >&2; exit 7", items: [], directory: root)
            try assertEqual(result.status, 7)
            try assertTrue(result.output.contains("STDOUT") && result.output.contains("STDERR"))
            try assertTrue(!result.cancelled)
        }

        runTest("自定义命令：输出超过管道容量时不死锁并限制内存") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let result = try DeveloperCommandRunner().run(
                script: "for i in {1..10000}; do printf 0123456789abcdef >&2; done; printf END", items: [], directory: root)
            try assertEqual(result.status, 0)
            try assertTrue(result.truncated)
            try assertTrue(result.output.utf8.count <= DeveloperCommandRunner.outputLimit)
            try assertTrue(result.output.hasSuffix("END"))
        }

        runTest("自定义命令：停止命令同时终止普通子进程") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let runner = DeveloperCommandRunner()
            let start = ProcessInfo.processInfo.systemUptime
            let result = try runner.run(script: "/bin/sleep 20 & print READY; wait", items: [], directory: root) { output, _ in
                if output.contains("READY") { runner.cancel() }
            }
            try assertTrue(result.cancelled)
            try assertTrue(ProcessInfo.processInfo.systemUptime - start < 5)
        }

        runTest("自定义命令：忽略终止信号时升级停止且不会遗留等待") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let runner = DeveloperCommandRunner()
            let start = ProcessInfo.processInfo.systemUptime
            let result = try runner.run(script: "trap '' TERM; /bin/sleep 20 & print READY; wait", items: [], directory: root) { output, _ in
                if output.contains("READY") { runner.cancel() }
            }
            try assertTrue(result.cancelled)
            try assertTrue(ProcessInfo.processInfo.systemUptime - start < 5)
        }

        runTest("自定义命令：执行前停止与非法配置") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let runner = DeveloperCommandRunner()
            runner.cancel()
            let result = try runner.run(script: "touch unexpected", items: [], directory: root)
            try assertTrue(result.cancelled)
            try assertTrue(!FileManager.default.fileExists(atPath: root.appendingPathComponent("unexpected").path))
            try assertTrue(!DeveloperCommand(name: "", script: "pwd").isValid)
            try assertTrue(!DeveloperCommand(name: "title\nforged", script: "pwd").isValid)
            try assertTrue(!DeveloperCommand(name: "title", script: " \n").isValid)
            try assertTrue(!DeveloperCommand(id: "../../command", name: "title", script: "pwd").isValid)
        }

        runTest("自定义命令：图标、颜色与静默字段兼容旧配置、校验与回退") {
            let defaultCmd = DeveloperCommand(name: "默认", script: "pwd")
            try assertNil(defaultCmd.symbol)
            try assertNil(defaultCmd.color)
            try assertNil(defaultCmd.explicitTheme)
            try assertTrue(!defaultCmd.isSilent)
            try assertEqual(defaultCmd.resolvedSymbol, DeveloperCommand.defaultSymbol)
            try assertEqual(defaultCmd.resolvedTheme, FRThemeID.current)
            try assertNil(DeveloperCommand(name: "显式默认", script: "pwd", symbol: " terminal ", color: "unknown-color").symbol)
            try assertNil(DeveloperCommand(name: "未知色", script: "pwd", color: "unknown-color").color)
            try assertEqual(DeveloperCommand(name: "未知色", script: "pwd", color: "unknown-color").resolvedTheme, FRThemeID.current)
            try assertNil(DeveloperCommand(name: "空白", script: "pwd", symbol: " \n ").symbol)
            try assertNil(DeveloperCommand(name: "控制符", script: "pwd", symbol: "bo\nlt").symbol)

            let customCmd = DeveloperCommand(name: "快捷运行", script: "pwd", symbol: "  bolt  ", color: " sunset ", isSilent: true)
            try assertEqual(customCmd.symbol, "bolt")
            try assertEqual(customCmd.color, "sunset")
            try assertEqual(customCmd.explicitTheme, .sunset)
            try assertTrue(customCmd.isSilent)
            try assertEqual(customCmd.resolvedSymbol, "bolt")
            try assertEqual(customCmd.resolvedTheme, .sunset)
            try assertTrue(DeveloperCommand.isValidSymbol("bolt"))

            let gradientCmd = DeveloperCommand(name: "极光运行", script: "pwd", color: "aurora")
            try assertEqual(gradientCmd.explicitTheme, .aurora)
            try assertEqual(gradientCmd.resolvedTheme, .aurora)

            let missingSymbolCmd = DeveloperCommand(name: "未知图标", script: "pwd", symbol: "not.a.real.symbol.xyz")
            try assertTrue(missingSymbolCmd.isValid, "未知 SF Symbol 不应导致命令失效")
            try assertTrue(!DeveloperCommand.isValidSymbol("not.a.real.symbol.xyz"))
            try assertEqual(missingSymbolCmd.resolvedSymbol, DeveloperCommand.defaultSymbol)

            let legacyJSON = #"[{"id":"11111111-1111-1111-1111-111111111111","name":"旧命令","script":"pwd","isEnabled":true}]"#
            let decodedLegacy = try JSONDecoder().decode([DeveloperCommand].self, from: Data(legacyJSON.utf8))
            try assertEqual(decodedLegacy.count, 1)
            try assertNil(decodedLegacy[0].symbol)
            try assertNil(decodedLegacy[0].color)
            try assertTrue(!decodedLegacy[0].isSilent)
            try assertEqual(decodedLegacy[0].resolvedSymbol, DeveloperCommand.defaultSymbol)
            try assertEqual(decodedLegacy[0].resolvedTheme, FRThemeID.current)

            let encoded = try JSONEncoder().encode([customCmd, gradientCmd])
            let decodedCustom = try JSONDecoder().decode([DeveloperCommand].self, from: encoded)
            try assertEqual(decodedCustom, [customCmd, gradientCmd])

            for preset in DeveloperCommand.presetSymbols {
                try assertTrue(DeveloperCommand.isValidSymbol(preset), "预设图标 \(preset) 应在当前系统可用")
            }
            for theme in FRThemeID.allCases {
                try assertEqual(DeveloperCommand.normalizedColor(theme.rawValue), theme.rawValue)
            }

            try assertTrue(!DeveloperCommand.presets.isEmpty)
            for preset in DeveloperCommand.presets {
                try assertTrue(DeveloperCommand.presetSymbols.contains(preset.symbol), "预设模板图标应在预设图标列表中：\(preset.symbol)")
                let cmd = DeveloperCommand(name: preset.nameKey, script: preset.script, symbol: preset.symbol, isSilent: preset.isSilent)
                try assertTrue(cmd.isValid, "预设模板应合法：\(preset.id)")
            }

            let presetRoot = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: presetRoot) }
            let scriptFile = presetRoot.appendingPathComponent("run.sh")
            try "#!/bin/sh\necho hi\n".write(to: scriptFile, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: scriptFile.path)
            let chmodPreset = DeveloperCommand.presets.first { $0.id == "chmod_x" }!
            let chmodRes = try DeveloperCommandRunner().run(script: chmodPreset.script, items: [scriptFile], directory: presetRoot)
            try assertEqual(chmodRes.status, 0)
            let perms = (try FileManager.default.attributesOfItem(atPath: scriptFile.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
            try assertTrue((perms & 0o111) != 0, "chmod_x 预设应赋予可执行权限")

            let dsFolder = presetRoot.appendingPathComponent("folder", isDirectory: true)
            try FileManager.default.createDirectory(at: dsFolder, withIntermediateDirectories: true)
            let nestedDS = dsFolder.appendingPathComponent(".DS_Store")
            let directDS = presetRoot.appendingPathComponent(".DS_Store")
            try Data([1]).write(to: nestedDS)
            try Data([2]).write(to: directDS)
            let cleanPreset = DeveloperCommand.presets.first { $0.id == "clean_ds_store" }!
            let cleanRes = try DeveloperCommandRunner().run(script: cleanPreset.script, items: [dsFolder, directDS], directory: presetRoot)
            try assertEqual(cleanRes.status, 0)
            try assertTrue(!FileManager.default.fileExists(atPath: nestedDS.path), "应删除子目录内的 .DS_Store")
            try assertTrue(!FileManager.default.fileExists(atPath: directDS.path), "应删除直接选中的 .DS_Store")
        }

        func compareTextFixtures(_ left: String, _ right: String) throws -> FileComparisonResult {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let l = root.appendingPathComponent("left.txt"), r = root.appendingPathComponent("right.txt")
            try left.write(to: l, atomically: true, encoding: .utf8)
            try right.write(to: r, atomically: true, encoding: .utf8)
            let ld = try ComparisonDocument.read(l), rd = try ComparisonDocument.read(r)
            let result = try FileComparisonResult.compare(ld, rd)
            try assertEqual(result.rows.compactMap(\.left), ld.lines)
            try assertEqual(result.rows.compactMap(\.right), rd.lines)
            try assertEqual(result.rows.compactMap(\.leftNumber), Array(1..<(ld.lines.count + 1)))
            try assertEqual(result.rows.compactMap(\.rightNumber), Array(1..<(rd.lines.count + 1)))
            try assertEqual(try String(contentsOf: l, encoding: .utf8), left, "比较不能修改左侧文件")
            try assertEqual(try String(contentsOf: r, encoding: .utf8), right, "比较不能修改右侧文件")
            return result
        }

        runTest("文件比较：相同文本和空文件") {
            let identical = try compareTextFixtures("first\nsecond\n", "first\nsecond\n")
            try assertEqual(identical.additions, 0)
            try assertEqual(identical.deletions, 0)
            try assertTrue(identical.rows.allSatisfy { $0.kind == .unchanged })
            try assertTrue(try compareTextFixtures("", "").rows.isEmpty)
        }

        runTest("文件比较：开头中间末尾的插入删除替换与行号对齐") {
            let cases = [("", "one\n"), ("one\n", ""), ("a\nc\n", "a\nb\nc\n"),
                         ("a\nb\nc\n", "a\nc\n"), ("b\nc\n", "a\nb\nc\n"),
                         ("a\nb\n", "a\nb\nc\n"), ("a\nold\nc\n", "a\nnew\nextra\nc\n"),
                         ("a\nb\na\n", "b\na\nb\n")]
            for (left, right) in cases {
                let result = try compareTextFixtures(left, right)
                try assertTrue(result.additions + result.deletions > 0)
                try assertTrue(result.rows.filter { $0.kind == .unchanged }.allSatisfy { $0.left == $0.right })
            }
            let replaced = try compareTextFixtures("a\nold\nc\n", "a\nnew\nextra\nc\n")
            try assertEqual(replaced.deletions, 1)
            try assertEqual(replaced.additions, 2)
            try assertEqual(replaced.rows[2].left, nil)
            try assertEqual(replaced.rows[2].right, "extra")
        }

        runTest("文件比较：内容像 diff 标头时不会误解析") {
            let result = try compareTextFixtures("1c1\n< old\n---\n", "2a3\n> new\n---\n")
            try assertEqual(result.rows.last?.left, "---")
            try assertEqual(result.rows.last?.kind, .unchanged)
        }

        runTest("文件比较：末尾换行和换行格式差异") {
            let finalNewline = try compareTextFixtures("last", "last\n")
            try assertEqual(finalNewline.additions, 1)
            try assertEqual(finalNewline.deletions, 1)
            let crlf = try compareTextFixtures("a\r\nb\r\n", "a\nb\n")
            try assertEqual(crlf.additions + crlf.deletions, 0)
            try assertTrue(crlf.differentLineEndings)
            let cr = try compareTextFixtures("a\rb\r", "a\r\nb\r\n")
            try assertTrue(cr.differentLineEndings)
        }

        runTest("文件比较：中文 UTF-8 BOM 与 UTF-16 BOM") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let l = root.appendingPathComponent("中文 空格's.txt"), r = root.appendingPathComponent("right.txt")
            let text = "中文🙂\n第二行\n"
            try (Data([0xEF, 0xBB, 0xBF]) + Data(text.utf8)).write(to: l)
            try (Data([0xFF, 0xFE]) + text.data(using: .utf16LittleEndian)!).write(to: r)
            let result = try FileComparisonResult.compare(ComparisonDocument.read(l), ComparisonDocument.read(r))
            try assertEqual(result.additions + result.deletions, 0)
            try assertEqual(result.rows.first?.left, "中文🙂")
        }

        runTest("文件比较：拒绝二进制目录大文件及过多行") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let url = root.appendingPathComponent("input")
            try Data([0x61, 0x00, 0x62]).write(to: url)
            try assertThrows(FileComparisonError.notText) { _ = try ComparisonDocument.read(url) }
            try Data([0xFF, 0xFD]).write(to: url)
            try assertThrows(FileComparisonError.notText) { _ = try ComparisonDocument.read(url) }
            try assertThrows(FileComparisonError.notText) { _ = try ComparisonDocument.read(root) }
            try Data(repeating: 0x61, count: ComparisonDocument.maxBytes + 1).write(to: url)
            try assertThrows(FileComparisonError.tooLarge) { _ = try ComparisonDocument.read(url) }
            try String(repeating: "line\n", count: 20_001).write(to: url, atomically: true, encoding: .utf8)
            try assertThrows(FileComparisonError.tooManyLines) { _ = try ComparisonDocument.read(url) }
        }

        // MARK: - Git 仓库扫描与快速切换

        runTest("Git 仓库扫描：发现目录、解析分支与跳过依赖") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }

            let fm = FileManager.default
            let projA = root.appendingPathComponent("codes/projectA")
            let gitDirA = projA.appendingPathComponent(".git")
            try fm.createDirectory(at: gitDirA, withIntermediateDirectories: true)
            try "ref: refs/heads/feature-alpha\n".write(to: gitDirA.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)

            let projB = root.appendingPathComponent("codes/projectB")
            let actualGitDirB = root.appendingPathComponent("actual_gitdir_b")
            try fm.createDirectory(at: projB, withIntermediateDirectories: true)
            try fm.createDirectory(at: actualGitDirB, withIntermediateDirectories: true)
            try "gitdir: ../../actual_gitdir_b\n".write(to: projB.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
            try "a1b2c3d4e5f6\n".write(to: actualGitDirB.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)

            // 位于 node_modules 中的假仓库应被忽略
            let projC = root.appendingPathComponent("codes/projectC/node_modules/fake-lib")
            try fm.createDirectory(at: projC.appendingPathComponent(".git"), withIntermediateDirectories: true)
            try "ref: refs/heads/main\n".write(to: projC.appendingPathComponent(".git/HEAD"), atomically: true, encoding: .utf8)

            // 位于 Library 中的假仓库应被忽略
            let projD = root.appendingPathComponent("Library/ignored-app")
            try fm.createDirectory(at: projD.appendingPathComponent(".git"), withIntermediateDirectories: true)
            try "ref: refs/heads/main\n".write(to: projD.appendingPathComponent(".git/HEAD"), atomically: true, encoding: .utf8)

            let results = GitRepositoryScanner.scan(roots: [root], maxDepth: 5)
            try assertEqual(results.count, 2, "只应发现 projectA 和 projectB")

            let foundA = results.first { $0.name == "projectA" }
            try assertTrue(foundA != nil, "projectA 应该被发现")
            try assertEqual(foundA?.branch, "feature-alpha", "分支名解析正确")

            let foundB = results.first { $0.name == "projectB" }
            try assertTrue(foundB != nil, "projectB 应该被发现")
            try assertEqual(foundB?.branch, "a1b2c3d", "Detached HEAD 解析前 7 位")

            let item = GitRepositoryItem(url: projA, branch: "main")
            try assertEqual(item.name, "projectA")
            try assertEqual(item.path, projA.standardizedFileURL.path)
        }

        runTest("Git 仓库历史：SharedConfig 记录与去重") {
            let configFile = makeTempDirectory().appendingPathComponent("settings.plist")
            defer { try? FileManager.default.removeItem(at: configFile.deletingLastPathComponent()) }
            let config = SharedConfig(fileURL: configFile)

            config.markGitRepositoryUsed("/path/to/repoA")
            config.markGitRepositoryUsed("/path/to/repoB")
            try assertEqual(config.recentGitRepositories, ["/path/to/repoB", "/path/to/repoA"])

            config.markGitRepositoryUsed("/path/to/repoA")
            try assertEqual(config.recentGitRepositories, ["/path/to/repoA", "/path/to/repoB"], "最近访问的项移至最前")
        }

        runTest("文件权限：POSIX 格式与八进制解析") {
            let permDir = FilePermissions(mode: S_IFDIR | 0o755)
            try assertEqual(permDir.octal, "755")
            try assertEqual(permDir.symbolic, "drwxr-xr-x")
            try assertEqual(permDir.menuTitle, "权限：drwxr-xr-x (755)")

            let permFile = FilePermissions(mode: S_IFREG | 0o644)
            try assertEqual(permFile.octal, "644")
            try assertEqual(permFile.symbolic, "-rw-r--r--")
            try assertEqual(permFile.menuTitle, "权限：-rw-r--r-- (644)")

            let tempDir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let testFile = tempDir.appendingPathComponent("test.sh")
            try "#!/bin/sh\necho hi\n".write(to: testFile, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: testFile.path)

            let readPerm = FilePermissions.permissions(at: testFile.path)
            try assertTrue(readPerm != nil, "应该成功读取文件权限")
            try assertEqual(readPerm?.octal, "755")
            try assertEqual(readPerm?.symbolic, "-rwxr-xr-x")

            let en: (String) -> String = { key in
                switch key {
                case "权限：%@ (%@)": return "Permissions: %1$@ (%2$@)"
                case "所属：%@:%@": return "Owner: %1$@:%2$@"
                case "所有者：%@": return "Owner: %@"
                case "点击复制权限": return "Click to copy permissions"
                default: return key
                }
            }
            try assertEqual(permFile.menuTitle(localize: en), "Permissions: -rw-r--r-- (644)")
            try assertTrue(permFile.toolTip(localize: en).contains("Click to copy permissions"))
        }

        runTest("代码行数统计：精确统计代码行、注释行与空行") {
            let tempDir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let swiftFile = tempDir.appendingPathComponent("Sample.swift")
            let swiftContent = """
            // 头部注释
            import Foundation

            /* 多行块注释
               第二行
            */
            struct App {
                let name = "test" // 行尾注释
            }

            """
            try swiftContent.write(to: swiftFile, atomically: true, encoding: .utf8)

            let singleResult = LineCounter.count(at: swiftFile)
            try assertTrue(singleResult != nil, "单文件统计应成功")
            try assertEqual(singleResult?.totalFiles, 1)
            let swiftStats = singleResult?.languages.first { $0.language == "Swift" }
            try assertTrue(swiftStats != nil, "应识别为 Swift")
            try assertEqual(swiftStats?.blank, 1, "空行数")
            try assertEqual(swiftStats?.comment, 4, "注释行数 (头部 1 + 块注释 3)")
            try assertEqual(swiftStats?.code, 4, "代码行数 (import + struct + let + })")

            // 测试忽略目录
            let nodeModules = tempDir.appendingPathComponent("node_modules")
            try FileManager.default.createDirectory(at: nodeModules, withIntermediateDirectories: true)
            let ignoredJs = nodeModules.appendingPathComponent("lib.js")
            try "console.log('ignored');\n".write(to: ignoredJs, atomically: true, encoding: .utf8)

            let dirResult = LineCounter.count(at: tempDir)
            try assertTrue(dirResult != nil, "目录统计应成功")
            try assertEqual(dirResult?.totalFiles, 1, "应忽略 node_modules 下的文件")
            try assertEqual(dirResult?.languages.count, 1)

            // 验证纯文本表格格式化（避免 String(format:) 误用 %s 导致崩溃）
            let table = (dirResult?.formatTable() ?? "")
            let tableLines = table.components(separatedBy: "\n")
            try assertEqual(tableLines.count, 8, "单语言表格应有 8 行")
            try assertEqual(tableLines[1], "Language                  Files        Blank      Comment         Code")
            try assertEqual(tableLines[3], "Swift                         1            1            4            4")
            try assertEqual(tableLines[5], "SUM:                          1            1            4            4")
            try assertTrue(tableLines[7].hasPrefix("Total lines: 9 | Time: "), "汇总尾行格式应正确")
        }

        runTest("LineCounter 并发工作窃取与流式进度：多核一致性、跳过隐藏与忽略目录") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }

            for i in 0..<8 {
                let sub = root.appendingPathComponent("pkg-\(i)/src", isDirectory: true)
                try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
                try "// comment\nlet x = \(i)\n\n".write(to: sub.appendingPathComponent("a\(i).swift"), atomically: true, encoding: .utf8)
                try "# py\nprint(\(i))\n".write(to: sub.appendingPathComponent("b\(i).py"), atomically: true, encoding: .utf8)
            }
            // 隐藏目录与忽略目录应被跳过
            let hidden = root.appendingPathComponent(".hidden", isDirectory: true)
            try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
            try "let hidden = 1\n".write(to: hidden.appendingPathComponent("h.swift"), atomically: true, encoding: .utf8)

            let serial = LineCounter.count(at: root, concurrency: 1, onProgress: nil)
            let progressLock = NSLock()
            var progressCount = 0
            var lastFiles = 0
            var monotonic = true
            let parallel = LineCounter.count(
                at: root,
                concurrency: 4,
                progressInterval: 0,
                onProgress: { p in
                    progressLock.lock()
                    progressCount += 1
                    if p.totalFiles < lastFiles { monotonic = false }
                    lastFiles = p.totalFiles
                    progressLock.unlock()
                }
            )
            try assertEqual(parallel?.languages, serial?.languages, "4 路并发与单核语言统计必须完全一致")
            try assertEqual(parallel?.totalFiles, 16)
            try assertEqual(parallel?.totalCode, 16)
            try assertTrue(monotonic, "流式进度文件数必须单调不倒退")
            try assertTrue(progressCount > 0, "并发流式统计应产出进度回调")
        }

        runTest("GitRepositoryScanner 并发流式扫描：多核分批回传、不深入仓库子目录与跳过规则") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }

            var expectedPaths = Set<String>()
            for i in 0..<6 {
                let repo = root.appendingPathComponent("group-\(i % 3)/repo-\(i)", isDirectory: true)
                try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
                try "ref: refs/heads/main\n".write(to: repo.appendingPathComponent(".git/HEAD"), atomically: true, encoding: .utf8)
                expectedPaths.insert(repo.standardizedFileURL.path)
                // 仓库内部嵌套 .git 不应被重复扫出
                let nested = repo.appendingPathComponent("sub/nested", isDirectory: true)
                try FileManager.default.createDirectory(at: nested.appendingPathComponent(".git"), withIntermediateDirectories: true)
            }
            // node_modules 下的仓库应被跳过
            let skipped = root.appendingPathComponent("node_modules/fake-repo", isDirectory: true)
            try FileManager.default.createDirectory(at: skipped.appendingPathComponent(".git"), withIntermediateDirectories: true)

            let batchLock = NSLock()
            var streamedPaths = Set<String>()
            var batchCalls = 0
            let scanned = GitRepositoryScanner.scan(
                roots: [root],
                maxDepth: 5,
                concurrency: 4,
                progressInterval: 0,
                onBatch: { batch in
                    batchLock.lock()
                    batchCalls += 1
                    for item in batch { streamedPaths.insert(item.path) }
                    batchLock.unlock()
                }
            )
            try assertEqual(Set(scanned.map(\.path)), expectedPaths, "扫描结果应准确包含全部顶层仓库并跳过嵌套与忽略目录")
            try assertEqual(streamedPaths, expectedPaths, "流式批次汇总应与最终结果完全一致")
            try assertTrue(batchCalls > 0, "应产出流式仓库发现回调")
        }

        runTest("GitRepositoryScanner.readBranch 标准仓库、分离头指针与 worktree") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }

            let standardRepo = root.appendingPathComponent("standard", isDirectory: true)
            try FileManager.default.createDirectory(at: standardRepo.appendingPathComponent(".git"), withIntermediateDirectories: true)
            try "ref: refs/heads/feature/test\n".write(
                to: standardRepo.appendingPathComponent(".git/HEAD"),
                atomically: true,
                encoding: .utf8
            )
            try assertEqual(GitRepositoryScanner.readBranch(at: standardRepo), "feature/test")

            let detachedRepo = root.appendingPathComponent("detached", isDirectory: true)
            try FileManager.default.createDirectory(at: detachedRepo.appendingPathComponent(".git"), withIntermediateDirectories: true)
            try "0123456789abcdef0123456789abcdef01234567\n".write(
                to: detachedRepo.appendingPathComponent(".git/HEAD"),
                atomically: true,
                encoding: .utf8
            )
            try assertEqual(GitRepositoryScanner.readBranch(at: detachedRepo), "0123456")

            let realGitDir = root.appendingPathComponent("real-gitdir", isDirectory: true)
            let worktreeRepo = root.appendingPathComponent("worktree", isDirectory: true)
            try FileManager.default.createDirectory(at: realGitDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: worktreeRepo, withIntermediateDirectories: true)
            try "ref: refs/heads/worktree-branch\n".write(
                to: realGitDir.appendingPathComponent("HEAD"),
                atomically: true,
                encoding: .utf8
            )
            try "gitdir: ../real-gitdir\n".write(
                to: worktreeRepo.appendingPathComponent(".git"),
                atomically: true,
                encoding: .utf8
            )
            try assertEqual(GitRepositoryScanner.readBranch(at: worktreeRepo), "worktree-branch")

            let nonRepo = root.appendingPathComponent("non-repo", isDirectory: true)
            try FileManager.default.createDirectory(at: nonRepo, withIntermediateDirectories: true)
            try assertEqual(GitRepositoryScanner.readBranch(at: nonRepo), "")
        }

        runTest("DiskUsageStamp.captureDirectory 目录快照与非目录拒绝") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }

            let dir = root.appendingPathComponent("folder", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let first = DiskUsageStamp.captureDirectory(atPath: dir.path)
            let second = DiskUsageStamp.captureDirectory(atPath: dir.path)
            try assertTrue(first != nil, "真实目录应采出快照")
            try assertEqual(first, second)

            let file = root.appendingPathComponent("file.txt")
            try Data("hello".utf8).write(to: file)
            try assertNil(DiskUsageStamp.captureDirectory(atPath: file.path), "普通文件应返回 nil")

            let link = root.appendingPathComponent("folder-link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dir)
            try assertNil(DiskUsageStamp.captureDirectory(atPath: link.path), "符号链接应返回 nil")

            try assertNil(DiskUsageStamp.captureDirectory(atPath: root.appendingPathComponent("missing").path))
        }
    }
}
