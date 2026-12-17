import SwiftUI
import AppKit
import PDFKit
import FinderRightKit

private func L(_ key: String) -> String { NSLocalizedString(key, comment: "print dialog") }

final class PrintDialogModel: ObservableObject {
    let files: [URL]
    @Published var printers: [PrinterInfo]
    @Published var selectedPrinterID: String {
        didSet {
            if selectedPrinterID != oldValue {
                loadCapabilities(for: selectedPrinterID)
            }
        }
    }
    @Published var paperSize: PrintPaperSize {
        didSet {
            if paperSize != oldValue {
                refreshTextPaginationIfNeeded()
            }
        }
    }
    @Published var colorMode: PrintColorMode
    @Published var copies: Int
    @Published var duplex: PrintDuplexMode

    // 排版与内容控制
    @Published var orientation: PrintOrientation {
        didSet {
            if orientation != oldValue {
                refreshTextPaginationIfNeeded()
            }
        }
    }
    @Published var scaleMode: PrintScaleMode
    @Published var scalePercent: Double
    @Published var margin: PrintMarginPreset {
        didSet {
            if margin != oldValue {
                refreshTextPaginationIfNeeded()
            }
        }
    }
    @Published var alignment: PrintAlignment
    @Published var offsetX: Double = 0
    @Published var offsetY: Double = 0
    @Published var textFontSize: PrintTextFontSize {
        didSet {
            if textFontSize != oldValue {
                refreshTextPaginationIfNeeded()
            }
        }
    }

    // 窗口置顶固定状态（默认不固定，点击顶栏固定按钮后保持置顶）
    @Published var isPinned: Bool = false

    // 页码范围（单文件多页时生效）
    @Published var pageRangeMode: PrintPageRangeMode = .all
    @Published var customPageRangeText: String = ""

    // 预览与文件路由状态
    @Published var activeFileIndex: Int = 0
    @Published var currentPageIndex: Int = 0
    @Published private(set) var renderedPage: PrintRenderedPage?
    @Published private(set) var isLoadingPreview: Bool = true
    @Published private(set) var totalPageCount: Int = 1
    @Published private(set) var activeDocumentIsText: Bool = false
    @Published private(set) var activeDocumentIsDefaultApp: Bool = false
    @Published private(set) var activeDocumentSupportsVisualTransform: Bool = false

    @Published private(set) var capabilities: PrinterCapabilities = .unknown
    @Published private(set) var customOptionFileCount: Int
    @Published private(set) var defaultAppFiles: [URL]
    @Published private(set) var hasTextFiles: Bool = false
    @Published private(set) var hasVisualTransformFiles: Bool = true
    @Published private(set) var isClassifying: Bool

    private var capabilitiesCache: [String: PrinterCapabilities] = [:]
    private var capabilityRequestID: UInt64 = 0

    private let previewQueue = DispatchQueue(label: "com.finderright.print.preview", qos: .userInitiated)
    private var documentCache: [URL: PrintPreviewDocument] = [:]
    private var pdfPageCache: [String: PrintRenderedPage] = [:]
    private var pdfPageCacheOrder: [String] = []
    private var activeDocument: PrintPreviewDocument?
    private var activeTextPaginator: PrintTextPaginator?
    private var activeTextLayoutKey: String?
    private var previewRequestID: UInt64 = 0

    init(
        files: [URL],
        printers: [PrinterInfo],
        saved: PrintOptions = SharedConfig.shared.lastPrintOptions
    ) {
        self.files = files
        self.printers = printers

        let initialPrinterID: String
        if let savedID = saved.printerID, printers.contains(where: { $0.id == savedID }) {
            initialPrinterID = savedID
        } else {
            initialPrinterID = printers.first(where: \.isDefault)?.id ?? printers.first?.id ?? ""
        }
        self.selectedPrinterID = initialPrinterID
        self.paperSize = saved.paperSize
        self.colorMode = saved.colorMode
        self.copies = PrintOptions.minCopies
        self.duplex = saved.duplex

        self.orientation = saved.layout.orientation
        self.scaleMode = saved.layout.scaleMode
        self.scalePercent = saved.layout.normalizedScalePercent
        self.margin = saved.layout.margin
        self.alignment = saved.layout.alignment
        self.offsetX = 0
        self.offsetY = 0
        self.textFontSize = saved.layout.textFontSize

        self.customOptionFileCount = files.count
        self.defaultAppFiles = []
        self.isClassifying = true

        classifyFilesAsync()
        loadCapabilities(for: initialPrinterID)
        loadPreviewForActiveFile()
    }

    var selectedPrinter: PrinterInfo? {
        printers.first { $0.id == selectedPrinterID }
    }

    var effectivePaperSize: PrintPaperSize {
        if paperSize != .auto { return paperSize }
        return capabilities.defaultPaperSize ?? .a4
    }

    var isGrayscalePreview: Bool {
        if capabilities.isDetected && capabilities.supportsColor == false {
            return true
        }
        return colorMode == .grayscale
    }

    var layoutOptions: PrintLayoutOptions {
        PrintLayoutOptions(
            orientation: orientation,
            scaleMode: scaleMode,
            scalePercent: scalePercent,
            margin: margin,
            alignment: alignment,
            offsetX: offsetX,
            offsetY: offsetY,
            textFontSize: textFontSize
        )
    }

    var effectiveGeometry: PrintLayoutGeometry {
        let contentSize = renderedPage?.contentSize ?? effectivePaperSize.pdfPageSize
        return PrintLayoutGeometry.compute(
            paperSize: effectivePaperSize,
            contentSize: contentSize,
            layout: layoutOptions,
            isText: activeDocumentIsText
        )
    }

    var isAllDefaultApp: Bool {
        !isClassifying && customOptionFileCount == 0 && !defaultAppFiles.isEmpty
    }

    var hasMixedRoutes: Bool {
        !isClassifying && customOptionFileCount > 0 && !defaultAppFiles.isEmpty
    }

    var showsPageRangeSection: Bool {
        files.count == 1 && !activeDocumentIsDefaultApp && totalPageCount > 1
    }

    var options: PrintOptions {
        PrintOptions(
            printerID: selectedPrinterID.isEmpty ? nil : selectedPrinterID,
            paperSize: paperSize,
            colorMode: colorMode,
            copies: copies,
            duplex: duplex,
            layout: layoutOptions
        ).clamped(to: capabilities)
    }

    var resolvedSelectedPages: Result<[Int]?, PrintPageRangeError> {
        guard showsPageRangeSection else { return .success(nil) }
        switch pageRangeMode {
        case .all:
            return .success(nil)
        case .current:
            let page = min(max(currentPageIndex + 1, 1), totalPageCount)
            return .success([page])
        case .custom:
            return PrintPageRangeParser.parse(customPageRangeText, totalPages: totalPageCount).map { Optional($0) }
        }
    }

    var pageRangeErrorMessage: String? {
        guard case .failure(let error) = resolvedSelectedPages else { return nil }
        switch error {
        case .empty:
            return L("请输入页码范围，例如 1-3, 5")
        case .invalidSyntax:
            return L("页码格式有误，请使用数字、连字符和逗号")
        case .reversedRange:
            return L("起始页不能大于结束页")
        case .outOfRange(let maxPage):
            return String(format: L("页码超出范围（共 %d 页）"), maxPage)
        }
    }

    var canPrint: Bool {
        !printers.isEmpty && !isClassifying && pageRangeErrorMessage == nil
    }

    var printSummaryFootnote: String? {
        guard !isAllDefaultApp, !printers.isEmpty else { return nil }
        if showsPageRangeSection {
            let pageCount: Int
            switch resolvedSelectedPages {
            case .success(let pages):
                pageCount = pages?.count ?? totalPageCount
            case .failure:
                return nil
            }
            if copies > 1 {
                return String(format: L("共打印 %d 页 × %d 份"), pageCount, copies)
            }
            return String(format: L("共打印 %d 页"), pageCount)
        }
        return nil
    }

    var capabilityFootnote: String? {
        guard !isAllDefaultApp, capabilities.isDetected else { return nil }
        let hideColor = !capabilities.supportsColorSelection
        let hideDuplex = !capabilities.supportsDuplex
        if hideColor && hideDuplex {
            return L("当前打印机不支持彩色切换与自动双面，已自动隐藏对应选项。")
        }
        if hideDuplex {
            return L("当前打印机不支持自动双面打印，已自动隐藏双面选项。")
        }
        if hideColor {
            return L("当前打印机不支持彩色切换，已自动隐藏色彩选项。")
        }
        return nil
    }

    func paperSizeTitle(for size: PrintPaperSize) -> String {
        if size == .auto, let defaultPaper = capabilities.defaultPaperSize {
            return String(format: L("打印机默认 (%@)"), L(defaultPaper.titleKey))
        }
        return L(size.titleKey)
    }

    func decrementCopies() {
        copies = max(PrintOptions.minCopies, copies - 1)
    }

    func incrementCopies() {
        copies = min(PrintOptions.maxCopies, copies + 1)
    }

    func selectAlignment(_ target: PrintAlignment) {
        alignment = target
        offsetX = 0
        offsetY = 0
    }

    func centerOffset() {
        offsetX = 0
        offsetY = 0
    }

    func resetVisualLayout() {
        orientation = .auto
        scaleMode = .fit
        scalePercent = 100
        margin = .auto
        alignment = .center
        offsetX = 0
        offsetY = 0
    }

    func setCustomScalePercent(_ value: Double) {
        let clamped = min(max(value, PrintLayoutOptions.minScalePercent), PrintLayoutOptions.maxScalePercent)
        scalePercent = clamped.rounded()
        if scaleMode != .custom {
            scaleMode = .custom
        }
    }

    func adjustScaleByWheel(deltaY: CGFloat, currentEffectivePercent: Double) {
        let base = (scaleMode == .custom) ? scalePercent : currentEffectivePercent
        setCustomScalePercent(base + Double(deltaY))
    }

    // MARK: - 文件与翻页切换

    func selectPreviousFile() {
        guard activeFileIndex > 0 else { return }
        activeFileIndex -= 1
        currentPageIndex = 0
        loadPreviewForActiveFile()
    }

    func selectNextFile() {
        guard activeFileIndex < files.count - 1 else { return }
        activeFileIndex += 1
        currentPageIndex = 0
        loadPreviewForActiveFile()
    }

    func selectPreviousPage() {
        guard currentPageIndex > 0 else { return }
        currentPageIndex -= 1
        renderCurrentPageForActiveDocument()
    }

    func selectNextPage() {
        guard currentPageIndex < totalPageCount - 1 else { return }
        currentPageIndex += 1
        renderCurrentPageForActiveDocument()
    }

    func refreshPrinters() {
        capabilitiesCache.removeAll()
        PrinterService.shared.refresh { [weak self] list in
            guard let self else { return }
            self.printers = list
            if !list.contains(where: { $0.id == self.selectedPrinterID }) {
                self.selectedPrinterID = list.first(where: \.isDefault)?.id ?? list.first?.id ?? ""
            } else {
                self.loadCapabilities(for: self.selectedPrinterID, forceRefresh: true)
            }
        }
    }

    // MARK: - 预览加载与分页渲染

    private func loadPreviewForActiveFile() {
        guard files.indices.contains(activeFileIndex) else {
            renderedPage = nil
            isLoadingPreview = false
            return
        }
        let url = files[activeFileIndex]
        previewRequestID &+= 1
        if let cached = documentCache[url] {
            applyLoadedDocument(cached)
            return
        }

        isLoadingPreview = true
        let requestID = previewRequestID
        previewQueue.async { [weak self] in
            PrintPreviewRenderer.loadDocument(for: url) { doc in
                DispatchQueue.main.async {
                    guard let self, self.previewRequestID == requestID else { return }
                    self.documentCache[url] = doc
                    self.applyLoadedDocument(doc)
                }
            }
        }
    }

    private func applyLoadedDocument(_ doc: PrintPreviewDocument) {
        activeDocument = doc
        activeTextPaginator = nil
        activeTextLayoutKey = nil
        activeDocumentIsText = doc.isText
        activeDocumentIsDefaultApp = doc.isDefaultApp
        activeDocumentSupportsVisualTransform = doc.supportsVisualTransform

        switch doc {
        case .image(let image, let naturalSize):
            applySinglePagePreview(image: image, contentSize: naturalSize)

        case .defaultApp(let thumbnail):
            applySinglePagePreview(image: thumbnail, contentSize: thumbnail.size)

        case .pdf(_, let count):
            totalPageCount = max(count, 1)
            currentPageIndex = min(max(currentPageIndex, 0), totalPageCount - 1)
            renderCurrentPageForActiveDocument()

        case .text:
            renderCurrentPageForActiveDocument()
        }
    }

    private func applySinglePagePreview(image: NSImage, contentSize: CGSize) {
        totalPageCount = 1
        currentPageIndex = 0
        renderedPage = PrintRenderedPage(image: image, contentSize: contentSize, isPrelaidOutPage: false)
        isLoadingPreview = false
    }

    private func refreshTextPaginationIfNeeded() {
        guard case .text = activeDocument else { return }
        renderCurrentPageForActiveDocument()
    }

    private func renderCurrentPageForActiveDocument() {
        guard let doc = activeDocument, files.indices.contains(activeFileIndex) else { return }
        let url = files[activeFileIndex]

        switch doc {
        case .pdf(let pdfDoc, let count):
            let clampedIndex = min(max(currentPageIndex, 0), max(count - 1, 0))
            let cacheKey = "\(url.path)#\(clampedIndex)"
            previewRequestID &+= 1
            if let cached = pdfPageCache[cacheKey] {
                totalPageCount = max(count, 1)
                currentPageIndex = clampedIndex
                renderedPage = cached
                isLoadingPreview = false
                return
            }

            isLoadingPreview = renderedPage == nil
            let requestID = previewRequestID
            previewQueue.async { [weak self] in
                let rendered = PrintPreviewRenderer.renderPDFPagePreview(document: pdfDoc, pageIndex: clampedIndex)
                DispatchQueue.main.async {
                    guard let self, self.previewRequestID == requestID else { return }
                    if let rendered {
                        self.storePDFPageCache(key: cacheKey, value: rendered)
                        self.totalPageCount = max(count, 1)
                        self.currentPageIndex = clampedIndex
                        self.renderedPage = rendered
                    }
                    self.isLoadingPreview = false
                }
            }

        case .text(let content):
            let paper = effectivePaperSize
            let layout = layoutOptions
            let layoutKey = "\(paper.rawValue)|\(layout.orientation.rawValue)|\(layout.margin.rawValue)|\(layout.textFontSize.rawValue)"
            let requestedPage = currentPageIndex

            previewRequestID &+= 1
            let requestID = previewRequestID
            let existingPaginator = (activeTextLayoutKey == layoutKey) ? activeTextPaginator : nil

            previewQueue.async { [weak self] in
                let paginator = existingPaginator ?? PrintTextPaginator(text: content, paperSize: paper, layout: layout)
                let total = paginator.pageCount
                let clampedIndex = min(max(requestedPage, 0), max(total - 1, 0))
                let image = paginator.renderPreviewImage(at: clampedIndex)
                DispatchQueue.main.async {
                    guard let self, self.previewRequestID == requestID else { return }
                    self.activeTextPaginator = paginator
                    self.activeTextLayoutKey = layoutKey
                    self.totalPageCount = total
                    self.currentPageIndex = clampedIndex
                    if let image {
                        self.renderedPage = PrintRenderedPage(
                            image: image,
                            contentSize: paginator.pageSize,
                            isPrelaidOutPage: true
                        )
                    }
                    self.isLoadingPreview = false
                }
            }

        case .image, .defaultApp:
            break
        }
    }

    private func storePDFPageCache(key: String, value: PrintRenderedPage) {
        pdfPageCache[key] = value
        pdfPageCacheOrder.removeAll { $0 == key }
        pdfPageCacheOrder.append(key)
        while pdfPageCacheOrder.count > 12 {
            let oldest = pdfPageCacheOrder.removeFirst()
            pdfPageCache.removeValue(forKey: oldest)
        }
    }

    // MARK: - 能力与路由探测

    private func loadCapabilities(for printerID: String, forceRefresh: Bool = false) {
        guard !printerID.isEmpty else {
            capabilities = .unknown
            return
        }
        if !forceRefresh, let cached = capabilitiesCache[printerID] {
            applyCapabilities(cached)
            return
        }
        capabilityRequestID &+= 1
        let requestID = capabilityRequestID
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let detected = PrinterService.queryCapabilities(for: printerID)
            DispatchQueue.main.async {
                guard let self, self.capabilityRequestID == requestID, self.selectedPrinterID == printerID else {
                    return
                }
                self.capabilitiesCache[printerID] = detected
                self.applyCapabilities(detected)
            }
        }
    }

    private func applyCapabilities(_ detected: PrinterCapabilities) {
        let oldDefaultPaper = capabilities.defaultPaperSize
        capabilities = detected
        if detected.isDetected, paperSize != .auto, !detected.supportedPaperSizes.contains(paperSize) {
            paperSize = .auto
        }
        if !detected.supportedDuplexModes.contains(duplex) {
            duplex = .oneSided
        }
        if paperSize == .auto, oldDefaultPaper != detected.defaultPaperSize {
            refreshTextPaginationIfNeeded()
        }
    }

    private func classifyFilesAsync() {
        let targets = files
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var customCount = 0
            var fallback: [URL] = []
            var sawText = false
            var sawVisual = false
            for url in targets {
                let route = PrintSupport.deliveryRoute(for: url)
                switch route {
                case .directCUPS, .convertImageToPNG:
                    customCount += 1
                    sawVisual = true
                case .renderTextToPDF:
                    customCount += 1
                    sawText = true
                case .defaultApp:
                    fallback.append(url)
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.customOptionFileCount = customCount
                self.defaultAppFiles = fallback
                self.hasTextFiles = sawText
                self.hasVisualTransformFiles = sawVisual
                self.isClassifying = false
            }
        }
    }
}

struct PrintDialogView: View {
    @ObservedObject var model: PrintDialogModel
    let onTogglePin: (Bool) -> Void
    let onPrint: () -> Void
    let onCancel: () -> Void

    @FocusState private var isPageRangeFocused: Bool

    private func printerLabel(_ printer: PrinterInfo) -> String {
        var suffixes: [String] = []
        if printer.isDefault { suffixes.append(L("默认")) }
        if printer.isStopped { suffixes.append(L("已暂停")) }
        if suffixes.isEmpty { return printer.name }
        return "\(printer.name) (\(suffixes.joined(separator: " · ")))"
    }

    private var sliderScaleBinding: Binding<Double> {
        Binding(
            get: {
                switch model.scaleMode {
                case .custom:
                    return model.scalePercent
                case .fit:
                    return 100
                case .fill:
                    return min(
                        max(model.effectiveGeometry.effectiveScalePercent, PrintLayoutOptions.minScalePercent),
                        PrintLayoutOptions.maxScalePercent
                    )
                }
            },
            set: { model.setCustomScalePercent($0) }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                PrintPreviewCanvas(model: model)
                    .frame(minWidth: 320, idealWidth: 370, maxWidth: .infinity, maxHeight: .infinity)

                Rectangle()
                    .fill(FRTheme.border)
                    .frame(width: 1)

                VStack(spacing: 0) {
                    rightTopBar
                    FRDivider()
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            if model.isAllDefaultApp {
                                routeBanner(
                                    icon: "info.circle.fill",
                                    tint: FRTheme.accentText,
                                    background: FRTheme.selection,
                                    message: L("所选文件为专有或富文档格式，将交由默认应用打印（下方参数仅适用于 PDF、图片和纯文本）")
                                )
                            } else if model.hasMixedRoutes {
                                routeBanner(
                                    icon: "info.circle.fill",
                                    tint: FRTheme.accentText,
                                    background: FRTheme.selection,
                                    message: String(
                                        format: L("其中 %d 个文件将按下方参数打印，另 %d 个专有格式交由默认应用打印"),
                                        model.customOptionFileCount,
                                        model.defaultAppFiles.count
                                    )
                                )
                            }

                            printerAndPaperCard
                                .disabled(model.isAllDefaultApp)
                                .opacity(model.isAllDefaultApp ? 0.55 : 1)

                            if !model.isAllDefaultApp {
                                layoutCard
                            }

                            if let footnote = model.capabilityFootnote {
                                FRFootnote(Text(verbatim: footnote))
                            }
                        }
                        .padding(16)
                    }
                }
                .frame(width: 400)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            FRDivider()

            HStack(spacing: 10) {
                if model.printers.isEmpty {
                    Text("未检测到可用打印机")
                        .font(.system(size: 12))
                        .foregroundColor(FRTheme.warnText)
                } else if let summary = model.printSummaryFootnote {
                    Text(verbatim: summary)
                        .font(.system(size: 12))
                        .foregroundColor(FRTheme.mute)
                }
                Spacer(minLength: 0)
                Button(L("取消"), action: onCancel)
                    .buttonStyle(.frSecondary)
                    .keyboardShortcut(.cancelAction)
                Button(model.isAllDefaultApp ? L("交由默认应用打印") : L("打印"), action: onPrint)
                    .buttonStyle(.frPrimary)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canPrint)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .frWindowBackground()
    }

    private var rightTopBar: some View {
        HStack(spacing: 8) {
            Text("打印选项")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundColor(FRTheme.text)
            if model.files.count > 1 {
                FRChip(text: Text(verbatim: String(format: L("共 %d 个文件"), model.files.count)), kind: .neutral)
            }
            Spacer(minLength: 6)
            FRHeaderIconButton(
                systemName: model.isPinned ? "pin.fill" : "pin",
                isOn: model.isPinned,
                helpKey: model.isPinned ? "已固定：打印窗口保持置顶" : "未固定：允许其他窗口遮挡打印窗口",
                accessibilityLabelKey: "固定打印窗口"
            ) {
                model.isPinned.toggle()
                onTogglePin(model.isPinned)
            }
            .accessibilityIdentifier("printDialog.pin")
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
        .background(FRTheme.card.opacity(0.6))
    }

    private func routeBanner(icon: String, tint: Color, background: Color, message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(tint)
                .padding(.top, 1)
            Text(verbatim: message)
                .font(.system(size: 12))
                .foregroundColor(FRTheme.text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(background))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(tint.opacity(0.22), lineWidth: 1))
    }

    private var printerAndPaperCard: some View {
        FRCard {
            FRRow(title: Text("打印机")) {
                HStack(spacing: 6) {
                    FRPicker(
                        label: "打印机",
                        title: Text(verbatim: model.selectedPrinter.map(printerLabel) ?? L("系统默认打印机")),
                        selection: $model.selectedPrinterID
                    ) {
                        ForEach(model.printers) { printer in
                            Text(verbatim: printerLabel(printer)).tag(printer.id)
                        }
                    }
                    .frame(maxWidth: 210, alignment: .trailing)

                    Button(action: model.refreshPrinters) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .buttonStyle(.frSecondary)
                    .controlSize(.small)
                    .help(L("刷新打印机列表"))
                    .accessibilityLabel(Text("刷新打印机列表"))
                }
            }

            if model.selectedPrinter?.isStopped == true, !model.isAllDefaultApp {
                FRDivider()
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5))
                        .foregroundColor(FRTheme.warnText)
                    Text("该打印机当前已暂停，提交后将进入打印队列等待恢复")
                        .font(.system(size: 11.5))
                        .foregroundColor(FRTheme.warnText)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }

            FRDivider()

            FRRow(title: Text("纸张大小")) {
                FRPicker(
                    label: "纸张大小",
                    title: Text(verbatim: model.paperSizeTitle(for: model.paperSize)),
                    selection: $model.paperSize
                ) {
                    ForEach(model.capabilities.selectablePaperSizes) { size in
                        Text(verbatim: model.paperSizeTitle(for: size)).tag(size)
                    }
                }
            }

            FRDivider()

            FRRow(title: Text("方向")) {
                FRSegmentedPicker(
                    label: "方向",
                    selection: $model.orientation,
                    PrintOrientation.allCases,
                    titleKey: \.titleKey
                )
                .controlSize(.small)
            }

            if model.capabilities.supportsColorSelection {
                FRDivider()

                FRRow(title: Text("色彩")) {
                    FRSegmentedPicker(
                        label: "色彩",
                        selection: $model.colorMode,
                        PrintColorMode.allCases,
                        titleKey: \.titleKey
                    )
                    .controlSize(.small)
                }
            }

            FRDivider()

            FRRow(title: Text("份数")) {
                HStack(spacing: 6) {
                    Button(action: model.decrementCopies) {
                        Image(systemName: "minus")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 14, height: 14)
                    }
                    .buttonStyle(.frSecondary)
                    .controlSize(.small)
                    .disabled(model.copies <= PrintOptions.minCopies)
                    .accessibilityLabel(Text("减少份数"))

                    Text(verbatim: "\(model.copies)")
                        .font(.system(size: 13, weight: .semibold).monospacedDigit())
                        .foregroundColor(FRTheme.text)
                        .frame(minWidth: 28, alignment: .center)

                    Button(action: model.incrementCopies) {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 14, height: 14)
                    }
                    .buttonStyle(.frSecondary)
                    .controlSize(.small)
                    .disabled(model.copies >= PrintOptions.maxCopies)
                    .accessibilityLabel(Text("增加份数"))
                }
            }

            if model.capabilities.supportsDuplex {
                FRDivider()

                FRRow(title: Text("双面打印")) {
                    if model.capabilities.supportedDuplexModes.count == 2 {
                        FRSegmentedPicker(
                            label: "双面打印",
                            selection: $model.duplex,
                            model.capabilities.supportedDuplexModes,
                            titleKey: \.titleKey
                        )
                        .controlSize(.small)
                    } else {
                        FRPicker(label: "双面打印", titleKey: model.duplex.titleKey, selection: $model.duplex) {
                            ForEach(model.capabilities.supportedDuplexModes) { mode in
                                Text(LocalizedStringKey(mode.titleKey)).tag(mode)
                            }
                        }
                    }
                }
            }
        }
    }

    private var layoutCard: some View {
        FRSection("内容排版") {
            FRCard {
                if model.showsPageRangeSection {
                    VStack(alignment: .leading, spacing: 8) {
                        FRRow(
                            title: Text("页码范围"),
                            subtitle: model.pageRangeMode == .current
                                ? Text(verbatim: String(format: L("仅打印当前预览的第 %d 页"), model.currentPageIndex + 1))
                                : nil
                        ) {
                            FRSegmentedPicker(
                                label: "页码范围",
                                selection: $model.pageRangeMode,
                                PrintPageRangeMode.allCases,
                                titleKey: \.titleKey
                            )
                            .controlSize(.small)
                        }

                        if model.pageRangeMode == .custom {
                            VStack(alignment: .leading, spacing: 5) {
                                FRTextFieldContainer(isFocused: isPageRangeFocused, height: 30) {
                                    TextField(L("例如 1-3, 5"), text: $model.customPageRangeText)
                                        .textFieldStyle(.plain)
                                        .font(.system(size: 12.5))
                                        .focused($isPageRangeFocused)
                                }
                                if let err = model.pageRangeErrorMessage {
                                    Text(verbatim: err)
                                        .font(.system(size: 11.5))
                                        .foregroundColor(FRTheme.danger)
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.bottom, 12)
                        }
                    }

                    FRDivider()
                }

                if model.hasVisualTransformFiles {
                    VStack(alignment: .leading, spacing: 6) {
                        FRRow(title: Text("缩放")) {
                            FRSegmentedPicker(
                                label: "缩放",
                                selection: $model.scaleMode,
                                PrintScaleMode.allCases,
                                titleKey: \.titleKey
                            )
                            .controlSize(.small)
                        }

                        HStack(spacing: 10) {
                            Slider(
                                value: sliderScaleBinding,
                                in: PrintLayoutOptions.minScalePercent...PrintLayoutOptions.maxScalePercent,
                                step: 1
                            )
                            .tint(FRTheme.accent)
                            .accessibilityLabel(Text("缩放比例"))

                            Text(verbatim: "\(Int(sliderScaleBinding.wrappedValue.rounded()))%")
                                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                                .foregroundColor(FRTheme.text)
                                .frame(width: 40, alignment: .trailing)
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                    }

                    FRDivider()
                }

                FRRow(title: Text("页边距")) {
                    FRPicker(label: "页边距", titleKey: model.margin.titleKey, selection: $model.margin) {
                        ForEach(PrintMarginPreset.allCases) { preset in
                            Text(LocalizedStringKey(preset.titleKey)).tag(preset)
                        }
                    }
                }

                if model.hasVisualTransformFiles {
                    FRDivider()

                    FRRow(
                        title: Text("页面位置"),
                        subtitle: model.layoutOptions.hasManualOffset ? Text("已通过画布拖拽微调") : nil
                    ) {
                        HStack(spacing: 10) {
                            if model.layoutOptions.hasManualOffset {
                                Button(L("归位")) {
                                    model.centerOffset()
                                }
                                .buttonStyle(.frLink)
                            }
                            PrintAlignmentGrid(
                                alignment: $model.alignment,
                                hasManualOffset: model.layoutOptions.hasManualOffset,
                                onSelect: model.selectAlignment
                            )
                        }
                    }
                }

                if model.hasTextFiles {
                    FRDivider()

                    FRRow(title: Text("文本字号")) {
                        FRPicker(
                            label: "文本字号",
                            titleKey: model.textFontSize.titleKey,
                            selection: $model.textFontSize
                        ) {
                            ForEach(PrintTextFontSize.allCases) { size in
                                Text(LocalizedStringKey(size.titleKey)).tag(size)
                            }
                        }
                    }
                }
            }
        }
    }
}

final class PrintDialogController: NSObject, NSWindowDelegate {
    static let shared = PrintDialogController()

    private var window: NSWindow?
    private var activeModel: PrintDialogModel?

    func show(
        files: [URL],
        printers: [PrinterInfo],
        service: FinderRightService
    ) {
        window?.close()

        let model = PrintDialogModel(files: files, printers: printers)
        activeModel = model

        let panel = FRTransientPanel(
            contentRect: NSRect(x: 0, y: 0, width: 790, height: 560),
            minSize: CGSize(width: 710, height: 480),
            autosaveKey: "printDialogV2"
        )
        panel.title = L("打印设置")
        panel.setAccessibilityIdentifier("printDialog.panel")
        panel.delegate = self
        panel.level = model.isPinned ? .floating : .normal
        panel.contentView = NSHostingView(rootView: PrintDialogView(
            model: model,
            onTogglePin: { [weak self] pinned in
                self?.updateWindowLevel(pinned: pinned)
            },
            onPrint: { [weak self, weak model] in
                guard let model, model.canPrint else { return }
                let options = model.options
                let capabilities = model.capabilities
                let printerName = model.selectedPrinter?.name
                let savePrefs = !model.isAllDefaultApp
                let selectedPages: [Int]?
                switch model.resolvedSelectedPages {
                case .success(let pages):
                    selectedPages = pages
                case .failure:
                    return
                }
                self?.window?.close()
                service.executeCustomPrint(
                    urls: files,
                    options: options,
                    capabilities: capabilities,
                    printerDisplayName: printerName,
                    selectedPages: selectedPages,
                    savePreferences: savePrefs
                )
            },
            onCancel: { [weak self] in
                self?.window?.close()
            }
        ))

        self.window = panel
        TransientWindowManager.shared.present(panel, openedFromExternalApplication: true)
    }

    func updateWindowLevel(pinned: Bool) {
        window?.level = pinned ? .floating : .normal
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window else { return }
        activeModel = nil
        window = nil
    }
}
