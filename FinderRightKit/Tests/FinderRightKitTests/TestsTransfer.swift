import Foundation
import FinderRightKit

enum TransferTests {
    static func run() {
        runTest("文件传输：首项开始前取消零磁盘写入且全部标记未开始") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let srcDir = root.appendingPathComponent("src", isDirectory: true)
            let dstDir = root.appendingPathComponent("dst", isDirectory: true)
            try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)

            let files = ["a.txt", "b.txt", "c.txt"].map { srcDir.appendingPathComponent($0) }
            for f in files { try Data("data".utf8).write(to: f) }

            let result = FileTransferBatch.execute(
                sourcePaths: files.map(\.path),
                destDir: dstDir,
                mode: .move,
                missingSourceMessage: "源文件不存在",
                destinationInsideSourceMessage: "不能放进它自身内部",
                isCancelled: { true }
            )

            try assertTrue(result.cancelled)
            try assertEqual(result.done.count, 0)
            try assertEqual(result.failed, 0)
            try assertEqual(result.alreadyInDestination, 0)
            try assertEqual(result.notStarted, 3)
            try assertEqual(result.undoableItems.count, 0)
            try assertEqual(result.itemResults.map(\.sourcePath), files.map(\.path))
            try assertTrue(result.itemResults.allSatisfy { $0.outcome == .notStarted })
            let dstContents = try FileManager.default.contentsOfDirectory(atPath: dstDir.path)
            try assertEqual(dstContents.count, 0)
            for f in files {
                try assertTrue(FileManager.default.fileExists(atPath: f.path))
            }

            let queuedCancel = FileTransferBatchResult.cancelledBeforeStart(sourcePaths: files.map(\.path))
            try assertTrue(queuedCancel.cancelled)
            try assertEqual(queuedCancel.notStarted, 3)
            try assertEqual(queuedCancel.itemResults.count, 3)
        }

        runTest("文件传输：部分完成后取消保持互斥统计并保留重名编号与原路径") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let srcDir = root.appendingPathComponent("src", isDirectory: true)
            let dstDir = root.appendingPathComponent("dst", isDirectory: true)
            try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)

            // 预放一个同名文件触发自动编号（f0.txt -> f0 1.txt）
            try Data("existing".utf8).write(to: dstDir.appendingPathComponent("f0.txt"))

            let files = (0..<10).map { srcDir.appendingPathComponent("f\($0).txt") }
            for (idx, f) in files.enumerated() {
                try Data("item-\(idx)".utf8).write(to: f)
            }

            var cancelFlag = false
            let result = FileTransferBatch.execute(
                sourcePaths: files.map(\.path),
                destDir: dstDir,
                mode: .move,
                missingSourceMessage: "源文件不存在",
                destinationInsideSourceMessage: "不能放进它自身内部",
                isCancelled: { cancelFlag },
                onProgress: { progress in
                    if progress.completedCount >= 4 {
                        cancelFlag = true
                    }
                }
            )

            try assertTrue(result.cancelled)
            try assertEqual(result.done.count, 4)
            try assertEqual(result.failed, 0)
            try assertEqual(result.alreadyInDestination, 0)
            try assertEqual(result.notStarted, 6)
            try assertEqual(result.done.count + result.failed + result.alreadyInDestination + result.notStarted, 10)
            try assertEqual(result.itemResults.count, 10)
            try assertEqual(result.itemResults.map(\.sourcePath), files.map(\.path))
            try assertEqual(result.undoableItems.count, 4)

            // 校验重名编号后的真实输出路径与移动前原路径
            try assertEqual(result.done[0].lastPathComponent, "f0 1.txt")
            try assertEqual(result.itemResults[0].destinationURL?.lastPathComponent, "f0 1.txt")
            try assertEqual(result.itemResults[0].originalURL?.path, files[0].path)

            // 校验后 6 项原封不动仍在源目录，目标目录没有多余落盘
            for i in 0..<4 {
                try assertTrue(!FileManager.default.fileExists(atPath: files[i].path))
            }
            for i in 4..<10 {
                try assertTrue(FileManager.default.fileExists(atPath: files[i].path))
                try assertTrue(!FileManager.default.fileExists(atPath: dstDir.appendingPathComponent("f\(i).txt").path))
                try assertEqual(result.itemResults[i].outcome, .notStarted)
            }
        }

        runTest("文件传输：混合完成、跳过、失败与未开始严格互斥且历史摘要保留失败信息") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let srcDir = root.appendingPathComponent("src", isDirectory: true)
            let dstDir = root.appendingPathComponent("dst", isDirectory: true)
            let nestedDst = srcDir.appendingPathComponent("parentFolder", isDirectory: true)
            try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: nestedDst, withIntermediateDirectories: true)

            let okFile = srcDir.appendingPathComponent("ok.txt")
            let alreadyInDst = dstDir.appendingPathComponent("already.txt")
            let missingFile = srcDir.appendingPathComponent("missing.txt")
            let notStartedFile = srcDir.appendingPathComponent("later.txt")
            try Data("ok".utf8).write(to: okFile)
            try Data("here".utf8).write(to: alreadyInDst)
            try Data("later".utf8).write(to: notStartedFile)

            let inputs = [okFile.path, alreadyInDst.path, missingFile.path, notStartedFile.path]
            var cancelFlag = false
            let result = FileTransferBatch.execute(
                sourcePaths: inputs,
                destDir: dstDir,
                mode: .move,
                missingSourceMessage: "源文件不存在",
                destinationInsideSourceMessage: "不能放进它自身内部",
                isCancelled: { cancelFlag },
                onProgress: { progress in
                    if progress.processedCount >= 3 {
                        cancelFlag = true
                    }
                }
            )

            try assertTrue(result.cancelled)
            try assertEqual(result.done.count, 1)
            try assertEqual(result.alreadyInDestination, 1)
            try assertEqual(result.failed, 1)
            try assertEqual(result.missing, 1)
            try assertEqual(result.notStarted, 1)
            try assertEqual(result.done.count + result.failed + result.alreadyInDestination + result.notStarted, inputs.count)
            try assertEqual(result.firstError, "源文件不存在")
            try assertEqual(result.itemResults[1].outcome, .skippedAlreadyInDestination)
            try assertEqual(result.itemResults[2].outcome, .failed(reason: "源文件不存在", isMissing: true))
            try assertEqual(result.itemResults[3].outcome, .notStarted)

            let note = OperationHistoryPresentation.transferBatchNote(mode: .move, result: result, localize: { $0 })
            try assertEqual(note, "已移动 1 项 · 失败 1 项 · 已跳过 1 项 · 未开始 1 项")

            let record = OperationRecord(
                kind: .move,
                subject: "4 个项目",
                failure: "1 项未能移动：源文件不存在",
                results: result.done,
                cancelled: true,
                location: dstDir,
                note: note
            )
            try assertEqual(OperationHistoryPresentation.Outcome(record), .cancelled)
            try assertTrue(OperationHistoryPresentation.transferSuccessMessage(record) == nil)
            try assertTrue(OperationHistoryPresentation.transferCancelledMessage(record)?.contains("已移动 1 项") == true)
        }

        runTest("文件传输：最后一项已落盘完成后迟到的取消信号不把全部完成误判为取消") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let srcDir = root.appendingPathComponent("src", isDirectory: true)
            let dstDir = root.appendingPathComponent("dst", isDirectory: true)
            let regDir = root.appendingPathComponent("reg", isDirectory: true)
            try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: regDir, withIntermediateDirectories: true)

            let f1 = srcDir.appendingPathComponent("1.txt")
            let f2 = srcDir.appendingPathComponent("2.txt")
            try Data("1".utf8).write(to: f1)
            try Data("2".utf8).write(to: f2)

            var cancelFlag = false
            let result = FileTransferBatch.execute(
                sourcePaths: [f1.path, f2.path],
                destDir: dstDir,
                mode: .copy,
                missingSourceMessage: "源文件不存在",
                destinationInsideSourceMessage: "不能放进它自身内部",
                scratchRegistry: ScratchDirectoryRegistry(registryDirectory: regDir),
                isCancelled: { cancelFlag },
                captureFingerprint: { url in
                    // 仅在最后一项已经落盘后才收到迟到的取消信号
                    if url.lastPathComponent == "2.txt" {
                        cancelFlag = true
                    }
                    return FileFingerprint.capture(url)
                }
            )

            try assertTrue(!result.cancelled)
            try assertEqual(result.done.count, 2)
            try assertEqual(result.cancelledInFlight, 0)
            try assertEqual(result.notStarted, 0)
            try assertEqual(result.undoableItems.count, 2)
        }

        runTest("文件传输：单个大文件分块复制字节进度单调递增且完整落盘") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let srcDir = root.appendingPathComponent("src", isDirectory: true)
            let dstDir = root.appendingPathComponent("dst", isDirectory: true)
            let regDir = root.appendingPathComponent("reg", isDirectory: true)
            try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: regDir, withIntermediateDirectories: true)

            let payload = Data((0..<(64 * 1024)).map { UInt8($0 & 0xFF) })
            let bigFile = srcDir.appendingPathComponent("movie.bin")
            try payload.write(to: bigFile)
            try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: bigFile.path)

            var observedBytes: [Int64] = []
            var observedTotal: Int64?
            let result = FileTransferBatch.execute(
                sourcePaths: [bigFile.path],
                destDir: dstDir,
                mode: .copy,
                missingSourceMessage: "源文件不存在",
                destinationInsideSourceMessage: "不能放进它自身内部",
                chunkSize: 8 * 1024,
                scratchRegistry: ScratchDirectoryRegistry(registryDirectory: regDir),
                onProgress: { progress in
                    if let bytes = progress.currentItemBytes {
                        observedBytes.append(bytes.completedBytes)
                        observedTotal = bytes.totalBytes
                    }
                }
            )

            try assertTrue(!result.cancelled)
            try assertEqual(result.done.count, 1)
            try assertEqual(result.cancelledInFlight, 0)
            try assertEqual(result.notStarted, 0)
            try assertEqual(observedTotal, Int64(payload.count))
            try assertTrue(observedBytes.count >= 5, "应观测到多次分块字节进度回调，实际 \(observedBytes.count)")
            try assertEqual(observedBytes.first, 0)
            try assertEqual(observedBytes.last, Int64(payload.count))
            for idx in 1..<observedBytes.count {
                try assertTrue(observedBytes[idx] >= observedBytes[idx - 1], "字节进度必须单调非递减")
            }

            let copied = result.done[0]
            try assertEqual(try Data(contentsOf: copied), payload)
            let dstContents = try FileManager.default.contentsOfDirectory(atPath: dstDir.path)
            try assertEqual(dstContents, ["movie.bin"], "目标目录不应残留任何暂存目录")
            try assertTrue(!FileManager.default.fileExists(atPath: regDir.appendingPathComponent(ScratchDirectoryRegistry.fileName).path))
        }

        runTest("文件传输：单个大文件复制中途取消清理半成品并保持源文件完好") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let srcDir = root.appendingPathComponent("src", isDirectory: true)
            let dstDir = root.appendingPathComponent("dst", isDirectory: true)
            let regDir = root.appendingPathComponent("reg", isDirectory: true)
            try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: regDir, withIntermediateDirectories: true)

            let payload = Data(repeating: 0xAB, count: 96 * 1024)
            let bigFile = srcDir.appendingPathComponent("archive.iso")
            try payload.write(to: bigFile)

            var cancelFlag = false
            var cancelledAtBytes: Int64 = 0
            let result = FileTransferBatch.execute(
                sourcePaths: [bigFile.path],
                destDir: dstDir,
                mode: .copy,
                missingSourceMessage: "源文件不存在",
                destinationInsideSourceMessage: "不能放进它自身内部",
                chunkSize: 8 * 1024,
                scratchRegistry: ScratchDirectoryRegistry(registryDirectory: regDir),
                isCancelled: { cancelFlag },
                onProgress: { progress in
                    if let bytes = progress.currentItemBytes, bytes.completedBytes >= 24 * 1024, !cancelFlag {
                        cancelFlag = true
                        cancelledAtBytes = bytes.completedBytes
                    }
                }
            )

            try assertTrue(result.cancelled)
            try assertTrue(cancelledAtBytes >= 24 * 1024 && cancelledAtBytes < Int64(payload.count))
            try assertEqual(result.done.count, 0)
            try assertEqual(result.failed, 0)
            try assertEqual(result.cancelledInFlight, 1)
            try assertEqual(result.notStarted, 0)
            try assertEqual(result.undoableItems.count, 0)
            try assertEqual(result.itemResults.count, 1)
            try assertEqual(result.itemResults[0].outcome, .cancelled)
            try assertEqual(try FileManager.default.contentsOfDirectory(atPath: dstDir.path), [], "取消后目标目录必须零残留半成品或暂存目录")
            try assertTrue(!FileManager.default.fileExists(atPath: regDir.appendingPathComponent(ScratchDirectoryRegistry.fileName).path))
            try assertEqual(try Data(contentsOf: bigFile), payload, "源文件必须保持完好无损")
        }

        runTest("文件传输：跨卷大文件移动中途取消清理目标且绝不删除源文件") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let srcDir = root.appendingPathComponent("src", isDirectory: true)
            let dstDir = root.appendingPathComponent("dst", isDirectory: true)
            let regDir = root.appendingPathComponent("reg", isDirectory: true)
            try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: regDir, withIntermediateDirectories: true)

            let payload = Data((0..<(80 * 1024)).map { UInt8(($0 * 7) & 0xFF) })
            let bigFile = srcDir.appendingPathComponent("video.mov")
            try payload.write(to: bigFile)

            var cancelFlag = false
            let cancelledResult = FileTransferBatch.execute(
                sourcePaths: [bigFile.path],
                destDir: dstDir,
                mode: .move,
                missingSourceMessage: "源文件不存在",
                destinationInsideSourceMessage: "不能放进它自身内部",
                chunkSize: 8 * 1024,
                scratchRegistry: ScratchDirectoryRegistry(registryDirectory: regDir),
                forceCrossVolumeMove: true,
                isCancelled: { cancelFlag },
                onProgress: { progress in
                    if let bytes = progress.currentItemBytes, bytes.completedBytes >= 16 * 1024 {
                        cancelFlag = true
                    }
                }
            )

            try assertTrue(cancelledResult.cancelled)
            try assertEqual(cancelledResult.done.count, 0)
            try assertEqual(cancelledResult.cancelledInFlight, 1)
            try assertEqual(cancelledResult.itemResults[0].outcome, .cancelled)
            try assertEqual(try FileManager.default.contentsOfDirectory(atPath: dstDir.path), [], "跨卷移动取消后目标目录必须干净")
            try assertTrue(FileManager.default.fileExists(atPath: bigFile.path), "跨卷移动取消绝不能删除源文件")
            try assertEqual(try Data(contentsOf: bigFile), payload, "源文件内容必须完全不变")

            // 再次完整执行跨卷移动：应成功落盘并删除源文件
            let completedResult = FileTransferBatch.execute(
                sourcePaths: [bigFile.path],
                destDir: dstDir,
                mode: .move,
                missingSourceMessage: "源文件不存在",
                destinationInsideSourceMessage: "不能放进它自身内部",
                chunkSize: 8 * 1024,
                scratchRegistry: ScratchDirectoryRegistry(registryDirectory: regDir),
                forceCrossVolumeMove: true
            )
            try assertTrue(!completedResult.cancelled)
            try assertEqual(completedResult.done.count, 1)
            try assertTrue(!FileManager.default.fileExists(atPath: bigFile.path), "跨卷移动完成后源文件应移除")
            try assertEqual(try Data(contentsOf: completedResult.done[0]), payload)
        }

        runTest("文件传输：目录递归复制保留嵌套结构与符号链接，中途取消彻底清理且保留已完成项可撤销") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let srcDir = root.appendingPathComponent("src", isDirectory: true)
            let dstDir = root.appendingPathComponent("dst", isDirectory: true)
            let trashDir = root.appendingPathComponent("trash", isDirectory: true)
            let regDir = root.appendingPathComponent("reg", isDirectory: true)
            for d in [srcDir, dstDir, trashDir, regDir] {
                try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            }

            let firstFile = srcDir.appendingPathComponent("01-done.txt")
            try Data("first-ok".utf8).write(to: firstFile)

            let folder = srcDir.appendingPathComponent("02-bundle", isDirectory: true)
            let nested = folder.appendingPathComponent("nested", isDirectory: true)
            let readOnlyDir = folder.appendingPathComponent("readonly", isDirectory: true)
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: readOnlyDir, withIntermediateDirectories: true)
            try Data(repeating: 0x33, count: 40 * 1024).write(to: nested.appendingPathComponent("chunk1.bin"))
            try Data(repeating: 0x44, count: 40 * 1024).write(to: nested.appendingPathComponent("chunk2.bin"))
            try Data("locked".utf8).write(to: readOnlyDir.appendingPathComponent("ro.txt"))
            try FileManager.default.createSymbolicLink(
                atPath: folder.appendingPathComponent("dangling-link").path,
                withDestinationPath: "/nonexistent/target"
            )
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnlyDir.path)
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnlyDir.path)
            }

            let thirdFile = srcDir.appendingPathComponent("03-pending.txt")
            try Data("pending".utf8).write(to: thirdFile)

            // 场景 A：第 1 项完成后，第 2 项大目录复制中途取消，第 3 项未开始
            var cancelFlag = false
            let cancelRes = FileTransferBatch.execute(
                sourcePaths: [firstFile.path, folder.path, thirdFile.path],
                destDir: dstDir,
                mode: .copy,
                missingSourceMessage: "源文件不存在",
                destinationInsideSourceMessage: "不能放进它自身内部",
                chunkSize: 8 * 1024,
                scratchRegistry: ScratchDirectoryRegistry(registryDirectory: regDir),
                isCancelled: { cancelFlag },
                onProgress: { progress in
                    if progress.currentIndex == 1, let bytes = progress.currentItemBytes, bytes.completedBytes >= 16 * 1024 {
                        cancelFlag = true
                    }
                }
            )

            try assertTrue(cancelRes.cancelled)
            try assertEqual(cancelRes.done.count, 1)
            try assertEqual(cancelRes.cancelledInFlight, 1)
            try assertEqual(cancelRes.notStarted, 1)
            try assertEqual(cancelRes.failed, 0)
            try assertEqual(cancelRes.done.count + cancelRes.failed + cancelRes.alreadyInDestination + cancelRes.cancelledInFlight + cancelRes.notStarted, 3)
            try assertEqual(cancelRes.itemResults[1].outcome, .cancelled)
            try assertEqual(cancelRes.itemResults[2].outcome, .notStarted)
            try assertEqual(cancelRes.undoableItems.count, 1)
            try assertEqual(try FileManager.default.contentsOfDirectory(atPath: dstDir.path), ["01-done.txt"], "半成品目录与暂存目录必须清理干净")

            let note = OperationHistoryPresentation.transferBatchNote(mode: .copy, result: cancelRes, localize: { $0 })
            try assertEqual(note, "已复制 1 项 · 已取消 1 项 · 未开始 1 项")

            // 已完成的第 1 项仍可安全撤销
            let undoRec = UndoRecord(
                kind: .copy,
                name: dstDir.lastPathComponent,
                items: cancelRes.undoableItems,
                cutQueueBefore: nil,
                finderSnapshot: nil,
                batchId: UUID()
            )
            let undoOutcome = UndoExecutor.run(undoRec) { url in
                try FileManager.default.moveItem(at: url, to: trashDir.appendingPathComponent(url.lastPathComponent))
            }
            try assertEqual(undoOutcome.status, .success)
            try assertEqual(try FileManager.default.contentsOfDirectory(atPath: dstDir.path), [])

            // 场景 B：完整复制含只读子目录与悬空符号链接的目录
            let fullRes = FileTransferBatch.execute(
                sourcePaths: [folder.path],
                destDir: dstDir,
                mode: .copy,
                missingSourceMessage: "源文件不存在",
                destinationInsideSourceMessage: "不能放进它自身内部",
                chunkSize: 8 * 1024,
                scratchRegistry: ScratchDirectoryRegistry(registryDirectory: regDir)
            )
            try assertTrue(!fullRes.cancelled)
            try assertEqual(fullRes.done.count, 1)
            let copiedFolder = fullRes.done[0]
            defer {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o755],
                    ofItemAtPath: copiedFolder.appendingPathComponent("readonly").path
                )
            }
            try assertEqual(
                try FileManager.default.destinationOfSymbolicLink(atPath: copiedFolder.appendingPathComponent("dangling-link").path),
                "/nonexistent/target"
            )
            try assertEqual(
                try String(contentsOf: copiedFolder.appendingPathComponent("readonly/ro.txt"), encoding: .utf8),
                "locked"
            )
        }

        runTest("文件传输：只读根目录、嵌套只读子目录、锁定文件/目录复制、取消清理与跨卷删源失败回滚") {
            let root = makeTempDirectory()
            defer {
                if let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) {
                    for case let url as URL in enumerator {
                        _ = lchflags(url.path, 0)
                        _ = chmod(url.path, 0o700)
                    }
                }
                _ = lchflags(root.path, 0)
                _ = chmod(root.path, 0o700)
                try? FileManager.default.removeItem(at: root)
            }
            let srcDir = root.appendingPathComponent("src", isDirectory: true)
            let dstDir = root.appendingPathComponent("dst", isDirectory: true)
            let regDir = root.appendingPathComponent("reg", isDirectory: true)
            for d in [srcDir, dstDir, regDir] {
                try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            }
            let registry = ScratchDirectoryRegistry(registryDirectory: regDir)

            // 1. 嵌套只读目录（父 0o555 + 子 0o555）复制成功并保留各自权限与修改时间
            let roParent = srcDir.appendingPathComponent("ro-parent", isDirectory: true)
            let roChild = roParent.appendingPathComponent("ro-child", isDirectory: true)
            try FileManager.default.createDirectory(at: roChild, withIntermediateDirectories: true)
            try Data("deep".utf8).write(to: roChild.appendingPathComponent("deep.txt"))
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: roChild.path)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_650_000_000)], ofItemAtPath: roParent.path)
            _ = chmod(roChild.path, 0o555)
            _ = chmod(roParent.path, 0o555)

            let copiedRO = try FileTransferExecutor.transferItem(
                from: roParent,
                into: dstDir,
                mode: .copy,
                scratchRegistry: registry
            )
            var pStat = stat()
            var cStat = stat()
            try assertEqual(lstat(copiedRO.path, &pStat), 0)
            try assertEqual(lstat(copiedRO.appendingPathComponent("ro-child").path, &cStat), 0)
            try assertEqual(pStat.st_mode & 0o777, 0o555, "只读根目录权限必须保留")
            try assertEqual(cStat.st_mode & 0o777, 0o555, "只读子目录权限必须保留")
            try assertEqual(pStat.st_mtimespec.tv_sec, 1_650_000_000, "根目录修改时间必须保留")
            try assertEqual(cStat.st_mtimespec.tv_sec, 1_700_000_000, "子目录修改时间必须保留")

            // 2. Finder 锁定文件（UF_IMMUTABLE）与锁定目录复制均成功，保留锁定标记且不残留暂存目录
            let lockedFile = srcDir.appendingPathComponent("locked.txt")
            try Data("locked-body".utf8).write(to: lockedFile)
            _ = chflags(lockedFile.path, UInt32(UF_IMMUTABLE))

            let lockedCopyDst = root.appendingPathComponent("dst-locked", isDirectory: true)
            try FileManager.default.createDirectory(at: lockedCopyDst, withIntermediateDirectories: true)
            let copiedLockedFile = try FileTransferExecutor.transferItem(
                from: lockedFile,
                into: lockedCopyDst,
                mode: .copy,
                scratchRegistry: registry
            )
            var lfStat = stat()
            try assertEqual(lstat(copiedLockedFile.path, &lfStat), 0)
            try assertTrue((lfStat.st_flags & UInt32(UF_IMMUTABLE)) != 0, "复制锁定文件后应保留 UF_IMMUTABLE 标记")
            try assertEqual(try FileManager.default.contentsOfDirectory(atPath: lockedCopyDst.path), ["locked.txt"])

            let lockedDir = srcDir.appendingPathComponent("locked-dir", isDirectory: true)
            try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
            let lockedInner = lockedDir.appendingPathComponent("01-inner.txt")
            try Data("inner".utf8).write(to: lockedInner)
            let bigSibling = lockedDir.appendingPathComponent("02-big.bin")
            try Data(repeating: 0x5A, count: 96 * 1024).write(to: bigSibling)
            _ = chflags(lockedInner.path, UInt32(UF_IMMUTABLE))
            _ = chflags(lockedDir.path, UInt32(UF_IMMUTABLE))

            let copiedLockedDir = try FileTransferExecutor.transferItem(
                from: lockedDir,
                into: lockedCopyDst,
                mode: .copy,
                chunkSize: 16 * 1024,
                scratchRegistry: registry
            )
            var ldStat = stat()
            var liStat = stat()
            try assertEqual(lstat(copiedLockedDir.path, &ldStat), 0)
            try assertEqual(lstat(copiedLockedDir.appendingPathComponent("01-inner.txt").path, &liStat), 0)
            try assertTrue((ldStat.st_flags & UInt32(UF_IMMUTABLE)) != 0, "复制锁定目录后应保留目录 UF_IMMUTABLE 标记")
            try assertTrue((liStat.st_flags & UInt32(UF_IMMUTABLE)) != 0, "复制锁定目录后应保留内部文件 UF_IMMUTABLE 标记")

            // 3. 复制含锁定文件的目录中途取消：暂存目录与登记表必须彻底清理
            let cancelDst = root.appendingPathComponent("dst-cancel-locked", isDirectory: true)
            try FileManager.default.createDirectory(at: cancelDst, withIntermediateDirectories: true)
            var cancelFlag = false
            do {
                _ = try FileTransferExecutor.transferItem(
                    from: lockedDir,
                    into: cancelDst,
                    mode: .copy,
                    chunkSize: 8 * 1024,
                    scratchRegistry: registry,
                    isCancelled: { cancelFlag },
                    onProgress: { p in
                        if p.completedBytes >= 16 * 1024 { cancelFlag = true }
                    }
                )
                throw TestFailure(message: "预期含锁定文件目录复制在中途取消")
            } catch FileTransferExecutor.Failure.cancelled {
                try assertEqual(try FileManager.default.contentsOfDirectory(atPath: cancelDst.path), [], "含锁定文件目录取消后不得残留暂存目录")
                try assertTrue(!FileManager.default.fileExists(atPath: regDir.appendingPathComponent(ScratchDirectoryRegistry.fileName).path))
            }

            // 4. 跨卷移动源目录删除失败（含 0o555 只读子目录）：必须可靠回滚已落盘副本且源文件完好
            let rollbackDst = root.appendingPathComponent("dst-rollback", isDirectory: true)
            try FileManager.default.createDirectory(at: rollbackDst, withIntermediateDirectories: true)
            let roMoveBundle = srcDir.appendingPathComponent("ro-move-bundle", isDirectory: true)
            let roMoveSub = roMoveBundle.appendingPathComponent("sub", isDirectory: true)
            try FileManager.default.createDirectory(at: roMoveSub, withIntermediateDirectories: true)
            try Data("keep".utf8).write(to: roMoveSub.appendingPathComponent("a.txt"))
            _ = chmod(roMoveSub.path, 0o555)

            do {
                _ = try FileTransferExecutor.transferItem(
                    from: roMoveBundle,
                    into: rollbackDst,
                    mode: .move,
                    scratchRegistry: registry,
                    forceCrossVolumeMove: true
                )
                throw TestFailure(message: "预期含只读子目录的跨卷移动因删除源失败而抛错")
            } catch FileTransferExecutor.Failure.failed {
                try assertTrue(FileManager.default.fileExists(atPath: roMoveBundle.path), "跨卷移动失败后源目录必须仍在")
                try assertEqual(try FileManager.default.contentsOfDirectory(atPath: rollbackDst.path), [], "跨卷删源失败后必须回滚删净目标副本")
            }
        }

        runTest("文件传输与撤销：逐项即时指纹识别批次期间外部修改且不覆盖外部占位文件") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let srcDir = root.appendingPathComponent("src", isDirectory: true)
            let dstDir = root.appendingPathComponent("dst", isDirectory: true)
            let trashDir = root.appendingPathComponent("trash", isDirectory: true)
            try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: trashDir, withIntermediateDirectories: true)

            let f1 = srcDir.appendingPathComponent("first.txt")
            let f2 = srcDir.appendingPathComponent("second.txt")
            let f3 = srcDir.appendingPathComponent("third.txt")
            try Data("v1".utf8).write(to: f1)
            try Data("v2".utf8).write(to: f2)
            try Data("v3".utf8).write(to: f3)

            // 模拟：f1 刚移动完成后、在 f2 开始处理时，外部改写了 dst/first.txt 的内容
            var tampered = false
            let moveRes = FileTransferBatch.execute(
                sourcePaths: [f1.path, f2.path, f3.path],
                destDir: dstDir,
                mode: .move,
                missingSourceMessage: "源文件不存在",
                destinationInsideSourceMessage: "不能放进它自身内部",
                onProgress: { progress in
                    if progress.currentIndex == 1 && !tampered {
                        tampered = true
                        let movedFirst = dstDir.appendingPathComponent("first.txt")
                        try? Data("externally-edited-content".utf8).write(to: movedFirst)
                    }
                }
            )
            try assertEqual(moveRes.undoableItems.count, 3)

            // 同时在 f2 的原位置放入一个用户新文件，验证撤销不覆盖外部占位文件
            try Data("user-new-file".utf8).write(to: f2)

            let record = UndoRecord(
                kind: .move,
                name: dstDir.lastPathComponent,
                items: moveRes.undoableItems,
                cutQueueBefore: nil,
                finderSnapshot: nil,
                batchId: UUID()
            )
            let outcome = UndoExecutor.run(record) { url in
                try FileManager.default.moveItem(at: url, to: trashDir.appendingPathComponent(url.lastPathComponent))
            }

            // f3 正常移回；f1 因修改被跳过；f2 因原位置被占用被跳过且不覆盖用户新文件
            try assertEqual(outcome.undone.map(\.lastPathComponent), ["third.txt"])
            try assertEqual(outcome.skipped.count, 2)
            let skippedByName = Dictionary(uniqueKeysWithValues: outcome.skipped.map { ($0.name, $0.reason) })
            try assertEqual(skippedByName["first.txt"], .modified)
            try assertEqual(skippedByName["second.txt"], .originalOccupied)
            try assertEqual(try String(contentsOf: f2, encoding: .utf8), "user-new-file")
            try assertEqual(try String(contentsOf: dstDir.appendingPathComponent("first.txt"), encoding: .utf8), "externally-edited-content")
        }

        runTest("文件传输与撤销：部分项指纹采集失败时精确统计可撤销项数") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let srcDir = root.appendingPathComponent("src", isDirectory: true)
            let dstDir = root.appendingPathComponent("dst", isDirectory: true)
            try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)

            let files = ["a.txt", "b.txt", "c.txt"].map { srcDir.appendingPathComponent($0) }
            for f in files { try Data("x".utf8).write(to: f) }

            let result = FileTransferBatch.execute(
                sourcePaths: files.map(\.path),
                destDir: dstDir,
                mode: .copy,
                missingSourceMessage: "源文件不存在",
                destinationInsideSourceMessage: "不能放进它自身内部",
                captureFingerprint: { url in
                    url.lastPathComponent == "b.txt" ? nil : FileFingerprint.capture(url)
                }
            )

            try assertEqual(result.done.count, 3)
            try assertEqual(result.undoableItems.count, 2)
            try assertEqual(result.fingerprintFailedCount, 1)
            try assertEqual(result.undoableItems.map(\.current.lastPathComponent), ["a.txt", "c.txt"])
        }

        runTest("撤销：UndoCenter 批次锁定原子领取防误撤销、并发互斥且失败回退不卡死") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let center = UndoCenter(stateDirectory: dir)

            let sampleFile = dir.appendingPathComponent("sample.txt")
            try Data("hello".utf8).write(to: sampleFile)
            guard let fp = FileFingerprint.capture(sampleFile) else {
                throw TestFailure(message: "无法采集示例文件指纹")
            }

            let batchA = UUID()
            let batchB = UUID()
            let recordA = UndoRecord(
                kind: .copy, name: "Target",
                items: [.init(current: sampleFile, original: nil, fingerprint: fp)],
                cutQueueBefore: nil, finderSnapshot: nil, batchId: batchA
            )
            let recordB = UndoRecord(
                kind: .copy, name: "Target",
                items: [.init(current: sampleFile, original: nil, fingerprint: fp)],
                cutQueueBefore: nil, finderSnapshot: nil, batchId: batchB
            )

            center.register(recordA)
            try assertEqual(center.batchUndoAvailability(for: batchA), .available(count: 1))

            // 批次 B（同名同类型同项数）覆盖批次 A 后，用旧 batchA 领取必须失败且绝不触碰 B
            center.register(recordB)
            try assertEqual(center.batchUndoAvailability(for: batchA), .unavailable)
            try assertEqual(center.batchUndoAvailability(for: batchB), .available(count: 1))
            try assertEqual(center.beginUndo(matchingBatchId: batchA), .unavailable)
            try assertEqual(center.current?.batchId, batchB)

            // 领取失败回退：abortUndoStart 清除 undoing 并在无新记录时还原原记录；若有新记录则不覆盖
            let claimed = center.beginUndo(matchingBatchId: batchB)
            try assertEqual(claimed, .claimed(recordB))
            try assertEqual(center.batchUndoAvailability(for: batchB), .undoing)
            center.abortUndoStart(restoring: recordB)
            try assertEqual(center.batchUndoAvailability(for: batchB), .available(count: 1))

            // 撤销进行中登记了新批次 C，endUndo 绝不能清空或覆盖 C
            let batchC = UUID()
            let recordC = UndoRecord(
                kind: .copy, name: "Target",
                items: [.init(current: sampleFile, original: nil, fingerprint: fp)],
                cutQueueBefore: nil, finderSnapshot: nil, batchId: batchC
            )
            _ = center.beginUndo(matchingBatchId: batchB)
            center.register(recordC)
            center.endUndo()
            try assertEqual(center.current?.batchId, batchC)
            try assertEqual(center.batchUndoAvailability(for: batchC), .available(count: 1))

            // 并发争抢：批次按钮 beginUndo(matchingBatchId:) 与 ⌘Z beginUndo() 同时发起，仅一人能成功领取
            let group = DispatchGroup()
            let winnersLock = NSLock()
            var winners = 0
            let startGate = DispatchSemaphore(value: 0)

            for i in 0..<8 {
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    startGate.wait()
                    let won: Bool
                    if i % 2 == 0 {
                        if case .claimed = center.beginUndo(matchingBatchId: batchC) {
                            won = true
                        } else {
                            won = false
                        }
                    } else {
                        won = (center.beginUndo() != nil)
                    }
                    if won {
                        winnersLock.lock()
                        winners += 1
                        winnersLock.unlock()
                    }
                    group.leave()
                }
            }
            for _ in 0..<8 { startGate.signal() }
            group.wait()
            center.endUndo()
            try assertEqual(winners, 1)
        }
    }
}
