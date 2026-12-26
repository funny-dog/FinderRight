import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import AVFoundation
import CoreServices

/// 访达空格预览悬浮信息条使用的轻量文件元数据。
public struct QuickLookItemInfo: Equatable {
    public let url: URL
    public let isDirectory: Bool
    public let fileSize: Int64?
    public let modificationDate: Date?
    public let pixelWidth: Int?
    public let pixelHeight: Int?
    public let durationSeconds: TimeInterval?
    public let pageCount: Int?
    public let lineCount: Int?
    public let symlinkTargetName: String?

    public init(
        url: URL,
        isDirectory: Bool,
        fileSize: Int64? = nil,
        modificationDate: Date? = nil,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        durationSeconds: TimeInterval? = nil,
        pageCount: Int? = nil,
        lineCount: Int? = nil,
        symlinkTargetName: String? = nil
    ) {
        self.url = url
        self.isDirectory = isDirectory
        self.fileSize = fileSize
        self.modificationDate = modificationDate
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.durationSeconds = durationSeconds
        self.pageCount = pageCount
        self.lineCount = lineCount
        self.symlinkTargetName = symlinkTargetName
    }
}

/// 自有预览扩展的文档关键计数（数据已在内存，零额外 I/O）。
public enum PreviewDocumentSummary: Equatable {
    case lines(Int)
    case words(Int)
    case table(rows: Int, columns: Int)
    case tables(Int)
    case cells(Int)

    public static func from(_ document: PreviewDocument) -> PreviewDocumentSummary? {
        switch document {
        case .text(let source, _):
            return .lines(countLines(in: source))
        case .json(let raw, _, _):
            return .lines(countLines(in: raw))
        case .propertyList(let source, _, _):
            return .lines(countLines(in: source))
        case .markdown(let source, _):
            return .words(countWords(in: source))
        case .table(let table):
            return .table(rows: table.rows.count, columns: table.columns.count)
        case .database(let tables, _):
            return .tables(tables.count)
        case .notebook(let cells, _):
            return .cells(cells.count)
        }
    }

    public static func countLines(in text: String) -> Int {
        countLines(in: text.utf8)
    }

    public static func countLines<C: Collection>(in bytes: C) -> Int where C.Element == UInt8 {
        guard !bytes.isEmpty else { return 0 }
        var lines = 0
        var lastWasNewline = false
        for byte in bytes {
            if byte == 0x0A {
                lines += 1
                lastWasNewline = true
            } else {
                lastWasNewline = false
            }
        }
        return lastWasNewline ? lines : lines + 1
    }

    /// 格式化文档关键统计，供两个自有 Quick Look 预览扩展共用。
    public func formatted(localize: (String) -> String = { $0 }) -> String? {
        switch self {
        case .lines(let count) where count > 0:
            return count == 1 ? localize("1 line") : String(format: localize("%ld lines"), count)
        case .words(let count) where count > 0:
            return count == 1 ? localize("1 word") : String(format: localize("%ld words"), count)
        case .table(let rows, let columns):
            return String(format: localize("%ld rows × %ld columns"), rows, columns)
        case .tables(let count):
            return count == 1 ? localize("1 table") : String(format: localize("%ld tables"), count)
        case .cells(let count):
            return count == 1 ? localize("1 cell") : String(format: localize("%ld cells"), count)
        default:
            return nil
        }
    }

    /// 统计 Markdown 正文字数：CJK 字符按单字计，非 CJK 字母数字连续串按词计，忽略常见标记符号。
    public static func countWords(in text: String) -> Int {
        var count = 0
        var inWord = false
        for scalar in text.unicodeScalars {
            if isCJK(scalar) {
                if inWord {
                    count += 1
                    inWord = false
                }
                count += 1
            } else if CharacterSet.alphanumerics.contains(scalar) {
                inWord = true
            } else if inWord {
                count += 1
                inWord = false
            }
        }
        if inWord { count += 1 }
        return count
    }

    private static func isCJK(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x4E00...0x9FFF, 0x3400...0x4DBF, 0x20000...0x2A6DF,
             0x3040...0x30FF, 0xAC00...0xD7AF, 0xF900...0xFAFF:
            return true
        default:
            return false
        }
    }
}

/// 判断目标文件是否由 FinderRight 自有 Quick Look 扩展渲染，供悬浮条避让，避免双重状态栏。
public enum QuickLookExtensionOwnership {
    /// 自有预览扩展底栏的辅助功能标识，主 App 据此避让已渲染的扩展窗口。
    public static let statusBarAccessibilityIdentifier = "com.finderright.preview.status"
    public static let markdownExtensions: Set<String> = ["md", "markdown", "mdown", "mkd", "mkdn", "mdwn"]
    public static let archiveExtensions: Set<String> = PreviewContents.zipExtensions.union([
        "tar", "tgz", "gz", "xz", "txz", "7z", "rar", "bz2", "tbz2", "tbz", "iso", "pkg", "deb", "rpm"
    ])

    public static func isHandledByFinderRight(
        url: URL,
        previewExtensionEnabled: Bool,
        markdownExtensionEnabled: Bool,
        hasMarkdownConflict: Bool = false
    ) -> Bool {
        let resolvedURL = (url as NSURL).filePathURL ?? url
        guard resolvedURL.isFileURL else { return false }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey, .fileSizeKey]
        guard let values = try? resolvedURL.resourceValues(forKeys: keys) else { return false }

        // 符号链接与文件包（.app / .pages 等）均由系统预览接管
        if values.isSymbolicLink == true || values.isPackage == true {
            return false
        }

        let ext = resolvedURL.pathExtension.lowercased()
        if values.isDirectory == true {
            return previewExtensionEnabled
        }

        if markdownExtensions.contains(ext) {
            return markdownExtensionEnabled && !hasMarkdownConflict
        }

        guard previewExtensionEnabled else { return false }

        if archiveExtensions.contains(ext) {
            return true
        }
        if PreviewDocument.supports(resolvedURL) {
            if PreviewDocument.sniffsText(resolvedURL) {
                return looksLikeSmallTextFile(resolvedURL, fileSize: values.fileSize)
            }
            return true
        }
        return false
    }

    private static func looksLikeSmallTextFile(_ url: URL, fileSize: Int?) -> Bool {
        if let fileSize, fileSize > 50 * 1024 * 1024 { return false }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let sample = try? handle.read(upToCount: 4096) else { return false }
        if sample.isEmpty { return true }
        if sample.starts(with: [0xFF, 0xFE]) || sample.starts(with: [0xFE, 0xFF]) {
            return true
        }
        guard !sample.contains(0) else { return false }
        // 允许末尾截断多字节 UTF-8
        for drop in 0...min(3, sample.count) {
            if String(data: sample.dropLast(drop), encoding: .utf8) != nil {
                return true
            }
        }
        return false
    }
}

/// 仅读取文件属性与轻量文件头（不解码完整图片/视频，不递归扫描目录）。
public enum QuickLookMetadataReader {
    private static let maxTextLineCountBytes: Int64 = 1_048_576
    private static let resourceKeys: Set<URLResourceKey> = [
        .isDirectoryKey,
        .isPackageKey,
        .isSymbolicLinkKey,
        .fileSizeKey,
        .contentModificationDateKey,
        .contentTypeKey,
    ]

    public static func read(url: URL, isCancelled: () -> Bool = { false }) -> QuickLookItemInfo? {
        guard !isCancelled() else { return nil }
        let resolvedURL = (url as NSURL).filePathURL ?? url
        guard resolvedURL.isFileURL else { return nil }
        guard let values = try? resolvedURL.resourceValues(forKeys: resourceKeys) else { return nil }

        let isSymlink = values.isSymbolicLink == true
        let isPackage = values.isPackage == true
        let isDirectory = values.isDirectory == true && !isPackage && !isSymlink
        let fileSize = (isDirectory || isPackage) ? nil : values.fileSize.map(Int64.init)
        let modDate = values.contentModificationDate
        let symlinkTargetName: String? = isSymlink ? readSymlinkTargetName(resolvedURL) : nil

        var pixelWidth: Int?
        var pixelHeight: Int?
        var durationSeconds: TimeInterval?
        var pageCount: Int?
        var lineCount: Int?

        if !isDirectory && !isPackage && !isSymlink && !isCancelled() {
            let contentType = values.contentType ?? UTType(filenameExtension: resolvedURL.pathExtension)
            if let contentType {
                if contentType.conforms(to: .image) {
                    if let size = readImageDimensions(resolvedURL) {
                        pixelWidth = size.width
                        pixelHeight = size.height
                    }
                } else if contentType.conforms(to: .pdf) {
                    pageCount = readPDFPageCount(resolvedURL)
                } else if contentType.conforms(to: .movie)
                            || contentType.conforms(to: .video)
                            || contentType.conforms(to: .audio)
                            || contentType.conforms(to: .audiovisualContent) {
                    let media = readMediaMetadata(resolvedURL, includeDimensions: !contentType.conforms(to: .audio), isCancelled: isCancelled)
                    pixelWidth = media.width
                    pixelHeight = media.height
                    durationSeconds = media.duration
                } else if contentType.conforms(to: .text),
                          let size = fileSize, size > 0, size <= maxTextLineCountBytes {
                    lineCount = readTextLineCount(resolvedURL)
                }
            }
        }

        guard !isCancelled() else { return nil }
        return QuickLookItemInfo(
            url: resolvedURL,
            isDirectory: isDirectory,
            fileSize: fileSize,
            modificationDate: modDate,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            durationSeconds: durationSeconds,
            pageCount: pageCount,
            lineCount: lineCount,
            symlinkTargetName: symlinkTargetName
        )
    }

    private static func readSymlinkTargetName(_ url: URL) -> String? {
        guard let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path),
              !dest.isEmpty else { return nil }
        let name = (dest as NSString).lastPathComponent
        return name.isEmpty ? dest : name
    }

    private static func readTextLineCount(_ url: URL) -> Int? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              !data.isEmpty,
              data.count <= maxTextLineCountBytes,
              !data.contains(0) else { return nil }
        return PreviewDocumentSummary.countLines(in: data)
    }

    private static func readImageDimensions(_ url: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let rawWidth = properties[kCGImagePropertyPixelWidth] as? Int,
              let rawHeight = properties[kCGImagePropertyPixelHeight] as? Int,
              rawWidth > 0, rawHeight > 0 else {
            return nil
        }
        let orientation = (properties[kCGImagePropertyOrientation] as? Int) ?? 1
        // EXIF 方向 5..8 包含 90°/270° 旋转，显示宽高互换
        if (5...8).contains(orientation) {
            return (rawHeight, rawWidth)
        }
        return (rawWidth, rawHeight)
    }

    private static func readPDFPageCount(_ url: URL) -> Int? {
        guard let doc = CGPDFDocument(url as CFURL) else { return nil }
        let count = doc.numberOfPages
        return count > 0 ? count : nil
    }

    private static func readMediaMetadata(
        _ url: URL,
        includeDimensions: Bool,
        isCancelled: () -> Bool
    ) -> (width: Int?, height: Int?, duration: TimeInterval?) {
        var width: Int?
        var height: Int?
        var duration: TimeInterval?

        // 优先读 Spotlight 现成元数据，通常仅 1 ms 左右，零解码开销
        if let mdItem = MDItemCreateWithURL(kCFAllocatorDefault, url as CFURL) {
            if let seconds = MDItemCopyAttribute(mdItem, kMDItemDurationSeconds) as? Double,
               seconds.isFinite, seconds > 0 {
                duration = seconds
            }
            if includeDimensions,
               let w = MDItemCopyAttribute(mdItem, kMDItemPixelWidth) as? Int,
               let h = MDItemCopyAttribute(mdItem, kMDItemPixelHeight) as? Int,
               w > 0, h > 0 {
                width = w
                height = h
            }
        }

        // 未命中 Spotlight 索引时，对本地文件做一次轻量快速时长回退（限时避免慢盘阻塞）
        if duration == nil, !isCancelled() {
            let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
            let semaphore = DispatchSemaphore(value: 0)
            let box = LockedDurationBox()
            let task = Task.detached(priority: .utility) {
                if let cmTime = try? await asset.load(.duration) {
                    let seconds = CMTimeGetSeconds(cmTime)
                    if seconds.isFinite && seconds > 0 {
                        box.set(seconds)
                    }
                }
                semaphore.signal()
            }
            if semaphore.wait(timeout: .now() + .milliseconds(250)) == .timedOut {
                task.cancel()
            }
            duration = box.get()
        }

        return (width, height, duration)
    }

    private final class LockedDurationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: TimeInterval?

        func set(_ newValue: TimeInterval) {
            lock.lock()
            value = newValue
            lock.unlock()
        }

        func get() -> TimeInterval? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }
}

/// 格式化悬浮条展示文案。
public enum QuickLookInfoFormatter {
    public static func formatDuration(_ seconds: TimeInterval) -> String? {
        guard seconds.isFinite, seconds >= 0 else { return nil }
        let total = Int(seconds.rounded())
        guard total > 0 else { return nil }
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    public static func format(
        _ info: QuickLookItemInfo,
        dateFormatter: DateFormatter? = nil,
        localize: (String) -> String = { $0 }
    ) -> String {
        var parts: [String] = []

        if let target = info.symlinkTargetName, !target.isEmpty {
            parts.append("→ \(target)")
        }
        if let w = info.pixelWidth, let h = info.pixelHeight, w > 0, h > 0 {
            parts.append("\(w) × \(h)")
        }
        if let duration = info.durationSeconds, let formatted = formatDuration(duration) {
            parts.append(formatted)
        }
        if let pages = info.pageCount, pages > 0 {
            if pages == 1 {
                parts.append(localize("1 页"))
            } else {
                parts.append(String(format: localize("%ld 页"), pages))
            }
        }
        if let lines = info.lineCount, lines > 0 {
            if lines == 1 {
                parts.append(localize("1 行"))
            } else {
                parts.append(String(format: localize("%ld 行"), lines))
            }
        }
        if !info.isDirectory, let size = info.fileSize {
            parts.append(DiskUsage.formatted(size))
        }
        if let date = info.modificationDate {
            let formatter = dateFormatter ?? defaultDateFormatter()
            parts.append(String(format: localize("修改于 %@"), formatter.string(from: date)))
        }

        return parts.joined(separator: " · ")
    }

    public static func defaultDateFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }
}

/// 多选预览时按 Quick Look 窗口标题匹配当前展示的文件。
public enum QuickLookSelectionResolver {
    public static func pickActiveURL(from candidates: [URL], windowTitle: String?) -> URL? {
        guard !candidates.isEmpty else { return nil }
        if candidates.count == 1 { return candidates[0] }
        guard let rawTitle = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawTitle.isEmpty else {
            return candidates[0]
        }

        if let exact = candidates.first(where: { $0.lastPathComponent == rawTitle }) {
            return exact
        }
        if let prefixed = candidates.first(where: {
            let name = $0.lastPathComponent
            guard rawTitle.hasPrefix(name), rawTitle.count > name.count else { return false }
            let next = rawTitle[rawTitle.index(rawTitle.startIndex, offsetBy: name.count)]
            return next == " " || next == "(" || next == "（" || next == "—" || next == "-"
        }) {
            return prefixed
        }
        if let stemExact = candidates.first(where: {
            let stem = $0.deletingPathExtension().lastPathComponent
            return !stem.isEmpty && stem == rawTitle
        }) {
            return stemExact
        }
        return candidates[0]
    }
}

/// 悬浮信息条的屏幕贴边布局计算（纯几何，便于单测）。
public enum QuickLookBarLayout {
    public struct ScreenGeometry: Equatable {
        public let frame: CGRect
        public let visibleFrame: CGRect

        public init(frame: CGRect, visibleFrame: CGRect) {
            self.frame = frame
            self.visibleFrame = visibleFrame
        }
    }

    /// 将 AX 窗口坐标（主屏左上原点、Y 向下）转换为 AppKit 屏幕坐标（主屏左下原点、Y 向上）。
    public static func appKitWindowFrame(fromAXFrame axFrame: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: axFrame.origin.x,
            y: primaryScreenHeight - axFrame.origin.y - axFrame.size.height,
            width: axFrame.size.width,
            height: axFrame.size.height
        )
    }

    /// 计算悬浮条贴合位置：优先窗口底部外沿居中；底部空间不足时贴顶部外沿；仍不足时贴底部内沿。
    public static func barFrame(
        forWindowAXFrame axFrame: CGRect,
        contentSize: CGSize,
        screens: [ScreenGeometry],
        primaryScreenHeight: CGFloat,
        gap: CGFloat = 8,
        margin: CGFloat = 8
    ) -> CGRect {
        let windowFrame = appKitWindowFrame(fromAXFrame: axFrame, primaryScreenHeight: primaryScreenHeight)
        let targetScreen = bestScreen(for: windowFrame, in: screens)
        let bounds = targetScreen?.visibleFrame ?? CGRect(x: 0, y: 0, width: max(1280, windowFrame.maxX + 64), height: primaryScreenHeight)

        let maxAllowedWidth = max(160, bounds.width - margin * 2)
        let width = min(max(120, contentSize.width), maxAllowedWidth)
        let height = max(24, contentSize.height)

        let idealX = windowFrame.midX - width / 2
        let clampedX = min(max(idealX, bounds.minX + margin), bounds.maxX - margin - width)

        let belowY = windowFrame.minY - gap - height
        let aboveY = windowFrame.maxY + gap
        let finalY: CGFloat
        if belowY >= bounds.minY + margin {
            finalY = belowY
        } else if aboveY + height <= bounds.maxY - margin {
            finalY = aboveY
        } else {
            finalY = min(max(windowFrame.minY + 14, bounds.minY + margin), bounds.maxY - margin - height)
        }

        return CGRect(x: clampedX.rounded(), y: finalY.rounded(), width: width.rounded(), height: height.rounded())
    }

    private static func bestScreen(for windowFrame: CGRect, in screens: [ScreenGeometry]) -> ScreenGeometry? {
        guard !screens.isEmpty else { return nil }
        return screens.max { a, b in
            let ia = a.frame.intersection(windowFrame)
            let ib = b.frame.intersection(windowFrame)
            let areaA = ia.isNull ? 0 : ia.width * ia.height
            let areaB = ib.isNull ? 0 : ib.width * ib.height
            return areaA < areaB
        }
    }
}
