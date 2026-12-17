import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import FinderRightKit

enum PrintTests {
    static func run() {
        runTest("打印参数：lpr 参数拼接、份数钳制、防选项注入与偏好记忆复位份数") {
            let defaults = PrintOptions()
            try assertEqual(
                defaults.lprArguments(for: "/tmp/-weird.pdf", fitToPage: false),
                ["-o", "ColorModel=RGB", "-o", "print-color-mode=color", "-o", "sides=one-sided", "/tmp/-weird.pdf"]
            )
            try assertEqual(
                defaults.lprArguments(for: "-relative.pdf", fitToPage: false, jobTitle: "AGENTS.md"),
                ["-T", "AGENTS.md", "-o", "ColorModel=RGB", "-o", "print-color-mode=color", "-o", "sides=one-sided", "./-relative.pdf"]
            )

            let custom = PrintOptions(
                printerID: "Canon_TS3600",
                paperSize: .a4,
                colorMode: .grayscale,
                copies: 150,
                duplex: .longEdge
            )
            try assertEqual(custom.normalizedCopies, PrintOptions.maxCopies)
            try assertEqual(
                custom.lprArguments(for: "/tmp/photo.png", fitToPage: true, jobTitle: "photo.png"),
                [
                    "-P", "Canon_TS3600",
                    "-#", "99",
                    "-T", "photo.png",
                    "-o", "media=A4",
                    "-o", "ColorModel=Gray", "-o", "print-color-mode=monochrome",
                    "-o", "sides=two-sided-long-edge",
                    "-o", "fit-to-page",
                    "/tmp/photo.png"
                ]
            )

            let persisted = custom.persistedPreferences
            try assertEqual(persisted.printerID, "Canon_TS3600")
            try assertEqual(persisted.paperSize, .a4)
            try assertEqual(persisted.colorMode, .grayscale)
            try assertEqual(persisted.duplex, .longEdge)
            try assertEqual(persisted.copies, 1, "保存的弹窗偏好份数应复位为 1")

            let zeroCopies = PrintOptions(copies: 0)
            try assertEqual(zeroCopies.normalizedCopies, 1)

            // 真实调用 /usr/bin/lpr 校验参数语法（指向不存在的队列与文件，绝不触发真实出纸，防止再次传入不支持的选项如 `--`）
            let lprCheckArgs = PrintOptions(printerID: "__finderright_no_such_printer__", paperSize: .a4, colorMode: .grayscale, copies: 2, duplex: .oneSided)
                .lprArguments(for: "/tmp/__finderright_missing_file__.pdf", fitToPage: false, jobTitle: "AGENTS.md")
            let lprRes = try ProcessRunner.run(executableURL: URL(fileURLWithPath: "/usr/bin/lpr"), arguments: lprCheckArgs, timeout: 5)
            try assertTrue(!lprRes.timedOut && lprRes.status != 0)
            try assertTrue(
                !lprRes.stderr.lowercased().contains("unknown option") && !lprRes.stderr.contains("未知选项"),
                "CUPS lpr 参数解析不得报未知选项，实际 stderr: \(lprRes.stderr)"
            )
        }

        runTest("打印判定：普通文件、文件夹、应用包、符号链接与分流路由") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }

            let pdf = dir.appendingPathComponent("report.pdf")
            let png = dir.appendingPathComponent("shot.png")
            let heic = dir.appendingPathComponent("photo.heic")
            let txt = dir.appendingPathComponent("notes.txt")
            let docx = dir.appendingPathComponent("plan.docx")
            let html = dir.appendingPathComponent("page.html")
            let dmg = dir.appendingPathComponent("installer.dmg")
            let appBundle = dir.appendingPathComponent("Demo.app", isDirectory: true)
            let folder = dir.appendingPathComponent("Folder", isDirectory: true)
            let missing = dir.appendingPathComponent("missing.pdf")

            try Data("%PDF-1.4".utf8).write(to: pdf)
            try Data([0x89, 0x50, 0x4E, 0x47]).write(to: png)
            try Data([0x00, 0x00, 0x00, 0x18]).write(to: heic)
            try Data("你好，打印测试\nSecond line".utf8).write(to: txt)
            try Data([0x50, 0x4B, 0x03, 0x04]).write(to: docx)
            try Data("<html><body>hi</body></html>".utf8).write(to: html)
            try Data([0x00, 0x01]).write(to: dmg)
            try FileManager.default.createDirectory(at: appBundle, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

            let linkToFile = dir.appendingPathComponent("link.pdf")
            let linkToFolder = dir.appendingPathComponent("link-folder")
            try FileManager.default.createSymbolicLink(at: linkToFile, withDestinationURL: pdf)
            try FileManager.default.createSymbolicLink(at: linkToFolder, withDestinationURL: folder)

            try assertTrue(PrintSupport.isPrintableForMenu(pdf))
            try assertTrue(PrintSupport.isPrintableOnDisk(pdf))
            try assertTrue(PrintSupport.isPrintableForMenu(docx))
            try assertTrue(PrintSupport.isPrintableForMenu(linkToFile))
            try assertTrue(PrintSupport.isPrintableOnDisk(linkToFile))

            try assertTrue(!PrintSupport.isPrintableForMenu(folder), "普通文件夹不应可打印")
            try assertTrue(!PrintSupport.isPrintableOnDisk(folder))
            try assertTrue(!PrintSupport.isPrintableForMenu(appBundle), ".app 应用包不应可打印")
            try assertTrue(!PrintSupport.isPrintableOnDisk(appBundle))
            try assertTrue(!PrintSupport.isPrintableForMenu(dmg), ".dmg 镜像不应可打印")
            try assertTrue(!PrintSupport.isPrintableForMenu(linkToFolder), "指向文件夹的符号链接不应可打印")
            try assertTrue(!PrintSupport.isPrintableOnDisk(linkToFolder))
            try assertTrue(!PrintSupport.isPrintableOnDisk(missing), "不存在的文件不应可打印")

            try assertEqual(PrintSupport.deliveryRoute(for: pdf), .directCUPS(fitToPage: false))
            try assertEqual(PrintSupport.deliveryRoute(for: png), .directCUPS(fitToPage: true))
            try assertEqual(PrintSupport.deliveryRoute(for: heic), .convertImageToPNG)
            try assertEqual(PrintSupport.deliveryRoute(for: txt), .renderTextToPDF)
            try assertEqual(PrintSupport.deliveryRoute(for: docx), .defaultApp)
            try assertEqual(PrintSupport.deliveryRoute(for: html), .defaultApp)
            try assertTrue(PrintSupport.deliveryRoute(for: pdf).supportsCustomOptions)
            try assertTrue(!PrintSupport.deliveryRoute(for: docx).supportsCustomOptions)

            // ≤10MB 二进制文件（如 .zip、.sqlite 或无扩展名二进制）不得误判为纯文本走乱码 PDF 渲染
            let zipFile = dir.appendingPathComponent("bundle.zip")
            let sqliteFile = dir.appendingPathComponent("data.sqlite")
            let rawBin = dir.appendingPathComponent("blob_no_ext")
            let utf16File = dir.appendingPathComponent("utf16.txt")
            try Data([0x50, 0x4B, 0x03, 0x04, 0x14, 0x00, 0x00, 0x00]).write(to: zipFile)
            try Data("SQLite format 3\0".utf8).write(to: sqliteFile)
            try Data([0x7F, 0x45, 0x4C, 0x46, 0x02, 0x01, 0x01, 0x00]).write(to: rawBin)
            try Data("UTF-16 文本".data(using: .utf16)!).write(to: utf16File)
            try assertEqual(PrintSupport.deliveryRoute(for: zipFile), .defaultApp)
            try assertEqual(PrintSupport.deliveryRoute(for: sqliteFile), .defaultApp)
            try assertEqual(PrintSupport.deliveryRoute(for: rawBin), .defaultApp)
            try assertEqual(PrintSupport.deliveryRoute(for: utf16File), .renderTextToPDF)

            // ProcessRunner 超时保护（SIGTERM/SIGKILL 及时返回 timedOut）
            let timedResult = try ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["5"],
                timeout: 0.2
            )
            try assertTrue(timedResult.timedOut, "超时子进程应被及时中止并标记 timedOut")
            let stdoutTimeout = try ProcessRunner.runCapturingStdout(
                executableURL: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["5"],
                timeout: 0.2
            )
            try assertTrue(stdoutTimeout.timedOut, "stdout 采集超时应及时返回 timedOut")

            // 多帧图片归一化应保留 allowMultiFrame: true 时的 EXIF 方向变换
            let rotatedTiff = dir.appendingPathComponent("rotated.tiff")
            let ctx = CGContext(
                data: nil, width: 20, height: 10, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            let cgImg = ctx.makeImage()!
            let dest = CGImageDestinationCreateWithURL(rotatedTiff as CFURL, UTType.tiff.identifier as CFString, 2, nil)!
            let exifProps: [CFString: Any] = [kCGImagePropertyOrientation: 6]
            CGImageDestinationAddImage(dest, cgImg, exifProps as CFDictionary)
            CGImageDestinationAddImage(dest, cgImg, exifProps as CFDictionary)
            try assertTrue(CGImageDestinationFinalize(dest))
            let imgSource = CGImageSourceCreateWithURL(rotatedTiff as CFURL, nil)!
            let normalized = try ClipboardFileContent.normalizedPNG(from: imgSource, allowMultiFrame: true)
            try assertEqual(normalized.width, 10, "EXIF orientation=6 应正确旋转宽高")
            try assertEqual(normalized.height, 20)
        }

        runTest("打印菜单：仅在有可用打印机且选中可打印文件时显示") {
            let enabled = Set(MenuFeatureCatalog.all.map(\.id))

            // 1. 无打印机：即使选中普通文件也不显示
            let noPrinterNodes = MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
                location: .items,
                selection: .singleFile(isTextEligible: true, isArchive: false, isPrintable: true),
                enabledFeatureIds: enabled,
                hasAvailablePrinters: false
            ))
            try assertTrue(!noPrinterNodes.contains(where: { $0.id == MenuFeatureCatalog.print }))

            // 2. 有打印机 + 选中可打印单文件：显示打印
            let singleFileNodes = MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
                location: .items,
                selection: .singleFile(isTextEligible: false, isArchive: false, isPrintable: true),
                enabledFeatureIds: enabled,
                hasAvailablePrinters: true
            ))
            let printNode = singleFileNodes.first(where: { $0.id == MenuFeatureCatalog.print })
            try assertTrue(printNode != nil)
            try assertEqual(printNode?.shortcutId, FinderKeyTakeover.printActionId)
            try assertEqual(
                FinderKeyTakeover.defaultShortcuts[FinderKeyTakeover.printActionId],
                ActionShortcut(key: "p", modifiers: 1 << 20),
                "打印默认快捷键应为 ⌘P"
            )
            try assertTrue(ServiceShortcuts.hasService(actionId: FinderKeyTakeover.printActionId))
            if case .action(let actionId, _) = printNode?.kind {
                try assertEqual(actionId, "printFiles")
            } else {
                throw TestFailure(message: "打印节点应为 action")
            }

            // 3. 有打印机 + 不可打印单文件（如 .app）或单文件夹或空白处/侧边栏：不显示
            for (loc, sel) in [
                (MenuTargetLocation.items, SelectionKind.singleFile(isTextEligible: false, isArchive: false, isPrintable: false)),
                (MenuTargetLocation.items, SelectionKind.singleFolder),
                (MenuTargetLocation.container, SelectionKind.empty),
                (MenuTargetLocation.sidebar, SelectionKind.empty),
                (MenuTargetLocation.items, SelectionKind.multiple(count: 2, hasRegularFiles: false, hasArchives: false, hasPrintableFiles: false))
            ] {
                let nodes = MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
                    location: loc,
                    selection: sel,
                    enabledFeatureIds: enabled,
                    hasAvailablePrinters: true
                ))
                try assertTrue(!nodes.contains(where: { $0.id == MenuFeatureCatalog.print }))
            }

            // 4. 有打印机 + 多选包含可打印文件：显示
            let multiNodes = MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
                location: .items,
                selection: .multiple(count: 2, hasRegularFiles: true, hasArchives: false, hasPrintableFiles: true),
                enabledFeatureIds: enabled,
                hasAvailablePrinters: true
            ))
            try assertTrue(multiNodes.contains(where: { $0.id == MenuFeatureCatalog.print }))

            // 5. 功能关闭时不显示
            let disabledNodes = MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
                location: .items,
                selection: .singleFile(isTextEligible: false, isArchive: false, isPrintable: true),
                enabledFeatureIds: enabled.subtracting([MenuFeatureCatalog.print]),
                hasAvailablePrinters: true
            ))
            try assertTrue(!disabledNodes.contains(where: { $0.id == MenuFeatureCatalog.print }))
        }

        runTest("打印配置：SharedConfig 持久化模式、打印机可用状态与弹窗偏好") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let url = dir.appendingPathComponent("settings.plist")

            let config = SharedConfig(fileURL: url)
            try assertTrue(config.isActionEnabled(MenuFeatureCatalog.print), "打印默认开启")
            try assertEqual(config.printMode, .system, "默认交由默认应用直接打印")
            try assertTrue(!config.hasAvailablePrinters)

            config.printMode = .dialog
            config.hasAvailablePrinters = true
            config.lastPrintOptions = PrintOptions(
                printerID: "Office_HP",
                paperSize: .letter,
                colorMode: .grayscale,
                copies: 5,
                duplex: .shortEdge
            )

            let reloaded = SharedConfig(fileURL: url)
            try assertEqual(reloaded.printMode, .dialog)
            try assertTrue(reloaded.hasAvailablePrinters)
            try assertEqual(reloaded.lastPrintOptions.printerID, "Office_HP")
            try assertEqual(reloaded.lastPrintOptions.paperSize, .letter)
            try assertEqual(reloaded.lastPrintOptions.colorMode, .grayscale)
            try assertEqual(reloaded.lastPrintOptions.duplex, .shortEdge)
            try assertEqual(reloaded.lastPrintOptions.copies, 1)
        }

        runTest("打印机能力解析：按型号识别纸张、色彩、双面并裁剪 lpr 参数") {
            // 1. 彩色单面喷墨机（类似 Canon TS3600）
            let canonOutput = """
            ColorModel/Color Mode: Gray *RGB
            cupsPrintQuality/Quality: Draft *Normal High
            PageSize/Media Size: 3.5x5 3.5x5.Fullbleed 4x6 4x6.Fullbleed 5x7 *A4 A5 B5 Legal Letter Custom.WIDTHxHEIGHT
            MediaType/MediaType: stationery *auto
            """
            let canon = PrinterCapabilities.parse(lpoptionsOutput: canonOutput)
            try assertTrue(canon.isDetected)
            try assertEqual(canon.defaultPaperSize, .a4)
            try assertEqual(canon.supportedPaperSizes, [.a4, .a5, .b5, .letter, .legal, .photo4x6, .photo5x7])
            try assertTrue(!canon.supportedPaperSizes.contains(.a3), "不支持 A3 时不应出现在列表")
            try assertEqual(canon.supportsColor, true)
            try assertTrue(canon.supportsColorSelection)
            try assertTrue(!canon.supportsDuplex, "无 Duplex 能力时不显示双面")
            try assertEqual(canon.supportedDuplexModes, [.oneSided])

            let unsupportedChoices = PrintOptions(
                printerID: "Canon_TS3600_series",
                paperSize: .a3,
                colorMode: .grayscale,
                copies: 2,
                duplex: .longEdge
            )
            let clamped = unsupportedChoices.clamped(to: canon)
            try assertEqual(clamped.paperSize, .auto, "不支持的纸张应回退为打印机默认")
            try assertEqual(clamped.duplex, .oneSided, "不支持双面时应回退为单面")
            try assertEqual(
                unsupportedChoices.lprArguments(for: "/tmp/a.pdf", fitToPage: false, capabilities: canon),
                [
                    "-P", "Canon_TS3600_series",
                    "-#", "2",
                    "-o", "ColorModel=Gray", "-o", "print-color-mode=monochrome",
                    "/tmp/a.pdf"
                ],
                "不支持的纸张与双面参数不应传给 lpr"
            )

            // 2. 黑白双面激光机（支持长边/短边双面，仅 Gray）
            let laserOutput = """
            PageSize/Media Size: iso_a4_210x297mm *na_letter_8.5x11in
            ColorModel/Color Mode: *Gray
            Duplex/2-Sided Printing: *None DuplexNoTumble DuplexTumble
            """
            let laser = PrinterCapabilities.parse(lpoptionsOutput: laserOutput)
            try assertTrue(laser.isDetected)
            try assertEqual(laser.defaultPaperSize, .letter)
            try assertEqual(laser.supportedPaperSizes, [.a4, .letter])
            try assertEqual(laser.supportsColor, false)
            try assertTrue(!laser.supportsColorSelection, "黑白机不应展示色彩切换")
            try assertTrue(laser.supportsDuplex)
            try assertEqual(laser.supportedDuplexModes, [.oneSided, .longEdge, .shortEdge])

            let laserOptions = PrintOptions(
                printerID: "Office_Laser",
                paperSize: .a4,
                colorMode: .color,
                copies: 1,
                duplex: .longEdge
            )
            try assertEqual(
                laserOptions.lprArguments(for: "/tmp/doc.pdf", fitToPage: false, capabilities: laser),
                [
                    "-P", "Office_Laser",
                    "-o", "media=iso_a4_210x297mm",
                    "-o", "sides=two-sided-long-edge",
                    "/tmp/doc.pdf"
                ],
                "黑白机不传 ColorModel，且保留驱动原始纸张 token"
            )

            // 3. 空输出或异常输出回退为 .unknown
            try assertEqual(PrinterCapabilities.parse(lpoptionsOutput: ""), .unknown)
            try assertTrue(!PrinterCapabilities.unknown.isDetected)
            try assertTrue(PrinterCapabilities.unknown.supportsColorSelection)
            try assertTrue(PrinterCapabilities.unknown.supportsDuplex)
        }

        runTest("快速搜索动作：打印仅在有打印机且含可打印文件时出现，并过滤混选文件夹") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }

            let pdf = dir.appendingPathComponent("doc.pdf")
            let folder = dir.appendingPathComponent("Sub", isDirectory: true)
            try Data("%PDF-1.4".utf8).write(to: pdf)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

            let allEnabled = Set(MenuFeatureCatalog.all.map(\.id))
            let withPrinter = QuickSearchActionSnapshot(enabledFeatureIds: allEnabled, hasAvailablePrinters: true)
            let withoutPrinter = QuickSearchActionSnapshot(enabledFeatureIds: allEnabled, hasAvailablePrinters: false)

            let mixedCtx = QuickSearchActionContext.selection([pdf, folder])
            let noPrinterIds = QuickSearchActionCatalog.available(context: mixedCtx, snapshot: withoutPrinter).map(\.id)
            try assertTrue(!noPrinterIds.contains(QuickSearchActionID.printFiles))

            let folderOnlyIds = QuickSearchActionCatalog.available(
                context: QuickSearchActionContext.selection([folder]),
                snapshot: withPrinter
            ).map(\.id)
            try assertTrue(!folderOnlyIds.contains(QuickSearchActionID.printFiles))

            let mixedIds = QuickSearchActionCatalog.available(context: mixedCtx, snapshot: withPrinter).map(\.id)
            try assertTrue(mixedIds.contains(QuickSearchActionID.printFiles))

            let planResult = QuickSearchActionCatalog.plan(
                actionId: QuickSearchActionID.printFiles,
                optionId: nil,
                context: mixedCtx,
                snapshot: withPrinter,
                terminalBundleId: "com.apple.Terminal"
            )
            switch planResult {
            case .success(let plan):
                let reqs = plan.ipcRequests()
                try assertEqual(reqs.count, 1)
                try assertEqual(reqs[0].action, "printFiles")
                try assertEqual(reqs[0].payload["items"]?.stringArrayValue, [pdf.standardizedFileURL.path])
            case .failure(let err):
                throw TestFailure(message: "预期构造打印计划成功，实际失败: \(err)")
            }
        }

        runTest("打印排版几何：方向自适应、缩放、边距、九宫格对齐、偏移与坐标翻转") {
            // 1. 横向图片在自动方向下应自动匹配横向 A4（842 × 595）
            let autoLandscape = PrintLayoutGeometry.compute(
                paperSize: .a4,
                contentSize: CGSize(width: 1600, height: 900),
                layout: PrintLayoutOptions()
            )
            try assertEqual(autoLandscape.resolvedOrientation, .landscape)
            try assertEqual(autoLandscape.pageSize, CGSize(width: 842, height: 595))
            try assertEqual(autoLandscape.marginPoints, 0)
            try assertTrue(abs(autoLandscape.drawRectTopOrigin.width - 842) < 0.01)
            try assertTrue(abs(autoLandscape.drawRectTopOrigin.height - 473.625) < 0.01)
            // 居中对称时顶原点与底原点 Y 应一致
            try assertTrue(abs(autoLandscape.drawRectTopOrigin.minY - autoLandscape.drawRectBottomOrigin.minY) < 0.01)

            // 2. 强制纵向 + 标准边距 + 自定义 50% + 左上对齐
            let topLeftLayout = PrintLayoutOptions(
                orientation: .portrait,
                scaleMode: .custom,
                scalePercent: 50,
                margin: .standard,
                alignment: .topLeft
            )
            let topLeftGeo = PrintLayoutGeometry.compute(
                paperSize: .a4,
                contentSize: CGSize(width: 595, height: 842),
                layout: topLeftLayout
            )
            try assertEqual(topLeftGeo.resolvedOrientation, .portrait)
            try assertEqual(topLeftGeo.marginPoints, 36)
            try assertTrue(abs(topLeftGeo.drawRectTopOrigin.minX - 36) < 0.01)
            try assertTrue(abs(topLeftGeo.drawRectTopOrigin.minY - 36) < 0.01)
            // 左上在 CoreGraphics 底原点坐标系中应贴近页面顶部（maxY = 842 - 36 = 806）
            try assertTrue(abs(topLeftGeo.drawRectBottomOrigin.maxY - (842 - 36)) < 0.01)

            // 3. 拖拽偏移（向右 10%，向下 20%）在顶/底原点坐标方向相反
            let shiftedLayout = PrintLayoutOptions(
                orientation: .portrait,
                scaleMode: .custom,
                scalePercent: 50,
                margin: .none,
                alignment: .center,
                offsetX: 0.1,
                offsetY: 0.2
            )
            let shifted = PrintLayoutGeometry.compute(
                paperSize: .a4,
                contentSize: CGSize(width: 595, height: 842),
                layout: shiftedLayout
            )
            let centered = PrintLayoutGeometry.compute(
                paperSize: .a4,
                contentSize: CGSize(width: 595, height: 842),
                layout: PrintLayoutOptions(orientation: .portrait, scaleMode: .custom, scalePercent: 50, margin: .none, alignment: .center)
            )
            try assertTrue(abs((shifted.drawRectTopOrigin.minX - centered.drawRectTopOrigin.minX) - 59.5) < 0.01)
            try assertTrue(abs((shifted.drawRectTopOrigin.minY - centered.drawRectTopOrigin.minY) - 168.4) < 0.01)
            try assertTrue(abs((shifted.drawRectBottomOrigin.minY - centered.drawRectBottomOrigin.minY) + 168.4) < 0.01)

            // 4. 填满页面 + 窄边距 + 无手动偏移时应裁切到内容框，产生偏移后裁切到整页
            let fillWithMargin = PrintLayoutGeometry.compute(
                paperSize: .a4,
                contentSize: CGSize(width: 1000, height: 500),
                layout: PrintLayoutOptions(orientation: .portrait, scaleMode: .fill, margin: .narrow)
            )
            try assertEqual(fillWithMargin.clipRectTopOrigin, fillWithMargin.contentBoundsTopOrigin)
            try assertEqual(fillWithMargin.clipRectBottomOrigin, fillWithMargin.contentBoundsBottomOrigin)

            let fillShifted = PrintLayoutGeometry.compute(
                paperSize: .a4,
                contentSize: CGSize(width: 1000, height: 500),
                layout: PrintLayoutOptions(orientation: .portrait, scaleMode: .fill, margin: .narrow, offsetX: 0.05)
            )
            try assertEqual(fillShifted.clipRectTopOrigin, CGRect(origin: .zero, size: fillShifted.pageSize))

            // 5. 纯文本默认边距应自动使用 36pt，且默认纵向；五档字号磅值递增
            let textGeo = PrintLayoutGeometry.compute(
                paperSize: .a4,
                contentSize: CGSize(width: 595, height: 842),
                layout: PrintLayoutOptions(),
                isText: true
            )
            try assertEqual(textGeo.marginPoints, 36)
            try assertEqual(textGeo.resolvedOrientation, .portrait)
            try assertEqual(PrintTextFontSize.allCases.map(\.points), [8.0, 9.0, 10.5, 12.0, 14.0])

            // 6. 中心轻吸附
            let snapped = PrintLayoutGeometry.snapNormalizedOffset(rawX: 0.01, rawY: -0.05)
            try assertEqual(snapped.x, 0)
            try assertTrue(snapped.snappedX)
            try assertTrue(!snapped.snappedY)
            try assertTrue(abs(snapped.y + 0.05) < 0.0001)
        }

        runTest("打印页码解析与旧版配置兼容：范围校验、向后兼容与 PDF 直通判定") {
            // 1. 页码范围解析
            try assertEqual(PrintPageRangeParser.parse("1-3, 5, 7-8", totalPages: 10), .success([1, 2, 3, 5, 7, 8]))
            try assertEqual(PrintPageRangeParser.parse("5、1~2，5", totalPages: 6), .success([1, 2, 5]))
            try assertEqual(PrintPageRangeParser.parse("2 4 6", totalPages: 6), .success([2, 4, 6]))
            try assertEqual(PrintPageRangeParser.parse("   ", totalPages: 5), .failure(.empty))
            try assertEqual(PrintPageRangeParser.parse("5-2", totalPages: 5), .failure(.reversedRange))
            try assertEqual(PrintPageRangeParser.parse("1-8", totalPages: 5), .failure(.outOfRange(maxPage: 5)))
            try assertEqual(PrintPageRangeParser.parse("1, abc", totalPages: 5), .failure(.invalidSyntax))
            try assertEqual(PrintPageRangeParser.parse("1,,2", totalPages: 5), .failure(.invalidSyntax))

            // 2. 旧版 PrintOptions JSON（不含 layout）反序列化兼容
            let legacyJSON = #"{"printerID":"HP_Office","paperSize":"A4","colorMode":"grayscale","copies":3,"duplex":"two-sided-long-edge"}"#
            let decoded = try JSONDecoder().decode(PrintOptions.self, from: Data(legacyJSON.utf8))
            try assertEqual(decoded.printerID, "HP_Office")
            try assertEqual(decoded.paperSize, .a4)
            try assertEqual(decoded.colorMode, .grayscale)
            try assertEqual(decoded.duplex, .longEdge)
            try assertEqual(decoded.layout, PrintLayoutOptions())

            // 3. 偏好记忆保留常规排版但复位拖拽偏移与份数
            let edited = PrintOptions(
                printerID: "HP_Office",
                paperSize: .a4,
                colorMode: .color,
                copies: 4,
                duplex: .oneSided,
                layout: PrintLayoutOptions(
                    orientation: .landscape,
                    scaleMode: .custom,
                    scalePercent: 75,
                    margin: .narrow,
                    alignment: .topRight,
                    offsetX: 0.15,
                    offsetY: -0.2,
                    textFontSize: .large
                )
            )
            let saved = edited.persistedPreferences
            try assertEqual(saved.copies, 1)
            try assertEqual(saved.layout.orientation, .landscape)
            try assertEqual(saved.layout.scaleMode, .custom)
            try assertEqual(saved.layout.scalePercent, 75)
            try assertEqual(saved.layout.margin, .narrow)
            try assertEqual(saved.layout.alignment, .topRight)
            try assertEqual(saved.layout.textFontSize, .large)
            try assertEqual(saved.layout.offsetX, 0)
            try assertEqual(saved.layout.offsetY, 0)

            // 4. PDF 直通与合成判定
            let defaultOpts = PrintOptions()
            try assertTrue(!defaultOpts.needsPDFSynthesis(for: .directCUPS(fitToPage: false), hasCustomPageSelection: false))
            try assertTrue(defaultOpts.needsPDFSynthesis(for: .directCUPS(fitToPage: false), hasCustomPageSelection: true))
            try assertTrue(PrintOptions(paperSize: .photo4x6).needsPDFSynthesis(for: .directCUPS(fitToPage: false), hasCustomPageSelection: false))
            try assertTrue(edited.needsPDFSynthesis(for: .directCUPS(fitToPage: false), hasCustomPageSelection: false))
            try assertTrue(defaultOpts.needsPDFSynthesis(for: .directCUPS(fitToPage: true), hasCustomPageSelection: false))
            try assertTrue(defaultOpts.needsPDFSynthesis(for: .convertImageToPNG, hasCustomPageSelection: false))
            try assertTrue(defaultOpts.needsPDFSynthesis(for: .renderTextToPDF, hasCustomPageSelection: false))
            try assertTrue(!edited.needsPDFSynthesis(for: .defaultApp, hasCustomPageSelection: true))
        }
    }
}
