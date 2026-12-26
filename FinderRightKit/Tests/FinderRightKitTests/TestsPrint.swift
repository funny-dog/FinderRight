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

        runTest("打印纸张类型：厂商介质名称、类型和质量同时传参，切换打印机后不沿用无效选项") {
            var canon = PrinterCapabilities.parse(lpoptionsOutput: """
            PageSize/Size: *A4 4x6
            MediaType/MediaType: com.canon-mtgr stationery photographic *auto photographic
            cupsPrintQuality/Quality: Draft *Normal High
            """)
            canon.loadDriverDetails(ppd: """
            *zh_CN.MediaType com.canon-mtgr/高级光面照片纸 II: ""
            *MediaType com.canon-mtgr/Photo Paper Plus Glossy II: ""
            *MediaType unavailable/Other: ""
            """, language: "zh_CN")
            try assertEqual(canon.mediaTypes, ["com.canon-mtgr", "stationery", "photographic", "auto"])
            try assertEqual(canon.mediaTypeNames, ["com.canon-mtgr": "高级光面照片纸 II"])
            let options = PrintOptions(paperSize: .photo4x6, mediaType: "com.canon-mtgr", quality: .high)
            let saved = try JSONEncoder().encode(options.persistedPreferences)
            try assertEqual(try JSONDecoder().decode(PrintOptions.self, from: saved).mediaType, "com.canon-mtgr")
            try assertEqual(options.lprArguments(for: "/a.pdf", fitToPage: false, capabilities: canon),
                            ["-o", "media=4x6", "-o", "MediaType=com.canon-mtgr", "-o", "cupsPrintQuality=High", "/a.pdf"])
            let ipp = PrinterCapabilities.parse(lpoptionsOutput: "media-type/Type: *stationery photographic")
            try assertNil(options.clamped(to: ipp).mediaType)
            try assertEqual(options.lprArguments(for: "/a.pdf", fitToPage: false, capabilities: ipp), ["/a.pdf"])
            try assertEqual(PrintOptions(mediaType: "photographic").lprArguments(for: "/a.pdf", fitToPage: false, capabilities: ipp),
                            ["-o", "media-type=photographic", "/a.pdf"])
            let legacy = try JSONDecoder().decode(PrintOptions.self, from: Data("{}".utf8))
            try assertNil(legacy.mediaType)
            try assertEqual(legacy.lprArguments(for: "/a.pdf", fitToPage: false, capabilities: canon), ["/a.pdf"])
            try assertTrue(PrinterCapabilities.unknown.mediaTypes.isEmpty)
        }

        runTest("打印质量：按驱动提供的档位传参，兼容旧偏好与切换打印机") {
            let canon = PrinterCapabilities.parse(lpoptionsOutput: "cupsPrintQuality/Quality: Draft *Normal High")
            try assertEqual(canon.selectableQualities, [.auto, .draft, .normal, .high])
            let old = try JSONDecoder().decode(PrintOptions.self, from: Data("{}".utf8))
            try assertEqual(old.quality, .auto)
            try assertEqual(old.lprArguments(for: "/a.pdf", fitToPage: false, capabilities: canon), ["/a.pdf"])
            for (quality, token) in [(PrintQuality.draft, "Draft"), (.normal, "Normal"), (.high, "High")] {
                let opts = PrintOptions(quality: quality)
                try assertEqual(opts.lprArguments(for: "/a.pdf", fitToPage: false, capabilities: canon),
                                ["-o", "cupsPrintQuality=\(token)", "/a.pdf"])
                let data = try JSONEncoder().encode(opts.persistedPreferences)
                try assertEqual(try JSONDecoder().decode(PrintOptions.self, from: data).quality, quality)
            }
            let ipp = PrinterCapabilities.parse(lpoptionsOutput: "print-quality/Quality: *4 5")
            try assertEqual(ipp.selectableQualities, [.auto, .normal, .high])
            try assertEqual(PrintOptions(quality: .high).lprArguments(for: "/a.pdf", fitToPage: false, capabilities: ipp),
                            ["-o", "print-quality=5", "/a.pdf"])
            let draft = PrintOptions(quality: .draft)
            try assertEqual(draft.clamped(to: ipp).quality, .auto)
            try assertEqual(draft.lprArguments(for: "/a.pdf", fitToPage: false, capabilities: ipp), ["/a.pdf"])
            try assertEqual(PrinterCapabilities.unknown.selectableQualities, [.auto])
        }

        runTest("打印机选项：自定义纸型与质量、无边距、份数上限和探测失败") {
            let full = CGRect(x: 0, y: 0, width: 288, height: 432)
            let metrics = PrintPaperMetrics(pageSize: full.size, printableRect: full)
            var caps = PrinterCapabilities.parse(lpoptionsOutput: """
            PageSize/Size: 4x6 *4x6.Fullbleed Label-X Custom.WIDTHxHEIGHT
            Quality/Quality: Fast *Normal PhotoMax
            """, paperMetrics: ["4x6.Fullbleed": metrics, "Label-X": metrics])
            caps.loadDriverDetails(ppd: """
            *cupsMaxCopies: 3
            *zh_CN.Quality PhotoMax/照片精细: ""
            """, language: "zh_CN")
            try assertEqual(caps.supportedPaperSizes.map(\.rawValue), ["4x6", "4x6.Fullbleed", "Label-X"])
            try assertEqual(caps.defaultPaperSize?.rawValue, "4x6.Fullbleed")
            try assertEqual(caps.paperMetrics(for: .auto), metrics)
            try assertEqual(caps.selectableQualities.map(\.rawValue), ["auto", "Fast", "normal", "PhotoMax"])
            let quality = PrintQuality(rawValue: "PhotoMax")
            try assertEqual(caps.qualityNames[quality], "照片精细")
            try assertNil(caps.supportsColor)
            let opts = PrintOptions(paperSize: PrintPaperSize(rawValue: "Label-X"), quality: quality, copies: 8, duplex: .longEdge)
            let decoded = try JSONDecoder().decode(PrintOptions.self, from: JSONEncoder().encode(opts))
            try assertEqual(decoded, opts)
            try assertEqual(opts.clamped(to: caps).copies, 3)
            try assertEqual(opts.lprArguments(for: "/f", fitToPage: false, capabilities: caps),
                            ["-#", "3", "-o", "media=Label-X", "-o", "Quality=PhotoMax", "/f"])
            let unknown = PrinterCapabilities.unknown
            try assertEqual(unknown.selectablePaperSizes, [.auto])
            try assertEqual(opts.clamped(to: unknown).paperSize, .auto)
            try assertEqual(opts.clamped(to: unknown).quality, .auto)
            try assertEqual(opts.lprArguments(for: "/f", fitToPage: false, capabilities: unknown), ["-#", "8", "/f"])
        }

        runTest("打印机能力解析：按型号识别纸张、色彩、双面并裁剪 lpr 参数") {
            // 1. 彩色单面喷墨机（类似 Canon TS3600）
            let canonOutput = """
            ColorModel/Color Mode: Gray *RGB
            cupsPrintQuality/Quality: Draft *Normal High
            PageSize/Media Size: 3.5x5 3.5x5.Fullbleed 4x6 4x6.Fullbleed 5x5 5x5.Fullbleed 5x7 *A4 A5 B5 Legal Letter Custom.WIDTHxHEIGHT
            MediaType/MediaType: stationery *auto
            """
            let canon = PrinterCapabilities.parse(lpoptionsOutput: canonOutput)
            try assertTrue(canon.isDetected)
            try assertEqual(canon.defaultPaperSize, .a4)
            try assertEqual(canon.supportedPaperSizes, [.a4, .a5, .b5, .letter, .legal, .photo3_5x5, .photo4x6, .photo5x5, .photo5x7])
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
            try assertTrue(!PrinterCapabilities.unknown.supportsColorSelection)
            try assertTrue(!PrinterCapabilities.unknown.supportsDuplex)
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

            // 7. 自定义缩放物理尺寸（mm）反算与宽高自适应
            let photoSize = CGSize(width: 1600, height: 900)
            let byWidthPct = PrintLayoutGeometry.scalePercent(
                forTargetMillimeters: 160,
                axis: .width,
                paperSize: .a4,
                contentSize: photoSize,
                layout: PrintLayoutOptions(orientation: .auto, scaleMode: .custom, margin: .none)
            )
            try assertTrue(byWidthPct != nil)
            let byWidthGeo = PrintLayoutGeometry.compute(
                paperSize: .a4,
                contentSize: photoSize,
                layout: PrintLayoutOptions(orientation: .auto, scaleMode: .custom, scalePercent: byWidthPct!, margin: .none)
            )
            try assertTrue(abs(byWidthGeo.drawSizeMillimeters.width - 160) < 0.1, "目标宽度应为 160mm，实际: \(byWidthGeo.drawSizeMillimeters.width)")
            try assertTrue(abs(byWidthGeo.drawSizeMillimeters.height - 90) < 0.1, "高度应等比自适应为 90mm，实际: \(byWidthGeo.drawSizeMillimeters.height)")

            let byHeightPct = PrintLayoutGeometry.scalePercent(
                forTargetMillimeters: 100,
                axis: .height,
                paperSize: .a4,
                contentSize: photoSize,
                layout: PrintLayoutOptions(orientation: .portrait, scaleMode: .custom, margin: .standard)
            )
            try assertTrue(byHeightPct != nil)
            let byHeightGeo = PrintLayoutGeometry.compute(
                paperSize: .a4,
                contentSize: photoSize,
                layout: PrintLayoutOptions(orientation: .portrait, scaleMode: .custom, scalePercent: byHeightPct!, margin: .standard)
            )
            try assertTrue(abs(byHeightGeo.drawSizeMillimeters.height - 100) < 0.1, "目标高度应为 100mm，实际: \(byHeightGeo.drawSizeMillimeters.height)")
            try assertTrue(abs(byHeightGeo.drawSizeMillimeters.width - (100 * 16.0 / 9.0)) < 0.15, "宽度应等比自适应")

            // 8. 小尺寸（如 25mm 宽证件照）允许低于 20% 缩放，越界输入钳制到 5...200，非法输入返回 nil
            let smallPct = PrintLayoutGeometry.scalePercent(
                forTargetMillimeters: 25,
                axis: .width,
                paperSize: .a4,
                contentSize: CGSize(width: 595, height: 842),
                layout: PrintLayoutOptions(orientation: .portrait, scaleMode: .custom, margin: .none)
            )
            try assertTrue(smallPct != nil && smallPct! < 20 && smallPct! > 5, "25mm 宽应允许低于 20% 缩放，实际: \(String(describing: smallPct))")
            let tooLargePct = PrintLayoutGeometry.scalePercent(
                forTargetMillimeters: 1000,
                axis: .width,
                paperSize: .a4,
                contentSize: CGSize(width: 595, height: 842),
                layout: PrintLayoutOptions(orientation: .portrait, scaleMode: .custom, margin: .none)
            )
            try assertEqual(tooLargePct, PrintLayoutOptions.maxScalePercent)
            let tooSmallPct = PrintLayoutGeometry.scalePercent(
                forTargetMillimeters: 1,
                axis: .width,
                paperSize: .a4,
                contentSize: CGSize(width: 595, height: 842),
                layout: PrintLayoutOptions(orientation: .portrait, scaleMode: .custom, margin: .none)
            )
            try assertEqual(tooSmallPct, PrintLayoutOptions.minScalePercent)
            try assertEqual(
                PrintLayoutGeometry.scalePercent(
                    forTargetMillimeters: 0,
                    axis: .width,
                    paperSize: .a4,
                    contentSize: photoSize,
                    layout: PrintLayoutOptions()
                ),
                nil
            )

            try assertEqual(PrintLayoutGeometry.formatMillimeters(210.0), "210")
            try assertEqual(PrintLayoutGeometry.formatMillimeters(148.54), "148.5")
            try assertEqual(PrintLayoutGeometry.parseMillimeters(" 120.5 mm "), 120.5)
            try assertEqual(PrintLayoutGeometry.parseMillimeters("88．5"), 88.5)
            try assertEqual(PrintLayoutGeometry.parseMillimeters("-10"), nil)
            try assertEqual(PrintLayoutGeometry.parseMillimeters("abc"), nil)
            try assertEqual(PrintLayoutOptions(scaleMode: .custom, scalePercent: 47.643).normalizedScalePercent, 47.64)
        }

        runTest("打印排版几何：4×6 适应、毫米尺寸和拖拽均按驱动可打印区域定位") {
            let paper = PrintPaperSize.photo4x6
            let area = CGRect(origin: .zero, size: paper.pdfPageSize).insetBy(dx: 9.6378, dy: 14.1732)
            var layout = PrintLayoutOptions(orientation: .portrait)
            layout.paperMetrics = PrintPaperMetrics(pageSize: paper.pdfPageSize, printableRect: area)
            let fit = PrintLayoutGeometry.compute(paperSize: paper, contentSize: paper.pdfPageSize, layout: layout)
            try assertEqual(fit.pageSize, CGSize(width: 288, height: 432))
            try assertTrue(abs(fit.drawSizeMillimeters.height - 142.2) < 0.01)
            try assertTrue(abs(fit.drawSizeMillimeters.width - 94.8) < 0.01)

            let image = CGSize(width: 856, height: 540)
            layout.scaleMode = .custom
            layout.margin = .none
            layout.scalePercent = PrintLayoutGeometry.scalePercent(
                forTargetMillimeters: 85.6, axis: .width, paperSize: paper, contentSize: image, layout: layout
            ) ?? 0
            for dx in [-1.0, 1.0] {
                for dy in [-1.0, 1.0] {
                    layout.offsetX = dx
                    layout.offsetY = dy
                    let g = PrintLayoutGeometry.compute(paperSize: paper, contentSize: image, layout: layout)
                    let rect = g.drawRectTopOrigin
                    try assertTrue(abs(g.drawSizeMillimeters.width - 85.6) < 0.01)
                    try assertTrue(abs(dx < 0 ? rect.minX - area.minX : rect.maxX - area.maxX) < 0.001)
                    try assertTrue(abs(dy < 0 ? rect.minY - area.minY : rect.maxY - area.maxY) < 0.001)
                    try assertTrue(abs(g.drawRectBottomOrigin.minY - (432 - rect.maxY)) < 0.001)
                    try assertTrue(area.insetBy(dx: -0.001, dy: -0.001).contains(g.drawRectBottomOrigin))
                    try assertTrue(abs(g.effectiveOffset.x) < 0.05 && abs(g.effectiveOffset.y) < 0.3)
                }
            }
            try assertNil(layout.persistedPreferences.paperMetrics)
        }

        runTest("打印排版几何：4×6 横向、不对称边距、缺失驱动数据及默认纸型") {
            let paper = PrintPaperSize.photo4x6
            let image = CGSize(width: 600, height: 400)
            var layout = PrintLayoutOptions(alignment: .topLeft)
            layout.paperMetrics = PrintPaperMetrics(pageSize: paper.pdfPageSize, printableRect: CGRect(x: 8, y: 12, width: 270, height: 400))
            let landscape = PrintLayoutGeometry.compute(paperSize: paper, contentSize: image, layout: layout)
            try assertEqual(landscape.pageSize, CGSize(width: 432, height: 288))
            try assertEqual(landscape.clipRectTopOrigin, CGRect(x: 12, y: 10, width: 400, height: 270))
            try assertEqual(landscape.clipRectBottomOrigin, CGRect(x: 12, y: 8, width: 400, height: 270))
            try assertEqual(landscape.drawRectTopOrigin.origin, CGPoint(x: 12, y: 10))
            layout.margin = .standard
            let text = PrintLayoutGeometry.compute(paperSize: paper, contentSize: image, layout: layout, isText: true)
            try assertEqual(text.contentBoundsTopOrigin, CGRect(x: 36, y: 36, width: 216, height: 360))
            var options = PrintOptions()
            let caps = PrinterCapabilities.parse(lpoptionsOutput: "PageSize/Media Size: *4x6 4x6.Fullbleed A4")
            options.layout.paperMetrics = caps.paperMetrics(for: .auto)
            let fallback = PrintLayoutGeometry.compute(paperSize: paper, contentSize: image, layout: options.layout)
            try assertEqual(fallback.clipRectTopOrigin, CGRect(x: 18, y: 18, width: 396, height: 252))
            try assertTrue(options.needsPDFSynthesis(for: .directCUPS(fitToPage: false)))
        }

        runTest("打印排版几何：按打印机和纸型匹配实际尺寸，区分同尺寸无边距变体") {
            var caps = PrinterCapabilities.parse(lpoptionsOutput: "PageSize: A3 A4 A5 *B5 Letter Legal 3.5x5 4x6 4x6.Fullbleed 5x5 5x7")
            let b5 = PrintPaperMetrics(pageSize: CGSize(width: 515.91, height: 728.50),
                                       printableRect: CGRect(x: 10, y: 14, width: 495.91, height: 700.50))
            caps.paperMetricsByToken["B5"] = b5
            try assertEqual(caps.paperMetrics(for: .auto), b5)
            let full = CGRect(origin: .zero, size: PrintPaperSize.photo4x6.pdfPageSize)
            caps.paperMetricsByToken["4x6.Fullbleed"] = PrintPaperMetrics(pageSize: full.size, printableRect: full)
            try assertEqual(caps.paperMetrics(for: .photo4x6).printableRect, full.insetBy(dx: 18, dy: 18))
            var other = PrinterCapabilities.parse(lpoptionsOutput: "PageSize: *4x6.Fullbleed 4x6 B5")
            other.paperMetricsByToken["4x6.Fullbleed"] = caps.paperMetricsByToken["4x6.Fullbleed"]
            try assertEqual(other.paperMetrics(for: .auto).printableRect, full)
            try assertTrue(other.paperMetrics(for: .b5) != b5)
            for paper in caps.supportedPaperSizes {
                guard let token = caps.rawPaperTokens[paper] else { throw TestFailure(message: "缺少介质名") }
                if paper != .b5 {
                    let bounds = CGRect(origin: .zero, size: paper.pdfPageSize)
                    caps.paperMetricsByToken[token] = PrintPaperMetrics(pageSize: bounds.size, printableRect: bounds.insetBy(dx: 9, dy: 14))
                }
                let metrics = caps.paperMetrics(for: paper)
                var layout = PrintLayoutOptions(orientation: .portrait, alignment: .bottomRight, offsetX: 1, offsetY: 1)
                layout.paperMetrics = metrics
                let g = PrintLayoutGeometry.compute(paperSize: paper, contentSize: CGSize(width: 600, height: 900), layout: layout)
                try assertEqual(g.pageSize, metrics.pageSize)
                try assertEqual(g.clipRectTopOrigin, metrics.printableRect)
                try assertTrue(metrics.printableRect.insetBy(dx: -0.001, dy: -0.001).contains(g.drawRectTopOrigin))
                let text = PrintLayoutGeometry.compute(paperSize: paper, contentSize: paper.pdfPageSize, layout: layout, isText: true)
                try assertEqual(text.contentBoundsTopOrigin, CGRect(origin: .zero, size: metrics.pageSize).insetBy(dx: 36, dy: 36))
                let decoded = try JSONDecoder().decode(PrintLayoutOptions.self, from: JSONEncoder().encode(layout))
                try assertNil(decoded.paperMetrics)
            }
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
