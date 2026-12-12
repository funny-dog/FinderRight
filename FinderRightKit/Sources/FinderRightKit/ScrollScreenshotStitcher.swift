import Accelerate
import Compression
import CoreGraphics
import Foundation

/// 滚动长截图的屏幕坐标与悬浮预览几何换算（脱离 AppKit 窗口以便单元测试）。
public enum ScrollCaptureGeometry {
    /// 滚动长截图要求的最小选区尺寸（点）
    public static let minimumSelectionPoints: CGFloat = 60

    /// 侧边预览条固定宽度与间距（点）
    public static let previewPanelWidth: CGFloat = 112
    public static let previewPanelGap: CGFloat = 12
    public static let previewPanelMargin: CGFloat = 12

    /// 将视图局部坐标（左下角为原点）下的选区换算为屏幕全局整数对齐区域，
    /// 并裁剪在目标屏幕范围内；宽高均不小于 `minimumSelectionPoints` 时返回。
    public static func normalizedSelectionInScreen(_ selectionInView: CGRect,
                                                   screenFrame: CGRect) -> CGRect? {
        let standardized = selectionInView.standardized
        let global = standardized.offsetBy(dx: screenFrame.minX, dy: screenFrame.minY)
        let minX = max(screenFrame.minX, round(global.minX))
        let minY = max(screenFrame.minY, round(global.minY))
        let maxX = min(screenFrame.maxX, round(global.maxX))
        let maxY = min(screenFrame.maxY, round(global.maxY))
        let width = maxX - minX
        let height = maxY - minY
        guard width >= minimumSelectionPoints, height >= minimumSelectionPoints else {
            return nil
        }
        return CGRect(x: minX, y: minY, width: width, height: height)
    }

    /// 将屏幕全局选区（左下角为原点）换算为 `SCStreamConfiguration.sourceRect` 所需的显示器局部坐标（左上角为原点）。
    public static func displaySourceRect(selectionInScreen: CGRect,
                                         screenFrame: CGRect) -> CGRect {
        CGRect(
            x: selectionInScreen.minX - screenFrame.minX,
            y: screenFrame.maxY - selectionInScreen.maxY,
            width: selectionInScreen.width,
            height: selectionInScreen.height
        )
    }

    /// 生成选区四周（上、下、左、右）互不重叠、且与选区零交集的遮罩矩形列表。
    public static func dimMaskFrames(selectionInScreen: CGRect,
                                     screenFrame: CGRect) -> [CGRect] {
        let candidates = [
            // 顶部遮罩（横跨全屏宽）
            CGRect(
                x: screenFrame.minX,
                y: selectionInScreen.maxY,
                width: screenFrame.width,
                height: screenFrame.maxY - selectionInScreen.maxY
            ),
            // 底部遮罩（横跨全屏宽）
            CGRect(
                x: screenFrame.minX,
                y: screenFrame.minY,
                width: screenFrame.width,
                height: selectionInScreen.minY - screenFrame.minY
            ),
            // 左侧遮罩（与选区等高）
            CGRect(
                x: screenFrame.minX,
                y: selectionInScreen.minY,
                width: selectionInScreen.minX - screenFrame.minX,
                height: selectionInScreen.height
            ),
            // 右侧遮罩（与选区等高）
            CGRect(
                x: selectionInScreen.maxX,
                y: selectionInScreen.minY,
                width: screenFrame.maxX - selectionInScreen.maxX,
                height: selectionInScreen.height
            ),
        ]
        return candidates.filter { $0.width > 0 && $0.height > 0 }
    }

    /// 计算选区下方（放不下则上方或内部底边）左右双胶囊悬浮工具条的布局位置，供静态与滚动状态共享。
    public static func toolbarFrames(selection: CGRect,
                                     containerBounds: CGRect,
                                     leftSize: CGSize,
                                     rightSize: CGSize) -> (left: CGRect, right: CGRect) {
        let margin: CGFloat = 8
        let barGap: CGFloat = 12
        let barHeight = max(rightSize.height, leftSize.height)
        let y: CGFloat
        if selection.minY - margin - barHeight >= containerBounds.minY + margin {
            y = selection.minY - margin - barHeight
        } else if selection.maxY + margin + barHeight <= containerBounds.maxY - margin {
            y = selection.maxY + margin
        } else {
            y = max(containerBounds.minY + margin, selection.minY + 12)
        }

        let maxRightX = max(containerBounds.minX + margin, containerBounds.maxX - rightSize.width - margin)
        let minRightXForLeft = min(maxRightX, containerBounds.minX + margin + leftSize.width + barGap)
        let rightX = min(max(minRightXForLeft, selection.maxX - rightSize.width), maxRightX)
        let leftX = max(containerBounds.minX + margin, min(selection.minX, rightX - barGap - leftSize.width))

        return (
            left: CGRect(x: round(leftX), y: round(y), width: ceil(leftSize.width), height: ceil(leftSize.height)),
            right: CGRect(x: round(rightX), y: round(y), width: ceil(rightSize.width), height: ceil(rightSize.height))
        )
    }

    /// 计算选区左上角尺寸徽标（放不下时内缩进选区顶边内）的矩形位置。
    public static func sizeBadgeFrame(selection: CGRect,
                                      containerBounds: CGRect,
                                      badgeSize: CGSize) -> CGRect {
        let margin: CGFloat = 6
        let badgeY: CGFloat = (selection.maxY + margin + badgeSize.height <= containerBounds.maxY)
            ? selection.maxY + margin
            : max(containerBounds.minY + margin, selection.maxY - badgeSize.height - margin)
        let badgeX = min(max(containerBounds.minX + margin, selection.minX), containerBounds.maxX - badgeSize.width - margin)
        return CGRect(x: round(badgeX), y: round(badgeY), width: ceil(badgeSize.width), height: ceil(badgeSize.height))
    }

    /// 计算侧边实时预览浮窗位置：优先放在选区右侧，右侧空间不足时尝试左侧，两侧均不足返回 nil。
    public static func previewPanelFrame(selectionInScreen: CGRect,
                                         screenVisibleFrame: CGRect,
                                         contentAspectRatio: CGFloat) -> CGRect? {
        let requiredSpace = previewPanelWidth + previewPanelGap + previewPanelMargin
        let x: CGFloat
        if screenVisibleFrame.maxX - selectionInScreen.maxX >= requiredSpace {
            x = selectionInScreen.maxX + previewPanelGap
        } else if selectionInScreen.minX - screenVisibleFrame.minX >= requiredSpace {
            x = selectionInScreen.minX - previewPanelGap - previewPanelWidth
        } else {
            return nil
        }

        let availableHeight = screenVisibleFrame.height - previewPanelMargin * 2
        guard availableHeight >= 80 else { return nil }

        let safeAspect = max(0.05, contentAspectRatio)
        let maxHeight = min(availableHeight, max(120, screenVisibleFrame.height * 0.75))
        let desiredHeight = max(120, 100 / safeAspect)
        let height = min(maxHeight, desiredHeight)

        let topY = min(selectionInScreen.maxY, screenVisibleFrame.maxY - previewPanelMargin)
        let y = max(screenVisibleFrame.minY + previewPanelMargin, topY - height)
        return CGRect(x: round(x), y: round(y), width: previewPanelWidth, height: round(height))
    }

    /// 将 AppKit 全局屏幕坐标（主屏左下角为原点）转换为 Quartz 全局显示坐标（主屏左上角为原点）。
    public static func quartzRect(fromAppKitRect rect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: rect.minX,
            y: primaryScreenHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }
}

/// 紧凑排列的单帧像素数据（固定 `BGRA8`，无行尾填充）。
public struct ScrollFramePixels {
    public let width: Int
    public let height: Int
    public let bytesPerRow: Int
    public let data: Data
    public let colorSpace: CGColorSpace

    public static let defaultColorSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    /// 从任意带行对齐填充的 `BGRA8` 内存逐行拷贝为紧凑缓冲区。
    public init?(baseAddress: UnsafeRawPointer,
                 width: Int,
                 height: Int,
                 bytesPerRow: Int,
                 colorSpace: CGColorSpace? = nil) {
        let tightRowBytes = width * 4
        guard width > 0, height > 0, bytesPerRow >= tightRowBytes else { return nil }

        var tightData = Data(count: tightRowBytes * height)
        tightData.withUnsafeMutableBytes { dstRaw in
            guard let dstBase = dstRaw.baseAddress else { return }
            if bytesPerRow == tightRowBytes {
                memcpy(dstBase, baseAddress, tightRowBytes * height)
            } else {
                for row in 0..<height {
                    memcpy(
                        dstBase.advanced(by: row * tightRowBytes),
                        baseAddress.advanced(by: row * bytesPerRow),
                        tightRowBytes
                    )
                }
            }
        }

        self.width = width
        self.height = height
        self.bytesPerRow = tightRowBytes
        self.data = tightData
        if let colorSpace, colorSpace.model == .rgb {
            self.colorSpace = colorSpace
        } else {
            self.colorSpace = Self.defaultColorSpace
        }
    }

    /// 将任意 `CGImage` 渲染为统一紧凑 `BGRA8` 帧（供测试或初始兜底图使用）。
    public init?(cgImage: CGImage) {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }

        let targetSpace: CGColorSpace
        if let imageSpace = cgImage.colorSpace, imageSpace.model == .rgb {
            targetSpace = imageSpace
        } else {
            targetSpace = Self.defaultColorSpace
        }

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

        self.width = width
        self.height = height
        self.bytesPerRow = tightRowBytes
        self.data = buffer
        self.colorSpace = targetSpace
    }

    func sliceRows(_ rowRange: Range<Int>) -> Data {
        guard rowRange.lowerBound >= 0,
              rowRange.upperBound <= height,
              rowRange.lowerBound < rowRange.upperBound else {
            return Data()
        }
        let startByte = rowRange.lowerBound * bytesPerRow
        let endByte = rowRange.upperBound * bytesPerRow
        return data.subdata(in: startByte..<endByte)
    }

    func downsampledRows(_ rowRange: Range<Int>, targetWidth: Int, targetHeight: Int) -> Data {
        guard targetWidth > 0,
              targetHeight > 0,
              rowRange.lowerBound >= 0,
              rowRange.upperBound <= height,
              rowRange.lowerBound < rowRange.upperBound else {
            return Data()
        }
        let srcRowCount = rowRange.count
        if targetWidth == width && targetHeight == srcRowCount {
            return sliceRows(rowRange)
        }

        let dstRowBytes = targetWidth * 4
        var out = Data(count: targetHeight * dstRowBytes)
        let colOffsets = (0..<targetWidth).map {
            min(width - 1, (($0 * 2 + 1) * width) / (targetWidth * 2)) * 4
        }

        data.withUnsafeBytes { srcRaw in
            out.withUnsafeMutableBytes { dstRaw in
                guard let srcBase = srcRaw.bindMemory(to: UInt8.self).baseAddress,
                      let dstBase = dstRaw.bindMemory(to: UInt8.self).baseAddress else { return }
                for dstRow in 0..<targetHeight {
                    let srcOffset = min(srcRowCount - 1, ((dstRow * 2 + 1) * srcRowCount) / (targetHeight * 2))
                    let srcRow = rowRange.lowerBound + srcOffset
                    let srcRowPtr = srcBase.advanced(by: srcRow * bytesPerRow)
                    let dstRowPtr = dstBase.advanced(by: dstRow * dstRowBytes)
                    for col in 0..<targetWidth {
                        let sOff = colOffsets[col]
                        let dOff = col * 4
                        dstRowPtr[dOff] = srcRowPtr[sOff]
                        dstRowPtr[dOff + 1] = srcRowPtr[sOff + 1]
                        dstRowPtr[dOff + 2] = srcRowPtr[sOff + 2]
                        dstRowPtr[dOff + 3] = 255
                    }
                }
            }
        }
        return out
    }
}

/// 滚动采集自动锁定的方向。
public enum ScrollDirection: Equatable {
    case undecided
    case down
    case up
}

/// 单帧输入拼接引擎后的结果。
public enum ScrollStitchOutcome: Equatable {
    case initialized(totalHeight: Int)
    case appended(deltaY: Int, totalHeight: Int)
    case unchanged
    case scrolledUp
    case scrolledDown
    case unmatched
    case reachedMaxHeight(totalHeight: Int)
}

/// 垂直滚动长截图拼接引擎：支持零拷贝特征提取、毫秒级两阶段粗精对齐、
/// 静态/半透明吸顶吸底栏接缝避让、LZ4 压缩条带存储及超长图安全上限保护。
public final class ScrollScreenshotStitcher {
    private struct FrameFeatures {
        let height: Int
        let sampleWidth: Int
        let pyrWidth: Int
        let pyrHeight: Int
        let pyrShiftedHeight: Int
        let pyrScaleY: Int
        let luma: [Float]
        let pyramidLuma: [Float]
        let pyramidLumaShifted: [Float]
        let rowMean: [Float]
        let rowGrad: [Float]
        let isInformative: [Bool]
        let pyrInformative: [Bool]
        let pyrShiftedInformative: [Bool]
    }

    private struct CommittedStrip {
        let rowCount: Int
        let rawByteCount: Int
        let isCompressed: Bool
        let payload: Data
    }

    private struct MatchEvaluation {
        let trimmedMAD: Float
        let inlierRatio: Float
        let inlierCount: Int
        let bestRunCount: Int
        let bestRunSpan: Int
        let bestRunTexturedCount: Int
        let bestRunMeanRange: Float
        let bestRunMAD: Float
    }

    private struct UnmatchedDiagnostic {
        var topStatic = 0
        var bottomStatic = 0
        var activeH = 0
        var maxDy = 0
        var zeroMeanMAD: Float = 0
        var bestDy = 0
        var bestTrimmedMAD: Float = -1
        var bestRunMAD: Float = -1
        var bestRunCount = 0
        var bestInlierRatio: Float = 0
        var bestInlierCount = 0
        var reasonCode = 0
    }

    public let maxOutputHeight: Int
    public let maxRawBytes: Int
    public let maxCompressedBytes: Int
    public let previewMaxWidth: Int
    public let minCommitDeltaY: Int

    /// 已提交条带占用的实际字节数（启用 LZ4 压缩后的统计值，用于容量护栏与测试验证）。
    public private(set) var storedStripBytes: Int = 0
    /// 当前锁定的滚动方向（首步有效滚动后自动锁定）。
    public private(set) var direction: ScrollDirection = .undecided

    private var frameWidth: Int = 0
    private var frameHeight: Int = 0
    private var colorSpace: CGColorSpace = ScrollFramePixels.defaultColorSpace

    private var committedStrips: [CommittedStrip] = []
    private var committedHeight: Int = 0

    private var tailFrame: ScrollFramePixels?
    private var tailFeatures: FrameFeatures?
    private var tailStartY: Int = 0
    private var headEndY: Int = 0

    private var previewWidth: Int = 0
    private var previewStrips: [(height: Int, data: Data)] = []
    private var previewCommittedHeight: Int = 0
    private var previewRowAccumulator: Double = 0
    private var previewScale: Double {
        frameWidth > 0 && previewWidth > 0 ? Double(previewWidth) / Double(frameWidth) : 1
    }

    private struct HistoricalAnchor {
        let recordedHeight: Int
        let pyramidLuma: [Float]
        let pyrInformative: [Bool]
        let pyrWidth: Int
        let pyrHeight: Int
        let pyrScaleY: Int
    }

    // 复用临时缓冲，消除高频采帧路径中的循环堆分配
    private var diffScratch: [Float] = []
    private var absScratch: [Float] = []
    private var selectedRowsScratch: [Int] = []
    private var rowErrorsScratch: [Float] = []
    private var lastSearchBestCandidate: (dy: Int, eval: MatchEvaluation)?
    private var firstUnmatchedSinceAppendDiag: UnmatchedDiagnostic?
    private var lastUnmatchedDiag: UnmatchedDiagnostic?
    private var hasBacktrackedVisually = false
    private var historicalAnchors: [HistoricalAnchor] = []
    private var lastHistoricalAnchorHeight = 0
    private let maxHistoricalAnchors = 64

    public var lastUnmatchedSummary: String {
        switch (firstUnmatchedSinceAppendDiag, lastUnmatchedDiag) {
        case (nil, nil):
            return "none"
        case (let first?, nil):
            return "first(\(Self.formatDiagnostic(first)))"
        case (nil, let last?):
            return "last(\(Self.formatDiagnostic(last)))"
        case (let first?, let last?):
            let f = Self.formatDiagnostic(first)
            let l = Self.formatDiagnostic(last)
            return f == l ? "first(\(f))" : "first(\(f)) last(\(l))"
        }
    }

    private static func formatDiagnostic(_ d: UnmatchedDiagnostic) -> String {
        let z = String(format: "%.1f", d.zeroMeanMAD)
        let t = String(format: "%.1f", d.bestTrimmedMAD)
        let b = String(format: "%.1f", d.bestRunMAD)
        let r = String(format: "%.2f", d.bestInlierRatio)
        return "reason=\(d.reasonCode) top=\(d.topStatic) bot=\(d.bottomStatic) actH=\(d.activeH) maxDy=\(d.maxDy) zMAD=\(z) dy=\(d.bestDy) tMAD=\(t) run=\(d.bestRunCount)@\(b) in=\(r)(\(d.bestInlierCount))"
    }

    public var hasContent: Bool { tailFrame != nil }
    public var currentWidth: Int { frameWidth }
    public var totalHeight: Int {
        guard let tailFrame else { return 0 }
        switch direction {
        case .undecided, .down:
            return committedHeight + max(0, tailFrame.height - tailStartY)
        case .up:
            return committedHeight + max(0, headEndY)
        }
    }

    /// 当前长截图相对输出高度与内存上限的占用比例（`0.0...1.0`）。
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

    /// 零拷贝入口：直接从锁定的 `CVPixelBuffer` 提取特征进行比对，仅在首帧或确认追加时拷贝像素。
    public func ingest(baseAddress: UnsafeRawPointer,
                       width: Int,
                       height: Int,
                       bytesPerRow: Int,
                       colorSpace: CGColorSpace? = nil,
                       expectedDeltaY: Int? = nil,
                       inputMotionHint: ScrollInputMotionHint = .normal) -> ScrollStitchOutcome {
        ingestCore(
            width: width,
            height: height,
            expectedDeltaY: expectedDeltaY,
            inputMotionHint: inputMotionHint,
            extractFeatures: {
                Self.extractFeatures(
                    baseAddress: baseAddress,
                    width: width,
                    height: height,
                    bytesPerRow: bytesPerRow
                )
            },
            makeFrame: {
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

    /// 喂入已拷贝好的像素帧（供单元测试或离线图片序列使用）。
    public func ingest(_ frame: ScrollFramePixels,
                       expectedDeltaY: Int? = nil,
                       inputMotionHint: ScrollInputMotionHint = .normal) -> ScrollStitchOutcome {
        ingestCore(
            width: frame.width,
            height: frame.height,
            expectedDeltaY: expectedDeltaY,
            inputMotionHint: inputMotionHint,
            extractFeatures: {
                frame.data.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return nil }
                    return Self.extractFeatures(
                        baseAddress: base,
                        width: frame.width,
                        height: frame.height,
                        bytesPerRow: frame.bytesPerRow
                    )
                }
            },
            makeFrame: { frame }
        )
    }

    private func ingestCore(width: Int,
                            height: Int,
                            expectedDeltaY: Int?,
                            inputMotionHint: ScrollInputMotionHint,
                            extractFeatures: () -> FrameFeatures?,
                            makeFrame: () -> ScrollFramePixels?) -> ScrollStitchOutcome {
        guard width >= 16, height >= 16 else { return .unmatched }
        if tailFrame != nil && (width != frameWidth || height != frameHeight) {
            return .unmatched
        }
        guard let currFeat = extractFeatures() else {
            return .unmatched
        }

        // 首帧初始化
        guard let prevFrame = tailFrame, let prevFeat = tailFeatures else {
            guard let initialFrame = makeFrame() else { return .unmatched }
            frameWidth = initialFrame.width
            frameHeight = initialFrame.height
            colorSpace = initialFrame.colorSpace
            previewWidth = min(initialFrame.width, previewMaxWidth)
            tailFrame = initialFrame
            tailFeatures = currFeat
            tailStartY = 0
            headEndY = initialFrame.height
            firstUnmatchedSinceAppendDiag = nil
            hasBacktrackedVisually = false
            historicalAnchors.removeAll(keepingCapacity: true)
            recordHistoricalAnchor(from: currFeat, atHeight: initialFrame.height)
            ensureScratchCapacity(sampleWidth: currFeat.sampleWidth, height: initialFrame.height)
            return .initialized(totalHeight: initialFrame.height)
        }

        let H = height
        ensureScratchCapacity(sampleWidth: currFeat.sampleWidth, height: H)
        let sw = currFeat.sampleWidth

        // 列级动静分离：自动屏蔽左右固定侧栏/固定面板
        var movingCols = Self.detectMovingColumns(prev: prevFeat, curr: currFeat)
        if movingCols.count < max(4, sw / 12) {
            let fullRowDiff = computeRowDifferences(prev: prevFeat, curr: currFeat, columns: nil)
            var fullMeanDiff: Float = 0
            vDSP_meanv(fullRowDiff, 1, &fullMeanDiff, vDSP_Length(H))
            let fullChangedRows = fullRowDiff.reduce(0) { $0 + ($1 > 2.5 ? 1 : 0) }
            if fullMeanDiff < 0.6 || fullChangedRows < max(8, H / 40) {
                return .unchanged
            }
            movingCols = Array(0..<sw)
        }

        let rowDiff = computeRowDifferences(prev: prevFeat, curr: currFeat, columns: movingCols)

        // 快速静止判定
        var meanDiff: Float = 0
        vDSP_meanv(rowDiff, 1, &meanDiff, vDSP_Length(H))
        let changedRows = rowDiff.reduce(0) { $0 + ($1 > 2.5 ? 1 : 0) }
        if meanDiff < 0.6 && changedRows < max(4, H / 100) {
            return .unchanged
        }

        // 静态吸顶/吸底栏粗检（仅依据动态列，避免固定侧栏污染；放宽至 50% 以兼容聊天输入框）
        let maxStaticBand = Int(Double(H) * 0.50)
        var topStatic = 0
        while topStatic < maxStaticBand && rowDiff[topStatic] < 2.0 {
            topStatic += 1
        }
        var bottomStatic = 0
        while bottomStatic < maxStaticBand && rowDiff[H - 1 - bottomStatic] < 2.0 {
            bottomStatic += 1
        }
        if H - topStatic - bottomStatic < max(40, Int(Double(H) * 0.12)) {
            topStatic = 0
            bottomStatic = 0
        }

        let activeTop = topStatic
        let activeBottom = H - bottomStatic
        let activeH = activeBottom - activeTop
        // 放宽快滑最小重叠至 10%（至少 28px），单帧最大可容忍近 90% 视口跳跃
        let minOverlap = max(28, Int(Double(activeH) * 0.10))
        let maxDy = activeH - minOverlap
        let canFallbackActiveBand = (topStatic > 0 || bottomStatic > 0) && activeH < Int(Double(H) * 0.72)
        if maxDy < 2 && !canFallbackActiveBand {
            recordUnmatchedDiagnostic(topStatic: topStatic, bottomStatic: bottomStatic, activeH: activeH, maxDy: maxDy, zeroMeanMAD: 0, reasonCode: 1, candidate: nil)
            return .unmatched
        }

        // 当存在固定侧栏时，仅基于动态列重算行显著性，防止固定侧栏的纹理把空白正文误标为显著行
        let hasColumnMask = movingCols.count < sw
        let prevInfo: [Bool]
        let currInfo: [Bool]
        if hasColumnMask {
            prevInfo = Self.computeColumnMaskedInformativeness(features: prevFeat, columns: movingCols)
            currInfo = Self.computeColumnMaskedInformativeness(features: currFeat, columns: movingCols)
        } else {
            prevInfo = prevFeat.isInformative
            currInfo = currFeat.isInformative
        }

        let pyrScaleY = currFeat.pyrScaleY
        let pyrW = currFeat.pyrWidth
        let movingPyrCols = Self.mapToPyramidColumns(movingCols, sampleWidth: sw, pyrWidth: pyrW)
        let prevPyrInfo = hasColumnMask
            ? Self.buildPyramidInformativeness(from: prevInfo, pyrHeight: currFeat.pyrHeight, pyrScaleY: pyrScaleY, yOffset: 0)
            : prevFeat.pyrInformative
        let currPyrInfo = hasColumnMask
            ? Self.buildPyramidInformativeness(from: currInfo, pyrHeight: currFeat.pyrHeight, pyrScaleY: pyrScaleY, yOffset: 0)
            : currFeat.pyrInformative
        let prevPyrShiftedInfo = hasColumnMask
            ? Self.buildPyramidInformativeness(from: prevInfo, pyrHeight: prevFeat.pyrShiftedHeight, pyrScaleY: pyrScaleY, yOffset: 2)
            : prevFeat.pyrShiftedInformative
        let currPyrShiftedInfo = hasColumnMask
            ? Self.buildPyramidInformativeness(from: currInfo, pyrHeight: currFeat.pyrShiftedHeight, pyrScaleY: pyrScaleY, yOffset: 2)
            : currFeat.pyrShiftedInformative

        let evaluateBandContext = { (bandTop: Int, bandBottom: Int) -> (fineRowStep: Int, sparse: Bool, zeroMeanMAD: Float) in
            let bandH = max(0, bandBottom - bandTop)
            let infoCount = (bandTop..<bandBottom).reduce(0) { count, row in
                count + ((prevInfo[row] || currInfo[row]) ? 1 : 0)
            }
            let sparse = infoCount < 8
            let step = (infoCount <= 160 || bandH <= 900) ? 1 : 2
            let zMAD = self.evaluateZeroShiftMeanMAD(
                prev: prevFeat,
                curr: currFeat,
                prevInfo: prevInfo,
                currInfo: currInfo,
                columns: movingCols,
                yRange: bandTop..<bandBottom,
                rowStep: step,
                allowUniformFallback: sparse
            ) ?? 255
            return (step, sparse, zMAD)
        }

        let primaryCtx = evaluateBandContext(activeTop, activeBottom)

        let runShiftSearch = { (isDown: Bool, bandTop: Int, bandBottom: Int, bandMaxDy: Int, ctx: (fineRowStep: Int, sparse: Bool, zeroMeanMAD: Float), priorDy: Int?) -> (dy: Int, eval: MatchEvaluation)? in
            guard bandMaxDy >= 2 else { return nil }
            if isDown {
                return self.findBestShift(
                    prev: prevFeat,
                    curr: currFeat,
                    prevInfo: prevInfo,
                    currInfo: currInfo,
                    columns: movingCols,
                    prevPyrInfo: prevPyrInfo,
                    currPyrInfo: currPyrInfo,
                    currPyrShiftedInfo: currPyrShiftedInfo,
                    pyrColumns: movingPyrCols,
                    activeTop: bandTop,
                    activeBottom: bandBottom,
                    maxDy: bandMaxDy,
                    fineRowStep: ctx.fineRowStep,
                    frameHasSparseTexture: ctx.sparse,
                    zeroMeanMAD: ctx.zeroMeanMAD,
                    expectedDeltaY: priorDy
                )
            } else {
                return self.findBestShift(
                    prev: currFeat,
                    curr: prevFeat,
                    prevInfo: currInfo,
                    currInfo: prevInfo,
                    columns: movingCols,
                    prevPyrInfo: currPyrInfo,
                    currPyrInfo: prevPyrInfo,
                    currPyrShiftedInfo: prevPyrShiftedInfo,
                    pyrColumns: movingPyrCols,
                    activeTop: bandTop,
                    activeBottom: bandBottom,
                    maxDy: bandMaxDy,
                    fineRowStep: ctx.fineRowStep,
                    frameHasSparseTexture: ctx.sparse,
                    zeroMeanMAD: ctx.zeroMeanMAD,
                    expectedDeltaY: priorDy
                )
            }
        }

        let fbTop = min(topStatic, Int(Double(H) * 0.20))
        let fbBottom = H - min(bottomStatic, Int(Double(H) * 0.25))
        let fbActiveH = max(0, fbBottom - fbTop)
        let fbMaxDy = fbActiveH - max(28, Int(Double(fbActiveH) * 0.10))
        var cachedFallbackCtx: (fineRowStep: Int, sparse: Bool, zeroMeanMAD: Float)?

        let searchWithFallback = { (isDown: Bool, priorDy: Int?) -> (match: (dy: Int, eval: MatchEvaluation), top: Int, bottom: Int)? in
            if let hit = runShiftSearch(isDown, activeTop, activeBottom, maxDy, primaryCtx, priorDy) {
                return (hit, activeTop, activeBottom)
            }
            guard canFallbackActiveBand, fbMaxDy >= 2 else { return nil }
            let fbCtx = cachedFallbackCtx ?? evaluateBandContext(fbTop, fbBottom)
            cachedFallbackCtx = fbCtx
            if let hit = runShiftSearch(isDown, fbTop, fbBottom, fbMaxDy, fbCtx, priorDy) {
                return (hit, fbTop, fbBottom)
            }
            return nil
        }

        let effectiveMinDelta = min(minCommitDeltaY, max(3, H / 80))

        let chosenDirection: ScrollDirection
        let bestDy: Int
        let usedActiveTop: Int
        let usedActiveBottom: Int

        switch direction {
        case .undecided:
            let downRes = searchWithFallback(true, expectedDeltaY)
            let upRes = searchWithFallback(false, expectedDeltaY)
            switch (downRes, upRes) {
            case (nil, nil):
                recordUnmatchedDiagnostic(topStatic: topStatic, bottomStatic: bottomStatic, activeH: activeH, maxDy: maxDy, zeroMeanMAD: primaryCtx.zeroMeanMAD, reasonCode: 2, candidate: lastSearchBestCandidate)
                return .unmatched
            case (let d?, nil):
                chosenDirection = .down
                bestDy = d.match.dy
                usedActiveTop = d.top
                usedActiveBottom = d.bottom
            case (nil, let u?):
                chosenDirection = .up
                bestDy = u.match.dy
                usedActiveTop = u.top
                usedActiveBottom = u.bottom
            case (let d?, let u?):
                if u.match.eval.trimmedMAD + 0.35 < d.match.eval.trimmedMAD {
                    chosenDirection = .up
                    bestDy = u.match.dy
                    usedActiveTop = u.top
                    usedActiveBottom = u.bottom
                } else {
                    chosenDirection = .down
                    bestDy = d.match.dy
                    usedActiveTop = d.top
                    usedActiveBottom = d.bottom
                }
            }
            if bestDy < effectiveMinDelta {
                return .unchanged
            }
            direction = chosenDirection

        case .down:
            // 输入层已明确处于反向回滚时，绝不执行正向匹配，避免误覆盖前沿锚点
            if inputMotionHint == .reversing {
                hasBacktrackedVisually = true
                return .scrolledUp
            }
            let requireStrictMatch = hasBacktrackedVisually || inputMotionHint == .returningToFrontier
            let forwardPrior = requireStrictMatch ? nil : expectedDeltaY
            guard let downRes = searchWithFallback(true, forwardPrior) else {
                let primaryBest = lastSearchBestCandidate
                if searchWithFallback(false, nil) != nil
                    || matchesHistoricalAnchor(curr: currFeat, movingPyrCols: movingPyrCols, activeTop: activeTop, activeBottom: activeBottom) {
                    hasBacktrackedVisually = true
                    return .scrolledUp
                }
                recordUnmatchedDiagnostic(topStatic: topStatic, bottomStatic: bottomStatic, activeH: activeH, maxDy: maxDy, zeroMeanMAD: primaryCtx.zeroMeanMAD, reasonCode: 3, candidate: primaryBest)
                return .unmatched
            }
            let downEval = downRes.match.eval
            if requireStrictMatch && !Self.isStrictFrontierMatch(downEval) {
                let primaryBest = lastSearchBestCandidate
                if searchWithFallback(false, nil) != nil
                    || matchesHistoricalAnchor(curr: currFeat, movingPyrCols: movingPyrCols, activeTop: activeTop, activeBottom: activeBottom) {
                    hasBacktrackedVisually = true
                    return .scrolledUp
                }
                recordUnmatchedDiagnostic(topStatic: topStatic, bottomStatic: bottomStatic, activeH: activeH, maxDy: maxDy, zeroMeanMAD: primaryCtx.zeroMeanMAD, reasonCode: 3, candidate: primaryBest)
                return .unmatched
            }
            // 非极高置信匹配必须与反方向竞争校验，防止反向滚动中因局部相似行误提交正向步长
            if !Self.isStrictFrontierMatch(downEval) || downEval.trimmedMAD > 1.2 || downEval.inlierRatio < 0.88 {
                if let upRes = searchWithFallback(false, nil),
                   Self.oppositeBeatsForward(forward: downEval, opposite: upRes.match.eval) {
                    hasBacktrackedVisually = true
                    return .scrolledUp
                }
            }
            if (requireStrictMatch || downEval.trimmedMAD > 0.8),
               matchesHistoricalAnchor(curr: currFeat, movingPyrCols: movingPyrCols, activeTop: activeTop, activeBottom: activeBottom) {
                hasBacktrackedVisually = true
                return .scrolledUp
            }
            if downRes.match.dy < effectiveMinDelta {
                return .unchanged
            }
            chosenDirection = .down
            bestDy = downRes.match.dy
            usedActiveTop = downRes.top
            usedActiveBottom = downRes.bottom

        case .up:
            if inputMotionHint == .reversing {
                hasBacktrackedVisually = true
                return .scrolledDown
            }
            let requireStrictMatch = hasBacktrackedVisually || inputMotionHint == .returningToFrontier
            let forwardPrior = requireStrictMatch ? nil : expectedDeltaY
            guard let upRes = searchWithFallback(false, forwardPrior) else {
                let primaryBest = lastSearchBestCandidate
                if searchWithFallback(true, nil) != nil
                    || matchesHistoricalAnchor(curr: currFeat, movingPyrCols: movingPyrCols, activeTop: activeTop, activeBottom: activeBottom) {
                    hasBacktrackedVisually = true
                    return .scrolledDown
                }
                recordUnmatchedDiagnostic(topStatic: topStatic, bottomStatic: bottomStatic, activeH: activeH, maxDy: maxDy, zeroMeanMAD: primaryCtx.zeroMeanMAD, reasonCode: 4, candidate: primaryBest)
                return .unmatched
            }
            let upEval = upRes.match.eval
            if requireStrictMatch && !Self.isStrictFrontierMatch(upEval) {
                let primaryBest = lastSearchBestCandidate
                if searchWithFallback(true, nil) != nil
                    || matchesHistoricalAnchor(curr: currFeat, movingPyrCols: movingPyrCols, activeTop: activeTop, activeBottom: activeBottom) {
                    hasBacktrackedVisually = true
                    return .scrolledDown
                }
                recordUnmatchedDiagnostic(topStatic: topStatic, bottomStatic: bottomStatic, activeH: activeH, maxDy: maxDy, zeroMeanMAD: primaryCtx.zeroMeanMAD, reasonCode: 4, candidate: primaryBest)
                return .unmatched
            }
            if !Self.isStrictFrontierMatch(upEval) || upEval.trimmedMAD > 1.2 || upEval.inlierRatio < 0.88 {
                if let downRes = searchWithFallback(true, nil),
                   Self.oppositeBeatsForward(forward: upEval, opposite: downRes.match.eval) {
                    hasBacktrackedVisually = true
                    return .scrolledDown
                }
            }
            if (requireStrictMatch || upEval.trimmedMAD > 0.8),
               matchesHistoricalAnchor(curr: currFeat, movingPyrCols: movingPyrCols, activeTop: activeTop, activeBottom: activeBottom) {
                hasBacktrackedVisually = true
                return .scrolledDown
            }
            if upRes.match.dy < effectiveMinDelta {
                return .unchanged
            }
            chosenDirection = .up
            bestDy = upRes.match.dy
            usedActiveTop = upRes.top
            usedActiveBottom = upRes.bottom
        }

        switch chosenDirection {
        case .down, .undecided:
            return commitDownwardStep(
                bestDy: bestDy,
                frameHeight: H,
                activeTop: usedActiveTop,
                activeBottom: usedActiveBottom,
                prevFrame: prevFrame,
                prevFeat: prevFeat,
                currFeat: currFeat,
                movingCols: movingCols,
                makeFrame: makeFrame
            )
        case .up:
            return commitUpwardStep(
                upDy: bestDy,
                frameHeight: H,
                activeTop: usedActiveTop,
                activeBottom: usedActiveBottom,
                prevFrame: prevFrame,
                prevFeat: prevFeat,
                currFeat: currFeat,
                movingCols: movingCols,
                makeFrame: makeFrame
            )
        }
    }

    private func commitDownwardStep(bestDy: Int,
                                    frameHeight H: Int,
                                    activeTop: Int,
                                    activeBottom: Int,
                                    prevFrame: ScrollFramePixels,
                                    prevFeat: FrameFeatures,
                                    currFeat: FrameFeatures,
                                    movingCols: [Int],
                                    makeFrame: () -> ScrollFramePixels?) -> ScrollStitchOutcome {
        let overlapHeight = H - bestDy
        let matchErr = computeExactRowErrors(
            dy: bestDy,
            prev: prevFeat,
            curr: currFeat,
            columns: movingCols,
            overlapHeight: overlapHeight
        )
        let seamBounds = Self.resolveOverlapBounds(
            matchErrors: matchErr,
            fallbackTop: activeTop,
            fallbackBottom: max(activeTop, activeBottom - bestDy),
            isCompatible: { min(H, $0.upperBound + bestDy) >= tailStartY }
        )

        let lowerBound = max(tailStartY, seamBounds.top + bestDy)
        let upperBound = min(H, max(tailStartY, seamBounds.bottom + bestDy))
        guard lowerBound <= upperBound else {
            return .unmatched
        }

        let overlapSpan = upperBound - lowerBound
        let idealSeam = seamBounds.top + bestDy + min(overlapSpan / 2, 48)
        let seamInPrev = min(upperBound, max(lowerBound, idealSeam))
        let nextTailStartY = seamInPrev - bestDy

        // 高度、原始字节与压缩条带内存上限保护
        let commitRows = seamInPrev - tailStartY
        let nextTotalHeight = committedHeight + commitRows + (H - nextTailStartY)
        let nextTotalRawBytes = Int64(nextTotalHeight) * Int64(frameWidth) * 4
        if nextTotalHeight > maxOutputHeight
            || nextTotalRawBytes > Int64(maxRawBytes)
            || storedStripBytes > maxCompressedBytes {
            return .reachedMaxHeight(totalHeight: totalHeight)
        }

        guard let newTailFrame = makeFrame() else {
            return .unmatched
        }

        let prevTotalHeight = totalHeight
        if commitRows > 0 {
            let stripRange = tailStartY..<seamInPrev
            let rawStrip = prevFrame.sliceRows(stripRange)
            let compressedStrip = Self.compressStrip(rawStrip, rowCount: commitRows)
            committedStrips.append(compressedStrip)
            committedHeight += commitRows
            storedStripBytes += compressedStrip.payload.count

            appendScaledPreviewStrip(from: prevFrame, rowRange: stripRange)
        }

        if prevTotalHeight - lastHistoricalAnchorHeight >= max(96, H / 4) {
            recordHistoricalAnchor(from: prevFeat, atHeight: prevTotalHeight)
        }

        tailFrame = newTailFrame
        tailFeatures = currFeat
        tailStartY = nextTailStartY
        firstUnmatchedSinceAppendDiag = nil
        hasBacktrackedVisually = false

        return .appended(deltaY: bestDy, totalHeight: totalHeight)
    }

    private func commitUpwardStep(upDy: Int,
                                  frameHeight H: Int,
                                  activeTop: Int,
                                  activeBottom: Int,
                                  prevFrame: ScrollFramePixels,
                                  prevFeat: FrameFeatures,
                                  currFeat: FrameFeatures,
                                  movingCols: [Int],
                                  makeFrame: () -> ScrollFramePixels?) -> ScrollStitchOutcome {
        let overlapHeight = H - upDy
        // 向上滚动：比较 Curr[y + upDy] 与 Anchor[y]，matchErr[y] 直接处于 Anchor 坐标系
        let matchErr = computeExactRowErrors(
            dy: upDy,
            prev: currFeat,
            curr: prevFeat,
            columns: movingCols,
            overlapHeight: overlapHeight
        )
        let seamBounds = Self.resolveOverlapBounds(
            matchErrors: matchErr,
            fallbackTop: activeTop,
            fallbackBottom: max(activeTop, activeBottom - upDy),
            isCompatible: { $0.lowerBound <= headEndY }
        )

        let lowerBound = max(0, min(headEndY, seamBounds.top))
        let upperBound = min(headEndY, seamBounds.bottom)
        guard lowerBound <= upperBound else {
            return .unmatched
        }

        let overlapSpan = upperBound - lowerBound
        let idealSeam = seamBounds.bottom - min(overlapSpan / 2, 48)
        let seamInPrev = max(lowerBound, min(upperBound, idealSeam))
        let nextHeadEndY = seamInPrev + upDy

        let commitRows = headEndY - seamInPrev
        let nextTotalHeight = committedHeight + commitRows + nextHeadEndY
        let nextTotalRawBytes = Int64(nextTotalHeight) * Int64(frameWidth) * 4
        if nextTotalHeight > maxOutputHeight
            || nextTotalRawBytes > Int64(maxRawBytes)
            || storedStripBytes > maxCompressedBytes {
            return .reachedMaxHeight(totalHeight: totalHeight)
        }

        guard let newHeadFrame = makeFrame() else {
            return .unmatched
        }

        let prevTotalHeight = totalHeight
        if commitRows > 0 {
            let stripRange = seamInPrev..<headEndY
            let rawStrip = prevFrame.sliceRows(stripRange)
            let compressedStrip = Self.compressStrip(rawStrip, rowCount: commitRows)
            committedStrips.append(compressedStrip)
            committedHeight += commitRows
            storedStripBytes += compressedStrip.payload.count

            appendScaledPreviewStrip(from: prevFrame, rowRange: stripRange)
        }

        if prevTotalHeight - lastHistoricalAnchorHeight >= max(96, H / 4) {
            recordHistoricalAnchor(from: prevFeat, atHeight: prevTotalHeight)
        }

        tailFrame = newHeadFrame
        tailFeatures = currFeat
        headEndY = nextHeadEndY
        firstUnmatchedSinceAppendDiag = nil
        hasBacktrackedVisually = false

        return .appended(deltaY: upDy, totalHeight: totalHeight)
    }

    private func findBestShift(prev: FrameFeatures,
                               curr: FrameFeatures,
                               prevInfo: [Bool],
                               currInfo: [Bool],
                               columns: [Int],
                               prevPyrInfo: [Bool],
                               currPyrInfo: [Bool],
                               currPyrShiftedInfo: [Bool],
                               pyrColumns: [Int],
                               activeTop: Int,
                               activeBottom: Int,
                               maxDy: Int,
                               fineRowStep: Int,
                               frameHasSparseTexture: Bool,
                               zeroMeanMAD: Float,
                               expectedDeltaY: Int? = nil) -> (dy: Int, eval: MatchEvaluation)? {
        lastSearchBestCandidate = nil
        var coarseCandidates: [(dy: Int, score: Float)] = []
        coarseCandidates.reserveCapacity(maxDy / 4 + 16)

        let microLimit = min(maxDy, 16)
        var dy = 2
        while dy <= microLimit {
            if let eval = evaluateFineShift(
                dy: dy,
                prev: prev,
                curr: curr,
                prevInfo: prevInfo,
                currInfo: currInfo,
                columns: columns,
                yRange: activeTop..<(activeBottom - dy),
                rowStep: 2,
                allowUniformFallback: frameHasSparseTexture
            ) {
                coarseCandidates.append((dy, eval.trimmedMAD))
            }
            dy += 2
        }

        let pyrScaleY = curr.pyrScaleY
        let pyrW = curr.pyrWidth
        if pyrScaleY > 1 && maxDy >= 8 {
            let pyrTop = (activeTop + pyrScaleY - 1) / pyrScaleY
            let pyrBottom = activeBottom / pyrScaleY
            let maxPyrDy = maxDy / pyrScaleY
            let pyrInformativeCount = (pyrTop..<pyrBottom).reduce(0) { count, pRow in
                count + ((prevPyrInfo[pRow] || currPyrInfo[pRow]) ? 1 : 0)
            }
            let pyrSparse = pyrInformativeCount < 4

            if pyrBottom - pyrTop > 2 && maxPyrDy >= 1 {
                for pDy in 1...maxPyrDy {
                    let mappedDy = pDy * pyrScaleY
                    guard mappedDy <= maxDy else { break }
                    if let score = evaluatePyramidShift(
                        pDy: pDy,
                        prevPyramid: prev.pyramidLuma,
                        currPyramid: curr.pyramidLuma,
                        prevPyrInfo: prevPyrInfo,
                        currPyrInfo: currPyrInfo,
                        pyrWidth: pyrW,
                        pyrColumns: pyrColumns,
                        yRange: pyrTop..<(pyrBottom - pDy),
                        allowUniformFallback: pyrSparse
                    ) {
                        coarseCandidates.append((mappedDy, score))
                    }
                }
            }

            let shiftedPyrBottom = min(curr.pyrShiftedHeight, max(0, (activeBottom - 2) / pyrScaleY))
            if curr.pyrShiftedHeight > 2 && shiftedPyrBottom > pyrTop + 1 {
                let maxShiftedPDy = (maxDy + 2) / pyrScaleY
                for pDy in 1...maxShiftedPDy {
                    let mappedDy = pDy * pyrScaleY - 2
                    guard mappedDy >= 2, mappedDy <= maxDy else { continue }
                    let upperCy = min(shiftedPyrBottom, pyrBottom - pDy)
                    guard pyrTop < upperCy else { continue }
                    if let score = evaluatePyramidShift(
                        pDy: pDy,
                        prevPyramid: prev.pyramidLuma,
                        currPyramid: curr.pyramidLumaShifted,
                        prevPyrInfo: prevPyrInfo,
                        currPyrInfo: currPyrShiftedInfo,
                        pyrWidth: pyrW,
                        pyrColumns: pyrColumns,
                        yRange: pyrTop..<upperCy,
                        allowUniformFallback: pyrSparse
                    ) {
                        coarseCandidates.append((mappedDy, score))
                    }
                }
            }
        } else {
            dy = 18
            while dy <= maxDy {
                if let eval = evaluateFineShift(
                    dy: dy,
                    prev: prev,
                    curr: curr,
                    prevInfo: prevInfo,
                    currInfo: currInfo,
                    columns: columns,
                    yRange: activeTop..<(activeBottom - dy),
                    rowStep: 2,
                    allowUniformFallback: frameHasSparseTexture
                ) {
                    coarseCandidates.append((dy, eval.trimmedMAD))
                }
                dy += 2
            }
        }

        coarseCandidates.sort { $0.score < $1.score }

        var centers: [Int] = []
        for candidate in coarseCandidates {
            if centers.allSatisfy({ abs($0 - candidate.dy) >= 8 }) {
                centers.append(candidate.dy)
                if centers.count == 5 { break }
            }
        }
        var priorCenter: Int?
        if let expected = expectedDeltaY,
           expected >= 2,
           expected <= maxDy,
           centers.allSatisfy({ abs($0 - expected) >= 8 }) {
            centers.append(expected)
            priorCenter = expected
        }
        guard !centers.isEmpty else { return nil }

        var refined: [(dy: Int, eval: MatchEvaluation)] = []
        var evaluatedDys = Set<Int>()
        for center in centers {
            let halfWindow = (center == priorCenter) ? min(14, max(6, center / 5)) : 5
            let low = max(2, center - halfWindow)
            let high = min(maxDy, center + halfWindow)
            var bestLocalDy = center
            var bestLocalEval: MatchEvaluation?
            for candidateDy in low...high {
                if !evaluatedDys.insert(candidateDy).inserted { continue }
                guard let eval = evaluateFineShift(
                    dy: candidateDy,
                    prev: prev,
                    curr: curr,
                    prevInfo: prevInfo,
                    currInfo: currInfo,
                    columns: columns,
                    yRange: activeTop..<(activeBottom - candidateDy),
                    rowStep: fineRowStep,
                    allowUniformFallback: frameHasSparseTexture
                ) else { continue }
                if let currentBest = bestLocalEval {
                    if eval.trimmedMAD < currentBest.trimmedMAD {
                        bestLocalDy = candidateDy
                        bestLocalEval = eval
                    }
                } else {
                    bestLocalDy = candidateDy
                    bestLocalEval = eval
                }
            }
            if let bestLocalEval {
                refined.append((bestLocalDy, bestLocalEval))
            }
        }

        guard !refined.isEmpty else { return nil }
        refined.sort { $0.eval.trimmedMAD < $1.eval.trimmedMAD }
        lastSearchBestCandidate = refined[0]

        let validRefined = refined.filter { Self.isEvaluationValid($0.eval, zeroMeanMAD: zeroMeanMAD) }
        guard !validRefined.isEmpty else { return nil }

        let sorted = validRefined.sorted { lhs, rhs in
            let lhsStd = Self.isStandardPass(lhs.eval)
            let rhsStd = Self.isStandardPass(rhs.eval)
            if lhsStd != rhsStd {
                return lhsStd
            }
            let lhsMAD = lhsStd ? lhs.eval.trimmedMAD : lhs.eval.bestRunMAD
            let rhsMAD = rhsStd ? rhs.eval.trimmedMAD : rhs.eval.bestRunMAD
            return lhsMAD < rhsMAD
        }
        var chosen = sorted[0]
        for other in sorted.dropFirst() where abs(other.dy - chosen.dy) >= 16 {
            if chosen.eval.trimmedMAD < 1.8 && other.eval.trimmedMAD < 1.8
                && abs(other.eval.trimmedMAD - chosen.eval.trimmedMAD) < 0.35
                && other.eval.inlierRatio >= 0.65 {
                if let expected = expectedDeltaY, expected >= 2 {
                    if abs(other.dy - expected) < abs(chosen.dy - expected) {
                        chosen = other
                    }
                } else if other.dy < chosen.dy {
                    chosen = other
                }
            }
        }
        return chosen
    }

    private static func isStandardPass(_ eval: MatchEvaluation) -> Bool {
        eval.trimmedMAD <= 8.5 && eval.inlierRatio >= 0.65
    }

    private static func isStrictFrontierMatch(_ eval: MatchEvaluation) -> Bool {
        eval.trimmedMAD <= 3.2 && eval.inlierRatio >= 0.80
    }

    private static func oppositeBeatsForward(forward: MatchEvaluation, opposite: MatchEvaluation) -> Bool {
        let fwdStd = isStandardPass(forward)
        let oppStd = isStandardPass(opposite)
        if oppStd != fwdStd {
            return oppStd
        }
        let fwdErr = fwdStd ? forward.trimmedMAD : forward.bestRunMAD
        let oppErr = oppStd ? opposite.trimmedMAD : opposite.bestRunMAD
        if oppErr + 0.15 < fwdErr {
            return true
        }
        if abs(oppErr - fwdErr) <= 0.45 && opposite.inlierRatio > forward.inlierRatio + 0.08 {
            return true
        }
        return false
    }

    private func recordHistoricalAnchor(from features: FrameFeatures, atHeight height: Int) {
        let anchor = HistoricalAnchor(
            recordedHeight: height,
            pyramidLuma: features.pyramidLuma,
            pyrInformative: features.pyrInformative,
            pyrWidth: features.pyrWidth,
            pyrHeight: features.pyrHeight,
            pyrScaleY: features.pyrScaleY
        )
        historicalAnchors.append(anchor)
        if historicalAnchors.count > maxHistoricalAnchors {
            historicalAnchors.removeFirst(historicalAnchors.count - maxHistoricalAnchors)
        }
        lastHistoricalAnchorHeight = height
    }

    /// 检查当前帧是否落入已提交的历史区域，防止深度回滚或拖滚动条返回旧位置后重复拼接同一区域。
    private func matchesHistoricalAnchor(curr: FrameFeatures,
                                         movingPyrCols: [Int],
                                         activeTop: Int,
                                         activeBottom: Int) -> Bool {
        guard !historicalAnchors.isEmpty, !movingPyrCols.isEmpty else { return false }
        let currentTotal = totalHeight
        let minSeparation = max(120, (curr.height * 3) / 10)
        let pyrScaleY = curr.pyrScaleY
        let pyrW = curr.pyrWidth
        let pyrTop = min(curr.pyrHeight, max(0, (activeTop + pyrScaleY - 1) / pyrScaleY))
        let pyrBottom = min(curr.pyrHeight, max(pyrTop, activeBottom / pyrScaleY))
        let bandRows = pyrBottom - pyrTop
        guard bandRows >= 6 else { return false }
        let minInformativeRows = max(8, bandRows / 5)
        let maxShift = max(2, bandRows / 5)
        let invCols = 1.0 / Float(movingPyrCols.count)

        let evaluateShift = { (anchor: HistoricalAnchor,
                               currPyr: [Float],
                               currInfo: [Bool],
                               currPyrHeight: Int,
                               pDy: Int) -> (meanMAD: Float, inlierRatio: Float)? in
            let yStart = max(pyrTop, -pDy)
            let yEnd = min(pyrBottom, currPyrHeight - pDy)
            guard yEnd - yStart >= minInformativeRows else { return nil }

            var infoCount = 0
            var inliers = 0
            var sumMAD: Float = 0

            anchor.pyramidLuma.withUnsafeBufferPointer { ancPtr in
                currPyr.withUnsafeBufferPointer { curPtr in
                    guard let aBase = ancPtr.baseAddress, let cBase = curPtr.baseAddress else { return }
                    for py in yStart..<yEnd {
                        let cPy = py + pDy
                        guard anchor.pyrInformative[py] || currInfo[cPy] else { continue }
                        let aOff = py * pyrW
                        let cOff = cPy * pyrW
                        var rowSum: Float = 0
                        for col in movingPyrCols {
                            rowSum += abs(aBase[aOff + col] - cBase[cOff + col])
                        }
                        let rowMAD = rowSum * invCols
                        infoCount += 1
                        sumMAD += rowMAD
                        if rowMAD < 6.5 {
                            inliers += 1
                        }
                    }
                }
            }

            guard infoCount >= minInformativeRows else { return nil }
            return (sumMAD / Float(infoCount), Float(inliers) / Float(infoCount))
        }

        let isHit: ((meanMAD: Float, inlierRatio: Float)) -> Bool = { res in
            res.meanMAD < 4.5 && res.inlierRatio >= 0.78
        }

        let matchesPhase = { (anchor: HistoricalAnchor, currPyr: [Float], currInfo: [Bool], currPyrH: Int) -> Bool in
            guard currPyrH >= minInformativeRows else { return false }
            var bestCoarseDy = 0
            var bestCoarseMAD: Float = 255
            var pDy = -maxShift
            while pDy <= maxShift {
                if let res = evaluateShift(anchor, currPyr, currInfo, currPyrH, pDy) {
                    if isHit(res) {
                        return true
                    }
                    if res.meanMAD < bestCoarseMAD {
                        bestCoarseMAD = res.meanMAD
                        bestCoarseDy = pDy
                    }
                }
                pDy += 2
            }

            if bestCoarseMAD < 12.0 {
                for fineDy in [bestCoarseDy - 1, bestCoarseDy + 1] where abs(fineDy) <= maxShift {
                    if let res = evaluateShift(anchor, currPyr, currInfo, currPyrH, fineDy), isHit(res) {
                        return true
                    }
                }
            }
            return false
        }

        for anchor in historicalAnchors.reversed() {
            guard currentTotal - anchor.recordedHeight >= minSeparation,
                  anchor.pyrWidth == pyrW,
                  anchor.pyrHeight == curr.pyrHeight,
                  anchor.pyrScaleY == pyrScaleY else {
                continue
            }

            if matchesPhase(anchor, curr.pyramidLuma, curr.pyrInformative, curr.pyrHeight) {
                return true
            }
            if curr.pyrShiftedHeight > 0,
               matchesPhase(anchor, curr.pyramidLumaShifted, curr.pyrShiftedInformative, curr.pyrShiftedHeight) {
                return true
            }
        }
        return false
    }

    private static func isEvaluationValid(_ eval: MatchEvaluation, zeroMeanMAD: Float) -> Bool {
        let standardPass = isStandardPass(eval)
        let occludedPass = eval.bestRunCount >= 24
            && eval.bestRunSpan >= 60
            && eval.bestRunTexturedCount >= 16
            && eval.bestRunMeanRange >= 3.0
            && eval.bestRunMAD <= 3.0
            && eval.inlierRatio >= 0.32
        guard standardPass || occludedPass else { return false }
        let effectiveMAD = standardPass ? eval.trimmedMAD : eval.bestRunMAD
        return effectiveMAD < zeroMeanMAD * 0.68
            || (zeroMeanMAD - effectiveMAD) >= 2.0
            || (effectiveMAD <= 3.5 && effectiveMAD < zeroMeanMAD * 0.80 && (zeroMeanMAD - effectiveMAD) >= 0.8)
    }

    private func recordUnmatchedDiagnostic(topStatic: Int,
                                           bottomStatic: Int,
                                           activeH: Int,
                                           maxDy: Int,
                                           zeroMeanMAD: Float,
                                           reasonCode: Int,
                                           candidate: (dy: Int, eval: MatchEvaluation)?) {
        var diag = UnmatchedDiagnostic(
            topStatic: topStatic,
            bottomStatic: bottomStatic,
            activeH: activeH,
            maxDy: maxDy,
            zeroMeanMAD: zeroMeanMAD,
            reasonCode: reasonCode
        )
        if let best = candidate {
            diag.bestDy = best.dy
            diag.bestTrimmedMAD = best.eval.trimmedMAD
            diag.bestRunMAD = best.eval.bestRunMAD
            diag.bestRunCount = best.eval.bestRunCount
            diag.bestInlierRatio = best.eval.inlierRatio
            diag.bestInlierCount = best.eval.inlierCount
        }
        lastUnmatchedDiag = diag
        if firstUnmatchedSinceAppendDiag == nil {
            firstUnmatchedSinceAppendDiag = diag
        }
    }

    /// 合成最终完整高清长截图（无论采集时向上或向下滚动，成图始终从上到下自然排列）。
    public func makeFinalImage() -> CGImage? {
        guard let tailFrame, frameWidth > 0 else { return nil }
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

            switch direction {
            case .undecided, .down:
                for strip in committedStrips {
                    guard writeOffset + strip.rawByteCount <= expectedTotalBytes,
                          decodeStrip(strip, dstBase.advanced(by: writeOffset)) else { return false }
                    writeOffset += strip.rawByteCount
                }

                let tailRowCount = max(0, tailFrame.height - tailStartY)
                if tailRowCount > 0 {
                    let tailBytes = tailRowCount * rowBytes
                    guard writeOffset + tailBytes <= expectedTotalBytes else { return false }
                    let startByte = tailStartY * tailFrame.bytesPerRow
                    tailFrame.data.withUnsafeBytes { tailRaw in
                        guard let tailBase = tailRaw.bindMemory(to: UInt8.self).baseAddress else { return }
                        memcpy(dstBase.advanced(by: writeOffset), tailBase.advanced(by: startByte), tailBytes)
                    }
                    writeOffset += tailBytes
                }

            case .up:
                // 向上滚动时先写入最顶端的最新帧 [0 ..< headEndY]，再按从上到下顺序逆序解压历史底端条带
                if headEndY > 0 {
                    let headBytes = headEndY * rowBytes
                    guard writeOffset + headBytes <= expectedTotalBytes else { return false }
                    tailFrame.data.withUnsafeBytes { headRaw in
                        guard let headBase = headRaw.bindMemory(to: UInt8.self).baseAddress else { return }
                        memcpy(dstBase.advanced(by: writeOffset), headBase, headBytes)
                    }
                    writeOffset += headBytes
                }

                for strip in committedStrips.reversed() {
                    guard writeOffset + strip.rawByteCount <= expectedTotalBytes,
                          decodeStrip(strip, dstBase.advanced(by: writeOffset)) else { return false }
                    writeOffset += strip.rawByteCount
                }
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

    /// 生成供侧边栏实时展示的等比例紧凑预览图（向下取底端、向上取顶端最多 `maxHeightPixels` 行，毫秒级出图）。
    public func makePreviewImage(maxHeightPixels: Int = 1600) -> CGImage? {
        guard let tailFrame, previewWidth > 0, maxHeightPixels > 0 else { return nil }
        let rowBytes = previewWidth * 4

        switch direction {
        case .undecided, .down:
            let tailRange = tailStartY..<tailFrame.height
            let tailScaledRows = tailRange.isEmpty ? 0 : max(1, Int(round(Double(tailRange.count) * previewScale)))
            let total = previewCommittedHeight + tailScaledRows
            guard total > 0 else { return nil }

            let targetHeight = min(total, maxHeightPixels)
            let skipRows = max(0, total - targetHeight)
            var previewData = Data(capacity: targetHeight * rowBytes)

            var cursor = 0
            for strip in previewStrips {
                let stripEnd = cursor + strip.height
                if stripEnd > skipRows {
                    let localStart = max(0, skipRows - cursor)
                    let byteStart = localStart * rowBytes
                    if byteStart < strip.data.count {
                        previewData.append(strip.data[byteStart..<strip.data.count])
                    }
                }
                cursor = stripEnd
            }

            let tailTakeRows = max(0, targetHeight - previewData.count / rowBytes)
            if tailTakeRows > 0, !tailRange.isEmpty, tailScaledRows > 0 {
                if tailTakeRows >= tailScaledRows {
                    previewData.append(
                        tailFrame.downsampledRows(tailRange, targetWidth: previewWidth, targetHeight: tailTakeRows)
                    )
                } else {
                    let skippedTail = tailScaledRows - tailTakeRows
                    let srcStart = tailRange.lowerBound + min(tailRange.count - 1, (skippedTail * tailRange.count) / tailScaledRows)
                    previewData.append(
                        tailFrame.downsampledRows(srcStart..<tailRange.upperBound, targetWidth: previewWidth, targetHeight: tailTakeRows)
                    )
                }
            }

            guard previewData.count == targetHeight * rowBytes else { return nil }
            return Self.makeBGRAImage(
                data: previewData,
                width: previewWidth,
                height: targetHeight,
                colorSpace: colorSpace
            )

        case .up:
            let headRange = 0..<headEndY
            let headScaledRows = headRange.isEmpty ? 0 : max(1, Int(round(Double(headRange.count) * previewScale)))
            let total = headScaledRows + previewCommittedHeight
            guard total > 0 else { return nil }

            let targetHeight = min(total, maxHeightPixels)
            var previewData = Data(capacity: targetHeight * rowBytes)

            let takeHead = min(headScaledRows, targetHeight)
            if takeHead > 0, !headRange.isEmpty, headScaledRows > 0 {
                if takeHead >= headScaledRows {
                    previewData.append(
                        tailFrame.downsampledRows(headRange, targetWidth: previewWidth, targetHeight: takeHead)
                    )
                } else {
                    let srcEnd = max(1, min(headRange.count, (takeHead * headRange.count) / headScaledRows))
                    previewData.append(
                        tailFrame.downsampledRows(0..<srcEnd, targetWidth: previewWidth, targetHeight: takeHead)
                    )
                }
            }

            var remaining = targetHeight - takeHead
            if remaining > 0 {
                for strip in previewStrips.reversed() {
                    let take = min(strip.height, remaining)
                    let byteCount = take * rowBytes
                    if byteCount > 0 && byteCount <= strip.data.count {
                        previewData.append(strip.data[0..<byteCount])
                    }
                    remaining -= take
                    if remaining == 0 { break }
                }
            }

            guard previewData.count == targetHeight * rowBytes else { return nil }
            return Self.makeBGRAImage(
                data: previewData,
                width: previewWidth,
                height: targetHeight,
                colorSpace: colorSpace
            )
        }
    }

    private func appendScaledPreviewStrip(from frame: ScrollFramePixels, rowRange: Range<Int>) {
        guard previewWidth > 0, !rowRange.isEmpty else { return }
        let exactRows = Double(rowRange.count) * previewScale + previewRowAccumulator
        let targetRows = Int(floor(exactRows))
        previewRowAccumulator = exactRows - Double(targetRows)
        guard targetRows > 0 else { return }
        let data = frame.downsampledRows(rowRange, targetWidth: previewWidth, targetHeight: targetRows)
        appendPreviewStrip(height: targetRows, data: data)
    }

    private func appendPreviewStrip(height: Int, data: Data) {
        guard height > 0, !data.isEmpty else { return }
        previewStrips.append((height: height, data: data))
        previewCommittedHeight += height

        // 仅保留末尾足够覆盖实时预览窗口的条带，控制峰值内存
        let maxRetainedPreviewRows = 3200
        while previewCommittedHeight > maxRetainedPreviewRows, previewStrips.count > 1 {
            let removed = previewStrips.removeFirst()
            previewCommittedHeight -= removed.height
        }
    }

    private func ensureScratchCapacity(sampleWidth: Int, height: Int) {
        if diffScratch.count < sampleWidth {
            diffScratch = [Float](repeating: 0, count: sampleWidth)
            absScratch = [Float](repeating: 0, count: sampleWidth)
        }
        if selectedRowsScratch.capacity < height {
            selectedRowsScratch.reserveCapacity(height)
            rowErrorsScratch.reserveCapacity(height)
        }
    }

    // MARK: - LZ4 条带压缩与图像构造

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

    // MARK: - 零拷贝双分辨率抗混叠特征提取与列级动静分离

    private static func extractFeatures(baseAddress: UnsafeRawPointer,
                                        width w: Int,
                                        height h: Int,
                                        bytesPerRow: Int) -> FrameFeatures? {
        guard w >= 16, h >= 16, bytesPerRow >= w * 4 else { return nil }

        // 仅略微裁去窗口最外缘与极窄滚动条，宽侧边栏由动态列掩码自动剔除
        let rawLeft = min(w / 20, max(0, Int(Double(w) * 0.02)))
        let rawRight = min(w / 10, max(20, Int(Double(w) * 0.03)))
        let leftMargin: Int
        let rightMargin: Int
        if w - rawLeft - rawRight < (w * 3) / 4 {
            let budget = w / 4
            leftMargin = budget / 3
            rightMargin = budget - leftMargin
        } else {
            leftMargin = rawLeft
            rightMargin = rawRight
        }

        let activeW = max(1, w - leftMargin - rightMargin)
        let sampleW = min(activeW, 64)
        var binTapOffsets: [[Int]] = []
        binTapOffsets.reserveCapacity(sampleW)
        for s in 0..<sampleW {
            let binStart = leftMargin + (s * activeW) / sampleW
            let binEnd = max(binStart + 1, leftMargin + ((s + 1) * activeW) / sampleW)
            let binLen = binEnd - binStart
            let taps = min(4, binLen)
            var offsets: [Int] = []
            offsets.reserveCapacity(taps)
            for t in 0..<taps {
                let x = binStart + (t * binLen) / taps
                offsets.append(x * 4)
            }
            binTapOffsets.append(offsets)
        }

        var luma = [Float](repeating: 0, count: h * sampleW)
        var rowMean = [Float](repeating: 0, count: h)
        var rowGrad = [Float](repeating: 0, count: h)

        let base = baseAddress.assumingMemoryBound(to: UInt8.self)
        let invSampleW = 1.0 / Float(sampleW)
        let invGradCount = sampleW > 1 ? 1.0 / Float(sampleW - 1) : 0

        for y in 0..<h {
            let rowPtr = base.advanced(by: y * bytesPerRow)
            let lumaRowOffset = y * sampleW
            var sum: Float = 0
            var gradSum: Float = 0
            var prevL: Float = 0

            for s in 0..<sampleW {
                let offsets = binTapOffsets[s]
                var tapSum: Float = 0
                for off in offsets {
                    let b = Float(rowPtr[off])
                    let g = Float(rowPtr[off + 1])
                    let r = Float(rowPtr[off + 2])
                    tapSum += 0.114 * b + 0.587 * g + 0.299 * r
                }
                let l = tapSum / Float(offsets.count)
                luma[lumaRowOffset + s] = l
                sum += l
                if s > 0 {
                    gradSum += abs(l - prevL)
                }
                prevL = l
            }

            rowMean[y] = sum * invSampleW
            rowGrad[y] = gradSum * invGradCount
        }

        let sortedMeans = rowMean.sorted()
        let medianLuma = sortedMeans[h / 2]

        var isInformative = [Bool](repeating: false, count: h)
        for y in 0..<h {
            let diffPrev = y > 0 ? abs(rowMean[y] - rowMean[y - 1]) : 0
            let diffNext = (y + 1 < h) ? abs(rowMean[y] - rowMean[y + 1]) : 0
            if rowGrad[y] > 1.0
                || diffPrev > 1.0
                || diffNext > 1.0
                || abs(rowMean[y] - medianLuma) > 15.0 {
                isInformative[y] = true
            }
        }

        // 真 4x 垂直 + 2x 水平抗混叠盒式金字塔（含相位 0 与相位 2px 两套，确保任意非 4 倍数位移误差 <= 1px）
        let pyrScaleY = h >= 120 ? 4 : 1
        let pyrH = max(1, h / pyrScaleY)
        let pyrShiftedH = pyrScaleY > 1 ? max(0, (h - 2) / pyrScaleY) : 0
        let pyrW = min(sampleW, 32)
        let colRanges = (0..<pyrW).map { c -> Range<Int> in
            let start = (c * sampleW) / pyrW
            let end = max(start + 1, ((c + 1) * sampleW) / pyrW)
            return start..<end
        }
        let pyramidLuma = buildBoxPyramid(
            luma: luma,
            sampleWidth: sampleW,
            pyrWidth: pyrW,
            pyrHeight: pyrH,
            pyrScaleY: pyrScaleY,
            yOffset: 0,
            colRanges: colRanges
        )
        let pyramidLumaShifted = pyrShiftedH > 0
            ? buildBoxPyramid(
                luma: luma,
                sampleWidth: sampleW,
                pyrWidth: pyrW,
                pyrHeight: pyrShiftedH,
                pyrScaleY: pyrScaleY,
                yOffset: 2,
                colRanges: colRanges
            )
            : []

        let pyrInformative = buildPyramidInformativeness(from: isInformative, pyrHeight: pyrH, pyrScaleY: pyrScaleY, yOffset: 0)
        let pyrShiftedInformative = pyrShiftedH > 0
            ? buildPyramidInformativeness(from: isInformative, pyrHeight: pyrShiftedH, pyrScaleY: pyrScaleY, yOffset: 2)
            : []

        return FrameFeatures(
            height: h,
            sampleWidth: sampleW,
            pyrWidth: pyrW,
            pyrHeight: pyrH,
            pyrShiftedHeight: pyrShiftedH,
            pyrScaleY: pyrScaleY,
            luma: luma,
            pyramidLuma: pyramidLuma,
            pyramidLumaShifted: pyramidLumaShifted,
            rowMean: rowMean,
            rowGrad: rowGrad,
            isInformative: isInformative,
            pyrInformative: pyrInformative,
            pyrShiftedInformative: pyrShiftedInformative
        )
    }

    private static func buildBoxPyramid(luma: [Float],
                                        sampleWidth: Int,
                                        pyrWidth: Int,
                                        pyrHeight: Int,
                                        pyrScaleY: Int,
                                        yOffset: Int,
                                        colRanges: [Range<Int>]) -> [Float] {
        var pyramid = [Float](repeating: 0, count: pyrHeight * pyrWidth)
        for py in 0..<pyrHeight {
            let yStart = yOffset + py * pyrScaleY
            let yEnd = yStart + pyrScaleY
            let pyrRowOffset = py * pyrWidth
            for pc in 0..<pyrWidth {
                let cols = colRanges[pc]
                var blockSum: Float = 0
                for y in yStart..<yEnd {
                    let rowOff = y * sampleWidth
                    for s in cols {
                        blockSum += luma[rowOff + s]
                    }
                }
                pyramid[pyrRowOffset + pc] = blockSum / Float(pyrScaleY * cols.count)
            }
        }
        return pyramid
    }

    private static func buildPyramidInformativeness(from rowInfo: [Bool],
                                                    pyrHeight: Int,
                                                    pyrScaleY: Int,
                                                    yOffset: Int) -> [Bool] {
        var result = [Bool](repeating: false, count: pyrHeight)
        for py in 0..<pyrHeight {
            let yStart = yOffset + py * pyrScaleY
            let yEnd = min(rowInfo.count, yStart + pyrScaleY)
            for y in yStart..<yEnd where rowInfo[y] {
                result[py] = true
                break
            }
        }
        return result
    }

    private static func mapToPyramidColumns(_ columns: [Int], sampleWidth: Int, pyrWidth: Int) -> [Int] {
        guard columns.count < sampleWidth else { return Array(0..<pyrWidth) }
        var seen = [Bool](repeating: false, count: pyrWidth)
        var mapped: [Int] = []
        mapped.reserveCapacity(pyrWidth)
        for col in columns {
            let pc = min(pyrWidth - 1, (col * pyrWidth) / sampleWidth)
            if !seen[pc] {
                seen[pc] = true
                mapped.append(pc)
            }
        }
        return mapped.isEmpty ? Array(0..<pyrWidth) : mapped
    }

    private static func detectMovingColumns(prev: FrameFeatures, curr: FrameFeatures) -> [Int] {
        let h = curr.height
        let sw = curr.sampleWidth
        let step = h > 600 ? 2 : 1
        let sampledRows = (h + step - 1) / step
        let minChangedRows = max(4, sampledRows / 60)

        var colChanged = [Int](repeating: 0, count: sw)
        var colSumDiff = [Float](repeating: 0, count: sw)

        prev.luma.withUnsafeBufferPointer { prevPtr in
            curr.luma.withUnsafeBufferPointer { currPtr in
                guard let pBase = prevPtr.baseAddress, let cBase = currPtr.baseAddress else { return }
                var y = 0
                while y < h {
                    let off = y * sw
                    for s in 0..<sw {
                        let d = abs(pBase[off + s] - cBase[off + s])
                        colSumDiff[s] += d
                        if d > 5.0 {
                            colChanged[s] += 1
                        }
                    }
                    y += step
                }
            }
        }

        var moving: [Int] = []
        moving.reserveCapacity(sw)
        let invSampled = 1.0 / Float(max(1, sampledRows))
        for s in 0..<sw {
            if colChanged[s] >= minChangedRows || (colSumDiff[s] * invSampled) >= 1.5 {
                moving.append(s)
            }
        }
        return moving
    }

    private static func computeColumnMaskedInformativeness(features: FrameFeatures, columns: [Int]) -> [Bool] {
        let h = features.height
        let sw = features.sampleWidth
        let colCount = columns.count
        guard colCount > 0 else { return features.isInformative }

        var means = [Float](repeating: 0, count: h)
        var grads = [Float](repeating: 0, count: h)
        let invCols = 1.0 / Float(colCount)
        let invGrads = colCount > 1 ? 1.0 / Float(colCount - 1) : 0

        features.luma.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            for y in 0..<h {
                let rowOff = y * sw
                var sum: Float = 0
                var gradSum: Float = 0
                var prevVal: Float = 0
                for (idx, col) in columns.enumerated() {
                    let v = base[rowOff + col]
                    sum += v
                    if idx > 0 {
                        gradSum += abs(v - prevVal)
                    }
                    prevVal = v
                }
                means[y] = sum * invCols
                grads[y] = gradSum * invGrads
            }
        }

        let sortedMeans = means.sorted()
        let medianLuma = sortedMeans[h / 2]
        var info = [Bool](repeating: false, count: h)
        for y in 0..<h {
            let diffPrev = y > 0 ? abs(means[y] - means[y - 1]) : 0
            let diffNext = (y + 1 < h) ? abs(means[y] - means[y + 1]) : 0
            if grads[y] > 1.0 || diffPrev > 1.0 || diffNext > 1.0 || abs(means[y] - medianLuma) > 15.0 {
                info[y] = true
            }
        }
        return info
    }

    // MARK: - 向量误差计算与两阶段位移搜索

    private func rowMeanAbsoluteDifference(prevBase: UnsafePointer<Float>,
                                           currBase: UnsafePointer<Float>,
                                           prevOffset: Int,
                                           currOffset: Int,
                                           sampleWidth: Int,
                                           columns: [Int]?) -> Float {
        if let columns, columns.count < sampleWidth {
            var sum: Float = 0
            for col in columns {
                sum += abs(prevBase[prevOffset + col] - currBase[currOffset + col])
            }
            return sum / Float(columns.count)
        }

        let len = vDSP_Length(sampleWidth)
        vDSP_vsub(currBase.advanced(by: currOffset), 1, prevBase.advanced(by: prevOffset), 1, &diffScratch, 1, len)
        vDSP_vabs(diffScratch, 1, &absScratch, 1, len)
        var mean: Float = 0
        vDSP_meanv(absScratch, 1, &mean, len)
        return mean
    }

    private func computeRowDifferences(prev: FrameFeatures,
                                       curr: FrameFeatures,
                                       columns: [Int]?) -> [Float] {
        let h = curr.height
        let sw = curr.sampleWidth
        var diff = [Float](repeating: 0, count: h)

        prev.luma.withUnsafeBufferPointer { prevPtr in
            curr.luma.withUnsafeBufferPointer { currPtr in
                guard let pBase = prevPtr.baseAddress, let cBase = currPtr.baseAddress else { return }
                for y in 0..<h {
                    let off = y * sw
                    diff[y] = rowMeanAbsoluteDifference(
                        prevBase: pBase,
                        currBase: cBase,
                        prevOffset: off,
                        currOffset: off,
                        sampleWidth: sw,
                        columns: columns
                    )
                }
            }
        }
        return diff
    }

    /// 阶段 1B 抗混叠金字塔粗搜：在 4x 降采样抗混叠金字塔上逐格搜索，无排序 Clipped-L1，零堆分配。
    private func evaluatePyramidShift(pDy: Int,
                                      prevPyramid: [Float],
                                      currPyramid: [Float],
                                      prevPyrInfo: [Bool],
                                      currPyrInfo: [Bool],
                                      pyrWidth pw: Int,
                                      pyrColumns: [Int],
                                      yRange: Range<Int>,
                                      allowUniformFallback: Bool) -> Float? {
        guard yRange.lowerBound < yRange.upperBound else { return nil }
        let colCount = pyrColumns.count
        guard colCount > 0 else { return nil }
        let invCols = 1.0 / Float(colCount)

        selectedRowsScratch.removeAll(keepingCapacity: true)
        for py in yRange where prevPyrInfo[py + pDy] || currPyrInfo[py] {
            selectedRowsScratch.append(py)
        }

        if selectedRowsScratch.count < 3 {
            guard allowUniformFallback else { return nil }
            selectedRowsScratch.removeAll(keepingCapacity: true)
            for py in yRange {
                selectedRowsScratch.append(py)
            }
        }
        guard !selectedRowsScratch.isEmpty else { return nil }

        var clippedSum: Float = 0
        prevPyramid.withUnsafeBufferPointer { prevPtr in
            currPyramid.withUnsafeBufferPointer { currPtr in
                guard let pBase = prevPtr.baseAddress, let cBase = currPtr.baseAddress else { return }
                if colCount == pw {
                    for py in selectedRowsScratch {
                        let pOff = (py + pDy) * pw
                        let cOff = py * pw
                        var sum: Float = 0
                        for c in 0..<pw {
                            sum += abs(pBase[pOff + c] - cBase[cOff + c])
                        }
                        clippedSum += min(sum * invCols, 25.0)
                    }
                } else {
                    for py in selectedRowsScratch {
                        let pOff = (py + pDy) * pw
                        let cOff = py * pw
                        var sum: Float = 0
                        for c in pyrColumns {
                            sum += abs(pBase[pOff + c] - cBase[cOff + c])
                        }
                        clippedSum += min(sum * invCols, 25.0)
                    }
                }
            }
        }
        return clippedSum / Float(selectedRowsScratch.count)
    }

    private func collectInformativeRows(dy: Int,
                                        prevInfo: [Bool],
                                        currInfo: [Bool],
                                        yRange: Range<Int>,
                                        rowStep: Int,
                                        allowUniformFallback: Bool) -> Bool {
        selectedRowsScratch.removeAll(keepingCapacity: true)
        let step = max(1, rowStep)
        var y = yRange.lowerBound
        while y < yRange.upperBound {
            if prevInfo[y + dy] || currInfo[y] {
                selectedRowsScratch.append(y)
            }
            y += step
        }

        if selectedRowsScratch.count < 8 && step > 1 {
            selectedRowsScratch.removeAll(keepingCapacity: true)
            for row in yRange where prevInfo[row + dy] || currInfo[row] {
                selectedRowsScratch.append(row)
            }
        }

        if selectedRowsScratch.count < 6 {
            guard allowUniformFallback else { return false }
            selectedRowsScratch.removeAll(keepingCapacity: true)
            y = yRange.lowerBound
            while y < yRange.upperBound {
                selectedRowsScratch.append(y)
                y += step
            }
        }
        return !selectedRowsScratch.isEmpty
    }

    private func evaluateZeroShiftMeanMAD(prev: FrameFeatures,
                                          curr: FrameFeatures,
                                          prevInfo: [Bool],
                                          currInfo: [Bool],
                                          columns: [Int],
                                          yRange: Range<Int>,
                                          rowStep: Int,
                                          allowUniformFallback: Bool) -> Float? {
        guard yRange.lowerBound < yRange.upperBound,
              collectInformativeRows(
                  dy: 0,
                  prevInfo: prevInfo,
                  currInfo: currInfo,
                  yRange: yRange,
                  rowStep: rowStep,
                  allowUniformFallback: allowUniformFallback
              ) else {
            return nil
        }

        let sw = curr.sampleWidth
        var sum: Float = 0
        prev.luma.withUnsafeBufferPointer { prevPtr in
            curr.luma.withUnsafeBufferPointer { currPtr in
                guard let pBase = prevPtr.baseAddress, let cBase = currPtr.baseAddress else { return }
                for rowY in selectedRowsScratch {
                    let off = rowY * sw
                    sum += rowMeanAbsoluteDifference(
                        prevBase: pBase,
                        currBase: cBase,
                        prevOffset: off,
                        currOffset: off,
                        sampleWidth: sw,
                        columns: columns
                    )
                }
            }
        }
        return sum / Float(selectedRowsScratch.count)
    }

    /// 阶段二精细评估：仅在动态列上计算 80% Trimmed MAD + 内点比例校验。
    private func evaluateFineShift(dy: Int,
                                   prev: FrameFeatures,
                                   curr: FrameFeatures,
                                   prevInfo: [Bool],
                                   currInfo: [Bool],
                                   columns: [Int],
                                   yRange: Range<Int>,
                                   rowStep: Int,
                                   allowUniformFallback: Bool = false) -> MatchEvaluation? {
        guard yRange.lowerBound < yRange.upperBound,
              collectInformativeRows(
                  dy: dy,
                  prevInfo: prevInfo,
                  currInfo: currInfo,
                  yRange: yRange,
                  rowStep: rowStep,
                  allowUniformFallback: allowUniformFallback
              ) else {
            return nil
        }

        let sw = curr.sampleWidth
        rowErrorsScratch.removeAll(keepingCapacity: true)
        rowErrorsScratch.reserveCapacity(selectedRowsScratch.count)
        var inliers = 0
        var curRunCount = 0
        var curRunStartY = 0
        var curRunEndY = 0
        var curRunMinMean: Float = 0
        var curRunMaxMean: Float = 0
        var curRunSumMAD: Float = 0
        var curRunTextured = 0
        var bestRunCount = 0
        var bestRunSpan = 0
        var bestRunTexturedCount = 0
        var bestRunMeanRange: Float = 0
        var bestRunMAD: Float = 255

        prev.luma.withUnsafeBufferPointer { prevPtr in
            curr.luma.withUnsafeBufferPointer { currPtr in
                guard let pBase = prevPtr.baseAddress, let cBase = currPtr.baseAddress else { return }
                for rowY in selectedRowsScratch {
                    let mad = rowMeanAbsoluteDifference(
                        prevBase: pBase,
                        currBase: cBase,
                        prevOffset: (rowY + dy) * sw,
                        currOffset: rowY * sw,
                        sampleWidth: sw,
                        columns: columns
                    )
                    rowErrorsScratch.append(mad)
                    if mad < 8.0 {
                        inliers += 1
                    }
                    if mad < 6.0 {
                        let rowM = prev.rowMean[rowY + dy]
                        if curRunCount == 0 {
                            curRunStartY = rowY
                            curRunMinMean = rowM
                            curRunMaxMean = rowM
                            curRunSumMAD = 0
                            curRunTextured = 0
                        } else {
                            if rowM < curRunMinMean { curRunMinMean = rowM }
                            if rowM > curRunMaxMean { curRunMaxMean = rowM }
                        }
                        curRunCount += 1
                        curRunEndY = rowY
                        curRunSumMAD += mad
                        if prev.rowGrad[rowY + dy] > 1.5 || curr.rowGrad[rowY] > 1.5 {
                            curRunTextured += 1
                        }
                        let curMAD = curRunSumMAD / Float(curRunCount)
                        if curRunCount > bestRunCount || (curRunCount == bestRunCount && curMAD < bestRunMAD) {
                            bestRunCount = curRunCount
                            bestRunSpan = curRunEndY - curRunStartY
                            bestRunTexturedCount = curRunTextured
                            bestRunMeanRange = curRunMaxMean - curRunMinMean
                            bestRunMAD = curMAD
                        }
                    } else {
                        curRunCount = 0
                    }
                }
            }
        }

        let count = rowErrorsScratch.count
        let inlierRatio = Float(inliers) / Float(count)

        rowErrorsScratch.sort()
        let trimCount = max(1, Int(ceil(Double(count) * 0.80)))
        var trimmedSum: Float = 0
        vDSP_sve(rowErrorsScratch, 1, &trimmedSum, vDSP_Length(trimCount))

        return MatchEvaluation(
            trimmedMAD: trimmedSum / Float(trimCount),
            inlierRatio: inlierRatio,
            inlierCount: inliers,
            bestRunCount: bestRunCount,
            bestRunSpan: bestRunSpan,
            bestRunTexturedCount: bestRunTexturedCount,
            bestRunMeanRange: bestRunMeanRange,
            bestRunMAD: bestRunMAD
        )
    }

    private func computeExactRowErrors(dy: Int,
                                       prev: FrameFeatures,
                                       curr: FrameFeatures,
                                       columns: [Int],
                                       overlapHeight: Int) -> [Float] {
        guard overlapHeight > 0 else { return [] }
        let sw = curr.sampleWidth
        var errors = [Float](repeating: 0, count: overlapHeight)

        prev.luma.withUnsafeBufferPointer { prevPtr in
            curr.luma.withUnsafeBufferPointer { currPtr in
                guard let pBase = prevPtr.baseAddress, let cBase = currPtr.baseAddress else { return }
                for y in 0..<overlapHeight {
                    errors[y] = rowMeanAbsoluteDifference(
                        prevBase: pBase,
                        currBase: cBase,
                        prevOffset: (y + dy) * sw,
                        currOffset: y * sw,
                        sampleWidth: sw,
                        columns: columns
                    )
                }
            }
        }
        return errors
    }

    /// 二阶段残差接缝区间定位：从精确对齐误差曲线中找出最长的连续高匹配区间，
    /// 自然跳过不透明或半透明吸顶栏/吸底栏以及局部动态元素。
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

/// 滚动输入事件控制动作。
public enum ScrollInputAction: Equatable {
    case passThrough
    case block
    case scale(Double)
}

/// 输入层对当前滚动状态的提示，供拼接器在反向回滚与回程追赶前沿时防重。
public enum ScrollInputMotionHint: Equatable {
    case normal
    case reversing
    case returningToFrontier
}

/// 滚动长截图会话期输入状态机：闭环随手阻尼背压限速、窗口滚动倍率自学习、回退深度追踪、惯性拦截、静止期判别与触顶单向锁滚。
public struct ScrollInputController {
    public let selectionHeightPoints: Double
    public let maxInFlightPoints: Double
    public let activityWindowSeconds: Double

    public private(set) var lockedScrollSign: Int = 0
    public private(set) var isLimitReached: Bool = false
    public private(set) var inFlightEstimatedPoints: Double = 0
    public private(set) var backtrackPoints: Double = 0
    public private(set) var continuousGain: Double = 1.1
    public private(set) var discreteGain: Double = 2.5

    public var activeGain: Double {
        lastInputWasContinuous ? continuousGain : discreteGain
    }

    public var expectedPendingDeltaPoints: Double {
        if backtrackPoints > 4.0 || lastReverseEventTime != nil {
            return 0
        }
        return inFlightEstimatedPoints
    }

    public func currentMotionHint(at timestamp: Double) -> ScrollInputMotionHint {
        guard lockedScrollSign != 0 else { return .normal }
        if let revTime = lastReverseEventTime, (timestamp - revTime) <= reverseCooldownSeconds {
            return .reversing
        }
        if backtrackPoints > 4.0 {
            return .returningToFrontier
        }
        return .normal
    }

    private let graceHoldSeconds: Double = 0.14
    private let idleResetSeconds: Double = 0.45
    private let reverseCooldownSeconds: Double = 0.28

    private var inFlightStartTime: Double?
    private var lastInFlightDecayTime: Double?
    private var lastScrollEventTime: Double?
    private var lastReverseEventTime: Double?
    private var lastInFlightSign: Int = 0
    private var lastActivityTime: Double?
    private var recentSignedDelta: Double = 0
    private var recentDeltaTime: Double = 0

    private var lastInputWasContinuous: Bool = true
    private var hasCalibratedContinuous: Bool = false
    private var hasCalibratedDiscrete: Bool = false
    private var calInputSum: Double = 0
    private var calStitchedSum: Double = 0

    public init(selectionHeightPoints: Double, activityWindowSeconds: Double = 0.60) {
        let clampedHeight = max(60, selectionHeightPoints)
        self.selectionHeightPoints = clampedHeight
        self.maxInFlightPoints = min(360, max(32, clampedHeight * 0.42))
        self.activityWindowSeconds = max(0.05, activityWindowSeconds)
    }

    public mutating func recordManualActivity(at timestamp: Double) {
        lastActivityTime = timestamp
    }

    public func isWithinActivityWindow(at timestamp: Double) -> Bool {
        guard let lastActivityTime else { return false }
        return (timestamp - lastActivityTime) <= activityWindowSeconds
    }

    public mutating func setLimitReached(_ reached: Bool) {
        isLimitReached = reached
        if reached {
            resetInFlightState()
        }
    }

    public mutating func handleScrollWheel(deltaPoints: Double,
                                         isContinuous: Bool = true,
                                         isMomentum: Bool = false,
                                         discreteLineCount: Int = 0,
                                         at timestamp: Double) -> ScrollInputAction {
        guard abs(deltaPoints) >= 0.001 else { return .passThrough }

        lastActivityTime = timestamp
        let sign = deltaPoints > 0 ? 1 : -1

        if lockedScrollSign == 0 && lastInFlightSign != 0 && sign != lastInFlightSign {
            recentSignedDelta = 0
            resetInFlightState()
            resetCalibrationAccumulator()
        }

        if timestamp - recentDeltaTime > 0.5 {
            recentSignedDelta = 0
        }
        recentSignedDelta += deltaPoints
        recentDeltaTime = timestamp

        if isLimitReached {
            if lockedScrollSign != 0 && sign == lockedScrollSign {
                return .block
            }
            let gain = isContinuous ? continuousGain : discreteGain
            backtrackPoints = min(50_000, backtrackPoints + abs(deltaPoints) * gain)
            lastReverseEventTime = timestamp
            resetInFlightState()
            resetCalibrationAccumulator()
            lastScrollEventTime = timestamp
            lastInFlightSign = sign
            return .passThrough
        }

        if lockedScrollSign != 0 && sign != lockedScrollSign {
            let gain = isContinuous ? continuousGain : discreteGain
            backtrackPoints = min(50_000, backtrackPoints + abs(deltaPoints) * gain)
            lastReverseEventTime = timestamp
            resetInFlightState()
            resetCalibrationAccumulator()
            lastScrollEventTime = timestamp
            lastInFlightSign = sign
            return .passThrough
        }

        if let prevTime = lastScrollEventTime, (timestamp - prevTime) >= idleResetSeconds {
            resetInFlightState()
            resetCalibrationAccumulator()
        } else if inFlightEstimatedPoints > 0, let waitStart = inFlightStartTime {
            let elapsedSinceStart = timestamp - waitStart
            if elapsedSinceStart > graceHoldSeconds {
                let decayStart = max(lastInFlightDecayTime ?? waitStart, waitStart + graceHoldSeconds)
                let decayDt = max(0, timestamp - decayStart)
                if decayDt > 0 {
                    let decayRate = maxInFlightPoints / 0.35
                    inFlightEstimatedPoints = max(0, inFlightEstimatedPoints - decayDt * decayRate)
                    if inFlightEstimatedPoints <= 0.5 {
                        resetInFlightState()
                    }
                }
            }
        }
        lastScrollEventTime = timestamp
        lastInFlightDecayTime = timestamp
        lastInFlightSign = sign

        if isContinuous != lastInputWasContinuous {
            resetCalibrationAccumulator()
            lastInputWasContinuous = isContinuous
        }

        let gain = isContinuous ? continuousGain : discreteGain
        let absDelta = abs(deltaPoints)
        let estMove = absDelta * gain

        if lockedScrollSign != 0 && backtrackPoints > 0 {
            if estMove >= 2.0 {
                lastReverseEventTime = nil
            }
            if estMove <= backtrackPoints {
                backtrackPoints -= estMove
                // 距离原前沿还较远时，回程追赶不施加强阻尼；逼近前沿缓冲带后再恢复闭环防冲过头
                if backtrackPoints > maxInFlightPoints * 0.85 {
                    return .passThrough
                }
            } else {
                backtrackPoints = 0
            }
        }

        let cap = isMomentum ? (maxInFlightPoints * 0.70) : maxInFlightPoints
        let remaining = cap - inFlightEstimatedPoints

        if estMove <= remaining {
            if inFlightEstimatedPoints == 0 {
                inFlightStartTime = timestamp
            }
            inFlightEstimatedPoints += estMove
            calInputSum += absDelta
            return .passThrough
        }

        if !isContinuous {
            if discreteLineCount >= 2 {
                let ratioScale = max(0, remaining) / estMove
                let allowedLines = Int(floor(Double(discreteLineCount) * ratioScale))
                if allowedLines >= 1 {
                    let ratio = Double(allowedLines) / Double(discreteLineCount)
                    let forwarded = absDelta * ratio
                    if inFlightEstimatedPoints == 0 {
                        inFlightStartTime = timestamp
                    }
                    inFlightEstimatedPoints += forwarded * gain
                    calInputSum += forwarded
                    return .scale(ratio)
                }
                if inFlightEstimatedPoints == 0 {
                    let ratio = 1.0 / Double(discreteLineCount)
                    let forwarded = absDelta * ratio
                    inFlightStartTime = timestamp
                    inFlightEstimatedPoints = forwarded * gain
                    calInputSum += forwarded
                    return .scale(ratio)
                }
                return .block
            }

            if inFlightEstimatedPoints == 0 {
                inFlightStartTime = timestamp
                inFlightEstimatedPoints = estMove
                calInputSum += absDelta
                return .passThrough
            }
            return .block
        }

        let minSlice = isMomentum ? 3.0 : 1.5
        guard remaining >= minSlice else {
            return .block
        }

        let factor = min(1.0, max(0.05, remaining / estMove))
        let forwarded = absDelta * factor
        if inFlightEstimatedPoints == 0 {
            inFlightStartTime = timestamp
        }
        inFlightEstimatedPoints += forwarded * gain
        calInputSum += forwarded
        return .scale(factor)
    }

    public mutating func noteScrollProgressCommitted() {
        noteStitchCommitted(deltaPoints: 0, at: lastScrollEventTime ?? 0)
    }

    public mutating func noteStitchCommitted(deltaPoints: Double, at timestamp: Double) {
        if lockedScrollSign == 0, abs(recentSignedDelta) > 0.01 {
            lockedScrollSign = recentSignedDelta > 0 ? 1 : -1
        }
        guard deltaPoints > 0 else { return }

        // 真实前沿成功推进后立即清零回退债务与反向冷却，避免顶/底空滚导致回程误锁
        backtrackPoints = 0
        lastReverseEventTime = nil

        inFlightEstimatedPoints = max(0, inFlightEstimatedPoints - deltaPoints)
        if inFlightEstimatedPoints <= 1.0 {
            inFlightEstimatedPoints = 0
            inFlightStartTime = nil
        } else {
            inFlightStartTime = timestamp
        }
        lastInFlightDecayTime = timestamp

        guard calInputSum > 0 else { return }
        calStitchedSum += deltaPoints
        if calInputSum >= 24.0 && calStitchedSum >= 12.0 {
            let measured = calStitchedSum / calInputSum
            if lastInputWasContinuous {
                let clamped = min(6.0, max(0.85, measured))
                if hasCalibratedContinuous {
                    continuousGain = continuousGain * 0.70 + clamped * 0.30
                } else {
                    continuousGain = clamped
                    hasCalibratedContinuous = true
                }
            } else {
                let clamped = min(8.0, max(1.0, measured))
                if hasCalibratedDiscrete {
                    discreteGain = discreteGain * 0.70 + clamped * 0.30
                } else {
                    discreteGain = clamped
                    hasCalibratedDiscrete = true
                }
            }
            if calInputSum >= 240.0 {
                calInputSum *= 0.5
                calStitchedSum *= 0.5
            }
        }
    }

    public mutating func noteStitchUnmatched(at timestamp: Double) {
        let floorBrake = maxInFlightPoints * 0.85
        if inFlightEstimatedPoints < floorBrake {
            inFlightEstimatedPoints = floorBrake
        }
        if inFlightStartTime == nil {
            inFlightStartTime = timestamp
        }
        lastInFlightDecayTime = timestamp
    }

    private mutating func resetInFlightState() {
        inFlightEstimatedPoints = 0
        inFlightStartTime = nil
        lastInFlightDecayTime = nil
    }

    private mutating func resetCalibrationAccumulator() {
        calInputSum = 0
        calStitchedSum = 0
    }
}
