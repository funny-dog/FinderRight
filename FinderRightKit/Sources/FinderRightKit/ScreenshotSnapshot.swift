import CoreGraphics
import Foundation

/// 截图入口的触发方式（默认系统原生）
public enum ScreenshotMode: String, Codable, CaseIterable, Identifiable {
    /// 唤起 macOS 原生「截屏」面板（⌘⇧5），无需额外权限
    case system
    /// 瞬时抓取屏幕静态快照，全屏框选并复制或保存到常用目录
    case snapshot

    public var id: String { rawValue }

    /// 设置界面显示名的本地化 key
    public var titleKey: String {
        switch self {
        case .system: return "系统原生"
        case .snapshot: return "FinderRight 快照"
        }
    }
}

/// FinderRight 快照截图的纯几何与命名逻辑（脱离 AppKit 窗口以便单元测试）。
public enum ScreenshotSnapshotGeometry {

    /// 默认截图文件名（不含扩展名），例如 "截图 2026-11-23 04.25.00"
    public static func defaultBaseName(at date: Date = Date(),
                                       timeZone: TimeZone = .current,
                                       prefix: String = NSLocalizedString("截图", comment: "default screenshot filename prefix")) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return "\(prefix) \(formatter.string(from: date))"
    }

    /// 将 AppKit 视图坐标（左下角为原点）下的选区，换算为 CGImage 像素坐标（左上角为原点）下的裁剪矩形。
    /// 若选区无效或宽高不足 2 像素则返回 nil。
    public static func pixelCropRect(selectionInView rect: CGRect,
                                     viewSize: CGSize,
                                     imageWidth: Int,
                                     imageHeight: Int) -> CGRect? {
        guard viewSize.width > 0, viewSize.height > 0,
              imageWidth > 0, imageHeight > 0 else { return nil }
        let normalized = rect.standardized
        let viewBounds = CGRect(origin: .zero, size: viewSize)
        let clipped = normalized.intersection(viewBounds)
        guard !clipped.isNull, clipped.width > 0, clipped.height > 0 else { return nil }

        let scaleX = CGFloat(imageWidth) / viewSize.width
        let scaleY = CGFloat(imageHeight) / viewSize.height

        let pixelRect = CGRect(
            x: clipped.minX * scaleX,
            y: (viewSize.height - clipped.maxY) * scaleY,
            width: clipped.width * scaleX,
            height: clipped.height * scaleY
        )
        let imageBounds = CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight)
        let integral = pixelRect.integral.intersection(imageBounds)
        guard !integral.isNull, integral.width >= 2, integral.height >= 2 else { return nil }
        return integral
    }

    /// 在当前 CoreGraphics 上下文中绘制画笔轨迹。
    public static func drawStrokes(_ strokes: [ScreenshotBrushStroke], in context: CGContext) {
        context.saveGState()
        context.setLineCap(.round)
        context.setLineJoin(.round)

        for stroke in strokes {
            guard let first = stroke.points.first else { continue }
            let color = stroke.color.cgColor
            let width = max(1, stroke.lineWidth)
            let isSinglePoint = stroke.points.count == 1
                || stroke.points.allSatisfy { hypot($0.x - first.x, $0.y - first.y) < 0.01 }

            if isSinglePoint {
                let radius = width / 2
                let dotRect = CGRect(x: first.x - radius, y: first.y - radius, width: width, height: width)
                context.setFillColor(color)
                context.fillEllipse(in: dotRect)
            } else {
                context.beginPath()
                context.move(to: first)
                for point in stroke.points.dropFirst() {
                    context.addLine(to: point)
                }
                context.setStrokeColor(color)
                context.setLineWidth(width)
                context.strokePath()
            }
        }

        context.restoreGState()
    }

    private static func makeBitmapContext(width: Int, height: Int, colorSpace: CGColorSpace?) -> CGContext? {
        let fallbackSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let preferredSpace = (colorSpace?.model == .rgb) ? (colorSpace ?? fallbackSpace) : fallbackSpace
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        return CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: preferredSpace,
            bitmapInfo: bitmapInfo
        ) ?? CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: fallbackSpace,
            bitmapInfo: bitmapInfo
        )
    }

    /// 将源图一次性高质量下采样为低分辨率网格底图，供马赛克涂抹时最近邻裁剪贴图（全局方块严格对齐，零接缝）。
    public static func makeMosaicSourceImage(from sourceImage: CGImage, blockPixels: CGFloat = 14) -> CGImage? {
        guard sourceImage.width > 0, sourceImage.height > 0 else { return nil }
        let block = max(4, blockPixels)
        let cols = max(2, Int(round(CGFloat(sourceImage.width) / block)))
        let rows = max(2, Int(round(CGFloat(sourceImage.height) / block)))

        guard let tinyContext = makeBitmapContext(width: cols, height: rows, colorSpace: sourceImage.colorSpace) else {
            return nil
        }

        // 下采样使用高质量区域平均，彻底打散原始文字与边缘；贴回画布时再用 .none 保留硬边缘像素块
        tinyContext.interpolationQuality = .high
        tinyContext.draw(sourceImage, in: CGRect(x: 0, y: 0, width: cols, height: rows))
        return tinyContext.makeImage()
    }

    /// 在当前 CoreGraphics 上下文中，将马赛克涂抹轨迹作为裁剪蒙版贴上像素化底图。
    public static func drawMosaicStrokes(_ strokes: [ScreenshotMosaicStroke],
                                         mosaicImage: CGImage,
                                         inBounds drawBounds: CGRect,
                                         in context: CGContext) {
        guard !strokes.isEmpty, drawBounds.width > 0, drawBounds.height > 0 else { return }

        let combined = CGMutablePath()
        for stroke in strokes {
            guard let first = stroke.points.first else { continue }
            let width = max(4, stroke.lineWidth)
            let isSinglePoint = stroke.points.count == 1
                || stroke.points.allSatisfy { hypot($0.x - first.x, $0.y - first.y) < 0.01 }
            if isSinglePoint {
                let radius = width / 2
                combined.addEllipse(in: CGRect(x: first.x - radius, y: first.y - radius, width: width, height: width))
            } else {
                let linePath = CGMutablePath()
                linePath.move(to: first)
                for point in stroke.points.dropFirst() {
                    linePath.addLine(to: point)
                }
                let stroked = linePath.copy(
                    strokingWithWidth: width,
                    lineCap: .round,
                    lineJoin: .round,
                    miterLimit: 10
                )
                combined.addPath(stroked)
            }
        }

        guard !combined.isEmpty else { return }
        context.saveGState()
        context.addPath(combined)
        context.clip()
        context.interpolationQuality = .none
        context.setShouldAntialias(false)
        context.draw(mosaicImage, in: drawBounds)
        context.restoreGState()
    }

    /// 将视图坐标系下的马赛克涂抹与画笔轨迹按裁剪像素区域合成到裁剪后的截图上。
    public static func renderCroppedImage(_ croppedImage: CGImage,
                                          strokes: [ScreenshotBrushStroke],
                                          mosaicStrokes: [ScreenshotMosaicStroke] = [],
                                          mosaicImage: CGImage? = nil,
                                          sourceImage: CGImage? = nil,
                                          viewSize: CGSize,
                                          imageWidth: Int,
                                          imageHeight: Int,
                                          cropRect: CGRect) -> CGImage {
        guard (!strokes.isEmpty || !mosaicStrokes.isEmpty),
              viewSize.width > 0, viewSize.height > 0,
              imageWidth > 0, imageHeight > 0 else {
            return croppedImage
        }

        let width = croppedImage.width
        let height = croppedImage.height
        guard let context = makeBitmapContext(width: width, height: height, colorSpace: croppedImage.colorSpace) else {
            return croppedImage
        }

        context.draw(croppedImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        let scaleX = CGFloat(imageWidth) / viewSize.width
        let scaleY = CGFloat(imageHeight) / viewSize.height
        context.translateBy(x: -cropRect.minX, y: -(CGFloat(imageHeight) - cropRect.maxY))
        context.scaleBy(x: scaleX, y: scaleY)

        if !mosaicStrokes.isEmpty {
            let fullBounds = CGRect(origin: .zero, size: viewSize)
            if let resolvedMosaic = mosaicImage ?? sourceImage.flatMap({ makeMosaicSourceImage(from: $0) }) {
                drawMosaicStrokes(mosaicStrokes, mosaicImage: resolvedMosaic, inBounds: fullBounds, in: context)
            } else if let croppedMosaic = makeMosaicSourceImage(from: croppedImage) {
                let croppedViewBounds = CGRect(
                    x: cropRect.minX / scaleX,
                    y: (CGFloat(imageHeight) - cropRect.maxY) / scaleY,
                    width: cropRect.width / scaleX,
                    height: cropRect.height / scaleY
                )
                drawMosaicStrokes(mosaicStrokes, mosaicImage: croppedMosaic, inBounds: croppedViewBounds, in: context)
            }
        }
        if !strokes.isEmpty {
            drawStrokes(strokes, in: context)
        }
        return context.makeImage() ?? croppedImage
    }

    private static func translatePoints(_ points: [CGPoint], dx: CGFloat, dy: CGFloat) -> [CGPoint] {
        points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
    }

    public static func translateMosaicStrokes(_ strokes: [ScreenshotMosaicStroke],
                                              dx: CGFloat,
                                              dy: CGFloat) -> [ScreenshotMosaicStroke] {
        guard !strokes.isEmpty, dx != 0 || dy != 0 else { return strokes }
        return strokes.map { stroke in
            var moved = stroke
            moved.points = translatePoints(stroke.points, dx: dx, dy: dy)
            return moved
        }
    }

    public static func translateStrokes(_ strokes: [ScreenshotBrushStroke], dx: CGFloat, dy: CGFloat) -> [ScreenshotBrushStroke] {
        guard !strokes.isEmpty, dx != 0 || dy != 0 else { return strokes }
        return strokes.map { stroke in
            var moved = stroke
            moved.points = translatePoints(stroke.points, dx: dx, dy: dy)
            return moved
        }
    }
}

public struct ScreenshotRGBA: Equatable {
    public let red: CGFloat
    public let green: CGFloat
    public let blue: CGFloat
    public let alpha: CGFloat

    public init(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    public var cgColor: CGColor {
        CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }
}

public struct ScreenshotBrushStroke: Equatable {
    public var points: [CGPoint]
    public var color: ScreenshotRGBA
    public var lineWidth: CGFloat

    public init(points: [CGPoint], color: ScreenshotRGBA, lineWidth: CGFloat) {
        self.points = points
        self.color = color
        self.lineWidth = lineWidth
    }
}

/// 视图坐标系（左下角原点）下的单条马赛克涂抹轨迹（类似橡皮擦，支持自定义笔触宽度）。
public struct ScreenshotMosaicStroke: Equatable, Sendable {
    public var points: [CGPoint]
    public var lineWidth: CGFloat

    public init(points: [CGPoint], lineWidth: CGFloat) {
        self.points = points
        self.lineWidth = lineWidth
    }
}
