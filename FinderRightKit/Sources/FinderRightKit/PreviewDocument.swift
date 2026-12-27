import Foundation

public enum PreviewDocumentError: String, LocalizedError {
    case invalid = "Invalid or unsupported preview document"
    case tooLarge = "The file is too large to preview"
    case database = "Unable to read the SQLite database"
    public var errorDescription: String? { rawValue }
}

public struct PreviewNotebookCell {
    public let kind: String
    public let source: String
    public let outputs: [String]
    public let omittedRichOutput: Bool
}

public enum PreviewDocument {
    case text(String, truncated: Bool = false)
    case notebook([PreviewNotebookCell], truncated: Bool)
    case database([PreviewDatabaseTable], truncated: Bool)
    /// frontMatter 为文件开头 `---` 包围的 YAML 元信息，单独以等宽原文显示，不参与 Markdown 解析。
    case markdown(String, frontMatter: String?)
    /// CSV / TSV：单张表格，首行为表头
    case table(PreviewDatabaseTable)
    /// plist：binary 为 true 表示原文件是二进制，已转换为 XML 显示
    case propertyList(String, binary: Bool, truncated: Bool)
    /// JSON：formatted 非 nil 表示原文件是小体积单行压缩 JSON，已提供可读的格式化版本
    case json(raw: String, formatted: String?, truncated: Bool)

    public static let textExtensions: Set<String> = ["yaml", "yml", "toml", "ini"]
    public static let jsonExtensions: Set<String> = ["json"]
    public static let databaseExtensions: Set<String> = ["sqlite", "sqlite3"]
    public static let propertyListExtensions: Set<String> = ["plist"]
    /// 系统不认识（动态 UTI）或认识但没有预览器的文本格式；扩展名不保证内容是文本，按内容判断。
    public static let sniffedTextExtensions: Set<String> = [
        // 配置
        "conf", "config", "cfg", "cnf", "properties", "env",
        // 源码（系统已认识的语言由系统文本预览处理）
        "cjs", "tsx", "jsx", "vue", "svelte", "css", "scss", "sass", "less",
        "lua", "fish", "cs", "kt", "kts", "go", "rs", "dart", "scala", "groovy", "gradle",
        "jl", "ex", "exs", "erl", "hs", "clj", "elm", "zig", "nim",
        "sql", "graphql", "gql", "proto", "tf", "hcl", "nix", "cmake",
        // 结构化文本
        "jsonl", "ndjson", "jsonc", "json5", "lock",
        // 字幕与标记文档
        "srt", "vtt", "ass", "rst", "adoc", "tex", "bib", "org"
    ]

    public static func supports(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return textExtensions.contains(ext) || jsonExtensions.contains(ext) || databaseExtensions.contains(ext)
            || ext == "ipynb" || PreviewDelimited.csvExtensions.contains(ext) || PreviewDelimited.tsvExtensions.contains(ext)
            || propertyListExtensions.contains(ext) || sniffsText(url)
    }

    /// 点文件与无扩展名文件（系统标为 public.data / public.unix-executable）及常见配置扩展名，
    /// 需按内容判断是否为文本；读取失败时应交回系统默认预览，而不是显示错误。
    public static func sniffsText(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext.isEmpty || sniffedTextExtensions.contains(ext)
    }

    public static func read(_ url: URL, request: PreviewRequest? = nil) throws -> PreviewDocument {
        try request?.checkCancellation()
        let ext = url.pathExtension.lowercased()
        if databaseExtensions.contains(ext) {
            return try PreviewDatabase.read(url, request: request)
        }
        if PreviewDelimited.csvExtensions.contains(ext) || PreviewDelimited.tsvExtensions.contains(ext) {
            return try PreviewDelimited.read(url)
        }
        if propertyListExtensions.contains(ext) {
            return try readPropertyList(url)
        }
        if jsonExtensions.contains(ext) {
            return try readJSON(url)
        }
        if textExtensions.contains(ext) || sniffsText(url) {
            let (text, truncated) = try readTextPrefix(url)
            if !truncated, (ext.isEmpty || ext == "jsonl" || ext == "ndjson"),
               let formatted = PreviewJSONFormatter.formatMinified(text) {
                return .json(raw: text, formatted: formatted, truncated: false)
            }
            return .text(text, truncated: truncated)
        }
        guard ext == "ipynb" else { throw PreviewDocumentError.invalid }
        let data = try boundedData(url, limit: 5 * 1_048_576)
        guard let notebook = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = notebook["nbformat"] as? Int, version == 4,
              let rawCells = notebook["cells"] as? [[String: Any]] else {
            throw PreviewDocumentError.invalid
        }
        var cells: [PreviewNotebookCell] = []
        var truncated = rawCells.count > 200
        for raw in rawCells.prefix(200) {
            try request?.checkCancellation()
            guard let kind = raw["cell_type"] as? String, ["markdown", "code", "raw"].contains(kind),
                  let source = notebookText(raw["source"]) else { throw PreviewDocumentError.invalid }
            var outputs: [String] = []
            var omitted = false
            if kind == "code", let rawOutputs = raw["outputs"] as? [[String: Any]] {
                truncated = truncated || rawOutputs.count > 100
                for output in rawOutputs.prefix(100) {
                    try request?.checkCancellation()
                    if let text = notebookText(output["text"]) { outputs.append(text) }
                    else if let data = output["data"] as? [String: Any] {
                        if let text = notebookText(data["text/plain"]) { outputs.append(text) }
                        else { omitted = true }
                    } else if let traceback = output["traceback"] as? [String] {
                        outputs.append(traceback.joined(separator: "\n"))
                    }
                }
            }
            cells.append(PreviewNotebookCell(kind: kind, source: source, outputs: outputs, omittedRichOutput: omitted))
        }
        return .notebook(cells, truncated: truncated)
    }

    /// 供独立的 Markdown 预览扩展使用；上限与纯文本一致，1 MiB 文档解析排版约需 1 秒。
    public static func readMarkdown(_ url: URL, request: PreviewRequest? = nil) throws -> PreviewDocument {
        try request?.checkCancellation()
        var text = try decodeText(boundedData(url, limit: 1_048_576))
        try request?.checkCancellation()
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        // Swift 把 \r\n 视为一个字符，按任意换行切分才能兼容 Windows 换行；拼回时统一为 \n。
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        func isFence(_ line: Substring, _ marks: Set<String>) -> Bool {
            marks.contains(line.trimmingCharacters(in: .whitespaces))
        }
        // 只认第一行就是 --- 且后面有闭合行的情况；否则开头的 --- 是普通分隔线。
        if let first = lines.first, isFence(first, ["---"]),
           let end = lines.dropFirst().firstIndex(where: { isFence($0, ["---", "..."]) }) {
            let frontMatter = lines[1..<end].joined(separator: "\n")
            return .markdown(lines[(end + 1)...].joined(separator: "\n"), frontMatter: frontMatter)
        }
        return .markdown(text, frontMatter: nil)
    }

    private static func readJSON(_ url: URL) throws -> PreviewDocument {
        let (text, truncated) = try readTextPrefix(url)
        let formatted = truncated ? nil : PreviewJSONFormatter.formatMinified(text)
        return .json(raw: text, formatted: formatted, truncated: truncated)
    }

    /// 限长读取并解码文本，纯文本与 CSV 共用；截断边界按 UTF-8/UTF-16 处理后再交给解码。
    static func readTextPrefix(
        _ url: URL, limit: Int = 1_048_576, fallbackEncoding: String.Encoding? = nil
    ) throws -> (text: String, truncated: Bool) {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw PreviewDocumentError.invalid }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var data = try file.read(upToCount: limit + 2) ?? Data()
        let truncated = data.count > limit
        if truncated {
            let utf16LE = data.starts(with: [0xFF, 0xFE])
            let utf16BE = data.starts(with: [0xFE, 0xFF])
            let unitSize = utf16LE || utf16BE ? 2 : 1
            let crlf: [UInt8] = utf16LE ? [13, 0, 10, 0] : utf16BE ? [0, 13, 0, 10] : [13, 10]
            let splitCRLF = data[(limit - unitSize)...].starts(with: crlf)
            data = Data(data.prefix(limit - (splitCRLF ? unitSize : 0)))
            // 限长可能落在字符中间：只移除尾部未完成的编码单元，再严格解码以拒绝二进制内容。
            if utf16LE || utf16BE {
                let littleEndian = utf16LE
                let last = data.count - 2
                let unit = littleEndian ? UInt16(data[last]) | UInt16(data[last + 1]) << 8
                                        : UInt16(data[last]) << 8 | UInt16(data[last + 1])
                if (0xD800...0xDBFF).contains(unit) { data.removeLast(2) }
            } else if let last = data.indices.last {
                var start = last
                while start > 0, data[start] & 0xC0 == 0x80 { start -= 1 }
                let lead = data[start]
                let length: Int
                switch lead {
                case 0xC2...0xDF: length = 2
                case 0xE0...0xEF: length = 3
                case 0xF0...0xF4: length = 4
                default: length = 1
                }
                if data.count - start < length { data.removeSubrange(start...) }
            }
        }
        var text = try decodeText(data, fallbackEncoding: fallbackEncoding)
        if truncated, let newline = text.lastIndex(where: \.isNewline) {
            text = String(text[...newline])
        }
        return (text, truncated)
    }

    private static func decodeText(_ data: Data, fallbackEncoding: String.Encoding? = nil) throws -> String {
        let encoding: String.Encoding = data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) ? .utf16 : .utf8
        if let text = String(data: data, encoding: encoding) {
            guard !text.contains("\0") else { throw PreviewDocumentError.invalid }
            return text
        }
        // 备用编码（如 CSV 的 GB18030）：限长可能把双字节字符切成两半，依次去掉末尾不完整字节重试。
        if let fallback = fallbackEncoding {
            for drop in 0...3 {
                if let text = String(data: data.dropLast(drop), encoding: fallback) {
                    guard !text.contains("\0") else { throw PreviewDocumentError.invalid }
                    return text
                }
            }
        }
        throw PreviewDocumentError.invalid
    }

    /// plist 显示为可读文本：二进制转成 XML，文本 plist 保留原文（注释与键顺序不动）。
    private static func readPropertyList(_ url: URL) throws -> PreviewDocument {
        let data = try boundedData(url, limit: 1_048_576)
        guard data.starts(with: Array("bplist".utf8)) else {
            return .propertyList(try decodeText(data), binary: false, truncated: false)
        }
        // plist 无法只解析一部分，超限已抛 tooLarge；二进制解析失败按无效文件处理。
        let object: Any
        do { object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) }
        catch { throw PreviewDocumentError.invalid }
        let xml = try PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0)
        guard var text = String(data: xml, encoding: .utf8) else { throw PreviewDocumentError.invalid }
        var truncated = false
        if text.utf8.count > 1_048_576 {
            truncated = true
            // 按 Character 累计字节数，截到最后一个完整字符内的换行，不切断多字节字符
            var bytes = 0
            var lastNewline: String.Index?
            var index = text.startIndex
            while index < text.endIndex {
                let char = text[index]
                let width = char.utf8.count
                if bytes + width > 1_048_576 { break }
                bytes += width
                if char.isNewline { lastNewline = index }
                index = text.index(after: index)
            }
            text = String(text[..<(lastNewline.map { text.index(after: $0) } ?? index)])
        }
        return .propertyList(text, binary: true, truncated: truncated)
    }

    private static func notebookText(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        if let lines = value as? [String] { return lines.joined() }
        return nil
    }

    private static func boundedData(_ url: URL, limit: Int) throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw PreviewDocumentError.invalid }
        guard (values.fileSize ?? 0) <= limit else { throw PreviewDocumentError.tooLarge }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw PreviewDocumentError.tooLarge }
        return data
    }
}

/// 面向小体积单行压缩 JSON 的词法格式化器：保留原始键顺序、数字字面量精度与斜杠原样。
public enum PreviewJSONFormatter {
    public static let maxFormattedInputBytes = 256 * 1024
    public static let maxFormattedOutputBytes = 1_048_576

    public static func formatMinified(
        _ source: String,
        maxInputBytes: Int = maxFormattedInputBytes,
        maxOutputBytes: Int = maxFormattedOutputBytes
    ) -> String? {
        guard maxInputBytes > 0, maxOutputBytes > 0, source.utf8.count <= maxInputBytes else { return nil }
        var body = source
        if body.hasPrefix("\u{FEFF}") { body.removeFirst() }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isNewline),
              let first = trimmed.first, let last = trimmed.last,
              (first == "{" && last == "}") || (first == "[" && last == "]") else {
            return nil
        }
        guard let data = trimmed.data(using: .utf8),
              (try? JSONSerialization.jsonObject(with: data, options: [])) != nil else {
            return nil
        }

        let bytes = Array(trimmed.utf8)
        var output: [UInt8] = []
        output.reserveCapacity(min(maxOutputBytes, bytes.count * 2))

        var index = 0
        var depth = 0
        var inString = false
        var escaped = false

        func isWhitespace(_ byte: UInt8) -> Bool {
            byte == 0x20 || byte == 0x09 || byte == 0x0D || byte == 0x0A
        }

        func appendByte(_ byte: UInt8) -> Bool {
            guard output.count < maxOutputBytes else { return false }
            output.append(byte)
            return true
        }

        func appendNewlineAndIndent(_ level: Int) -> Bool {
            let spaces = level * 2
            guard output.count + 1 + spaces <= maxOutputBytes else { return false }
            output.append(0x0A)
            if spaces > 0 {
                output.append(contentsOf: repeatElement(0x20 as UInt8, count: spaces))
            }
            return true
        }

        while index < bytes.count {
            let byte = bytes[index]
            if inString {
                guard appendByte(byte) else { return nil }
                if escaped {
                    escaped = false
                } else if byte == 0x5C { // \
                    escaped = true
                } else if byte == 0x22 { // "
                    inString = false
                }
                index += 1
                continue
            }

            if isWhitespace(byte) {
                index += 1
                continue
            }

            switch byte {
            case 0x22: // "
                inString = true
                guard appendByte(byte) else { return nil }
                index += 1
            case 0x7B, 0x5B: // { or [
                let closing: UInt8 = byte == 0x7B ? 0x7D : 0x5D
                var lookahead = index + 1
                while lookahead < bytes.count && isWhitespace(bytes[lookahead]) {
                    lookahead += 1
                }
                if lookahead < bytes.count && bytes[lookahead] == closing {
                    guard appendByte(byte), appendByte(closing) else { return nil }
                    index = lookahead + 1
                } else {
                    depth += 1
                    guard appendByte(byte), appendNewlineAndIndent(depth) else { return nil }
                    index += 1
                }
            case 0x7D, 0x5D: // } or ]
                depth = max(0, depth - 1)
                guard appendNewlineAndIndent(depth), appendByte(byte) else { return nil }
                index += 1
            case 0x2C: // ,
                guard appendByte(byte), appendNewlineAndIndent(depth) else { return nil }
                index += 1
            case 0x3A: // :
                guard appendByte(byte), appendByte(0x20) else { return nil }
                index += 1
            default:
                guard appendByte(byte) else { return nil }
                index += 1
            }
        }

        guard output.contains(0x0A) else { return nil }
        return String(decoding: output, as: UTF8.self)
    }
}
