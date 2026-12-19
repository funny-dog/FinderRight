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

/// 可复用的紧致像素缓冲区，避免 60/120 FPS 高频采集反复向系统分配和回收大块内存。
public final class ScrollPixelPool: @unchecked Sendable {
    private let lock = NSLock()
    private let maxCachedBytes: Int
    private var expectedByteCount: Int = 0
    private var freeBuffers: [Data] = []
    private var cachedBytes: Int = 0

    public init(maxCachedBytes: Int = 32 * 1024 * 1024) {
        self.maxCachedBytes = max(1024 * 1024, maxCachedBytes)
    }

    public func borrow(byteCount: Int) -> Data {
        guard byteCount > 0 else { return Data() }
        lock.lock()
        if expectedByteCount != byteCount {
            freeBuffers.removeAll(keepingCapacity: false)
            cachedBytes = 0
            expectedByteCount = byteCount
        }
        if let reused = freeBuffers.popLast() {
            cachedBytes = max(0, cachedBytes - reused.count)
            lock.unlock()
            return reused
        }
        lock.unlock()
        return Data(count: byteCount)
    }

    public func recycle(_ buffer: Data) {
        let count = buffer.count
        guard count > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        guard count == expectedByteCount, cachedBytes + count <= maxCachedBytes else { return }
        freeBuffers.append(buffer)
        cachedBytes += count
    }

    public func clear() {
        lock.lock()
        freeBuffers.removeAll(keepingCapacity: false)
        cachedBytes = 0
        expectedByteCount = 0
        lock.unlock()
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

    /// 从任意带行对齐填充的 `BGRA8` 内存逐行拷贝为紧凑缓冲区（可选复用像素池）。
    public init?(baseAddress: UnsafeRawPointer,
                 width: Int,
                 height: Int,
                 bytesPerRow: Int,
                 colorSpace: CGColorSpace? = nil,
                 pool: ScrollPixelPool? = nil) {
        let tightRowBytes = width * 4
        guard width > 0, height > 0, bytesPerRow >= tightRowBytes else { return nil }

        let totalBytes = tightRowBytes * height
        var tightData = pool?.borrow(byteCount: totalBytes) ?? Data(count: totalBytes)
        if tightData.count != totalBytes {
            tightData = Data(count: totalBytes)
        }
        tightData.withUnsafeMutableBytes { dstRaw in
            guard let dstBase = dstRaw.baseAddress else { return }
            if bytesPerRow == tightRowBytes {
                memcpy(dstBase, baseAddress, totalBytes)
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

/// 滚动方向（向上扩展 / 向下扩展 / 未确定）。
public enum ScrollDirection: Equatable, Sendable {
    case undecided
    case down
    case up
}

/// 实时运动追踪状态机状态：区分正常追踪、短暂失配、重定位与确凿缺口。
public enum ScrollTrackingState: Equatable, Sendable {
    case idle
    case tracking
    case temporarilyLost
    case relocalized
    case gapConfirmed(recoveryDirection: ScrollDirection)
}

/// 轻量诊断指标：记录步进长截图会话关键计数，不含任何用户屏幕内容或敏感信息。
public struct ScrollCaptureDiagnostics: Sendable {
    public var validFrames: Int = 0
    public var duplicateSkippedFrames: Int = 0
    public var trackingSuccessCount: Int = 0
    public var transientMismatchCount: Int = 0
    public var confirmedGapCount: Int = 0
    public var committedAppendCount: Int = 0
    public var rejectedStitchCount: Int = 0
    public var committedStripCount: Int = 0
    public var outputWidth: Int = 0
    public var outputHeight: Int = 0

    public init() {}

    public func formattedSummary(targetFPS: Int) -> String {
        "fps=\(targetFPS) valid=\(validFrames) dupSkip=\(duplicateSkippedFrames) "
            + "trackOK=\(trackingSuccessCount) mismatch=\(transientMismatchCount) gaps=\(confirmedGapCount) "
            + "appends=\(committedAppendCount) rejected=\(rejectedStitchCount) strips=\(committedStripCount) "
            + "size=\(outputWidth)x\(outputHeight)"
    }
}
