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
public struct PrintPaperSize: RawRepresentable, Hashable, Codable, Identifiable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let auto = Self(rawValue: "auto")
    public static let a4 = Self(rawValue: "A4")
    public static let a3 = Self(rawValue: "A3")
    public static let a5 = Self(rawValue: "A5")
    public static let b5 = Self(rawValue: "B5")
    public static let letter = Self(rawValue: "Letter")
    public static let legal = Self(rawValue: "Legal")
    public static let photo3_5x5 = Self(rawValue: "3.5x5")
    public static let photo4x6 = Self(rawValue: "4x6")
    public static let photo5x5 = Self(rawValue: "5x5")
    public static let photo5x7 = Self(rawValue: "5x7")

    fileprivate static let standardSizes: [Self] = [
        .a4, .a3, .a5, .b5, .letter, .legal, .photo3_5x5, .photo4x6, .photo5x5, .photo5x7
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
        case .photo3_5x5: return "3.5×5 英寸"
        case .photo4x6: return "4×6 英寸"
        case .photo5x5: return "5×5 英寸"
        case .photo5x7: return "5×7 英寸"
        default: return rawValue
        }
    }

    /// 传给 CUPS `lpr -o media=...` 的标准介质名；`.auto` 不显式覆盖打印机默认设置
    public var cupsMediaName: String? {
        switch self {
        case .auto: return nil
        default: return rawValue
        }
    }

    /// 驱动尺寸不可用时的备用页面尺寸（点，72 pt = 1 inch）
    public var pdfPageSize: CGSize {
        switch self {
        case .auto, .a4: return CGSize(width: 595, height: 842)
        case .a3: return CGSize(width: 842, height: 1191)
        case .a5: return CGSize(width: 420, height: 595)
        case .b5: return CGSize(width: 499, height: 709)
        case .letter: return CGSize(width: 612, height: 792)
        case .legal: return CGSize(width: 612, height: 1008)
        case .photo3_5x5: return CGSize(width: 252, height: 360)
        case .photo4x6: return CGSize(width: 288, height: 432)
        case .photo5x5: return CGSize(width: 360, height: 360)
        case .photo5x7: return CGSize(width: 360, height: 504)
        default: return Self.a4.pdfPageSize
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
        case "3.5x5", "oe_photo-l_3.5x5in", "3.5x5in":
            return .photo3_5x5
        case "4x6", "na_index-4x6_4x6in", "oe_photo-4x6_4x6in", "4x6in", "photo4x6":
            return .photo4x6
        case "5x5", "oe_square-photo_5x5in", "5x5in":
            return .photo5x5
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

/// 保留打印机默认值，只有用户明确选择档位时才覆盖驱动设置。
public struct PrintQuality: RawRepresentable, Hashable, Codable, Identifiable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let auto = Self(rawValue: "auto")
    public static let draft = Self(rawValue: "draft")
    public static let normal = Self(rawValue: "normal")
    public static let high = Self(rawValue: "high")

    public var id: String { rawValue }

    public var titleKey: String {
        switch self {
        case .auto: return "打印机默认"
        case .draft: return "草稿"
        case .normal: return "标准"
        case .high: return "最佳"
        default: return String(rawValue.dropFirst(rawValue.hasPrefix("driver:") ? 7 : 0))
        }
    }

    fileprivate static func fromDriver(_ value: String) -> PrintQuality? {
        switch value.lowercased() {
        case "draft", "3": return .draft
        case "normal", "standard", "4": return .normal
        case "high", "best", "5": return .high
        default: return nil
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

/// 打印纸张方向
public enum PrintOrientation: String, Codable, CaseIterable, Identifiable {
    case auto = "auto"
    case portrait = "portrait"
    case landscape = "landscape"

    public var id: String { rawValue }

    public var titleKey: String {
        switch self {
        case .auto: return "自动"
        case .portrait: return "纵向"
        case .landscape: return "横向"
        }
    }
}

/// 内容缩放方式
public enum PrintScaleMode: String, Codable, CaseIterable, Identifiable {
    case fit = "fit"
    case fill = "fill"
    case custom = "custom"

    public var id: String { rawValue }

    public var titleKey: String {
        switch self {
        case .fit: return "适应"
        case .fill: return "填满"
        case .custom: return "自定义"
        }
    }
}

/// 页边距预设
public enum PrintMarginPreset: String, Codable, CaseIterable, Identifiable {
    case auto = "auto"
    case none = "none"
    case narrow = "narrow"
    case standard = "standard"
    case wide = "wide"

    public var id: String { rawValue }

    public var titleKey: String {
        switch self {
        case .auto: return "默认"
        case .none: return "无额外边距"
        case .narrow: return "窄"
        case .standard: return "标准"
        case .wide: return "宽"
        }
    }

    /// 实际页边距（点，72 pt = 1 inch）。`.auto` 对 PDF/图片不额外缩边，对纯文本保留 36 pt 标准留白。
    public func effectivePoints(isText: Bool) -> CGFloat {
        switch self {
        case .auto: return isText ? 36 : 0
        case .none: return 0
        case .narrow: return 18
        case .standard: return 36
        case .wide: return 54
        }
    }
}

/// 内容在纸张上的九宫格对齐位置（行优先排列，便于直接映射到 3×3 网格）
public enum PrintAlignment: String, Codable, CaseIterable, Identifiable {
    case topLeft = "top-left"
    case topCenter = "top-center"
    case topRight = "top-right"
    case middleLeft = "middle-left"
    case center = "center"
    case middleRight = "middle-right"
    case bottomLeft = "bottom-left"
    case bottomCenter = "bottom-center"
    case bottomRight = "bottom-right"

    public var id: String { rawValue }

    public var horizontalFactor: CGFloat {
        switch self {
        case .topLeft, .middleLeft, .bottomLeft: return 0
        case .topCenter, .center, .bottomCenter: return 0.5
        case .topRight, .middleRight, .bottomRight: return 1
        }
    }

    /// 顶原点坐标系下的纵向系数（0 为顶部，1 为底部，与屏幕预览一致）
    public var verticalFactor: CGFloat {
        switch self {
        case .topLeft, .topCenter, .topRight: return 0
        case .middleLeft, .center, .middleRight: return 0.5
        case .bottomLeft, .bottomCenter, .bottomRight: return 1
        }
    }

    public var titleKey: String {
        switch self {
        case .topLeft: return "左上"
        case .topCenter: return "中上"
        case .topRight: return "右上"
        case .middleLeft: return "左中"
        case .center: return "居中"
        case .middleRight: return "右中"
        case .bottomLeft: return "左下"
        case .bottomCenter: return "中下"
        case .bottomRight: return "右下"
        }
    }
}

/// 纯文本打印字号（常用离散档位，直接标明具体磅值）
public enum PrintTextFontSize: String, Codable, CaseIterable, Identifiable {
    case compact = "compact"
    case small = "small"
    case medium = "medium"
    case large = "large"
    case extraLarge = "extra-large"

    public var id: String { rawValue }

    public var titleKey: String {
        switch self {
        case .compact: return "紧凑 (8 pt)"
        case .small: return "小 (9 pt)"
        case .medium: return "标准 (10.5 pt)"
        case .large: return "大 (12 pt)"
        case .extraLarge: return "特大 (14 pt)"
        }
    }

    public var points: CGFloat {
        switch self {
        case .compact: return 8.0
        case .small: return 9.0
        case .medium: return 10.5
        case .large: return 12.0
        case .extraLarge: return 14.0
        }
    }
}

/// 多页文档打印页码范围模式
public enum PrintPageRangeMode: String, Codable, CaseIterable, Identifiable {
    case all = "all"
    case current = "current"
    case custom = "custom"

    public var id: String { rawValue }

    public var titleKey: String {
        switch self {
        case .all: return "全部"
        case .current: return "当前页"
        case .custom: return "自定义"
        }
    }
}

/// 自定义页码范围解析错误
public enum PrintPageRangeError: Error, Equatable {
    case empty
    case invalidSyntax
    case reversedRange
    case outOfRange(maxPage: Int)
}

/// 解析类似 `1-3, 5, 7-9` 的 1-based 页码范围表达式
public enum PrintPageRangeParser {
    public static func parse(_ raw: String, totalPages: Int) -> Result<[Int], PrintPageRangeError> {
        guard totalPages > 0 else {
            return .failure(.outOfRange(maxPage: 0))
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.empty)
        }

        // 先按中英文逗号/顿号/分号分段，兼容 "1 - 3, 5" 及 "1 3 5"
        let separators = CharacterSet(charactersIn: ",，、;；")
        let rawSegments = trimmed.components(separatedBy: separators)
        var tokens: [String] = []
        for segment in rawSegments {
            let piece = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            if piece.isEmpty {
                return .failure(.invalidSyntax)
            }
            if piece.contains(where: { $0 == "-" || $0 == "–" || $0 == "—" || $0 == "~" }) {
                tokens.append(piece)
            } else {
                let sub = piece.split(whereSeparator: \.isWhitespace).map(String.init)
                tokens.append(contentsOf: sub)
            }
        }

        var pageSet = Set<Int>()
        for token in tokens {
            let normalizedDash = token
                .replacingOccurrences(of: "–", with: "-")
                .replacingOccurrences(of: "—", with: "-")
                .replacingOccurrences(of: "~", with: "-")
            let parts = normalizedDash.split(separator: "-", omittingEmptySubsequences: false)
            if parts.count == 1 {
                guard let page = Int(parts[0].trimmingCharacters(in: .whitespaces)), page >= 1 else {
                    return .failure(.invalidSyntax)
                }
                guard page <= totalPages else {
                    return .failure(.outOfRange(maxPage: totalPages))
                }
                pageSet.insert(page)
            } else if parts.count == 2 {
                let lhsStr = parts[0].trimmingCharacters(in: .whitespaces)
                let rhsStr = parts[1].trimmingCharacters(in: .whitespaces)
                guard !lhsStr.isEmpty, !rhsStr.isEmpty,
                      let start = Int(lhsStr), let end = Int(rhsStr),
                      start >= 1, end >= 1 else {
                    return .failure(.invalidSyntax)
                }
                guard start <= end else {
                    return .failure(.reversedRange)
                }
                guard end <= totalPages else {
                    return .failure(.outOfRange(maxPage: totalPages))
                }
                for page in start...end {
                    pageSet.insert(page)
                }
            } else {
                return .failure(.invalidSyntax)
            }
        }

        guard !pageSet.isEmpty else {
            return .failure(.empty)
        }
        return .success(pageSet.sorted())
    }
}

/// 驱动提供的纵向纸张尺寸和可打印范围（点，左上原点）。
public struct PrintPaperMetrics: Equatable {
    public let pageSize: CGSize
    public let printableRect: CGRect

    public init(pageSize: CGSize, printableRect: CGRect) {
        self.pageSize = pageSize
        self.printableRect = printableRect
    }
}

/// 打印排版控制参数（方向、缩放、边距、九宫格对齐、画布拖拽微调与纯文本字号）
public struct PrintLayoutOptions: Codable, Equatable {
    public static let minScalePercent: Double = 5
    public static let maxScalePercent: Double = 200
    public static let minNormalizedOffset: Double = -1.0
    public static let maxNormalizedOffset: Double = 1.0

    public var orientation: PrintOrientation
    public var scaleMode: PrintScaleMode
    /// 自定义缩放百分比（以「适应页面」为 100% 基准，范围 5...200）
    public var scalePercent: Double
    public var margin: PrintMarginPreset
    public var alignment: PrintAlignment
    /// 相对纸张宽度的归一化水平偏移（向右为正，范围 -1...1）
    public var offsetX: Double
    /// 相对纸张高度的归一化垂直偏移（向下为正，范围 -1...1）
    public var offsetY: Double
    public var textFontSize: PrintTextFontSize
    /// 随打印机和纸张重新获取，不写入偏好。
    public var paperMetrics: PrintPaperMetrics?

    public init(
        orientation: PrintOrientation = .auto,
        scaleMode: PrintScaleMode = .fit,
        scalePercent: Double = 100,
        margin: PrintMarginPreset = .auto,
        alignment: PrintAlignment = .center,
        offsetX: Double = 0,
        offsetY: Double = 0,
        textFontSize: PrintTextFontSize = .medium
    ) {
        self.orientation = orientation
        self.scaleMode = scaleMode
        self.scalePercent = scalePercent
        self.margin = margin
        self.alignment = alignment
        self.offsetX = offsetX
        self.offsetY = offsetY
        self.textFontSize = textFontSize
    }

    enum CodingKeys: String, CodingKey {
        case orientation, scaleMode, scalePercent, margin, alignment, offsetX, offsetY, textFontSize
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.orientation = try c.decodeIfPresent(PrintOrientation.self, forKey: .orientation) ?? .auto
        self.scaleMode = try c.decodeIfPresent(PrintScaleMode.self, forKey: .scaleMode) ?? .fit
        self.scalePercent = try c.decodeIfPresent(Double.self, forKey: .scalePercent) ?? 100
        self.margin = try c.decodeIfPresent(PrintMarginPreset.self, forKey: .margin) ?? .auto
        self.alignment = try c.decodeIfPresent(PrintAlignment.self, forKey: .alignment) ?? .center
        self.offsetX = try c.decodeIfPresent(Double.self, forKey: .offsetX) ?? 0
        self.offsetY = try c.decodeIfPresent(Double.self, forKey: .offsetY) ?? 0
        self.textFontSize = try c.decodeIfPresent(PrintTextFontSize.self, forKey: .textFontSize) ?? .medium
    }

    public var normalizedScalePercent: Double {
        let clamped = min(max(scalePercent.isFinite ? scalePercent : 100, Self.minScalePercent), Self.maxScalePercent)
        return (clamped * 100).rounded() / 100
    }

    public var normalizedOffsetX: Double {
        let v = offsetX.isFinite ? min(max(offsetX, Self.minNormalizedOffset), Self.maxNormalizedOffset) : 0
        return abs(v) < 0.0005 ? 0 : v
    }

    public var normalizedOffsetY: Double {
        let v = offsetY.isFinite ? min(max(offsetY, Self.minNormalizedOffset), Self.maxNormalizedOffset) : 0
        return abs(v) < 0.0005 ? 0 : v
    }

    public var hasManualOffset: Bool {
        normalizedOffsetX != 0 || normalizedOffsetY != 0
    }

    /// 是否处于未修改排版状态（原生 PDF 在此状态下可直接直通 `lpr`）
    public var isDefaultVisualLayout: Bool {
        orientation == .auto
            && scaleMode == .fit
            && margin == .auto
            && alignment == .center
            && !hasManualOffset
    }

    /// 持久化用户偏好时复位单次拖拽偏移，避免下次打印其他文件时意外跑偏
    public var persistedPreferences: PrintLayoutOptions {
        PrintLayoutOptions(
            orientation: orientation,
            scaleMode: scaleMode,
            scalePercent: normalizedScalePercent,
            margin: margin,
            alignment: alignment,
            offsetX: 0,
            offsetY: 0,
            textFontSize: textFontSize
        )
    }
}

/// 自定义打印尺寸输入轴
public enum PrintDimensionAxis: Equatable {
    case width
    case height
}

/// 预览画布与 PDF 合成共用的单一排版几何结果，保证所见即所得
public struct PrintLayoutGeometry: Equatable {
    /// 排版点与物理毫米的精确换算系数（72 pt = 1 inch = 25.4 mm）
    public static let pointsPerMillimeter: CGFloat = 72.0 / 25.4

    public let pageSize: CGSize
    public let resolvedOrientation: PrintOrientation
    public let marginPoints: CGFloat
    public let contentBoundsTopOrigin: CGRect
    public let contentBoundsBottomOrigin: CGRect
    public let drawRectTopOrigin: CGRect
    public let drawRectBottomOrigin: CGRect
    public let clipRectTopOrigin: CGRect
    public let clipRectBottomOrigin: CGRect
    public let effectiveScalePercent: Double
    public let effectiveOffset: CGPoint

    /// 当前内容实际打印物理尺寸（mm）
    public var drawSizeMillimeters: CGSize {
        CGSize(
            width: drawRectTopOrigin.width / Self.pointsPerMillimeter,
            height: drawRectTopOrigin.height / Self.pointsPerMillimeter
        )
    }

    /// 根据目标宽度或高度（mm）反推等比例缩放百分比（以「适应页面」为 100% 基准，钳制在 5...200）
    public static func scalePercent(
        forTargetMillimeters millimeters: Double,
        axis: PrintDimensionAxis,
        paperSize: PrintPaperSize,
        contentSize: CGSize,
        layout: PrintLayoutOptions
    ) -> Double? {
        guard millimeters.isFinite, millimeters > 0 else { return nil }
        var fitLayout = layout
        fitLayout.scaleMode = .fit
        let fitGeometry = compute(
            paperSize: paperSize,
            contentSize: contentSize,
            layout: fitLayout,
            isText: false
        )
        let fitDimensionPt = (axis == .width)
            ? fitGeometry.drawRectTopOrigin.width
            : fitGeometry.drawRectTopOrigin.height
        guard fitDimensionPt > 0 else { return nil }
        let targetPt = CGFloat(millimeters) * pointsPerMillimeter
        let rawPercent = Double((targetPt / fitDimensionPt) * 100.0)
        return PrintLayoutOptions(scaleMode: .custom, scalePercent: rawPercent).normalizedScalePercent
    }

    /// 将毫米数值格式化为紧凑字符串（最多 1 位小数，整数省略 `.0`）
    public static func formatMillimeters(_ value: CGFloat) -> String {
        guard value.isFinite, value > 0 else { return "" }
        let rounded = (Double(value) * 10).rounded() / 10
        if abs(rounded - rounded.rounded()) < 0.05 {
            return String(format: "%.0f", rounded)
        }
        return String(format: "%.1f", rounded)
    }

    /// 解析用户输入的毫米数值（容忍空白、末尾 `mm` 及全角小数点）
    public static func parseMillimeters(_ raw: String) -> Double? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "。", with: ".")
            .replacingOccurrences(of: "．", with: ".")
        if text.hasSuffix("mm") {
            text = String(text.dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.isEmpty, let value = Double(text), value.isFinite, value > 0 else {
            return nil
        }
        return value
    }

    /// 计算最终纸张尺寸、可打印内容框、内容绘制框及裁切框（同时输出顶原点与底原点坐标）
    public static func compute(
        paperSize: PrintPaperSize,
        contentSize: CGSize,
        layout: PrintLayoutOptions,
        isText: Bool = false
    ) -> PrintLayoutGeometry {
        let portraitSize = layout.paperMetrics?.pageSize ?? paperSize.pdfPageSize
        let resolvedOrientation: PrintOrientation
        switch layout.orientation {
        case .portrait:
            resolvedOrientation = .portrait
        case .landscape:
            resolvedOrientation = .landscape
        case .auto:
            if !isText && contentSize.width > 0 && contentSize.height > 0
                && contentSize.width > contentSize.height * 1.02 {
                resolvedOrientation = .landscape
            } else {
                resolvedOrientation = .portrait
            }
        }

        let pageSize = resolvedOrientation == .landscape
            ? CGSize(width: portraitSize.height, height: portraitSize.width)
            : portraitSize

        let pageBounds = CGRect(origin: .zero, size: pageSize)
        let printable: CGRect
        if let rect = layout.paperMetrics?.printableRect {
            printable = resolvedOrientation == .landscape
                ? CGRect(x: rect.minY, y: portraitSize.width - rect.maxX, width: rect.height, height: rect.width)
                : rect
        } else {
            printable = pageBounds
        }

        let rawMargin = layout.margin.effectivePoints(isText: isText)
        let maxAllowedMargin = min(pageSize.width, pageSize.height) * 0.4
        let marginPoints = min(max(rawMargin, 0), maxAllowedMargin)

        // 用户边距从纸边起算，不在硬件留白上再叠加一层。
        let intersection = pageBounds.insetBy(dx: marginPoints, dy: marginPoints).intersection(printable)
        let contentBoundsTop = intersection.isEmpty ? printable : intersection
        let contentBoundsBottom = flipY(contentBoundsTop, pageHeight: pageSize.height)

        let safeContent = (contentSize.width > 0 && contentSize.height > 0)
            ? contentSize
            : contentBoundsTop.size

        let fitScale = min(contentBoundsTop.width / safeContent.width, contentBoundsTop.height / safeContent.height)
        let fillScale = max(contentBoundsTop.width / safeContent.width, contentBoundsTop.height / safeContent.height)

        let actualScale: CGFloat
        let effectiveScalePercent: Double
        if isText {
            actualScale = fitScale
            effectiveScalePercent = 100
        } else {
            switch layout.scaleMode {
            case .fit:
                actualScale = fitScale
                effectiveScalePercent = 100
            case .fill:
                actualScale = fillScale
                effectiveScalePercent = fitScale > 0 ? Double((fillScale / fitScale) * 100) : 100
            case .custom:
                let pct = layout.normalizedScalePercent
                actualScale = fitScale * CGFloat(pct / 100.0)
                effectiveScalePercent = pct
            }
        }

        let drawSize = CGSize(width: safeContent.width * actualScale, height: safeContent.height * actualScale)
        let baseX = contentBoundsTop.minX + (contentBoundsTop.width - drawSize.width) * (isText ? 0.5 : layout.alignment.horizontalFactor)
        let baseY = contentBoundsTop.minY + (contentBoundsTop.height - drawSize.height) * (isText ? 0.5 : layout.alignment.verticalFactor)

        let offsetDX = isText ? 0 : CGFloat(layout.normalizedOffsetX) * pageSize.width
        let offsetDY = isText ? 0 : CGFloat(layout.normalizedOffsetY) * pageSize.height

        // 能放下的轴只移动到可打印边缘。填满或主动放大时仍可拖动选择裁切部分。
        func position(_ requested: CGFloat, length: CGFloat, minEdge: CGFloat, maxEdge: CGFloat) -> CGFloat {
            guard layout.paperMetrics != nil else { return requested }
            let opposite = maxEdge - length
            return min(max(requested, min(minEdge, opposite)), max(minEdge, opposite))
        }
        let drawTop = CGRect(
            x: position(baseX + offsetDX, length: drawSize.width, minEdge: printable.minX, maxEdge: printable.maxX),
            y: position(baseY + offsetDY, length: drawSize.height, minEdge: printable.minY, maxEdge: printable.maxY),
            width: drawSize.width,
            height: drawSize.height
        )
        let drawBottom = flipY(drawTop, pageHeight: pageSize.height)

        let clipToContentBounds = !isText && marginPoints > 0 && !layout.hasManualOffset && layout.scaleMode == .fill
        let clipTop = clipToContentBounds ? contentBoundsTop : printable
        let clipBottom = flipY(clipTop, pageHeight: pageSize.height)

        return PrintLayoutGeometry(
            pageSize: pageSize,
            resolvedOrientation: resolvedOrientation,
            marginPoints: marginPoints,
            contentBoundsTopOrigin: contentBoundsTop,
            contentBoundsBottomOrigin: contentBoundsBottom,
            drawRectTopOrigin: drawTop,
            drawRectBottomOrigin: drawBottom,
            clipRectTopOrigin: clipTop,
            clipRectBottomOrigin: clipBottom,
            effectiveScalePercent: effectiveScalePercent,
            effectiveOffset: CGPoint(x: (drawTop.minX - baseX) / pageSize.width,
                                     y: (drawTop.minY - baseY) / pageSize.height)
        )
    }

    /// 拖拽接近水平/垂直零偏移时执行轻吸附，便于手动摆回居中
    public static func snapNormalizedOffset(
        rawX: Double,
        rawY: Double,
        threshold: Double = 0.015
    ) -> (x: Double, y: Double, snappedX: Bool, snappedY: Bool) {
        let clampedX = min(max(rawX.isFinite ? rawX : 0, PrintLayoutOptions.minNormalizedOffset), PrintLayoutOptions.maxNormalizedOffset)
        let clampedY = min(max(rawY.isFinite ? rawY : 0, PrintLayoutOptions.minNormalizedOffset), PrintLayoutOptions.maxNormalizedOffset)
        let snapX = abs(clampedX) <= threshold
        let snapY = abs(clampedY) <= threshold
        return (snapX ? 0 : clampedX, snapY ? 0 : clampedY, snapX, snapY)
    }

    private static func flipY(_ rect: CGRect, pageHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: pageHeight - rect.maxY, width: rect.width, height: rect.height)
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
    /// 按原始介质名匹配，避免同尺寸的普通纸和无边距纸互相覆盖。
    public var paperNames: [PrintPaperSize: String] = [:]
    public var paperMetricsByToken: [String: PrintPaperMetrics] = [:]
    public private(set) var defaultPaperToken: String?

    public func paperMetrics(for paper: PrintPaperSize) -> PrintPaperMetrics {
        let size = paper == .auto ? defaultPaperSize ?? .a4 : paper
        let token = paper == .auto ? defaultPaperToken ?? rawPaperTokens[size] : rawPaperTokens[size]
        if let token, let metrics = paperMetricsByToken[token] { return metrics }

        // 无法获取驱动信息时保守使用「窄」边距。驱动明确返回零边距时保留整页。
        let bounds = CGRect(origin: .zero, size: size.pdfPageSize)
        let inset = PrintMarginPreset.narrow.effectivePoints(isText: false)
        return PrintPaperMetrics(pageSize: bounds.size, printableRect: bounds.insetBy(dx: inset, dy: inset))
    }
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

    public private(set) var mediaTypes: [String] = []
    public private(set) var mediaTypeNames: [String: String] = [:]
    fileprivate var mediaTypeKey: String?

    public private(set) var maxCopies = PrintOptions.maxCopies
    public private(set) var qualityNames: [PrintQuality: String] = [:]
    public private(set) var selectableQualities: [PrintQuality] = [.auto]
    fileprivate var qualityKey: String?
    fileprivate var qualityValues: [PrintQuality: String] = [:]

    /// PPD 只补充名称和份数限制，可选值以当前队列公布的选项为准。
    public mutating func loadDriverDetails(ppd: String, language: String) {
        for line in ppd.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("*cupsMaxCopies:") {
                if let limit = Int(line.dropFirst("*cupsMaxCopies:".count).trimmingCharacters(in: .whitespaces)), limit > 0 {
                    maxCopies = min(PrintOptions.maxCopies, limit)
                }
                continue
            }
            guard let space = line.firstIndex(of: " ") else { continue }
            let key = line[..<space].dropFirst()
            let preferred = key.hasPrefix("\(language).")
            let option = preferred ? String(key.dropFirst(language.count + 1)) : String(key)
            guard option == mediaTypeKey || option == qualityKey else { continue }
            let entry = line[line.index(after: space)...].prefix { $0 != ":" }
            guard let slash = entry.firstIndex(of: "/") else { continue }
            let token = String(entry[..<slash])
            let name = entry[entry.index(after: slash)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            if option == mediaTypeKey, mediaTypes.contains(token), preferred || mediaTypeNames[token] == nil {
                mediaTypeNames[token] = name
            } else if option == qualityKey, let quality = qualityValues.first(where: { $0.value == token })?.key,
                      preferred || qualityNames[quality] == nil {
                qualityNames[quality] = name
            }
        }
    }

    public var supportsDuplex: Bool {
        supportedDuplexModes.contains { $0 != .oneSided }
    }

    /// 弹窗中展示的完整纸张列表（始终以 `.auto` 开头）
    public var selectablePaperSizes: [PrintPaperSize] {
        [.auto] + supportedPaperSizes
    }

    /// 未探测到能力时只保留队列默认值。
    public static let unknown = PrinterCapabilities(isDetected: false, supportedPaperSizes: [])

    public init(
        isDetected: Bool,
        supportedPaperSizes: [PrintPaperSize],
        rawPaperTokens: [PrintPaperSize: String] = [:],
        defaultPaperSize: PrintPaperSize? = nil,
        supportsColor: Bool? = nil,
        supportsColorSelection: Bool = false,
        colorOptionKey: String? = nil,
        colorOptionValue: String? = nil,
        grayscaleOptionValue: String? = nil,
        supportedDuplexModes: [PrintDuplexMode] = [.oneSided]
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
    public static func parse(
        lpoptionsOutput: String,
        paperMetrics: [String: PrintPaperMetrics] = [:]
    ) -> PrinterCapabilities {
        var parsedAnyOption = false
        var rawTokensBySize: [PrintPaperSize: String] = [:]
        var defaultPaper: PrintPaperSize?
        var defaultToken: String?

        var colorKey: String?
        var colorVal: String?
        var grayVal: String?
        var foundColorOption = false

        var mediaTypeKey: String?
        var mediaTypes: [String] = []
        var qualityKey: String?
        var qualityValues: [PrintQuality: String] = [:]
        var qualities: [PrintQuality] = [.auto]
        var extraSizes: [PrintPaperSize] = []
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
                    if isDefault { defaultToken = clean }
                    guard !clean.isEmpty, clean != "auto", !clean.hasPrefix("Custom.") else { continue }
                    let size: PrintPaperSize
                    if let standard = PrintPaperSize.fromPPDToken(clean), rawTokensBySize[standard] == nil {
                        size = standard
                    } else if paperMetrics[clean] != nil, !rawTokensBySize.values.contains(clean) {
                        // 非标准纸与无边距变体只有拿到真实尺寸才可用于排版。
                        size = PrintPaperSize(rawValue: clean)
                        guard rawTokensBySize[size] == nil else { continue }
                        extraSizes.append(size)
                    } else {
                        continue
                    }
                    rawTokensBySize[size] = clean
                    if isDefault { defaultPaper = size }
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
            } else if (lowerKey == "mediatype" || lowerKey == "media-type"), mediaTypes.isEmpty {
                mediaTypeKey = key
                for token in tokens {
                    let value = token.hasPrefix("*") ? String(token.dropFirst()) : token
                    if !value.isEmpty, !mediaTypes.contains(value) { mediaTypes.append(value) }
                }
            } else if ["cupsprintquality", "print-quality", "printquality", "quality"].contains(lowerKey), qualityKey == nil {
                qualityKey = key
                for token in tokens {
                    let value = token.hasPrefix("*") ? String(token.dropFirst()) : token
                    guard !value.isEmpty, !qualityValues.values.contains(value) else { continue }
                    var quality = PrintQuality.fromDriver(value) ?? PrintQuality(rawValue: value)
                    if quality == .auto || qualityValues[quality] != nil {
                        quality = PrintQuality(rawValue: "driver:" + value)
                    }
                    qualities.append(quality)
                    qualityValues[quality] = value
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

        let orderedSizes = PrintPaperSize.standardSizes.filter { rawTokensBySize[$0] != nil } + extraSizes
        let supportsColor: Bool?
        let supportsColorSelection: Bool
        if foundColorOption {
            supportsColor = (colorVal != nil)
            supportsColorSelection = (colorVal != nil && grayVal != nil)
        } else {
            // 驱动未声明色彩选项（常见于黑白激光机或仅默认输出的简单驱动）
            supportsColor = nil
            supportsColorSelection = false
        }

        var capabilities = PrinterCapabilities(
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
        capabilities.defaultPaperToken = defaultToken
        capabilities.mediaTypeKey = mediaTypeKey
        capabilities.mediaTypes = mediaTypes
        capabilities.paperMetricsByToken = paperMetrics
        capabilities.qualityKey = qualityKey
        capabilities.qualityValues = qualityValues
        capabilities.selectableQualities = qualities
        return capabilities
    }
}

/// 打印设置弹窗参数（既用于执行，也用于持久化用户最近偏好）
public struct PrintOptions: Codable, Equatable {
    public static let minCopies = 1
    public static let maxCopies = 99

    /// 目标打印机 CUPS 队列 ID；nil 表示使用系统默认打印机
    public var printerID: String?
    public var paperSize: PrintPaperSize
    public var mediaType: String?
    public var quality: PrintQuality
    public var colorMode: PrintColorMode
    public var copies: Int
    public var duplex: PrintDuplexMode
    public var layout: PrintLayoutOptions

    public init(
        printerID: String? = nil,
        paperSize: PrintPaperSize = .auto,
        mediaType: String? = nil,
        quality: PrintQuality = .auto,
        colorMode: PrintColorMode = .color,
        copies: Int = 1,
        duplex: PrintDuplexMode = .oneSided,
        layout: PrintLayoutOptions = PrintLayoutOptions()
    ) {
        self.printerID = printerID
        self.paperSize = paperSize
        self.mediaType = mediaType
        self.quality = quality
        self.colorMode = colorMode
        self.copies = copies
        self.duplex = duplex
        self.layout = layout
    }

    enum CodingKeys: String, CodingKey {
        case printerID, paperSize, mediaType, quality, colorMode, copies, duplex, layout
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.printerID = try c.decodeIfPresent(String.self, forKey: .printerID)
        self.paperSize = try c.decodeIfPresent(PrintPaperSize.self, forKey: .paperSize) ?? .auto
        self.mediaType = try c.decodeIfPresent(String.self, forKey: .mediaType)
        self.quality = try c.decodeIfPresent(PrintQuality.self, forKey: .quality) ?? .auto
        self.colorMode = try c.decodeIfPresent(PrintColorMode.self, forKey: .colorMode) ?? .color
        self.copies = try c.decodeIfPresent(Int.self, forKey: .copies) ?? 1
        self.duplex = try c.decodeIfPresent(PrintDuplexMode.self, forKey: .duplex) ?? .oneSided
        self.layout = try c.decodeIfPresent(PrintLayoutOptions.self, forKey: .layout) ?? PrintLayoutOptions()
    }

    public var normalizedCopies: Int {
        min(max(copies, Self.minCopies), Self.maxCopies)
    }

    /// 实际用于预览与 PDF 合成的目标纸张（`.auto` 时回退到打印机默认纸张或 A4）
    public func effectivePaperSize(capabilities: PrinterCapabilities?) -> PrintPaperSize {
        if paperSize != .auto { return paperSize }
        return capabilities?.defaultPaperSize ?? .a4
    }

    /// 判定在当前参数下该路由是否需要合成临时排版 PDF（原生 PDF 未指定跨纸张缩印、未改排版且未选页码范围时可直通）
    public func needsPDFSynthesis(
        for route: PrintSupport.DeliveryRoute,
        hasCustomPageSelection: Bool = false
    ) -> Bool {
        switch route {
        case .directCUPS(let fitToPage):
            if fitToPage {
                // 图片统一合成 PDF，保证纸张、方向、边距、缩放和拖拽偏移与预览 100% 一致
                return true
            }
            return paperSize != .auto || layout.paperMetrics != nil
                || !layout.isDefaultVisualLayout || hasCustomPageSelection
        case .convertImageToPNG, .renderTextToPDF:
            return true
        case .defaultApp:
            return false
        }
    }

    /// 保存为下次默认偏好时，份数复位为 1、拖拽偏移归零，避免误按上次临时设置重复打印
    public var persistedPreferences: PrintOptions {
        PrintOptions(
            printerID: printerID,
            paperSize: paperSize,
            mediaType: mediaType,
            quality: quality,
            colorMode: colorMode,
            copies: 1,
            duplex: duplex,
            layout: layout.persistedPreferences
        )
    }

    /// 将当前选项收敛到目标打印机支持的能力范围内
    public func clamped(to capabilities: PrinterCapabilities) -> PrintOptions {
        var result = self
        if result.paperSize != .auto,
           !capabilities.supportedPaperSizes.contains(result.paperSize) {
            result.paperSize = .auto
        }
        if let mediaType, !capabilities.mediaTypes.contains(mediaType) { result.mediaType = nil }
        if !capabilities.selectableQualities.contains(quality) { result.quality = .auto }
        if !capabilities.supportsColorSelection, capabilities.supportsColor == false {
            result.colorMode = .grayscale
        }
        if !capabilities.supportedDuplexModes.contains(result.duplex) {
            result.duplex = .oneSided
        }
        result.copies = min(normalizedCopies, capabilities.maxCopies)
        return result
    }

    /// 构造传给 macOS CUPS `/usr/bin/lpr` 的安全参数列表。
    /// 注意：CUPS `lpr` 不支持 `--` 选项结束符，会对 `--` 报「未知选项“-”」；
    /// 改为将 `-` 开头的相对路径补前缀 `./` 以避免选项注入，绝对路径（`/` 开头）直接安全传入。
    public func lprArguments(
        for filePath: String,
        fitToPage: Bool,
        capabilities: PrinterCapabilities? = nil,
        jobTitle: String? = nil
    ) -> [String] {
        var args: [String] = []
        if let printerID, !printerID.isEmpty {
            args += ["-P", printerID]
        }
        let count = min(normalizedCopies, capabilities?.maxCopies ?? Self.maxCopies)
        if count > 1 {
            args += ["-#", "\(count)"]
        }
        if let jobTitle, !jobTitle.isEmpty {
            args += ["-T", jobTitle]
        }

        if paperSize != .auto {
            let canSpecifyPaper = capabilities.map { $0.supportedPaperSizes.contains(paperSize) } ?? true
            if canSpecifyPaper, let media = capabilities?.rawPaperTokens[paperSize] ?? paperSize.cupsMediaName {
                args += ["-o", "media=\(media)"]
            }
        }

        if let mediaType, let capabilities, let key = capabilities.mediaTypeKey,
           capabilities.mediaTypes.contains(mediaType) {
            args += ["-o", "\(key)=\(mediaType)"]
        }

        if let key = capabilities?.qualityKey, let value = capabilities?.qualityValues[quality] {
            args += ["-o", "\(key)=\(value)"]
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
        let safePath = filePath.hasPrefix("-") ? "./\(filePath)" : filePath
        args.append(safePath)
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
