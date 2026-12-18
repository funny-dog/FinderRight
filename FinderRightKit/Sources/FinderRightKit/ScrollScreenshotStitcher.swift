import CoreGraphics
import Foundation

/// 追踪线程产出并投递给异步拼接线程的待提交作业。
public struct ScrollStitchJob {
    public let frameID: UInt64
    public let timestamp: Double
    public let estimatedY: Int
    public let features: ScrollFrameFeatures
    public let pixels: ScrollFramePixels

    public init(frameID: UInt64,
                timestamp: Double,
                estimatedY: Int,
                features: ScrollFrameFeatures,
                pixels: ScrollFramePixels) {
        self.frameID = frameID
        self.timestamp = timestamp
        self.estimatedY = estimatedY
        self.features = features
        self.pixels = pixels
    }
}

/// 滚动长截图同步协调门面：组合独立的 `ScrollMotionTracker`（连续运动追踪 + 多帧交叉验证）
/// 与 `ScrollCanvasStitcher`（统一双向文档坐标画布 + 接缝避让 + LZ4 压缩）。
///
/// 面向实时 60/120 FPS 会话（如 `ScrollCaptureSession`）可直接将 `ScrollFrameBuffer`、
/// `ScrollMotionTracker` 与 `ScrollCanvasStitcher` 部署在独立串行队列解耦运行；
/// 面向单元测试或离线序列可直接通过本门面同步驱动与验收。
public final class ScrollScreenshotStitcher {
    public let tracker: ScrollMotionTracker
    public let canvas: ScrollCanvasStitcher

    public private(set) var diagnostics = ScrollCaptureDiagnostics()

    private var nextFrameID: UInt64 = 1
    private var syntheticClock: Double = 0
    private var lastFrameHeight: Int = 0

    public var maxOutputHeight: Int { canvas.maxOutputHeight }
    public var maxRawBytes: Int { canvas.maxRawBytes }
    public var maxCompressedBytes: Int { canvas.maxCompressedBytes }
    public var previewMaxWidth: Int { canvas.previewMaxWidth }
    public var minCommitDeltaY: Int { canvas.minCommitDeltaY }

    public var storedStripBytes: Int { canvas.storedStripBytes }
    public var direction: ScrollDirection { canvas.primaryDirection }
    public var lastExtendedDirection: ScrollDirection { canvas.lastExtendedDirection }
    public var hasContent: Bool { canvas.hasContent }
    public var currentWidth: Int { canvas.currentWidth }
    public var totalHeight: Int { canvas.totalHeight }
    public var capacityProgress: Double { canvas.capacityProgress }

    public var trackingState: ScrollTrackingState { tracker.state }
    public var viewportY: Int { tracker.viewportY }
    public var confirmedRange: Range<Int> { canvas.confirmedRange }

    public var coverage: ScrollDocumentCoverage {
        let vpH = max(0, lastFrameHeight)
        return ScrollDocumentCoverage(
            confirmedRange: canvas.confirmedRange,
            viewportRange: tracker.viewportY..<(tracker.viewportY + vpH)
        )
    }

    public init(maxOutputHeight: Int = 32_768,
                maxRawBytes: Int = 512 * 1024 * 1024,
                maxCompressedBytes: Int = 128 * 1024 * 1024,
                previewMaxWidth: Int = 224,
                minCommitDeltaY: Int = 8) {
        self.tracker = ScrollMotionTracker()
        self.canvas = ScrollCanvasStitcher(
            maxOutputHeight: maxOutputHeight,
            maxRawBytes: maxRawBytes,
            maxCompressedBytes: maxCompressedBytes,
            previewMaxWidth: previewMaxWidth,
            minCommitDeltaY: minCommitDeltaY
        )
    }

    /// 零拷贝入口：从锁定的像素内存提取特征，先执行独立运动追踪，再按需提交至双向画布拼接。
    public func ingest(baseAddress: UnsafeRawPointer,
                       width: Int,
                       height: Int,
                       bytesPerRow: Int,
                       colorSpace: CGColorSpace? = nil,
                       expectedDeltaY: Int? = nil,
                       timestamp: Double? = nil) -> ScrollStitchOutcome {
        let ts = timestamp ?? nextSyntheticTimestamp()
        let hint = ScrollMotionHint(approximateMagnitudePixels: expectedDeltaY)
        return ingestCore(
            width: width,
            height: height,
            timestamp: ts,
            motionHint: hint,
            extractFeatures: {
                ScrollFrameFeatures.extract(
                    baseAddress: baseAddress,
                    width: width,
                    height: height,
                    bytesPerRow: bytesPerRow
                )
            },
            makePixels: {
                ScrollFramePixels(
                    baseAddress: baseAddress,
                    width: width,
                    height: height,
                    bytesPerRow: bytesPerRow,
                    colorSpace: colorSpace
                )
            }
        )
    }

    /// 喂入已拷贝好的像素帧（供单元测试或离线序列使用）。
    public func ingest(_ frame: ScrollFramePixels,
                       expectedDeltaY: Int? = nil,
                       timestamp: Double? = nil) -> ScrollStitchOutcome {
        let ts = timestamp ?? nextSyntheticTimestamp()
        let hint = ScrollMotionHint(approximateMagnitudePixels: expectedDeltaY)
        return ingestCore(
            width: frame.width,
            height: frame.height,
            timestamp: ts,
            motionHint: hint,
            extractFeatures: {
                ScrollFrameFeatures.extract(from: frame)
            },
            makePixels: { frame }
        )
    }

    public func makeFinalImage() -> CGImage? {
        canvas.makeFinalImage()
    }

    public func makePreviewImage(maxHeightPixels: Int = 1600, focusViewportY: Int? = nil) -> CGImage? {
        canvas.makePreviewImage(maxHeightPixels: maxHeightPixels, focusViewportY: focusViewportY)
    }

    public func makePreviewSnapshot(maxHeightPixels: Int = 1600, focusViewportY: Int? = nil) -> ScrollPreviewSnapshot? {
        canvas.makePreviewSnapshot(maxHeightPixels: maxHeightPixels, focusViewportY: focusViewportY)
    }

    // MARK: - 内部协调逻辑

    private func nextSyntheticTimestamp() -> Double {
        syntheticClock += 1.0 / 60.0
        return syntheticClock
    }

    private func ingestCore(width: Int,
                            height: Int,
                            timestamp: Double,
                            motionHint: ScrollMotionHint,
                            extractFeatures: () -> ScrollFrameFeatures?,
                            makePixels: () -> ScrollFramePixels?) -> ScrollStitchOutcome {
        guard width >= 16, height >= 16 else { return .unmatched }
        if canvas.hasContent && (width != canvas.frameWidth || height != canvas.frameHeight) {
            return .unmatched
        }
        guard let features = extractFeatures() else {
            return .unmatched
        }

        let frameID = nextFrameID
        nextFrameID += 1
        diagnostics.callbackFrames += 1
        diagnostics.validFrames += 1

        let trackStart = ProcessInfo.processInfo.systemUptime
        let trackResult = tracker.process(
            frameID: frameID,
            timestamp: timestamp,
            features: features,
            makePixels: makePixels,
            motionHint: motionHint
        )
        let trackMs = (ProcessInfo.processInfo.systemUptime - trackStart) * 1000.0
        diagnostics.recordTrackingDuration(ms: trackMs)

        if trackResult.usedMultiFrameRecovery {
            diagnostics.multiFrameRecoveryCount += 1
        }
        if trackResult.usedKeyframeRelocalization {
            diagnostics.keyframeRelocalizationCount += 1
        }
        if trackResult.confirmedNewGap {
            diagnostics.confirmedGapCount += 1
        }
        if trackResult.consecutiveMismatchDurationMs > diagnostics.maxConsecutiveMismatchMs {
            diagnostics.maxConsecutiveMismatchMs = trackResult.consecutiveMismatchDurationMs
        }

        if trackResult.isInitializedFrame, let first = trackResult.resolvedFrames.first {
            lastFrameHeight = height
            let res = canvas.initialize(with: first.pixels, features: first.features)
            diagnostics.outputWidth = canvas.currentWidth
            diagnostics.outputHeight = canvas.totalHeight
            if case .initialized(let totalH) = res {
                return .initialized(totalHeight: totalH)
            }
            return .unmatched
        }

        if trackResult.isUnchanged {
            diagnostics.duplicateSkippedFrames += 1
            return .unchanged
        }

        guard let signedDeltaY = trackResult.signedDeltaY else {
            diagnostics.transientMismatchCount += 1
            return .unmatched
        }
        diagnostics.trackingSuccessCount += 1

        // 逐帧将追踪器本次确认的绝对坐标帧提交给双向画布拼接器
        let heightBefore = canvas.totalHeight
        var hitMaxHeight = false
        var anyRejectedOutside = false
        let stitchStart = ProcessInfo.processInfo.systemUptime

        for resolved in trackResult.resolvedFrames {
            let commitRes = canvas.submit(
                frame: resolved.pixels,
                features: resolved.features,
                estimatedY: resolved.estimatedY
            )
            let job = ScrollStitchJob(frameID: resolved.frameID, timestamp: resolved.timestamp,
                                      estimatedY: resolved.estimatedY, features: resolved.features, pixels: resolved.pixels)
            if let feedback = canvas.edgeFeedback(for: commitRes, job: job) {
                tracker.applyEdgeFeedback(feedback)
            }
            switch commitRes {
            case .initialized:
                break
            case .extended:
                diagnostics.committedAppendCount += 1
            case .covered:
                break
            case .rejected:
                diagnostics.rejectedStitchCount += 1
                // 仅当估算位置确实超出画布边界却未通过边缘高精度验证时记录拒绝
                let outside = resolved.estimatedY > canvas.bottomEdgeY || resolved.estimatedY < canvas.topEdgeY
                if outside { anyRejectedOutside = true }
            case .reachedMaxHeight:
                hitMaxHeight = true
            }
        }

        let stitchMs = (ProcessInfo.processInfo.systemUptime - stitchStart) * 1000.0
        diagnostics.recordStitchDuration(ms: stitchMs)
        diagnostics.committedStripCount = canvas.committedStripCount
        diagnostics.outputWidth = canvas.currentWidth
        diagnostics.outputHeight = canvas.totalHeight

        if hitMaxHeight {
            return .reachedMaxHeight(totalHeight: canvas.totalHeight)
        }

        let addedHeight = canvas.totalHeight - heightBefore
        if addedHeight > 0 {
            return .appended(deltaY: addedHeight, totalHeight: canvas.totalHeight)
        }

        if anyRejectedOutside {
            return .unmatched
        }

        // 视口落在已确认画布内部：不重复拼接；根据移动方向反馈状态，兼容旧接口测试
        if canvas.primaryDirection == .down && signedDeltaY < 0 {
            return .scrolledUp
        }
        if canvas.primaryDirection == .up && signedDeltaY > 0 {
            return .scrolledDown
        }
        return .unchanged
    }
}
