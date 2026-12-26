import Foundation
import AppKit
import CoreGraphics
import CoreText
import ImageIO
import PDFKit
import QuickLookThumbnailing
import FinderRightKit

private func L(_ key: String) -> String { NSLocalizedString(key, comment: "print preview") }

/// 统一构造打印模块错误
func makePrintError(code: Int, message: String) -> NSError {
    NSError(domain: "com.finderright.print", code: code, userInfo: [NSLocalizedDescriptionKey: message])
}

/// 单个文件的已加载预览源（预览渲染与实际打印共用同一套几何与分页规则）
enum PrintPreviewDocument {
    case image(image: NSImage, naturalSize: CGSize)
    case pdf(document: PDFDocument, pageCount: Int)
    case text(content: String)
    case defaultApp(thumbnail: NSImage)

    var supportsVisualTransform: Bool {
        switch self {
        case .image, .pdf: return true
        case .text, .defaultApp: return false
        }
    }

    var isText: Bool {
        if case .text = self { return true }
        return false
    }

    var isDefaultApp: Bool {
        if case .defaultApp = self { return true }
        return false
    }
}

/// 预览单页渲染结果
struct PrintRenderedPage {
    let image: NSImage
    /// 内容自然视觉尺寸（点或像素，已按 EXIF / PDF Rotate 旋正）
    let contentSize: CGSize
    /// 纯文本已按纸张、边距和字号直接排版成整页图像；图片与 PDF 由画布按几何矩形实时摆放
    let isPrelaidOutPage: Bool
}

/// 纯文本 CoreText 分页与渲染器（预览与最终 PDF 导出共用，确保分页总数与换行完全一致）
struct PrintTextPaginator {
    static let maxPages = 500

    let pageSize: CGSize
    let contentRectBottomOrigin: CGRect
    let framesetter: CTFramesetter
    let pageRanges: [CFRange]

    var pageCount: Int { max(pageRanges.count, 1) }

    init(text: String, paperSize: PrintPaperSize, layout: PrintLayoutOptions) {
        let geometry = PrintLayoutGeometry.compute(
            paperSize: paperSize,
            contentSize: layout.paperMetrics?.pageSize ?? paperSize.pdfPageSize,
            layout: layout,
            isText: true
        )
        self.pageSize = geometry.pageSize
        self.contentRectBottomOrigin = geometry.contentBoundsBottomOrigin

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineBreakMode = .byWordWrapping
        paragraphStyle.lineSpacing = 3

        let font = NSFont.monospacedSystemFont(ofSize: layout.textFontSize.points, weight: .regular)
        let attributed = NSAttributedString(
            string: text.isEmpty ? " " : text,
            attributes: [
                .font: font,
                .foregroundColor: NSColor.black,
                .paragraphStyle: paragraphStyle
            ]
        )
        let setter = CTFramesetterCreateWithAttributedString(attributed)
        self.framesetter = setter

        let totalLength = attributed.length
        let path = CGPath(rect: geometry.contentBoundsBottomOrigin, transform: nil)
        var ranges: [CFRange] = []
        var currentIndex = 0

        while currentIndex < totalLength && ranges.count < Self.maxPages {
            let frame = CTFramesetterCreateFrame(setter, CFRange(location: currentIndex, length: 0), path, nil)
            let visible = CTFrameGetVisibleStringRange(frame)
            if visible.length <= 0 { break }
            ranges.append(visible)
            currentIndex += visible.length
        }

        self.pageRanges = ranges.isEmpty ? [CFRange(location: 0, length: 0)] : ranges
    }

    func drawPage(at index: Int, into context: CGContext) {
        guard pageRanges.indices.contains(index) else { return }
        context.saveGState()
        context.setFillColor(NSColor.white.cgColor)
        context.fill(CGRect(origin: .zero, size: pageSize))
        context.textMatrix = .identity

        let range = pageRanges[index]
        if range.length > 0 {
            let path = CGPath(rect: contentRectBottomOrigin, transform: nil)
            let frame = CTFramesetterCreateFrame(framesetter, range, path, nil)
            CTFrameDraw(frame, context)
        }
        context.restoreGState()
    }

    func renderPreviewImage(at index: Int, maxPixels: CGFloat = 1100) -> NSImage? {
        PrintPreviewRenderer.makeBitmapImage(size: pageSize, maxPixels: maxPixels, maxScale: 2.0) { ctx, pixelW, pixelH in
            ctx.scaleBy(x: CGFloat(pixelW) / pageSize.width, y: CGFloat(pixelH) / pageSize.height)
            drawPage(at: index, into: ctx)
        }
    }

    func writePDF(to outputURL: URL, selectedPages: [Int]?) throws {
        let indices: [Int]
        if let selectedPages {
            indices = selectedPages.compactMap { page in
                let idx = page - 1
                return pageRanges.indices.contains(idx) ? idx : nil
            }
            guard !indices.isEmpty else {
                throw makePrintError(code: 6, message: L("所选页码超出文档总页数"))
            }
        } else {
            indices = Array(pageRanges.indices)
        }

        var mediaBox = CGRect(origin: .zero, size: pageSize)
        guard let pdfContext = CGContext(outputURL as CFURL, mediaBox: &mediaBox, nil) else {
            throw makePrintError(code: 4, message: L("无法创建临时打印 PDF"))
        }

        for idx in indices {
            pdfContext.beginPDFPage(nil)
            drawPage(at: idx, into: pdfContext)
            pdfContext.endPDFPage()
        }
        pdfContext.closePDF()
    }
}

/// 预览渲染与 PDF/图片共享绘制工具
enum PrintPreviewRenderer {
    static let maxPreviewPixels = 1200
    /// 打印渲染的像素上限（40M 像素，与剪贴板图片保护对齐，避免超大图片 OOM）
    static let maxPrintPixels = 40_000_000

    /// 异步加载单个文件的预览源对象
    static func loadDocument(for url: URL, completion: @escaping (PrintPreviewDocument) -> Void) {
        switch PrintSupport.deliveryRoute(for: url) {
        case .directCUPS(false):
            if let doc = PDFDocument(url: url), !doc.isLocked, doc.pageCount > 0 {
                completion(.pdf(document: doc, pageCount: doc.pageCount))
            } else {
                loadDefaultAppThumbnail(for: url, completion: completion)
            }

        case .directCUPS(true), .convertImageToPNG:
            if let (image, naturalSize) = loadPreviewImage(from: url, maxPixels: maxPreviewPixels) {
                completion(.image(image: image, naturalSize: naturalSize))
            } else {
                loadDefaultAppThumbnail(for: url, completion: completion)
            }

        case .renderTextToPDF:
            if case .success(let content) = FileContentReader.readText(from: url, maxBytes: PrintSupport.maxTextRenderBytes) {
                completion(.text(content: content))
            } else {
                loadDefaultAppThumbnail(for: url, completion: completion)
            }

        case .defaultApp:
            loadDefaultAppThumbnail(for: url, completion: completion)
        }
    }

    private static func loadDefaultAppThumbnail(for url: URL, completion: @escaping (PrintPreviewDocument) -> Void) {
        let fallback = NSWorkspace.shared.icon(forFile: url.path)
        fallback.size = NSSize(width: 256, height: 256)

        let request = QLThumbnailGenerator.Request(
            fileAt: url,
            size: CGSize(width: 480, height: 480),
            scale: 2.0,
            representationTypes: .thumbnail
        )
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { rep, _ in
            if let cgImage = rep?.cgImage {
                let thumb = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                completion(.defaultApp(thumbnail: thumb))
            } else {
                completion(.defaultApp(thumbnail: fallback))
            }
        }
    }

    /// 用 ImageIO 按 EXIF 旋正并读取缩略图，同时返回原图旋正后的自然尺寸
    static func loadPreviewImage(from url: URL, maxPixels: Int) -> (NSImage, CGSize)? {
        guard let (cgImage, natural) = decodeNormalizedCGImage(from: url, maxPixelsOverride: maxPixels) else {
            return nil
        }
        let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        return (image, natural)
    }

    /// 读取用于打印输出的高分辨率旋正 CGImage（带 40M 像素保护，避免超大图片 OOM）
    static func loadPrintableCGImage(from url: URL) throws -> CGImage {
        guard let (cgImage, _) = decodeNormalizedCGImage(from: url, maxPixelsOverride: nil) else {
            throw makePrintError(code: 1, message: L("无法读取图片内容"))
        }
        return cgImage
    }

    /// 渲染 PDF 指定页（0-based）的预览图，返回旋正后的图像与真实页面尺寸（pt）
    static func renderPDFPagePreview(
        document: PDFDocument,
        pageIndex: Int,
        maxPixels: CGFloat = CGFloat(maxPreviewPixels)
    ) -> PrintRenderedPage? {
        guard pageIndex >= 0, pageIndex < document.pageCount,
              let page = document.page(at: pageIndex) else {
            return nil
        }
        let size = visualSize(of: page)
        guard let image = makeBitmapImage(size: size, maxPixels: maxPixels, maxScale: 2.5, draw: { ctx, pixelW, pixelH in
            let rect = CGRect(x: 0, y: 0, width: CGFloat(pixelW), height: CGFloat(pixelH))
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fill(rect)
            drawPDFPage(page, into: ctx, targetRect: rect)
        }) else {
            return nil
        }
        return PrintRenderedPage(image: image, contentSize: size, isPrelaidOutPage: false)
    }

    /// 获取 PDF 页面经 `/Rotate` 旋转后的视觉尺寸（点）
    static func visualSize(of page: PDFPage) -> CGSize {
        let rawBox = page.bounds(for: .cropBox)
        let rotation = ((page.rotation % 360) + 360) % 360
        return (rotation == 90 || rotation == 270)
            ? CGSize(width: rawBox.height, height: rawBox.width)
            : rawBox.size
    }

    /// 将 PDF 页面（含 `/Rotate` 与非零原点 `cropBox`）精准绘制到任意目标矩形（支持放大与缩小）
    static func drawPDFPage(_ page: PDFPage, into context: CGContext, targetRect: CGRect) {
        let rawBox = page.bounds(for: .cropBox)
        let rotation = ((page.rotation % 360) + 360) % 360
        let size = visualSize(of: page)
        guard size.width > 0, size.height > 0, targetRect.width > 0, targetRect.height > 0 else { return }

        context.saveGState()
        context.interpolationQuality = .high
        context.translateBy(x: targetRect.midX, y: targetRect.midY)
        context.scaleBy(x: targetRect.width / size.width, y: targetRect.height / size.height)
        if rotation != 0 {
            context.rotate(by: -CGFloat(rotation) * .pi / 180.0)
        }
        context.translateBy(x: -rawBox.midX, y: -rawBox.midY)
        context.clip(to: rawBox)
        if let cgPage = page.pageRef {
            context.drawPDFPage(cgPage)
        } else {
            page.draw(with: .cropBox, to: context)
        }
        context.restoreGState()
    }

    /// 创建指定尺寸上限的 RGB 预览位图
    static func makeBitmapImage(
        size: CGSize,
        maxPixels: CGFloat,
        maxScale: CGFloat,
        draw: (CGContext, Int, Int) -> Void
    ) -> NSImage? {
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(maxPixels / max(size.width, size.height), maxScale)
        let pixelW = max(Int((size.width * scale).rounded()), 1)
        let pixelH = max(Int((size.height * scale).rounded()), 1)
        guard let ctx = CGContext(
            data: nil,
            width: pixelW,
            height: pixelH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        draw(ctx, pixelW, pixelH)
        guard let cgImage = ctx.makeImage() else { return nil }
        return NSImage(cgImage: cgImage, size: size)
    }

    private static func decodeNormalizedCGImage(from url: URL, maxPixelsOverride: Int?) -> (CGImage, CGSize)? {
        guard let source = CGImageSourceCreateWithURL(
            url as CFURL,
            [kCGImageSourceShouldCache: false] as CFDictionary
        ), CGImageSourceGetCount(source) >= 1 else {
            return nil
        }

        let natural = naturalPixelSize(from: source)
        let maxSide: Int
        if let override = maxPixelsOverride {
            maxSide = override
        } else if natural.width > 0 && natural.height > 0 {
            let totalPixels = natural.width * natural.height
            let scale = totalPixels > CGFloat(maxPrintPixels) ? sqrt(CGFloat(maxPrintPixels) / totalPixels) : 1
            maxSide = max(Int((max(natural.width, natural.height) * scale).rounded()), 1)
        } else {
            maxSide = 8192
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let resolvedNatural = (natural.width > 0 && natural.height > 0)
            ? natural
            : CGSize(width: cgImage.width, height: cgImage.height)
        return (cgImage, resolvedNatural)
    }

    private static func naturalPixelSize(from source: CGImageSource) -> CGSize {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              var width = props[kCGImagePropertyPixelWidth] as? CGFloat,
              var height = props[kCGImagePropertyPixelHeight] as? CGFloat,
              width > 0, height > 0 else {
            return .zero
        }
        if let orientation = props[kCGImagePropertyOrientation] as? Int, (5...8).contains(orientation) {
            swap(&width, &height)
        }
        return CGSize(width: width, height: height)
    }
}
