import Foundation
import AppKit
import CoreGraphics
import CoreText
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import FinderRightKit

private func L(_ key: String) -> String { NSLocalizedString(key, comment: "print") }

private enum PrintPreparationError: Error {
    case binaryFallback
}

/// 为 CUPS `lpr` 准备统一排版的临时 PDF（图片、重排 PDF、纯文本均与预览共享 `PrintLayoutGeometry`）。
enum PrintDocumentPreparer {

    /// 按与预览一致的几何排版将图片合成单页 PDF（自动处理 EXIF 方向与 40M 像素保护）。
    static func renderImageToTemporaryPDF(
        sourceURL: URL,
        paperSize: PrintPaperSize,
        layout: PrintLayoutOptions,
        in scratchDir: URL
    ) throws -> URL {
        let cgImage = try PrintPreviewRenderer.loadPrintableCGImage(from: sourceURL)
        let contentSize = CGSize(width: cgImage.width, height: cgImage.height)
        let geometry = PrintLayoutGeometry.compute(
            paperSize: paperSize,
            contentSize: contentSize,
            layout: layout,
            isText: false
        )

        let outputURL = scratchDir.appendingPathComponent("\(UUID().uuidString).pdf")
        var mediaBox = CGRect(origin: .zero, size: geometry.pageSize)
        guard let pdfContext = CGContext(outputURL as CFURL, mediaBox: &mediaBox, nil) else {
            throw makePrintError(code: 4, message: L("无法创建临时打印 PDF"))
        }

        pdfContext.beginPDFPage(nil)
        pdfContext.saveGState()
        pdfContext.setFillColor(NSColor.white.cgColor)
        pdfContext.fill(mediaBox)
        pdfContext.clip(to: geometry.clipRectBottomOrigin)
        pdfContext.interpolationQuality = .high
        pdfContext.draw(cgImage, in: geometry.drawRectBottomOrigin)
        pdfContext.restoreGState()
        pdfContext.endPDFPage()
        pdfContext.closePDF()
        return outputURL
    }

    /// 按页码筛选与排版几何将 PDF 重新合成为目标纸张尺寸的临时 PDF（保留矢量清晰度）。
    static func renderPDFToTemporaryPDF(
        sourceURL: URL,
        paperSize: PrintPaperSize,
        layout: PrintLayoutOptions,
        selectedPages: [Int]?,
        in scratchDir: URL
    ) throws -> URL {
        guard let document = PDFDocument(url: sourceURL), document.pageCount > 0 else {
            throw makePrintError(code: 7, message: L("无法读取 PDF 内容"))
        }
        guard !document.isLocked else {
            throw makePrintError(code: 8, message: L("该 PDF 受密码保护，请先解锁或改用默认应用打印"))
        }

        let pageNumbers: [Int]
        if let selectedPages {
            pageNumbers = selectedPages.filter { $0 >= 1 && $0 <= document.pageCount }
            guard !pageNumbers.isEmpty else {
                throw makePrintError(code: 6, message: L("所选页码超出文档总页数"))
            }
        } else {
            pageNumbers = Array(1...document.pageCount)
        }

        let outputURL = scratchDir.appendingPathComponent("\(UUID().uuidString).pdf")
        var defaultBox = CGRect(origin: .zero, size: layout.paperMetrics?.pageSize ?? paperSize.pdfPageSize)
        guard let pdfContext = CGContext(outputURL as CFURL, mediaBox: &defaultBox, nil) else {
            throw makePrintError(code: 4, message: L("无法创建临时打印 PDF"))
        }

        for pageNumber in pageNumbers {
            guard let page = document.page(at: pageNumber - 1) else { continue }
            let visualSize = PrintPreviewRenderer.visualSize(of: page)
            let geometry = PrintLayoutGeometry.compute(
                paperSize: paperSize,
                contentSize: visualSize,
                layout: layout,
                isText: false
            )
            var pageBox = CGRect(origin: .zero, size: geometry.pageSize)
            let pageInfo: [CFString: Any] = [
                kCGPDFContextMediaBox: Data(bytes: &pageBox, count: MemoryLayout<CGRect>.size)
            ]
            pdfContext.beginPDFPage(pageInfo as CFDictionary)
            pdfContext.saveGState()
            pdfContext.setFillColor(NSColor.white.cgColor)
            pdfContext.fill(pageBox)
            pdfContext.clip(to: geometry.clipRectBottomOrigin)
            PrintPreviewRenderer.drawPDFPage(page, into: pdfContext, targetRect: geometry.drawRectBottomOrigin)
            pdfContext.restoreGState()
            pdfContext.endPDFPage()
        }

        pdfContext.closePDF()
        return outputURL
    }

    /// 读取纯文本并按指定纸张、方向、边距与字号渲染为支持中英文的临时多页 PDF。
    static func renderTextToTemporaryPDF(
        sourceURL: URL,
        paperSize: PrintPaperSize,
        layout: PrintLayoutOptions,
        selectedPages: [Int]?,
        in scratchDir: URL
    ) throws -> URL {
        let text: String
        switch FileContentReader.readText(from: sourceURL, maxBytes: PrintSupport.maxTextRenderBytes) {
        case .success(let content):
            text = content
        case .binaryFile:
            throw PrintPreparationError.binaryFallback
        case .notRegularFile, .fileTooLarge, .readFailed:
            throw makePrintError(code: 5, message: L("无法读取文本内容"))
        }

        let outputURL = scratchDir.appendingPathComponent("\(UUID().uuidString).pdf")
        let paginator = PrintTextPaginator(text: text, paperSize: paperSize, layout: layout)
        try paginator.writePDF(to: outputURL, selectedPages: selectedPages)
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
        selectedPages: [Int]? = nil,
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
                printerDisplayName: printerDisplayName,
                selectedPages: urls.count == 1 ? selectedPages : nil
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
        printerDisplayName: String?,
        selectedPages: [Int]?
    ) {
        let scratchDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("finderright-print-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: scratchDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratchDir) }

        let effectivePaper = options.effectivePaperSize(capabilities: capabilities)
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
            case .directCUPS(true), .convertImageToPNG:
                do {
                    // 图片统一按预览几何合成为临时 PDF，避免不同打印机驱动对 scaling/position 行为不一
                    let tempPDF = try PrintDocumentPreparer.renderImageToTemporaryPDF(
                        sourceURL: url,
                        paperSize: effectivePaper,
                        layout: options.layout,
                        in: scratchDir
                    )
                    defer { try? FileManager.default.removeItem(at: tempPDF) }
                    try submitToLPR(fileURL: tempPDF, options: options, capabilities: capabilities, fitToPage: false, jobTitle: name)
                    sentViaCUPS += 1
                } catch {
                    failures.append((name, error.localizedDescription))
                }

            case .directCUPS(false):
                do {
                    if options.needsPDFSynthesis(for: route, hasCustomPageSelection: selectedPages != nil) {
                        let tempPDF = try PrintDocumentPreparer.renderPDFToTemporaryPDF(
                            sourceURL: url,
                            paperSize: effectivePaper,
                            layout: options.layout,
                            selectedPages: selectedPages,
                            in: scratchDir
                        )
                        defer { try? FileManager.default.removeItem(at: tempPDF) }
                        try submitToLPR(fileURL: tempPDF, options: options, capabilities: capabilities, fitToPage: false, jobTitle: name)
                    } else {
                        try submitToLPR(fileURL: url, options: options, capabilities: capabilities, fitToPage: false, jobTitle: name)
                    }
                    sentViaCUPS += 1
                } catch {
                    failures.append((name, error.localizedDescription))
                }

            case .renderTextToPDF:
                do {
                    let tempPDF = try PrintDocumentPreparer.renderTextToTemporaryPDF(
                        sourceURL: url,
                        paperSize: effectivePaper,
                        layout: options.layout,
                        selectedPages: selectedPages,
                        in: scratchDir
                    )
                    defer { try? FileManager.default.removeItem(at: tempPDF) }
                    try submitToLPR(fileURL: tempPDF, options: options, capabilities: capabilities, fitToPage: false, jobTitle: name)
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
        fitToPage: Bool,
        jobTitle: String? = nil
    ) throws {
        let args = options.lprArguments(for: fileURL.path, fitToPage: fitToPage, capabilities: capabilities, jobTitle: jobTitle)
        let result = try ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/lpr"),
            arguments: args,
            timeout: 30
        )
        if result.timedOut {
            throw makePrintError(code: -1, message: L("打印命令响应超时"))
        }
        guard result.status == 0 else {
            let detail = OperationRecord.summary(of: result.stderr)
                ?? String(format: L("打印命令失败（退出码 %d）"), result.status)
            throw makePrintError(code: Int(result.status), message: detail)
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
