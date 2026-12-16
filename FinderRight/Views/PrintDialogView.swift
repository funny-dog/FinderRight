import SwiftUI
import AppKit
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
    @Published var paperSize: PrintPaperSize
    @Published var colorMode: PrintColorMode
    @Published var copies: Int
    @Published var duplex: PrintDuplexMode

    @Published private(set) var capabilities: PrinterCapabilities = .unknown
    @Published private(set) var customOptionFileCount: Int
    @Published private(set) var defaultAppFiles: [URL]
    @Published private(set) var isClassifying: Bool

    private var capabilitiesCache: [String: PrinterCapabilities] = [:]
    private var capabilityRequestID: UInt64 = 0

    init(
        files: [URL],
        printers: [PrinterInfo],
        saved: PrintOptions = SharedConfig.shared.lastPrintOptions,
        initialCapabilities: PrinterCapabilities? = nil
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

        self.customOptionFileCount = files.count
        self.defaultAppFiles = []
        self.isClassifying = true

        classifyFilesAsync()
        if let initialCapabilities, initialCapabilities.isDetected, !initialPrinterID.isEmpty {
            self.capabilitiesCache[initialPrinterID] = initialCapabilities
            applyCapabilities(initialCapabilities)
        } else {
            loadCapabilities(for: initialPrinterID)
        }
    }

    var selectedPrinter: PrinterInfo? {
        printers.first { $0.id == selectedPrinterID }
    }

    var isAllDefaultApp: Bool {
        !isClassifying && customOptionFileCount == 0 && !defaultAppFiles.isEmpty
    }

    var hasMixedRoutes: Bool {
        !isClassifying && customOptionFileCount > 0 && !defaultAppFiles.isEmpty
    }

    var options: PrintOptions {
        PrintOptions(
            printerID: selectedPrinterID.isEmpty ? nil : selectedPrinterID,
            paperSize: paperSize,
            colorMode: colorMode,
            copies: copies,
            duplex: duplex
        ).clamped(to: capabilities)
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
        capabilities = detected
        if detected.isDetected, paperSize != .auto, !detected.supportedPaperSizes.contains(paperSize) {
            paperSize = .auto
        }
        if !detected.supportedDuplexModes.contains(duplex) {
            duplex = .oneSided
        }
    }

    private func classifyFilesAsync() {
        let targets = files
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var customCount = 0
            var fallback: [URL] = []
            for url in targets {
                if PrintSupport.deliveryRoute(for: url).supportsCustomOptions {
                    customCount += 1
                } else {
                    fallback.append(url)
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.customOptionFileCount = customCount
                self.defaultAppFiles = fallback
                self.isClassifying = false
            }
        }
    }
}

struct PrintDialogView: View {
    @ObservedObject var model: PrintDialogModel
    let onPrint: () -> Void
    let onCancel: () -> Void

    private var fileSummaryTitle: String {
        if model.files.count == 1, let first = model.files.first {
            return first.lastPathComponent
        }
        return String(format: L("共 %d 个文件"), model.files.count)
    }

    private var fileSummarySubtitle: String? {
        guard model.files.count > 1 else {
            return model.files.first?.deletingLastPathComponent().lastPathComponent
        }
        let preview = model.files.prefix(3).map(\.lastPathComponent).joined(separator: "、")
        if model.files.count > 3 {
            return preview + L(" 等")
        }
        return preview
    }

    private func printerLabel(_ printer: PrinterInfo) -> String {
        var suffixes: [String] = []
        if printer.isDefault { suffixes.append(L("默认")) }
        if printer.isStopped { suffixes.append(L("已暂停")) }
        if suffixes.isEmpty { return printer.name }
        return "\(printer.name) (\(suffixes.joined(separator: " · ")))"
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    headerCard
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
                    optionsCard
                        .disabled(model.isAllDefaultApp)
                        .opacity(model.isAllDefaultApp ? 0.55 : 1)

                    if let footnote = model.capabilityFootnote {
                        FRFootnote(Text(verbatim: footnote))
                    }
                }
                .padding(18)
            }

            FRDivider()

            HStack(spacing: 10) {
                if model.printers.isEmpty {
                    Text("未检测到可用打印机")
                        .font(.system(size: 12))
                        .foregroundColor(FRTheme.warnText)
                }
                Spacer(minLength: 0)
                Button(L("取消"), action: onCancel)
                    .buttonStyle(.frSecondary)
                    .keyboardShortcut(.cancelAction)
                Button(model.isAllDefaultApp ? L("交由默认应用打印") : L("打印"), action: onPrint)
                    .buttonStyle(.frPrimary)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.printers.isEmpty || model.isClassifying)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .frWindowBackground()
    }

    private var headerCard: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(FRTheme.selection)
                    .frame(width: 38, height: 38)
                Image(systemName: "printer.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(FRTheme.accentText)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: fileSummaryTitle)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(FRTheme.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let subtitle = fileSummarySubtitle, !subtitle.isEmpty {
                    Text(verbatim: subtitle)
                        .font(.system(size: 11.5))
                        .foregroundColor(FRTheme.mute)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(FRTheme.card))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(FRTheme.border, lineWidth: 1))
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

    private var optionsCard: some View {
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
                    .frame(maxWidth: 230, alignment: .trailing)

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

            if model.capabilities.supportsColorSelection {
                FRDivider()

                FRRow(title: Text("色彩")) {
                    FRSegmentedPicker(
                        label: "色彩",
                        selection: $model.colorMode,
                        PrintColorMode.allCases,
                        titleKey: \.titleKey
                    )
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
}

final class PrintDialogController: NSObject, NSWindowDelegate {
    static let shared = PrintDialogController()

    private var window: NSWindow?
    private var activeModel: PrintDialogModel?

    func show(
        files: [URL],
        printers: [PrinterInfo],
        initialCapabilities: PrinterCapabilities? = nil,
        service: FinderRightService
    ) {
        window?.close()

        let model = PrintDialogModel(files: files, printers: printers, initialCapabilities: initialCapabilities)
        activeModel = model

        let panel = FRTransientPanel(
            contentRect: NSRect(x: 0, y: 0, width: 470, height: 428),
            minSize: CGSize(width: 440, height: 340),
            autosaveKey: "printDialog"
        )
        panel.title = L("打印设置")
        panel.setAccessibilityIdentifier("printDialog.panel")
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: PrintDialogView(
            model: model,
            onPrint: { [weak self, weak model] in
                guard let model else { return }
                let options = model.options
                let capabilities = model.capabilities
                let printerName = model.selectedPrinter?.name
                let savePrefs = !model.isAllDefaultApp
                self?.window?.close()
                service.executeCustomPrint(
                    urls: files,
                    options: options,
                    capabilities: capabilities,
                    printerDisplayName: printerName,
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

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window else { return }
        activeModel = nil
        window = nil
    }
}
