import Compression
import CoreGraphics
import Foundation

/// 异步高精度拼接提交结果。
public enum ScrollCanvasCommitResult: Equatable, Sendable {
    case initialized(totalHeight: Int)
    case extended(direction: ScrollDirection, deltaY: Int, exactEdgeY: Int, totalHeight: Int)
    case covered(totalHeight: Int)
    case rejected
    case reachedMaxHeight(totalHeight: Int)
}

/// 从拼接队列送回追踪队列的已验证画布边缘，不跨队列读取可变画布。
public struct ScrollEdgeFeedback {
    let edgeY: Int
    let features: ScrollFrameFeatures
    let direction: ScrollDirection
    let estimatedY: Int
    let rejectedJob: ScrollStitchJob?
}

/// 预览图快照：包含紧凑缩略图及其对应的文档坐标区间，供侧边预览窗精确绘制当前视口指示框。
public struct ScrollPreviewSnapshot {
    public let image: CGImage
    public let documentRange: Range<Int>
    public let totalDocumentRange: Range<Int>
    public let isTruncated: Bool
}

/// 独立的异步高精度图像拼接引擎与统一双向文档画布。
///
/// 职责与追踪层完全解耦：
/// - 维护统一文档坐标系 `[confirmedTopY, confirmedBottomY)`，天然支持从上往下、从下往上及任意双向扩展；
/// - 仅在收到高置信定位帧且通过与画布边缘的局部 1px 精确校验后才提交条带；
/// - 复用二阶段残差接缝定位（避开固定/半透明吸顶吸底栏）和 LZ4 条带压缩；
/// - 维护增量低分辨率双向预览缓存，避免重建整张长图。
public final class ScrollCanvasStitcher {
    private struct CommittedStrip {
        let rowCount: Int
        let rawByteCount: Int
        let isCompressed: Bool
        let payload: Data
    }

    private struct PreviewStrip {
        let scaledRows: Int
        let docRows: Int
        let data: Data
    }

    public let maxOutputHeight: Int
    public let maxRawBytes: Int
    public let maxCompressedBytes: Int
    public let previewMaxWidth: Int
    public let minCommitDeltaY: Int

    public private(set) var storedStripBytes: Int = 0
    public private(set) var committedStripCount: Int = 0
    /// 首次扩展确定的主方向（用于兼容旧接口与默认锚定），但画布本身始终支持双向自由扩展。
    public private(set) var primaryDirection: ScrollDirection = .undecided
    /// 最近一次实际扩展的方向（决定侧边预览默认贴顶或贴底）。
    public private(set) var lastExtendedDirection: ScrollDirection = .undecided

    public private(set) var frameWidth: Int = 0
    public private(set) var frameHeight: Int = 0
    public private(set) var confirmedTopY: Int = 0
    public private(set) var confirmedBottomY: Int = 0

    private let matcher = ScrollFrameMatcher()
    private var colorSpace: CGColorSpace = ScrollFramePixels.defaultColorSpace

    private var hasExpanded = false
    private var topEdgeFrame: ScrollFramePixels?
    private var topEdgeFeatures: ScrollFrameFeatures?
    private var topEdgeEndY: Int = 0

    private var bottomEdgeFrame: ScrollFramePixels?
    private var bottomEdgeFeatures: ScrollFrameFeatures?
    private var bottomEdgeStartY: Int = 0

    private var upperStrips: [CommittedStrip] = []
    private var upperStripsHeight: Int = 0
    private var lowerStrips: [CommittedStrip] = []
    private var lowerStripsHeight: Int = 0

    private var previewWidth: Int = 0
    private var upperPreviewStrips: [PreviewStrip] = []
    private var lowerPreviewStrips: [PreviewStrip] = []
    private var upperPreviewHeight: Int = 0
    private var lowerPreviewHeight: Int = 0
    private var upperPreviewAccumulator: Double = 0
    private var lowerPreviewAccumulator: Double = 0

    private var previewScale: Double {
        frameWidth > 0 && previewWidth > 0 ? Double(previewWidth) / Double(frameWidth) : 1.0
    }

    public var hasContent: Bool { topEdgeFrame != nil && bottomEdgeFrame != nil }
    public var currentWidth: Int { frameWidth }
    public var totalHeight: Int { max(0, confirmedBottomY - confirmedTopY) }
    public var confirmedRange: Range<Int> { confirmedTopY..<confirmedBottomY }

    public var topEdgeY: Int { confirmedTopY }
    public var bottomEdgeY: Int { confirmedBottomY - frameHeight }

    public var capacityProgress: Double {
        guard hasContent, frameWidth > 0 else { return 0 }
        let currentHeight = totalHeight
        let heightRatio = Double(currentHeight) / Double(maxOutputHeight)
        let rawBytesRatio = Double(Int64(currentHeight) * Int64(frameWidth) * 4) / Double(maxRawBytes)
        let compressedRatio = Double(storedStripBytes) / Double(maxCompressedBytes)
        return min(1.0, max(0.0, max(heightRatio, max(rawBytesRatio, compressedRatio))))
    }

    public init(maxOutputHeight: Int = 32_768,
                maxRawBytes: Int = 512 * 1024 * 1024,
                maxCompressedBytes: Int = 128 * 1024 * 1024,
                previewMaxWidth: Int = 224,
                minCommitDeltaY: Int = 8) {
        self.maxOutputHeight = max(1, maxOutputHeight)
        self.maxRawBytes = max(1024, maxRawBytes)
        self.maxCompressedBytes = max(1024, maxCompressedBytes)
        self.previewMaxWidth = max(16, previewMaxWidth)
        self.minCommitDeltaY = max(1, minCommitDeltaY)
    }

    /// 用首帧初始化画布 `[0, frame.height)`。
    @discardableResult
    public func initialize(with frame: ScrollFramePixels, features: ScrollFrameFeatures) -> ScrollCanvasCommitResult {
        frameWidth = frame.width
        frameHeight = frame.height
        colorSpace = frame.colorSpace
        previewWidth = min(frame.width, previewMaxWidth)

        confirmedTopY = 0
        confirmedBottomY = frame.height
        hasExpanded = false
        primaryDirection = .undecided
        lastExtendedDirection = .undecided

        topEdgeFrame = frame
        topEdgeFeatures = features
        topEdgeEndY = frame.height

        bottomEdgeFrame = frame
        bottomEdgeFeatures = features
        bottomEdgeStartY = frame.height

        upperStrips.removeAll(keepingCapacity: false)
        lowerStrips.removeAll(keepingCapacity: false)
        upperStripsHeight = 0
        lowerStripsHeight = 0
        storedStripBytes = 0
        committedStripCount = 0

        upperPreviewStrips.removeAll(keepingCapacity: false)
        lowerPreviewStrips.removeAll(keepingCapacity: false)
        upperPreviewHeight = 0
        lowerPreviewHeight = 0
        upperPreviewAccumulator = 0
        lowerPreviewAccumulator = 0

        return .initialized(totalHeight: frame.height)
    }

    /// 提交一帧已由运动追踪定位的帧：
    /// 仅当该帧超出已确认文档范围 `[confirmedTopY, confirmedBottomY)` 且通过边缘 1px 高精度验证时扩展画布。
    public func submit(frame: ScrollFramePixels,
                       features: ScrollFrameFeatures,
                       estimatedY: Int) -> ScrollCanvasCommitResult {
        guard hasContent else {
            return initialize(with: frame, features: features)
        }
        guard frame.width == frameWidth, frame.height == frameHeight else {
            return .rejected
        }

        let effectiveMinDelta = min(minCommitDeltaY, max(3, frameHeight / 80))

        let shift: Int
        let edge: ScrollFrameFeatures?
        if estimatedY - bottomEdgeY >= effectiveMinDelta {
            shift = estimatedY - bottomEdgeY
            edge = bottomEdgeFeatures
        } else if topEdgeY - estimatedY >= effectiveMinDelta {
            shift = estimatedY - topEdgeY
            edge = topEdgeFeatures
        } else {
            return .covered(totalHeight: totalHeight)
        }
        guard let edge else { return .rejected }

        // 正常路径只在估计位置附近精校。失败后从真实边缘重新搜索，不扩大误差容限。
        let verified: ScrollMotionMatch
        if let local = matcher.verifyLocalShift(prev: edge, curr: features, aroundSignedDy: shift, radius: 8) {
            verified = local
        } else {
            guard case .matched(let match) = matcher.matchPair(prev: edge, curr: features),
                  match.signedDeltaY.signum() == shift.signum(),
                  (match.trimmedMAD <= 3.5 && match.inlierRatio >= 0.80)
                      || (match.bestRunMAD <= 2.5 && match.bestRunSpan >= 36 && match.inlierRatio >= 0.45),
                  match.bestRunSpan >= 24, match.inlierCount >= 16 else { return .rejected }
            verified = match
        }
        guard verified.signedDeltaY.signum() == shift.signum() else {
            return .covered(totalHeight: totalHeight)
        }
        return extendDirectly(direction: shift > 0 ? .down : .up,
                              exactDeltaY: abs(verified.signedDeltaY),
                              activeTop: verified.activeTop, activeBottom: verified.activeBottom,
                              movingCols: verified.movingCols, currFrame: frame, currFeat: features)
    }

    public func edgeFeedback(for result: ScrollCanvasCommitResult, job: ScrollStitchJob) -> ScrollEdgeFeedback? {
        let estimatedY = job.estimatedY
        let direction: ScrollDirection
        let rejectedJob: ScrollStitchJob?
        switch result {
        case .extended(let side, _, _, _):
            direction = side
            rejectedJob = nil
        case .rejected where estimatedY < topEdgeY || estimatedY > bottomEdgeY:
            direction = estimatedY < topEdgeY ? .up : .down
            rejectedJob = job
        default:
            return nil
        }
        guard let features = direction == .up ? topEdgeFeatures : bottomEdgeFeatures else { return nil }
        return ScrollEdgeFeedback(edgeY: direction == .up ? topEdgeY : bottomEdgeY, features: features,
                                  direction: direction, estimatedY: estimatedY, rejectedJob: rejectedJob)
    }

    /// 内部已验证边缘位移后的快捷提交（零重复搜索，仍做接缝与上限校验）。
    private func extendDirectly(direction: ScrollDirection,
                               exactDeltaY: Int,
                               activeTop: Int,
                               activeBottom: Int,
                               movingCols: [Int],
                               currFrame: ScrollFramePixels,
                               currFeat: ScrollFrameFeatures) -> ScrollCanvasCommitResult {
        guard hasContent, currFrame.width == frameWidth, currFrame.height == frameHeight else {
            return .rejected
        }
        let effectiveMinDelta = min(minCommitDeltaY, max(3, frameHeight / 80))
        guard exactDeltaY >= effectiveMinDelta else {
            return .covered(totalHeight: totalHeight)
        }
        switch direction {
        case .down:
            return commitDownward(
                bestDy: exactDeltaY,
                activeTop: activeTop,
                activeBottom: activeBottom,
                movingCols: movingCols,
                currFrame: currFrame,
                currFeat: currFeat
            )
        case .up:
            return commitUpward(
                upDy: exactDeltaY,
                activeTop: activeTop,
                activeBottom: activeBottom,
                movingCols: movingCols,
                currFrame: currFrame,
                currFeat: currFeat
            )
        case .undecided:
            return .rejected
        }
    }

    public func reset() {
        topEdgeFrame = nil
        topEdgeFeatures = nil
        bottomEdgeFrame = nil
        bottomEdgeFeatures = nil
        upperStrips.removeAll(keepingCapacity: false)
        lowerStrips.removeAll(keepingCapacity: false)
        upperPreviewStrips.removeAll(keepingCapacity: false)
        lowerPreviewStrips.removeAll(keepingCapacity: false)
        frameWidth = 0
        frameHeight = 0
        confirmedTopY = 0
        confirmedBottomY = 0
        upperStripsHeight = 0
        lowerStripsHeight = 0
        upperPreviewHeight = 0
        lowerPreviewHeight = 0
        storedStripBytes = 0
        committedStripCount = 0
        hasExpanded = false
        primaryDirection = .undecided
        lastExtendedDirection = .undecided
    }

    // MARK: - 双向高精度边缘对齐与接缝提交

    private func commitDownward(bestDy: Int,
                                activeTop: Int,
                                activeBottom: Int,
                                movingCols: [Int],
                                currFrame: ScrollFramePixels,
                                currFeat: ScrollFrameFeatures) -> ScrollCanvasCommitResult {
        guard let prevFrame = bottomEdgeFrame, let prevFeat = bottomEdgeFeatures else { return .rejected }
        let H = frameHeight
        let overlapHeight = H - bestDy
        guard overlapHeight > 0 else { return .rejected }

        let matchErr = matcher.computeExactRowErrors(
            dy: bestDy,
            prev: prevFeat,
            curr: currFeat,
            columns: movingCols,
            overlapHeight: overlapHeight
        )
        let currentStartY = hasExpanded ? bottomEdgeStartY : 0
        let seamBounds = Self.resolveOverlapBounds(
            matchErrors: matchErr,
            fallbackTop: activeTop,
            fallbackBottom: max(activeTop, activeBottom - bestDy),
            isCompatible: { min(H, $0.upperBound + bestDy) >= currentStartY }
        )

        let lowerBound = max(currentStartY, seamBounds.top + bestDy)
        let upperBound = min(H, max(currentStartY, seamBounds.bottom + bestDy))
        guard lowerBound <= upperBound else { return .rejected }

        let overlapSpan = upperBound - lowerBound
        let idealSeam = seamBounds.top + bestDy + min(overlapSpan / 2, 48)
        let seamInPrev = min(upperBound, max(lowerBound, idealSeam))
        let nextBottomStartY = seamInPrev - bestDy

        let nextTotalHeight = totalHeight + bestDy
        let nextTotalRawBytes = Int64(nextTotalHeight) * Int64(frameWidth) * 4
        if nextTotalHeight > maxOutputHeight
            || nextTotalRawBytes > Int64(maxRawBytes)
            || storedStripBytes > maxCompressedBytes {
            return .reachedMaxHeight(totalHeight: totalHeight)
        }

        if !hasExpanded {
            // 首次向下扩展：topEdgeFrame 保留为初始帧 [0..<seamInPrev]，bottomEdgeFrame 切换为新帧 [nextBottomStartY..<H]
            hasExpanded = true
            topEdgeEndY = seamInPrev
            if primaryDirection == .undecided { primaryDirection = .down }
        } else {
            let commitRows = seamInPrev - bottomEdgeStartY
            if commitRows > 0 {
                let stripRange = bottomEdgeStartY..<seamInPrev
                let rawStrip = prevFrame.sliceRows(stripRange)
                let compressedStrip = Self.compressStrip(rawStrip, rowCount: commitRows)
                lowerStrips.append(compressedStrip)
                lowerStripsHeight += commitRows
                storedStripBytes += compressedStrip.payload.count
                committedStripCount += 1

                appendPreviewStrip(from: prevFrame, rowRange: stripRange, isUpper: false)
            }
        }

        bottomEdgeFrame = currFrame
        bottomEdgeFeatures = currFeat
        bottomEdgeStartY = nextBottomStartY
        confirmedBottomY += bestDy
        lastExtendedDirection = .down

        return .extended(direction: .down, deltaY: bestDy, exactEdgeY: bottomEdgeY, totalHeight: totalHeight)
    }

    private func commitUpward(upDy: Int,
                              activeTop: Int,
                              activeBottom: Int,
                              movingCols: [Int],
                              currFrame: ScrollFramePixels,
                              currFeat: ScrollFrameFeatures) -> ScrollCanvasCommitResult {
        guard let prevFrame = topEdgeFrame, let prevFeat = topEdgeFeatures else { return .rejected }
        let H = frameHeight
        let overlapHeight = H - upDy
        guard overlapHeight > 0 else { return .rejected }

        let matchErr = matcher.computeExactRowErrors(
            dy: upDy,
            prev: currFeat,
            curr: prevFeat,
            columns: movingCols,
            overlapHeight: overlapHeight
        )
        let currentEndY = hasExpanded ? topEdgeEndY : H
        let seamBounds = Self.resolveOverlapBounds(
            matchErrors: matchErr,
            fallbackTop: activeTop,
            fallbackBottom: max(activeTop, activeBottom - upDy),
            isCompatible: { $0.lowerBound <= currentEndY }
        )

        let lowerBound = max(0, min(currentEndY, seamBounds.top))
        let upperBound = min(currentEndY, seamBounds.bottom)
        guard lowerBound <= upperBound else { return .rejected }

        let overlapSpan = upperBound - lowerBound
        let idealSeam = seamBounds.bottom - min(overlapSpan / 2, 48)
        let seamInPrev = max(lowerBound, min(upperBound, idealSeam))
        let nextTopEndY = seamInPrev + upDy

        let nextTotalHeight = totalHeight + upDy
        let nextTotalRawBytes = Int64(nextTotalHeight) * Int64(frameWidth) * 4
        if nextTotalHeight > maxOutputHeight
            || nextTotalRawBytes > Int64(maxRawBytes)
            || storedStripBytes > maxCompressedBytes {
            return .reachedMaxHeight(totalHeight: totalHeight)
        }

        if !hasExpanded {
            // 首次向上扩展：bottomEdgeFrame 保留为初始帧 [seamInPrev..<H]，topEdgeFrame 切换为新帧 [0..<nextTopEndY]
            hasExpanded = true
            bottomEdgeStartY = seamInPrev
            if primaryDirection == .undecided { primaryDirection = .up }
        } else {
            let commitRows = topEdgeEndY - seamInPrev
            if commitRows > 0 {
                let stripRange = seamInPrev..<topEdgeEndY
                let rawStrip = prevFrame.sliceRows(stripRange)
                let compressedStrip = Self.compressStrip(rawStrip, rowCount: commitRows)
                upperStrips.append(compressedStrip)
                upperStripsHeight += commitRows
                storedStripBytes += compressedStrip.payload.count
                committedStripCount += 1

                appendPreviewStrip(from: prevFrame, rowRange: stripRange, isUpper: true)
            }
        }

        topEdgeFrame = currFrame
        topEdgeFeatures = currFeat
        topEdgeEndY = nextTopEndY
        confirmedTopY -= upDy
        lastExtendedDirection = .up

        return .extended(direction: .up, deltaY: upDy, exactEdgeY: topEdgeY, totalHeight: totalHeight)
    }

    // MARK: - 最终高清成图与增量低分辨率预览

    /// 合成最终完整高清长截图（从上到下四段无缝排列：顶边缘帧 + 向上条带逆序 + 向下条带正序 + 底边缘帧）。
    public func makeFinalImage() -> CGImage? {
        guard let topEdgeFrame, let bottomEdgeFrame, frameWidth > 0 else { return nil }
        let finalHeight = totalHeight
        guard finalHeight > 0 else { return nil }

        let rowBytes = frameWidth * 4
        let expectedTotalBytes = finalHeight * rowBytes
        var finalData = Data(count: expectedTotalBytes)

        let decodeStrip: (CommittedStrip, UnsafeMutablePointer<UInt8>) -> Bool = { strip, targetPtr in
            strip.payload.withUnsafeBytes { srcRaw -> Bool in
                guard let srcBase = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return false }
                if strip.isCompressed {
                    let decoded = compression_decode_buffer(
                        targetPtr,
                        strip.rawByteCount,
                        srcBase,
                        strip.payload.count,
                        nil,
                        COMPRESSION_LZ4
                    )
                    return decoded == strip.rawByteCount
                } else {
                    memcpy(targetPtr, srcBase, strip.rawByteCount)
                    return true
                }
            }
        }

        let assembled = finalData.withUnsafeMutableBytes { dstRaw -> Bool in
            guard let dstBase = dstRaw.bindMemory(to: UInt8.self).baseAddress else { return false }
            var writeOffset = 0

            // 1. 顶边缘帧 [0 ..< topEdgeEndY]
            if topEdgeEndY > 0 {
                let topBytes = topEdgeEndY * rowBytes
                guard writeOffset + topBytes <= expectedTotalBytes else { return false }
                topEdgeFrame.data.withUnsafeBytes { topRaw in
                    guard let topBase = topRaw.bindMemory(to: UInt8.self).baseAddress else { return }
                    memcpy(dstBase.advanced(by: writeOffset), topBase, topBytes)
                }
                writeOffset += topBytes
            }

            // 2. 向上扩展历史条带（逆序，从上到下）
            for strip in upperStrips.reversed() {
                guard writeOffset + strip.rawByteCount <= expectedTotalBytes,
                      decodeStrip(strip, dstBase.advanced(by: writeOffset)) else { return false }
                writeOffset += strip.rawByteCount
            }

            // 3. 向下扩展历史条带（正序，从上到下）
            for strip in lowerStrips {
                guard writeOffset + strip.rawByteCount <= expectedTotalBytes,
                      decodeStrip(strip, dstBase.advanced(by: writeOffset)) else { return false }
                writeOffset += strip.rawByteCount
            }

            // 4. 底边缘帧 [bottomEdgeStartY ..< frameHeight]
            let tailRowCount = max(0, bottomEdgeFrame.height - bottomEdgeStartY)
            if tailRowCount > 0 {
                let tailBytes = tailRowCount * rowBytes
                guard writeOffset + tailBytes <= expectedTotalBytes else { return false }
                let startByte = bottomEdgeStartY * bottomEdgeFrame.bytesPerRow
                bottomEdgeFrame.data.withUnsafeBytes { tailRaw in
                    guard let tailBase = tailRaw.bindMemory(to: UInt8.self).baseAddress else { return }
                    memcpy(dstBase.advanced(by: writeOffset), tailBase.advanced(by: startByte), tailBytes)
                }
                writeOffset += tailBytes
            }

            return writeOffset == expectedTotalBytes
        }

        guard assembled else { return nil }
        return Self.makeBGRAImage(
            data: finalData,
            width: frameWidth,
            height: finalHeight,
            colorSpace: colorSpace
        )
    }

    /// 基于增量低分辨率预览条带生成侧边预览快照（不重建整张高清长图）。
    /// 当总高度超过 `maxHeightPixels` 时，自动围绕当前视口或最近扩展方向截取可见窗口。
    public func makePreviewSnapshot(maxHeightPixels: Int = 1600,
                                    focusViewportY: Int? = nil) -> ScrollPreviewSnapshot? {
        guard let topEdgeFrame, let bottomEdgeFrame, previewWidth > 0, maxHeightPixels > 0 else { return nil }
        let rowBytes = previewWidth * 4
        let scale = previewScale

        // 构造当前完整低分辨率分段（从上到下）
        var segments: [(scaledRows: Int, docRows: Int, data: Data)] = []
        segments.reserveCapacity(upperPreviewStrips.count + lowerPreviewStrips.count + 2)

        if topEdgeEndY > 0 {
            let scaled = max(1, Int(round(Double(topEdgeEndY) * scale)))
            let data = topEdgeFrame.downsampledRows(0..<topEdgeEndY, targetWidth: previewWidth, targetHeight: scaled)
            segments.append((scaled, topEdgeEndY, data))
        }
        for s in upperPreviewStrips.reversed() {
            segments.append((s.scaledRows, s.docRows, s.data))
        }
        for s in lowerPreviewStrips {
            segments.append((s.scaledRows, s.docRows, s.data))
        }
        if bottomEdgeStartY < bottomEdgeFrame.height {
            let range = bottomEdgeStartY..<bottomEdgeFrame.height
            let scaled = max(1, Int(round(Double(range.count) * scale)))
            let data = bottomEdgeFrame.downsampledRows(range, targetWidth: previewWidth, targetHeight: scaled)
            segments.append((scaled, range.count, data))
        }

        let totalScaled = segments.reduce(0) { $0 + $1.scaledRows }
        guard totalScaled > 0 else { return nil }

        let targetHeight = min(totalScaled, maxHeightPixels)
        let skipRows: Int
        if totalScaled <= targetHeight {
            skipRows = 0
        } else if let vpY = focusViewportY {
            // 围绕当前视口居中截取预览窗，让用户回滚浏览时也能流畅看到当前所在段落
            let vpCenterDoc = Double(vpY - confirmedTopY) + Double(frameHeight) * 0.5
            let vpCenterScaled = Int(round(vpCenterDoc * scale))
            let desiredStart = vpCenterScaled - targetHeight / 2
            skipRows = min(totalScaled - targetHeight, max(0, desiredStart))
        } else if lastExtendedDirection == .up || (lastExtendedDirection == .undecided && primaryDirection == .up) {
            skipRows = 0
        } else {
            skipRows = totalScaled - targetHeight
        }

        let endRow = skipRows + targetHeight
        var previewData = Data(capacity: targetHeight * rowBytes)
        var cursor = 0
        for seg in segments {
            let segEnd = cursor + seg.scaledRows
            if segEnd > skipRows && cursor < endRow {
                let localStart = max(0, skipRows - cursor)
                let localEnd = min(seg.scaledRows, endRow - cursor)
                let byteStart = localStart * rowBytes
                let byteEnd = localEnd * rowBytes
                if byteStart < byteEnd && byteEnd <= seg.data.count {
                    previewData.append(seg.data[byteStart..<byteEnd])
                }
            }
            cursor = segEnd
            if cursor >= endRow { break }
        }

        guard previewData.count == targetHeight * rowBytes,
              let cgImage = Self.makeBGRAImage(
                  data: previewData,
                  width: previewWidth,
                  height: targetHeight,
                  colorSpace: colorSpace
              ) else {
            return nil
        }

        let invScale = scale > 0 ? 1.0 / scale : 1.0
        let docStart = confirmedTopY + Int(round(Double(skipRows) * invScale))
        let docEnd = min(confirmedBottomY, confirmedTopY + Int(round(Double(endRow) * invScale)))
        let clampedStart = min(docStart, max(confirmedTopY, docEnd - 1))
        let clampedEnd = max(clampedStart + 1, docEnd)

        return ScrollPreviewSnapshot(
            image: cgImage,
            documentRange: clampedStart..<clampedEnd,
            totalDocumentRange: confirmedRange,
            isTruncated: totalScaled > targetHeight
        )
    }

    public func makePreviewImage(maxHeightPixels: Int = 1600, focusViewportY: Int? = nil) -> CGImage? {
        makePreviewSnapshot(maxHeightPixels: maxHeightPixels, focusViewportY: focusViewportY)?.image
    }

    // MARK: - 预览条带维护与压缩辅助

    private func appendPreviewStrip(from frame: ScrollFramePixels, rowRange: Range<Int>, isUpper: Bool) {
        guard previewWidth > 0, !rowRange.isEmpty else { return }
        let accumulator = isUpper ? upperPreviewAccumulator : lowerPreviewAccumulator
        let exactRows = Double(rowRange.count) * previewScale + accumulator
        let targetRows = Int(floor(exactRows))
        let remainder = exactRows - Double(targetRows)
        if isUpper {
            upperPreviewAccumulator = remainder
        } else {
            lowerPreviewAccumulator = remainder
        }
        guard targetRows > 0 else { return }
        let data = frame.downsampledRows(rowRange, targetWidth: previewWidth, targetHeight: targetRows)
        let strip = PreviewStrip(scaledRows: targetRows, docRows: rowRange.count, data: data)
        if isUpper {
            upperPreviewStrips.append(strip)
            upperPreviewHeight += targetRows
        } else {
            lowerPreviewStrips.append(strip)
            lowerPreviewHeight += targetRows
        }
        trimPreviewBuffersIfNeeded()
    }

    /// 预览缓存占用的最大行数上限（约 224×4000×4 ≈ 3.5MB），避免超长图预览条带内存无限增长。
    private func trimPreviewBuffersIfNeeded() {
        let maxRetainedRows = 4000
        while upperPreviewHeight + lowerPreviewHeight > maxRetainedRows {
            if lastExtendedDirection == .up {
                if !lowerPreviewStrips.isEmpty {
                    let removed = lowerPreviewStrips.removeLast()
                    lowerPreviewHeight -= removed.scaledRows
                } else if upperPreviewStrips.count > 1 {
                    let removed = upperPreviewStrips.removeFirst()
                    upperPreviewHeight -= removed.scaledRows
                } else {
                    break
                }
            } else {
                if !upperPreviewStrips.isEmpty {
                    let removed = upperPreviewStrips.removeLast()
                    upperPreviewHeight -= removed.scaledRows
                } else if lowerPreviewStrips.count > 1 {
                    let removed = lowerPreviewStrips.removeFirst()
                    lowerPreviewHeight -= removed.scaledRows
                } else {
                    break
                }
            }
        }
    }

    private static func compressStrip(_ rawStrip: Data, rowCount: Int) -> CommittedStrip {
        let rawByteCount = rawStrip.count
        guard rawByteCount >= 64 else {
            return CommittedStrip(rowCount: rowCount, rawByteCount: rawByteCount, isCompressed: false, payload: rawStrip)
        }

        var compressed = Data(count: rawByteCount)
        let encodedSize = rawStrip.withUnsafeBytes { srcRaw -> Int in
            guard let srcBase = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compressed.withUnsafeMutableBytes { dstRaw -> Int in
                guard let dstBase = dstRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(
                    dstBase,
                    rawByteCount,
                    srcBase,
                    rawByteCount,
                    nil,
                    COMPRESSION_LZ4
                )
            }
        }

        if encodedSize > 0 && encodedSize < (rawByteCount * 9) / 10 {
            return CommittedStrip(
                rowCount: rowCount,
                rawByteCount: rawByteCount,
                isCompressed: true,
                payload: compressed.prefix(encodedSize)
            )
        }
        return CommittedStrip(rowCount: rowCount, rawByteCount: rawByteCount, isCompressed: false, payload: rawStrip)
    }

    private static func makeBGRAImage(data: Data,
                                      width: Int,
                                      height: Int,
                                      colorSpace: CGColorSpace) -> CGImage? {
        let rowBytes = width * 4
        guard data.count == rowBytes * height,
              let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: rowBytes,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    /// 二阶段残差接缝区间定位：找出最长连续高匹配区间，跳过固定/半透明吸顶吸底栏和局部动态元素。
    private static func resolveOverlapBounds(matchErrors: [Float],
                                             fallbackTop: Int,
                                             fallbackBottom: Int,
                                             isCompatible: (Range<Int>) -> Bool) -> (top: Int, bottom: Int) {
        let overlapH = matchErrors.count
        let clampedFallbackBottom = min(overlapH, fallbackBottom)
        let clampedFallbackTop = min(fallbackTop, clampedFallbackBottom)

        var runs: [Range<Int>] = []
        var runStart: Int?
        for y in 0..<overlapH {
            if matchErrors[y] < 8.5 {
                if runStart == nil { runStart = y }
            } else if let start = runStart {
                if y - start >= 4 {
                    runs.append(start..<y)
                }
                runStart = nil
            }
        }
        if let start = runStart, overlapH - start >= 4 {
            runs.append(start..<overlapH)
        }

        if let compatibleLongest = runs
            .filter(isCompatible)
            .max(by: { $0.count < $1.count }) {
            return (compatibleLongest.lowerBound, compatibleLongest.upperBound)
        }

        return (clampedFallbackTop, clampedFallbackBottom)
    }
}
