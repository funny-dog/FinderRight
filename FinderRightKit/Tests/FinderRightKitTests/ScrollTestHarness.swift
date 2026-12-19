import CoreGraphics
import Foundation
import FinderRightKit

/// 单帧输入拼接引擎后的同步结果（仅单元测试离线门面使用）。
enum ScrollStitchOutcome: Equatable {
    case initialized(totalHeight: Int)
    case appended(deltaY: Int, totalHeight: Int)
    case unchanged
    case scrolledUp
    case scrolledDown
    case unmatched
    case reachedMaxHeight(totalHeight: Int)
}

/// 统一文档坐标系覆盖状态（仅单元测试断言使用）。
struct ScrollDocumentCoverage: Equatable {
    let confirmedRange: Range<Int>
    let viewportRange: Range<Int>

    var normalizedViewportRange: ClosedRange<Double>? {
        let total = confirmedRange.count
        guard total > 0, !viewportRange.isEmpty else { return nil }
        let start = Double(viewportRange.lowerBound - confirmedRange.lowerBound) / Double(total)
        let end = Double(viewportRange.upperBound - confirmedRange.lowerBound) / Double(total)
        let clampedStart = min(1.0, max(0.0, start))
        let clampedEnd = min(1.0, max(clampedStart, end))
        return clampedStart...clampedEnd
    }
}

/// 测试侧扩展诊断指标（在精简的正式统计之外保留多帧恢复与关键帧重定位计数供断言）。
struct ScrollTestDiagnostics {
    var core = ScrollCaptureDiagnostics()
    var multiFrameRecoveryCount: Int = 0
    var keyframeRelocalizationCount: Int = 0

    var validFrames: Int { get { core.validFrames } set { core.validFrames = newValue } }
    var duplicateSkippedFrames: Int { get { core.duplicateSkippedFrames } set { core.duplicateSkippedFrames = newValue } }
    var trackingSuccessCount: Int { get { core.trackingSuccessCount } set { core.trackingSuccessCount = newValue } }
    var transientMismatchCount: Int { get { core.transientMismatchCount } set { core.transientMismatchCount = newValue } }
    var confirmedGapCount: Int { get { core.confirmedGapCount } set { core.confirmedGapCount = newValue } }
    var committedAppendCount: Int { get { core.committedAppendCount } set { core.committedAppendCount = newValue } }
    var rejectedStitchCount: Int { get { core.rejectedStitchCount } set { core.rejectedStitchCount = newValue } }
    var committedStripCount: Int { get { core.committedStripCount } set { core.committedStripCount = newValue } }
    var outputWidth: Int { get { core.outputWidth } set { core.outputWidth = newValue } }
    var outputHeight: Int { get { core.outputHeight } set { core.outputHeight = newValue } }
}

extension ScrollFramePixels {
    /// 将任意 `CGImage` 渲染为统一紧凑 `BGRA8` 帧（供测试把成图转回像素逐像素断言）。
    init?(cgImage: CGImage) {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }

        let targetSpace: CGColorSpace = {
            if let imageSpace = cgImage.colorSpace, imageSpace.model == .rgb {
                return imageSpace
            }
            return Self.defaultColorSpace
        }()

        let tightRowBytes = width * 4
        var buffer = Data(count: tightRowBytes * height)
        let bitmapInfo = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

        let rendered: Bool = buffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let context = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: tightRowBytes,
                      space: targetSpace,
                      bitmapInfo: bitmapInfo
                  ) ?? CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: tightRowBytes,
                      space: Self.defaultColorSpace,
                      bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return nil }
        self.init(
            baseAddress: buffer.withUnsafeBytes { $0.baseAddress! },
            width: width,
            height: height,
            bytesPerRow: tightRowBytes,
            colorSpace: targetSpace
        )
    }
}

/// 滚动长截图同步离线协调门面（从正式库下沉至此，专供单元测试与离线序列驱动）。
final class ScrollScreenshotStitcher {
    let tracker: ScrollMotionTracker
    let canvas: ScrollCanvasStitcher

    private(set) var diagnostics = ScrollTestDiagnostics()

    private var nextFrameID: UInt64 = 1
    private var syntheticClock: Double = 0
    private var lastFrameHeight: Int = 0
    private var firstDirection: ScrollDirection = .undecided

    var maxOutputHeight: Int { canvas.maxOutputHeight }
    var maxRawBytes: Int { canvas.maxRawBytes }
    var maxCompressedBytes: Int { canvas.maxCompressedBytes }
    var storedStripBytes: Int { canvas.storedStripBytes }
    var direction: ScrollDirection { firstDirection }
    var lastExtendedDirection: ScrollDirection { canvas.lastExtendedDirection }
    var hasContent: Bool { canvas.hasContent }
    var totalHeight: Int { canvas.totalHeight }
    var capacityProgress: Double { canvas.capacityProgress }
    var trackingState: ScrollTrackingState { tracker.state }
    var viewportY: Int { tracker.viewportY }
    var confirmedRange: Range<Int> { canvas.confirmedRange }

    var coverage: ScrollDocumentCoverage {
        let vpH = max(0, lastFrameHeight)
        return ScrollDocumentCoverage(
            confirmedRange: canvas.confirmedRange,
            viewportRange: tracker.viewportY..<(tracker.viewportY + vpH)
        )
    }

    init(maxOutputHeight: Int = 32_768,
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

    func ingest(baseAddress: UnsafeRawPointer,
                width: Int,
                height: Int,
                bytesPerRow: Int,
                colorSpace: CGColorSpace? = nil,
                timestamp: Double? = nil) -> ScrollStitchOutcome {
        let ts = timestamp ?? nextSyntheticTimestamp()
        return ingestCore(
            width: width,
            height: height,
            timestamp: ts,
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

    func ingest(_ frame: ScrollFramePixels,
                timestamp: Double? = nil) -> ScrollStitchOutcome {
        let ts = timestamp ?? nextSyntheticTimestamp()
        return ingestCore(
            width: frame.width,
            height: frame.height,
            timestamp: ts,
            extractFeatures: { ScrollFrameFeatures.extract(from: frame) },
            makePixels: { frame }
        )
    }

    func makeFinalImage() -> CGImage? {
        canvas.makeFinalImage()
    }

    func makePreviewImage(maxHeightPixels: Int = 1600, focusViewportY: Int? = nil) -> CGImage? {
        canvas.makePreviewSnapshot(maxHeightPixels: maxHeightPixels, focusViewportY: focusViewportY)?.image
    }

    func makePreviewSnapshot(maxHeightPixels: Int = 1600, focusViewportY: Int? = nil) -> ScrollPreviewSnapshot? {
        canvas.makePreviewSnapshot(maxHeightPixels: maxHeightPixels, focusViewportY: focusViewportY)
    }

    private func nextSyntheticTimestamp() -> Double {
        syntheticClock += 1.0 / 60.0
        return syntheticClock
    }

    private func ingestCore(width: Int,
                            height: Int,
                            timestamp: Double,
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
        diagnostics.validFrames += 1

        let trackResult = tracker.process(
            frameID: frameID,
            timestamp: timestamp,
            features: features,
            makePixels: makePixels
        )
        if trackResult.usedMultiFrameRecovery {
            diagnostics.multiFrameRecoveryCount += 1
        }
        if trackResult.usedKeyframeRelocalization {
            diagnostics.keyframeRelocalizationCount += 1
        }
        if trackResult.confirmedNewGap {
            diagnostics.confirmedGapCount += 1
        }

        if trackResult.isInitializedFrame, let first = trackResult.resolvedFrames.first {
            lastFrameHeight = height
            firstDirection = .undecided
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

        let heightBefore = canvas.totalHeight
        var hitMaxHeight = false
        var anyRejectedOutside = false

        for resolved in trackResult.resolvedFrames {
            let commitRes = canvas.submit(
                frame: resolved.pixels,
                features: resolved.features,
                estimatedY: resolved.estimatedY
            )
            let job = ScrollStitchJob(
                frameID: resolved.frameID,
                timestamp: resolved.timestamp,
                estimatedY: resolved.estimatedY,
                features: resolved.features,
                pixels: resolved.pixels
            )
            if let feedback = canvas.edgeFeedback(for: commitRes, job: job) {
                tracker.applyEdgeFeedback(feedback)
            }
            switch commitRes {
            case .initialized, .covered:
                break
            case .extended:
                if firstDirection == .undecided {
                    firstDirection = canvas.lastExtendedDirection
                }
                diagnostics.committedAppendCount += 1
            case .rejected:
                diagnostics.rejectedStitchCount += 1
                let outside = resolved.estimatedY > canvas.bottomEdgeY || resolved.estimatedY < canvas.topEdgeY
                if outside { anyRejectedOutside = true }
            case .reachedMaxHeight:
                hitMaxHeight = true
            }
        }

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
        if firstDirection == .down && signedDeltaY < 0 {
            return .scrolledUp
        }
        if firstDirection == .up && signedDeltaY > 0 {
            return .scrolledDown
        }
        return .unchanged
    }
}
