import Foundation
import AppKit
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers
import FinderRightKit

private func L(_ key: String) -> String { NSLocalizedString(key, comment: "print") }

private enum PrintPreparationError: Error {
    case binaryFallback
}

/// 为 CUPS `lpr` 准备临时渲染文件（HEIC/WebP 转 PNG、纯文本转多页 UTF-8 PDF）。
enum PrintDocumentPreparer {

    /// 用 ImageIO 把 HEIC / WebP / BMP 等图片按 EXIF 方向归一化为临时 PNG（含 40M 像素保护）。
    static func convertImageToTemporaryPNG(sourceURL: URL, in scratchDir: URL) throws -> URL {
        guard let source = CGImageSourceCreateWithURL(
            sourceURL as CFURL,
            [kCGImageSourceShouldCache: false] as CFDictionary
        ) else {
            throw NSError(domain: "com.finderright.print", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: L("无法读取图片内容")])
        }
        let pngData = try ClipboardFileContent.normalizedPNG(from: source, allowMultiFrame: true).data
        let outputURL = scratchDir.appendingPathComponent("\(UUID().uuidString).png")
        try pngData.write(to: outputURL, options: .atomic)
        return outputURL
    }

    /// 读取纯文本并按指定纸张尺寸渲染为支持中英文的临时多页 PDF，避免 `lpr` 直接打印中文纯文本乱码。
    static func renderTextToTemporaryPDF(sourceURL: URL, pageSize: CGSize, in scratchDir: URL) throws -> URL {
        let text: String
        switch FileContentReader.readText(from: sourceURL, maxBytes: PrintSupport.maxTextRenderBytes) {
        case .success(let content):
            text = content
        case .binaryFile:
            throw PrintPreparationError.binaryFallback
        case .notRegularFile, .fileTooLarge, .readFailed:
            throw NSError(domain: "com.finderright.print", code: 5,
                          userInfo: [NSLocalizedDescriptionKey: L("无法读取文本内容")])
        }

        let outputURL = scratchDir.appendingPathComponent("\(UUID().uuidString).pdf")
        var mediaBox = CGRect(origin: .zero, size: pageSize)
        guard let pdfContext = CGContext(outputURL as CFURL, mediaBox: &mediaBox, nil) else {
            throw NSError(domain: "com.finderright.print", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: L("无法创建临时打印 PDF")])
        }

        let margin: CGFloat = 44
        let contentRect = mediaBox.insetBy(dx: margin, dy: margin)
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineBreakMode = .byWordWrapping
        paragraphStyle.lineSpacing = 3

        let font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        let attributed = NSAttributedString(
            string: text.isEmpty ? " " : text,
            attributes: [
                .font: font,
                .foregroundColor: NSColor.black,
                .paragraphStyle: paragraphStyle
            ]
        )

        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        let totalLength = attributed.length
        var currentIndex = 0
        var pageCount = 0
        let maxPages = 500

        while currentIndex < totalLength && pageCount < maxPages {
            pdfContext.beginPDFPage(nil)
            pdfContext.textMatrix = .identity

            let path = CGPath(rect: contentRect, transform: nil)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: currentIndex, length: 0), path, nil)
            CTFrameDraw(frame, pdfContext)

            let visibleRange = CTFrameGetVisibleStringRange(frame)
            pdfContext.endPDFPage()
            pageCount += 1

            if visibleRange.length <= 0 {
                break
            }
            currentIndex += visibleRange.length
        }

        pdfContext.closePDF()
        return outputURL
    }
}

// MARK: - 打印

extension FinderRightService {

    static let printQueue = DispatchQueue(label: "com.finderright.app.print", qos: .userInitiated)

    func printFiles(_ req: IPCRequest) -> IPCResponse {
        SharedConfig.shared.reload()
        guard SharedConfig.shared.isActionEnabled(MenuFeatureCatalog.print) else {
            return IPCResponse(id: req.id, success: false, message: L("此功能已关闭，请在设置中启用"))
        }
        guard let rawItems = req.payload["items"]?.stringArrayValue, !rawItems.isEmpty else {
            return IPCResponse(id: req.id, success: false, message: L("没有可打印的文件"))
        }

        let printableURLs = resolvePrintableURLs(from: rawItems)
        guard !printableURLs.isEmpty else {
            return IPCResponse(id: req.id, success: false, message: L("所选项目中没有可打印的文件"))
        }

        let printers = PrinterService.queryPrinters()
        SharedConfig.shared.hasAvailablePrinters = !printers.isEmpty
        guard !printers.isEmpty else {
            return IPCResponse(id: req.id, success: false, message: L("当前没有可用的打印机，请在系统设置中添加打印机"))
        }

        switch SharedConfig.shared.printMode {
        case .system:
            guard Self.runGuarded(on: Self.printQueue, work: { [weak self] in
                self?.executeDefaultAppPrint(urls: printableURLs)
            }) else {
                return Self.exitInProgressResponse(req)
            }
            return IPCResponse(id: req.id, success: true, message: "ok")

        case .dialog:
            DispatchQueue.main.async {
                PrintDialogController.shared.show(
                    files: printableURLs,
                    printers: printers,
                    service: self
                )
            }
            return IPCResponse(id: req.id, success: true, message: "ok")
        }
    }

    /// 过滤出合法且可打印的磁盘文件 URL（自动跳过混选中的文件夹与不可打印包）
    func resolvePrintableURLs(from rawPaths: [String]) -> [URL] {
        var seen = Set<String>()
        var result: [URL] = []
        for raw in rawPaths {
            let expanded = (raw as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded).standardizedFileURL
            guard seen.insert(url.path).inserted else { continue }
            guard isPathAllowed(url.path, role: .source) else {
                serviceLog("打印源路径越界被拦截: \(url.path)")
                continue
            }
            guard PrintSupport.isPrintableOnDisk(url) else { continue }
            result.append(url)
        }
        return result
    }

    /// 模式 A：交由各文件对应的默认应用直接打印（等同在访达按 ⌘P）
    func executeDefaultAppPrint(urls: [URL]) {
        let (sent, failures) = dispatchToDefaultApplications(urls: urls)
        recordPrintResult(
            urls: urls,
            sentCount: sent,
            failures: failures,
            successMessage: sent == 1
                ? L("已发送到默认应用打印")
                : String(format: L("已发送 %d 个文件到默认应用打印"), sent)
        )
    }

    /// 模式 B：按弹窗设置的参数打印（PDF / 图片 / 纯文本经 CUPS `lpr`，专有格式交由默认应用）
    func executeCustomPrint(
        urls: [URL],
        options: PrintOptions,
        capabilities: PrinterCapabilities? = nil,
        printerDisplayName: String?,
        savePreferences: Bool = true
    ) {
        if savePreferences {
            SharedConfig.shared.lastPrintOptions = options
        }

        guard Self.runGuarded(on: Self.printQueue, work: { [weak self] in
            self?.runCustomPrintBatch(
                urls: urls,
                options: options,
                capabilities: capabilities,
                printerDisplayName: printerDisplayName
            )
        }) else {
            Self.reportExitInProgress()
            return
        }
    }

    private func runCustomPrintBatch(
        urls: [URL],
        options: PrintOptions,
        capabilities: PrinterCapabilities?,
        printerDisplayName: String?
    ) {
        let scratchDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("finderright-print-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: scratchDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratchDir) }

        var sentViaCUPS = 0
        var defaultAppURLs: [URL] = []
        var failures: [(name: String, reason: String)] = []

        for url in urls {
            let name = url.lastPathComponent
            guard isPathAllowed(url.path, role: .source), PrintSupport.isPrintableOnDisk(url) else {
                failures.append((name, L("文件不存在或无法打印")))
                continue
            }

            let route = PrintSupport.deliveryRoute(for: url)
            switch route {
            case .directCUPS(let fitToPage):
                do {
                    try submitToLPR(fileURL: url, options: options, capabilities: capabilities, fitToPage: fitToPage)
                    sentViaCUPS += 1
                } catch {
                    failures.append((name, error.localizedDescription))
                }

            case .convertImageToPNG:
                do {
                    let tempPNG = try PrintDocumentPreparer.convertImageToTemporaryPNG(sourceURL: url, in: scratchDir)
                    defer { try? FileManager.default.removeItem(at: tempPNG) }
                    try submitToLPR(fileURL: tempPNG, options: options, capabilities: capabilities, fitToPage: true)
                    sentViaCUPS += 1
                } catch {
                    failures.append((name, error.localizedDescription))
                }

            case .renderTextToPDF:
                do {
                    let effectivePaper = options.paperSize == .auto
                        ? (capabilities?.defaultPaperSize ?? .a4)
                        : options.paperSize
                    let tempPDF = try PrintDocumentPreparer.renderTextToTemporaryPDF(
                        sourceURL: url,
                        pageSize: effectivePaper.pdfPageSize,
                        in: scratchDir
                    )
                    defer { try? FileManager.default.removeItem(at: tempPDF) }
                    try submitToLPR(fileURL: tempPDF, options: options, capabilities: capabilities, fitToPage: false)
                    sentViaCUPS += 1
                } catch PrintPreparationError.binaryFallback {
                    defaultAppURLs.append(url)
                } catch {
                    failures.append((name, error.localizedDescription))
                }

            case .defaultApp:
                defaultAppURLs.append(url)
            }
        }

        var sentViaDefaultApp = 0
        if !defaultAppURLs.isEmpty {
            let (sent, appFailures) = dispatchToDefaultApplications(urls: defaultAppURLs)
            sentViaDefaultApp = sent
            failures.append(contentsOf: appFailures)
        }

        let totalSent = sentViaCUPS + sentViaDefaultApp
        let successMessage: String
        if sentViaCUPS > 0 && sentViaDefaultApp > 0 {
            successMessage = String(format: L("已发送 %d 个文件打印（其中 %d 个交由默认应用）"), totalSent, sentViaDefaultApp)
        } else if sentViaCUPS > 0 {
            if let printerName = printerDisplayName, !printerName.isEmpty {
                successMessage = totalSent == 1
                    ? String(format: L("已发送到「%@」打印"), printerName)
                    : String(format: L("已发送 %d 个文件到「%@」打印"), totalSent, printerName)
            } else {
                successMessage = totalSent == 1
                    ? L("已发送到打印机")
                    : String(format: L("已发送 %d 个文件到打印机"), totalSent)
            }
        } else {
            successMessage = totalSent == 1
                ? L("已发送到默认应用打印")
                : String(format: L("已发送 %d 个文件到默认应用打印"), totalSent)
        }

        recordPrintResult(urls: urls, sentCount: totalSent, failures: failures, successMessage: successMessage)
    }

    private func submitToLPR(
        fileURL: URL,
        options: PrintOptions,
        capabilities: PrinterCapabilities?,
        fitToPage: Bool
    ) throws {
        let args = options.lprArguments(for: fileURL.path, fitToPage: fitToPage, capabilities: capabilities)
        let result = try ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/lpr"),
            arguments: args,
            timeout: 30
        )
        if result.timedOut {
            throw NSError(domain: "com.finderright.print", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: L("打印命令响应超时")])
        }
        guard result.status == 0 else {
            let detail = OperationRecord.summary(of: result.stderr)
                ?? String(format: L("打印命令失败（退出码 %d）"), result.status)
            throw NSError(domain: "com.finderright.print", code: Int(result.status),
                          userInfo: [NSLocalizedDescriptionKey: detail])
        }
    }

    private func dispatchToDefaultApplications(urls: [URL]) -> (sent: Int, failures: [(name: String, reason: String)]) {
        var groups: [URL: [URL]] = [:]
        var orderedApps: [URL] = []
        var unmapped: [URL] = []

        for url in urls {
            if let appURL = NSWorkspace.shared.urlForApplication(toOpen: url) {
                if groups[appURL] == nil {
                    orderedApps.append(appURL)
                    groups[appURL] = []
                }
                groups[appURL]?.append(url)
            } else {
                unmapped.append(url)
            }
        }

        let lock = NSLock()
        var sent = 0
        var failures: [(name: String, reason: String)] = []
        var pendingNames: [String: Int] = [:]
        let group = DispatchGroup()

        func trackPending(_ names: [String]) {
            lock.lock()
            for name in names {
                pendingNames[name, default: 0] += 1
            }
            lock.unlock()
        }

        func finishPending(_ names: [String]) {
            for name in names {
                if let count = pendingNames[name] {
                    if count <= 1 {
                        pendingNames.removeValue(forKey: name)
                    } else {
                        pendingNames[name] = count - 1
                    }
                }
            }
        }

        for appURL in orderedApps {
            guard let batch = groups[appURL], !batch.isEmpty else { continue }
            let batchNames = batch.map(\.lastPathComponent)
            trackPending(batchNames)
            group.enter()
            let config = NSWorkspace.OpenConfiguration()
            config.isForPrinting = true
            NSWorkspace.shared.open(batch, withApplicationAt: appURL, configuration: config) { _, error in
                lock.lock()
                finishPending(batchNames)
                if let error {
                    for name in batchNames {
                        failures.append((name, error.localizedDescription))
                    }
                } else {
                    sent += batch.count
                }
                lock.unlock()
                group.leave()
            }
        }

        for url in unmapped {
            let name = url.lastPathComponent
            trackPending([name])
            group.enter()
            let config = NSWorkspace.OpenConfiguration()
            config.isForPrinting = true
            NSWorkspace.shared.open(url, configuration: config) { _, error in
                lock.lock()
                finishPending([name])
                if let error {
                    failures.append((name, error.localizedDescription))
                } else {
                    sent += 1
                }
                lock.unlock()
                group.leave()
            }
        }

        let waitResult = group.wait(timeout: .now() + 15)
        lock.lock()
        defer { lock.unlock() }
        if waitResult == .timedOut, !pendingNames.isEmpty {
            let timeoutReason = L("默认应用响应超时")
            for (name, count) in pendingNames.sorted(by: { $0.key < $1.key }) {
                for _ in 0..<count {
                    failures.append((name, timeoutReason))
                }
            }
            pendingNames.removeAll()
        }
        return (sent, failures)
    }

    private func recordPrintResult(
        urls: [URL],
        sentCount: Int,
        failures: [(name: String, reason: String)],
        successMessage: String
    ) {
        let subject = Self.subject(forPaths: urls.map(\.path))
        let location = urls.first?.deletingLastPathComponent()
        let failureDetails = failures.map { "\($0.name)：\($0.reason)" }.joined(separator: "\n")

        RecentOperations.shared.record(OperationRecord(
            kind: .print,
            subject: subject,
            failure: failures.isEmpty ? nil : failureDetails,
            results: sentCount > 0 ? urls : [],
            location: location,
            note: failures.isEmpty ? successMessage : nil
        ))

        if failures.isEmpty && sentCount > 0 {
            ClipboardToast.showCopied(message: successMessage)
        } else if sentCount > 0 && !failures.isEmpty {
            let msg = String(format: L("已发送 %d 个文件，%d 个打印失败"), sentCount, failures.count)
            ClipboardToast.show(message: msg, style: .failure)
        } else if let first = failures.first {
            let msg = String(format: L("打印失败：%@"), first.reason)
            ClipboardToast.show(message: msg, style: .failure)
        }
    }
}
