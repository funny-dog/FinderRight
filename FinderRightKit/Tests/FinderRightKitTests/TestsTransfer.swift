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

        runTest("文件传输：最后一项执行期间到达取消信号不把全部完成误判为取消") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let srcDir = root.appendingPathComponent("src", isDirectory: true)
            let dstDir = root.appendingPathComponent("dst", isDirectory: true)
            try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)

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
                isCancelled: { cancelFlag },
                onProgress: { progress in
                    // 仅在最后一项（index == 1）开始执行时触发取消信号
                    if progress.currentIndex == 1 {
                        cancelFlag = true
                    }
                }
            )

            try assertTrue(!result.cancelled)
            try assertEqual(result.done.count, 2)
            try assertEqual(result.notStarted, 0)
            try assertEqual(result.undoableItems.count, 2)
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
