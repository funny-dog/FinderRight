import Foundation
import UniformTypeIdentifiers

/// 右键「打印」的默认执行方式
public enum PrintMode: String, Codable, CaseIterable, Identifiable {
    /// 交由文件对应的默认应用直接打印（等同在访达按 ⌘P）
    case system = "system"
    /// 先弹出 FinderRight 打印设置窗口（纸张大小、色彩、份数、双面）再打印
    case dialog = "dialog"

    public var id: String { rawValue }

    public var titleKey: String {
        switch self {
        case .system: return "默认应用打印"
        case .dialog: return "打印设置弹窗"
        }
    }
}

/// 打印设置弹窗中的纸张大小选项
public enum PrintPaperSize: String, Codable, CaseIterable, Identifiable {
    case auto = "auto"
    case a4 = "A4"
    case a3 = "A3"
    case a5 = "A5"
    case b5 = "B5"
    case letter = "Letter"
    case legal = "Legal"
    case photo4x6 = "4x6"
    case photo5x7 = "5x7"

    /// 无法探测打印机能力时的默认可选纸张列表（不含 `.auto`）
    fileprivate static let fallbackSelectableSizes: [PrintPaperSize] = [
        .a4, .a3, .a5, .b5, .letter, .legal
    ]

    /// 全部具体纸张的固定展示顺序（不含 `.auto`）
    fileprivate static let concreteSizes: [PrintPaperSize] = [
        .a4, .a3, .a5, .b5, .letter, .legal, .photo4x6, .photo5x7
    ]

    public var id: String { rawValue }

    public var titleKey: String {
        switch self {
        case .auto: return "打印机默认"
        case .a4: return "A4"
        case .a3: return "A3"
        case .a5: return "A5"
        case .b5: return "B5"
        case .letter: return "Letter"
        case .legal: return "Legal"
        case .photo4x6: return "4×6 英寸"
        case .photo5x7: return "5×7 英寸"
        }
    }

    /// 传给 CUPS `lpr -o media=...` 的标准介质名；`.auto` 不显式覆盖打印机默认设置
    public var cupsMediaName: String? {
        switch self {
        case .auto: return nil
        default: return rawValue
        }
    }

    /// 纯文本渲染为临时 PDF 时使用的页面尺寸（点，72 pt = 1 inch）
    public var pdfPageSize: CGSize {
        switch self {
        case .auto, .a4: return CGSize(width: 595, height: 842)
        case .a3: return CGSize(width: 842, height: 1191)
        case .a5: return CGSize(width: 420, height: 595)
        case .b5: return CGSize(width: 499, height: 709)
        case .letter: return CGSize(width: 612, height: 792)
        case .legal: return CGSize(width: 612, height: 1008)
        case .photo4x6: return CGSize(width: 288, height: 432)
        case .photo5x7: return CGSize(width: 360, height: 504)
        }
    }

    /// 把 CUPS/PPD/PWG 纸张标识归一化为标准纸张；跳过无边距变体与自定义占位项。
    public static func fromPPDToken(_ rawToken: String) -> PrintPaperSize? {
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return nil }
        let lower = token.lowercased()
        if lower.hasPrefix("custom") || lower.contains("fullbleed") || lower.contains("borderless") {
            return nil
        }
        switch lower {
        case "a4", "iso_a4_210x297mm", "iso-a4":
            return .a4
        case "a3", "iso_a3_297x420mm", "iso-a3":
            return .a3
        case "a5", "iso_a5_148x210mm", "iso-a5":
            return .a5
        case "b5", "jis_b5_182x257mm", "iso_b5_176x250mm", "jis-b5", "iso-b5":
            return .b5
        case "letter", "na_letter_8.5x11in", "na-letter":
            return .letter
        case "legal", "na_legal_8.5x14in", "na-legal":
            return .legal
        case "4x6", "na_index-4x6_4x6in", "oe_photo-4x6_4x6in", "4x6in", "photo4x6":
            return .photo4x6
        case "5x7", "na_5x7_5x7in", "oe_photo-5x7_5x7in", "5x7in", "photo5x7":
            return .photo5x7
        default:
            return nil
        }
    }
}

/// 打印色彩选项
public enum PrintColorMode: String, Codable, CaseIterable, Identifiable {
    case color = "color"
    case grayscale = "grayscale"

    public var id: String { rawValue }

    public var titleKey: String {
        switch self {
        case .color: return "彩色"
        case .grayscale: return "黑白"
        }
    }
}

/// 双面打印选项
public enum PrintDuplexMode: String, Codable, CaseIterable, Identifiable {
    case oneSided = "one-sided"
    case longEdge = "two-sided-long-edge"
    case shortEdge = "two-sided-short-edge"

    public var id: String { rawValue }

    public var titleKey: String {
        switch self {
        case .oneSided: return "单面"
        case .longEdge: return "双面（长边翻转）"
        case .shortEdge: return "双面（短边翻转）"
        }
    }
}

/// 单台打印机的实际硬件/驱动能力（从 `lpoptions -p <id> -l` 解析）
public struct PrinterCapabilities: Equatable {
    /// 是否成功探测到该打印机的 PPD/IPP 选项
    public let isDetected: Bool
    /// 打印机支持的标准纸张列表（不含 `.auto`）
    public let supportedPaperSizes: [PrintPaperSize]
    /// 驱动中各标准纸张对应的原始 PPD 介质 token（保证传递给 `lpr -o media=` 与驱动一致）
    public let rawPaperTokens: [PrintPaperSize: String]
    /// 驱动默认纸张（标有 `*` 的项）
    public let defaultPaperSize: PrintPaperSize?
    /// 是否支持彩色打印（nil 表示无法探测）
    public let supportsColor: Bool?
    /// 是否支持在彩色与黑白之间切换
    public let supportsColorSelection: Bool
    /// 驱动的色彩选项键（如 `ColorModel`）及彩色/黑白对应值
    public let colorOptionKey: String?
    public let colorOptionValue: String?
    public let grayscaleOptionValue: String?
    /// 支持的双面模式（至少包含 `.oneSided`；仅有 `.oneSided` 表示不支持自动双面）
    public let supportedDuplexModes: [PrintDuplexMode]

    public var supportsDuplex: Bool {
        supportedDuplexModes.contains { $0 != .oneSided }
    }

    /// 弹窗中展示的完整纸张列表（始终以 `.auto` 开头）
    public var selectablePaperSizes: [PrintPaperSize] {
        if isDetected {
            return [.auto] + supportedPaperSizes
        }
        return [.auto] + PrintPaperSize.fallbackSelectableSizes
    }

    /// 无法探测能力时的安全回退：保留全部常用选项，避免误隐藏可用功能
    public static let unknown = PrinterCapabilities(
        isDetected: false,
        supportedPaperSizes: PrintPaperSize.fallbackSelectableSizes,
        rawPaperTokens: [:],
        defaultPaperSize: nil,
        supportsColor: nil,
        supportsColorSelection: true,
        colorOptionKey: nil,
        colorOptionValue: nil,
        grayscaleOptionValue: nil,
        supportedDuplexModes: PrintDuplexMode.allCases
    )

    public init(
        isDetected: Bool,
        supportedPaperSizes: [PrintPaperSize],
        rawPaperTokens: [PrintPaperSize: String] = [:],
        defaultPaperSize: PrintPaperSize? = nil,
        supportsColor: Bool? = nil,
        supportsColorSelection: Bool = true,
        colorOptionKey: String? = nil,
        colorOptionValue: String? = nil,
        grayscaleOptionValue: String? = nil,
        supportedDuplexModes: [PrintDuplexMode] = PrintDuplexMode.allCases
    ) {
        self.isDetected = isDetected
        self.supportedPaperSizes = supportedPaperSizes
        self.rawPaperTokens = rawPaperTokens
        self.defaultPaperSize = defaultPaperSize
        self.supportsColor = supportsColor
        self.supportsColorSelection = supportsColorSelection
        self.colorOptionKey = colorOptionKey
        self.colorOptionValue = colorOptionValue
        self.grayscaleOptionValue = grayscaleOptionValue
        self.supportedDuplexModes = supportedDuplexModes.isEmpty ? [.oneSided] : supportedDuplexModes
    }

    private static let colorOptionKeys: Set<String> = [
        "colormodel", "colormode", "print-color-mode", "cncolormode", "hpcolormode", "brmonocolor"
    ]
    private static let duplexOptionKeys: Set<String> = [
        "duplex", "sides", "efduplex", "kmduplex", "cnduplex", "brduplex", "hpduplex"
    ]
    private static let grayscaleTokens: Set<String> = [
        "gray", "grey", "grayscale", "greyscale", "mono", "monochrome",
        "black", "k", "devicegray", "blackonly", "fastgray"
    ]
    private static let colorTokens: Set<String> = [
        "rgb", "srgb", "cmyk", "color", "colour", "fullcolor",
        "devicergb", "devicecmyk", "color2"
    ]

    /// 解析 `LC_ALL=C lpoptions -p <printerID> -l` 的标准输出。
    public static func parse(lpoptionsOutput: String) -> PrinterCapabilities {
        var parsedAnyOption = false
        var rawTokensBySize: [PrintPaperSize: String] = [:]
        var defaultPaper: PrintPaperSize?

        var colorKey: String?
        var colorVal: String?
        var grayVal: String?
        var foundColorOption = false

        var duplexModes: [PrintDuplexMode] = [.oneSided]

        for rawLine in lpoptionsOutput.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let colonIdx = line.firstIndex(of: ":") else { continue }
            let header = String(line[..<colonIdx]).trimmingCharacters(in: .whitespaces)
            let valuesPart = String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
            guard !header.isEmpty, !valuesPart.isEmpty else { continue }

            let key = (header.split(separator: "/", maxSplits: 1).first.map(String.init) ?? header)
                .trimmingCharacters(in: .whitespaces)
            let lowerKey = key.lowercased()
            let tokens = valuesPart.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !tokens.isEmpty else { continue }
            parsedAnyOption = true

            if lowerKey == "pagesize" {
                for rawToken in tokens {
                    let isDefault = rawToken.hasPrefix("*")
                    let clean = isDefault ? String(rawToken.dropFirst()) : rawToken
                    if let size = PrintPaperSize.fromPPDToken(clean) {
                        if rawTokensBySize[size] == nil {
                            rawTokensBySize[size] = clean
                        }
                        if isDefault {
                            defaultPaper = size
                        }
                    }
                }
            } else if colorOptionKeys.contains(lowerKey), !foundColorOption {
                var matchedColor: String?
                var matchedGray: String?
                for rawToken in tokens {
                    let clean = rawToken.hasPrefix("*") ? String(rawToken.dropFirst()) : rawToken
                    let lowerVal = clean.lowercased()
                    if matchedGray == nil, grayscaleTokens.contains(lowerVal) {
                        matchedGray = clean
                    } else if matchedColor == nil, colorTokens.contains(lowerVal) {
                        matchedColor = clean
                    }
                }
                if matchedColor != nil || matchedGray != nil {
                    foundColorOption = true
                    colorKey = key
                    colorVal = matchedColor
                    grayVal = matchedGray
                }
            } else if duplexOptionKeys.contains(lowerKey) {
                for rawToken in tokens {
                    let clean = rawToken.hasPrefix("*") ? String(rawToken.dropFirst()) : rawToken
                    let lowerVal = clean.lowercased()
                    if lowerVal == "duplexnotumble" || lowerVal == "two-sided-long-edge"
                        || lowerVal == "longedge" || lowerVal == "duplex_long"
                        || lowerVal == "true" || lowerVal == "on" {
                        if !duplexModes.contains(.longEdge) { duplexModes.append(.longEdge) }
                    } else if lowerVal == "duplextumble" || lowerVal == "two-sided-short-edge"
                        || lowerVal == "shortedge" || lowerVal == "duplex_short" {
                        if !duplexModes.contains(.shortEdge) { duplexModes.append(.shortEdge) }
                    }
                }
            }
        }

        guard parsedAnyOption else { return .unknown }

        let orderedSizes = PrintPaperSize.concreteSizes.filter { rawTokensBySize[$0] != nil }
        let supportsColor: Bool
        let supportsColorSelection: Bool
        if foundColorOption {
            supportsColor = (colorVal != nil)
            supportsColorSelection = (colorVal != nil && grayVal != nil)
        } else {
            // 驱动未声明色彩选项（常见于黑白激光机或仅默认输出的简单驱动）
            supportsColor = false
            supportsColorSelection = false
        }

        return PrinterCapabilities(
            isDetected: true,
            supportedPaperSizes: orderedSizes,
            rawPaperTokens: rawTokensBySize,
            defaultPaperSize: defaultPaper,
            supportsColor: supportsColor,
            supportsColorSelection: supportsColorSelection,
            colorOptionKey: colorKey,
            colorOptionValue: colorVal,
            grayscaleOptionValue: grayVal,
            supportedDuplexModes: duplexModes
        )
    }
}

/// 打印设置弹窗参数（既用于执行，也用于持久化用户最近偏好）
public struct PrintOptions: Codable, Equatable {
    public static let minCopies = 1
    public static let maxCopies = 99

    /// 目标打印机 CUPS 队列 ID；nil 表示使用系统默认打印机
    public var printerID: String?
    public var paperSize: PrintPaperSize
    public var colorMode: PrintColorMode
    public var copies: Int
    public var duplex: PrintDuplexMode

    public init(
        printerID: String? = nil,
        paperSize: PrintPaperSize = .auto,
        colorMode: PrintColorMode = .color,
        copies: Int = 1,
        duplex: PrintDuplexMode = .oneSided
    ) {
        self.printerID = printerID
        self.paperSize = paperSize
        self.colorMode = colorMode
        self.copies = copies
        self.duplex = duplex
    }

    public var normalizedCopies: Int {
        min(max(copies, Self.minCopies), Self.maxCopies)
    }

    /// 保存为下次默认偏好时，份数复位为 1，避免误按上次多份配置重复打印
    public var persistedPreferences: PrintOptions {
        PrintOptions(
            printerID: printerID,
            paperSize: paperSize,
            colorMode: colorMode,
            copies: 1,
            duplex: duplex
        )
    }

    /// 将当前选项收敛到目标打印机支持的能力范围内
    public func clamped(to capabilities: PrinterCapabilities) -> PrintOptions {
        var result = self
        if capabilities.isDetected, result.paperSize != .auto,
           !capabilities.supportedPaperSizes.contains(result.paperSize) {
            result.paperSize = .auto
        }
        if !capabilities.supportsColorSelection, capabilities.supportsColor == false {
            result.colorMode = .grayscale
        }
        if !capabilities.supportedDuplexModes.contains(result.duplex) {
            result.duplex = .oneSided
        }
        result.copies = normalizedCopies
        return result
    }

    /// 构造传给 `/usr/bin/lpr` 的安全参数列表（`--` 隔离文件名，防 `-` 开头文件名触发选项注入）
    public func lprArguments(
        for filePath: String,
        fitToPage: Bool,
        capabilities: PrinterCapabilities? = nil
    ) -> [String] {
        var args: [String] = []
        if let printerID, !printerID.isEmpty {
            args += ["-P", printerID]
        }
        let count = normalizedCopies
        if count > 1 {
            args += ["-#", "\(count)"]
        }

        if paperSize != .auto {
            let canSpecifyPaper = capabilities.map { !$0.isDetected || $0.supportedPaperSizes.contains(paperSize) } ?? true
            if canSpecifyPaper, let media = capabilities?.rawPaperTokens[paperSize] ?? paperSize.cupsMediaName {
                args += ["-o", "media=\(media)"]
            }
        }

        let shouldSpecifyColor = capabilities?.supportsColorSelection ?? true
        if shouldSpecifyColor {
            if let key = capabilities?.colorOptionKey,
               let value = (colorMode == .color ? capabilities?.colorOptionValue : capabilities?.grayscaleOptionValue) {
                args += ["-o", "\(key)=\(value)"]
                if key.lowercased() != "print-color-mode" {
                    args += ["-o", "print-color-mode=\(colorMode == .color ? "color" : "monochrome")"]
                }
            } else {
                switch colorMode {
                case .color:
                    args += ["-o", "ColorModel=RGB", "-o", "print-color-mode=color"]
                case .grayscale:
                    args += ["-o", "ColorModel=Gray", "-o", "print-color-mode=monochrome"]
                }
            }
        }

        let shouldSpecifyDuplex = capabilities.map { $0.supportsDuplex && $0.supportedDuplexModes.contains(duplex) } ?? true
        if shouldSpecifyDuplex {
            args += ["-o", "sides=\(duplex.rawValue)"]
        }

        if fitToPage {
            args += ["-o", "fit-to-page"]
        }
        args += ["--", filePath]
        return args
    }
}

/// 可打印文件判定与弹窗模式下的格式分流规则（跨扩展、主 App 与快速搜索共享）
public enum PrintSupport {
    /// 纯文本转临时 PDF 的最大大小（10 MB），避免超大日志把内存撑爆
    public static let maxTextRenderBytes: Int64 = 10 * 1024 * 1024

    /// 不可打印的应用、插件包及磁盘镜像/安装包扩展名
    private static let nonPrintableExtensions: Set<String> = [
        "app", "appex", "bundle", "framework", "kext", "plugin", "prefpane",
        "qlgenerator", "xpc", "saver", "wdgt", "mdimporter", "action", "workflow",
        "dext", "systemextension", "pkg", "mpkg", "dmg", "iso", "sparsebundle", "sparseimage"
    ]

    /// CUPS `lpr` 原生可直接按参数打印的图片格式
    private static let directCUPSImageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "tif", "tiff", "gif"
    ]

    /// 需要用 ImageIO 转为临时 PNG 再交由 `lpr` 打印的图片格式
    private static let convertibleImageExtensions: Set<String> = [
        "heic", "heif", "webp", "bmp", "ico", "jp2"
    ]

    /// 富文本/网页/办公文档等专有格式：交由默认应用打印以保留完整样式与排版
    private static let richDocumentExtensions: Set<String> = [
        "html", "htm", "xhtml", "mht", "mhtml", "webarchive", "rtf", "rtfd", "svg",
        "doc", "docx", "xls", "xlsx", "ppt", "pptx", "odt", "ods", "odp",
        "pages", "numbers", "key", "epub"
    ]

    /// 打印弹窗模式下，单个文件的实际派发路径
    public enum DeliveryRoute: Equatable {
        /// 直接通过 `lpr` 按所选参数打印（PDF / CUPS 原生图片）
        case directCUPS(fitToPage: Bool)
        /// 先用 ImageIO 转为临时 PNG，再通过 `lpr -o fit-to-page` 打印（HEIC / WebP 等）
        case convertImageToPNG
        /// 渲染为支持中文的临时多页 PDF，再按所选参数通过 `lpr` 打印（纯文本 / 代码）
        case renderTextToPDF
        /// 交由默认应用打印（Office / iWork / 富文档等专有格式）
        case defaultApp

        /// 是否支持在 FinderRight 打印弹窗中应用自定义参数（纸张 / 色彩 / 份数 / 双面）
        public var supportsCustomOptions: Bool {
            switch self {
            case .directCUPS, .convertImageToPNG, .renderTextToPDF:
                return true
            case .defaultApp:
                return false
            }
        }
    }

    private static func isExcludedByExtension(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if nonPrintableExtensions.contains(ext) { return true }
        if !ext.isEmpty, let type = UTType(filenameExtension: ext), type.conforms(to: .application) {
            return true
        }
        return false
    }

    private static func isDirectoryPackage(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) ?? false
    }

    /// 菜单展示阶段的快速可打印判定：不读文件内容，仅依据文件类型与扩展名。
    /// 普通文件与文档包（如 `.pages`、`.rtfd`）返回 true；普通文件夹与应用/镜像包返回 false。
    public static func isPrintableForMenu(_ url: URL) -> Bool {
        if isExcludedByExtension(url) { return false }

        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let fileType = attrs[.type] as? FileAttributeType {
            if fileType == .typeDirectory {
                return isDirectoryPackage(url)
            }
            if fileType == .typeSymbolicLink {
                let resolved = url.resolvingSymlinksInPath()
                if resolved.path != url.path,
                   let targetAttrs = try? fm.attributesOfItem(atPath: resolved.path),
                   (targetAttrs[.type] as? FileAttributeType) == .typeDirectory {
                    return isDirectoryPackage(resolved)
                }
            }
            return true
        }

        return !url.hasDirectoryPath
    }

    /// 主 App 执行打印前的磁盘复核：要求路径真实存在，且解析符号链接后不是普通目录或排除包。
    public static func isPrintableOnDisk(_ url: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return false }
        let resolved = url.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolved.path, isDirectory: &isDir) else { return false }
        if isExcludedByExtension(resolved) { return false }
        return isDir.boolValue ? isDirectoryPackage(resolved) : true
    }

    /// 判定在「打印设置弹窗」模式下单个文件的派发路径
    public static func deliveryRoute(for url: URL) -> DeliveryRoute {
        let resolved = url.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir), isDir.boolValue {
            return .defaultApp
        }

        let ext = resolved.pathExtension.lowercased()
        if ext == "pdf" {
            return .directCUPS(fitToPage: false)
        }
        if directCUPSImageExtensions.contains(ext) {
            return .directCUPS(fitToPage: true)
        }
        if convertibleImageExtensions.contains(ext) {
            return .convertImageToPNG
        }
        if richDocumentExtensions.contains(ext) {
            return .defaultApp
        }
        if !ext.isEmpty, let type = UTType(filenameExtension: ext) {
            if type.conforms(to: .pdf) {
                return .directCUPS(fitToPage: false)
            }
            if type.conforms(to: .image) {
                return .convertImageToPNG
            }
        }
        if isPrintableTextFile(resolved, fileExtension: ext) {
            return .renderTextToPDF
        }
        return .defaultApp
    }

    /// 仅读取文件头部最多 8KB 校验是否为纯文本（防止 .zip/.mp3/.sqlite 等 ≤10MB 二进制误走文本渲染）。
    private static func isPrintableTextFile(_ url: URL, fileExtension ext: String) -> Bool {
        guard FileContentReader.isEligible(url: url, maxBytes: maxTextRenderBytes) else {
            return false
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        defer { try? handle.close() }
        let sample = (try? handle.read(upToCount: 8192)) ?? Data()
        if sample.isEmpty {
            return true
        }
        if sample.starts(with: [0xFE, 0xFF]) || sample.starts(with: [0xFF, 0xFE]) {
            let evenLength = sample.count - (sample.count % 2)
            guard evenLength >= 2,
                  let text = String(data: sample.prefix(evenLength), encoding: .utf16),
                  !text.contains("\0") else {
                return false
            }
            return true
        }
        if sample.contains(0) {
            return false
        }
        if !ext.isEmpty, let type = UTType(filenameExtension: ext),
           type.conforms(to: .text) || type.conforms(to: .sourceCode) {
            return true
        }
        // 未知或无扩展名：裁掉 8KB 边界可能被截断的最后一个 UTF-8 多字节序列后再做严格 UTF-8 校验
        var trimmed = sample
        if sample.count == 8192 {
            var dropped = 0
            while let last = trimmed.last, (last & 0xC0) == 0x80, dropped < 3 {
                trimmed.removeLast()
                dropped += 1
            }
            if let last = trimmed.last, (last & 0x80) != 0 {
                trimmed.removeLast()
            }
        }
        guard let text = String(data: trimmed, encoding: .utf8) else {
            return false
        }
        return !text.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D && v != 0x0C) || v == 0x7F
        }
    }
}
