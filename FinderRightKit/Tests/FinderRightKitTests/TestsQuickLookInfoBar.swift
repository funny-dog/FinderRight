import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import FinderRightKit

enum QuickLookInfoBarTests {
    static func run() {
        runTest("QuickLook 元数据：读取普通文件大小与修改时间") {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fr-ql-info-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            let file = dir.appendingPathComponent("note.txt")
            try Data("hello quicklook".utf8).write(to: file)
            let expectedDate = Date(timeIntervalSince1970: 1_760_000_000)
            try FileManager.default.setAttributes([.modificationDate: expectedDate], ofItemAtPath: file.path)

            let info = QuickLookMetadataReader.read(url: file)
            try assertTrue(info != nil, "应读出文件元数据")
            try assertEqual(info?.isDirectory, false, "普通文件不应标为目录")
            try assertEqual(info?.fileSize, 15, "文件大小应为 15 字节")
            try assertEqual(info?.lineCount, 1, "单行文本应计 1 行")
            try assertTrue(info?.modificationDate != nil, "应包含修改时间")
            try assertTrue(abs(info!.modificationDate!.timeIntervalSince(expectedDate)) < 2, "修改时间应匹配")
            try assertNil(info?.pixelWidth, "纯文本不应有图片像素宽")
            try assertNil(info?.pageCount, "纯文本不应有 PDF 页数")
        }

        runTest("QuickLook 元数据：符号链接目标与文本多行统计") {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fr-ql-sym-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            let target = dir.appendingPathComponent("target.txt")
            try Data("line1\nline2\nline3\n".utf8).write(to: target)
            let link = dir.appendingPathComponent("alias.txt")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

            let textInfo = QuickLookMetadataReader.read(url: target)
            try assertEqual(textInfo?.lineCount, 3, "末尾带换行的 3 行文本应计 3 行")

            let linkInfo = QuickLookMetadataReader.read(url: link)
            try assertEqual(linkInfo?.symlinkTargetName, "target.txt", "符号链接应读出目标名")
            let formatted = QuickLookInfoFormatter.format(linkInfo!)
            try assertTrue(formatted.hasPrefix("→ target.txt"), "符号链接文案应以目标开头：\(formatted)")
        }

        runTest("QuickLook 文本探测与文档预览使用相同的编码和截断规则") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let file = dir.appendingPathComponent("config.conf")
            func usesPreview() -> Bool {
                QuickLookExtensionOwnership.isHandledByFinderRight(
                    url: file, previewExtensionEnabled: true, markdownExtensionEnabled: false
                )
            }
            try Data().write(to: file)
            try assertTrue(usesPreview())
            try Data([0x61, 0x80]).write(to: file)
            try assertTrue(!usesPreview(), "无效的尾字节不能当作采样截断")
            try Data((String(repeating: "a", count: 4095) + "中文").utf8).write(to: file)
            try assertTrue(usesPreview(), "取样边界落在汉字中间时仍应识别文本")

            let utf16 = dir.appendingPathComponent("note.txt")
            try "甲\r\n乙\r丙\n".write(to: utf16, atomically: true, encoding: .utf16)
            try assertEqual(QuickLookMetadataReader.read(url: utf16)?.lineCount, 3)
            try assertNil(PreviewDocumentSummary.from(.text("partial", truncated: true)))
            try assertNil(PreviewDocumentSummary.from(.table(
                PreviewDatabaseTable(name: "", columns: ["A"], rows: [["1"]], truncated: true)
            )))
        }

        runTest("QuickLook 文档统计与自有扩展避让判断") {
            try assertEqual(PreviewDocumentSummary.countLines(in: "a\nb\nc"), 3)
            try assertEqual(PreviewDocumentSummary.countLines(in: "a\nb\n"), 2)
            try assertEqual(PreviewDocumentSummary.countWords(in: "# 标题\nHello world 你好"), 6)
            try assertEqual(PreviewDocumentSummary.lines(1).formatted(), "1 line")
            try assertEqual(PreviewDocumentSummary.lines(42).formatted(), "42 lines")
            try assertEqual(PreviewDocumentSummary.words(1).formatted(), "1 word")
            try assertEqual(PreviewDocumentSummary.words(8).formatted(), "8 words")
            try assertEqual(PreviewDocumentSummary.table(rows: 3, columns: 4).formatted(), "3 rows × 4 columns")
            try assertEqual(PreviewDocumentSummary.tables(2).formatted(), "2 tables")
            try assertEqual(PreviewDocumentSummary.cells(1).formatted(), "1 cell")
            try assertNil(PreviewDocumentSummary.lines(0).formatted())

            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fr-ql-own-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            let md = dir.appendingPathComponent("doc.md")
            let json = dir.appendingPathComponent("data.json")
            let txt = dir.appendingPathComponent("plain.txt")
            try Data("# hi".utf8).write(to: md)
            try Data("{}".utf8).write(to: json)
            try Data("hello".utf8).write(to: txt)

            try assertTrue(QuickLookExtensionOwnership.isHandledByFinderRight(url: dir, previewExtensionEnabled: true, markdownExtensionEnabled: true))
            try assertTrue(!QuickLookExtensionOwnership.isHandledByFinderRight(url: dir, previewExtensionEnabled: false, markdownExtensionEnabled: true))
            try assertTrue(QuickLookExtensionOwnership.isHandledByFinderRight(url: md, previewExtensionEnabled: true, markdownExtensionEnabled: true))
            try assertTrue(!QuickLookExtensionOwnership.isHandledByFinderRight(url: md, previewExtensionEnabled: true, markdownExtensionEnabled: false))
            try assertTrue(!QuickLookExtensionOwnership.isHandledByFinderRight(url: md, previewExtensionEnabled: true, markdownExtensionEnabled: true, hasMarkdownConflict: true))
            try assertTrue(QuickLookExtensionOwnership.isHandledByFinderRight(url: json, previewExtensionEnabled: true, markdownExtensionEnabled: true))
            try assertTrue(!QuickLookExtensionOwnership.isHandledByFinderRight(url: txt, previewExtensionEnabled: true, markdownExtensionEnabled: true), "纯 .txt 交由系统原生预览，悬浮条不应避让")
        }

        runTest("QuickLook 元数据：读取图片尺寸并处理 EXIF 旋转") {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fr-ql-img-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            let imageURL = dir.appendingPathComponent("rotated.jpg")
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(
                data: nil, width: 120, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
                space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ), let cgImage = ctx.makeImage(),
            let dest = CGImageDestinationCreateWithURL(imageURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
                throw TestFailure(message: "无法构造测试图片")
            }
            CGImageDestinationAddImage(dest, cgImage, [kCGImagePropertyOrientation: 6] as CFDictionary)
            try assertTrue(CGImageDestinationFinalize(dest), "写入测试 JPEG 应成功")

            let info = QuickLookMetadataReader.read(url: imageURL)
            try assertTrue(info != nil)
            try assertEqual(info?.pixelWidth, 80, "EXIF 90° 旋转后显示宽度应为原高度 80")
            try assertEqual(info?.pixelHeight, 120, "EXIF 90° 旋转后显示高度应为原宽度 120")
        }

        runTest("QuickLook 元数据：读取 PDF 页数与文件夹省略大小") {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fr-ql-pdf-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            let pdfURL = dir.appendingPathComponent("sample.pdf")
            var mediaBox = CGRect(x: 0, y: 0, width: 200, height: 200)
            guard let pdfCtx = CGContext(pdfURL as CFURL, mediaBox: &mediaBox, nil) else {
                throw TestFailure(message: "无法创建测试 PDF")
            }
            pdfCtx.beginPDFPage(nil)
            pdfCtx.endPDFPage()
            pdfCtx.beginPDFPage(nil)
            pdfCtx.endPDFPage()
            pdfCtx.closePDF()

            let pdfInfo = QuickLookMetadataReader.read(url: pdfURL)
            try assertEqual(pdfInfo?.pageCount, 2, "应读出 2 页")

            let dirInfo = QuickLookMetadataReader.read(url: dir)
            try assertEqual(dirInfo?.isDirectory, true, "目录标记应为 true")
            try assertNil(dirInfo?.fileSize, "目录不应递归计算大小")
            try assertTrue(dirInfo?.modificationDate != nil, "目录应包含修改时间")
        }

        runTest("QuickLook 信息格式化：图片、视频、PDF 与时长") {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyyy/MM/dd HH:mm"
            let date = Date(timeIntervalSince1970: 1_766_707_200) // 2025/12/26 00:00 UTC

            let imgText = QuickLookInfoFormatter.format(
                QuickLookItemInfo(
                    url: URL(fileURLWithPath: "/tmp/a.png"),
                    isDirectory: false,
                    fileSize: 2_048,
                    modificationDate: date,
                    pixelWidth: 1920,
                    pixelHeight: 1080
                ),
                dateFormatter: formatter
            )
            try assertTrue(imgText.contains("1920 × 1080"), "应包含分辨率：\(imgText)")
            try assertTrue(imgText.contains("修改于 2025/12/26 00:00"), "应包含修改时间：\(imgText)")

            let pdfText = QuickLookInfoFormatter.format(
                QuickLookItemInfo(
                    url: URL(fileURLWithPath: "/tmp/a.pdf"),
                    isDirectory: false,
                    fileSize: 1024,
                    modificationDate: date,
                    pageCount: 12
                ),
                dateFormatter: formatter
            )
            try assertTrue(pdfText.contains("12 页"), "应包含页数：\(pdfText)")

            try assertEqual(QuickLookInfoFormatter.formatDuration(84), "01:24")
            try assertEqual(QuickLookInfoFormatter.formatDuration(3665), "1:01:05")
            try assertNil(QuickLookInfoFormatter.formatDuration(.greatestFiniteMagnitude))
        }

        runTest("QuickLook 多选匹配：按窗口标题锁定当前项") {
            let a = URL(fileURLWithPath: "/tmp/first.png")
            let b = URL(fileURLWithPath: "/tmp/second.jpg")
            let c = URL(fileURLWithPath: "/tmp/report.pdf")

            try assertEqual(QuickLookSelectionResolver.pickActiveURL(from: [a, b, c], windowTitle: "second.jpg"), b)
            try assertEqual(QuickLookSelectionResolver.pickActiveURL(from: [a, b, c], windowTitle: "report.pdf (3/3)"), c)
            try assertEqual(QuickLookSelectionResolver.pickActiveURL(from: [a, b, c], windowTitle: "second"), b)
            try assertEqual(QuickLookSelectionResolver.pickActiveURL(from: [a], windowTitle: "无关标题"), a)
        }

        runTest("QuickLook 悬浮条布局：底边优先、靠底自动翻顶、全屏退回底内沿") {
            let screen = QuickLookBarLayout.ScreenGeometry(
                frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                visibleFrame: CGRect(x: 0, y: 40, width: 1440, height: 835)
            )
            let barSize = CGSize(width: 300, height: 28)

            // 1. 常规居中窗口（AX y=150, h=500 -> AppKit y=250..750），底部空间足够 -> 贴底外沿 y = 250 - 8 - 28 = 214
            let normal = QuickLookBarLayout.barFrame(
                forWindowAXFrame: CGRect(x: 420, y: 150, width: 600, height: 500),
                contentSize: barSize,
                screens: [screen],
                primaryScreenHeight: 900
            )
            try assertEqual(normal.origin.x, 570, "应水平居中对齐预览窗")
            try assertEqual(normal.origin.y, 214, "应贴预览窗底部外沿")

            // 2. 紧贴 Dock 的窗口（AX y=350, h=505 -> AppKit y=45..550），底部空间不足 -> 翻到顶外沿 y = 550 + 8 = 558
            let nearDock = QuickLookBarLayout.barFrame(
                forWindowAXFrame: CGRect(x: 420, y: 350, width: 600, height: 505),
                contentSize: barSize,
                screens: [screen],
                primaryScreenHeight: 900
            )
            try assertEqual(nearDock.origin.y, 558, "底部空间不足时应自动贴到顶部外沿")

            // 3. 满屏窗口（AX y=25, h=835 -> AppKit y=40..875），上下外沿都不够 -> 落到窗口底部内沿 y = 40 + 14 = 54
            let full = QuickLookBarLayout.barFrame(
                forWindowAXFrame: CGRect(x: 0, y: 25, width: 1440, height: 835),
                contentSize: barSize,
                screens: [screen],
                primaryScreenHeight: 900
            )
            try assertEqual(full.origin.y, 54, "满屏时应落到窗口底部内沿安全区")
        }
    }
}
