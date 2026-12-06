import Foundation

// MARK: - 搜索模式与结果模型

public enum QuickSearchMode: Equatable {
    case favorites
    case path
    case files
}

public struct QuickSearchResultItem: Identifiable, Equatable {
    public enum Kind: Equatable {
        case favorite
        case exactPath
        case pathCompletion
        case indexedMatch
    }

    public let id: String
    public let path: String
    public let name: String
    public let displayParentPath: String
    public let isDirectory: Bool
    public let isPackage: Bool
    public let kind: Kind
    public let mtime: UInt32

    public init(
        path: String,
        name: String,
        displayParentPath: String,
        isDirectory: Bool,
        isPackage: Bool = false,
        kind: Kind,
        mtime: UInt32 = 0
    ) {
        self.id = path
        self.path = path
        self.name = name
        self.displayParentPath = displayParentPath
        self.isDirectory = isDirectory
        self.isPackage = isPackage
        self.kind = kind
        self.mtime = mtime
    }
}

// MARK: - 统一快速搜索引擎

/// 将「路径直达 + 路径补全 + 本地文件名索引搜索 + 常用目录」收敛为一个统一查询入口（纯逻辑，可单测）。
public enum QuickSearchEngine {

    public static func mode(for rawInput: String) -> QuickSearchMode {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .favorites }
        let cleaned = stripQuotes(trimmed)
        let lower = cleaned.lowercased()
        if cleaned == "~" || cleaned.hasPrefix("~/") || cleaned.hasPrefix("/") || lower.hasPrefix("file://") {
            return .path
        }
        return .files
    }

    /// 统一搜索入口：空输入列常用目录，路径输入做精确解析+目录补全，关键词输入查本地文件索引。
    public static func search(
        query rawInput: String,
        home: String,
        favoriteDirectories: [String],
        indexSearch: (_ query: String, _ limit: Int) -> [FileSearchMatch],
        limit: Int = 60
    ) -> (mode: QuickSearchMode, items: [QuickSearchResultItem]) {
        let normalizedHome = FileSearchIndexPolicy.normalizePath(home)
        let currentMode = mode(for: rawInput)

        switch currentMode {
        case .favorites:
            return (.favorites, favoriteItems(favoriteDirectories: favoriteDirectories, home: normalizedHome, limit: limit))
        case .path:
            return (.path, pathItems(for: rawInput, home: normalizedHome, limit: limit))
        case .files:
            let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
            let matches = indexSearch(trimmed, limit)
            let items = matches.map { m in
                QuickSearchResultItem(
                    path: m.path,
                    name: m.name,
                    displayParentPath: abbreviatePath(m.parentPath, home: normalizedHome),
                    isDirectory: m.isDirectory,
                    isPackage: m.isPackage,
                    kind: .indexedMatch,
                    mtime: m.mtime
                )
            }
            return (.files, items)
        }
    }

    // MARK: - 常用目录 / 快捷目录

    public static func favoriteItems(favoriteDirectories: [String], home: String, limit: Int = 20) -> [QuickSearchResultItem] {
        let normalizedHome = FileSearchIndexPolicy.normalizePath(home)
        let configured = existingDirectories(from: favoriteDirectories)
        let source: [String]
        if !configured.isEmpty {
            source = configured
        } else {
            source = existingDirectories(from: [
                normalizedHome,
                "\(normalizedHome)/Desktop",
                "\(normalizedHome)/Documents",
                "\(normalizedHome)/Downloads",
                "/Applications",
            ])
        }

        return source.prefix(limit).map { path in
            let url = URL(fileURLWithPath: path, isDirectory: true)
            let name = path == "/" ? "/" : url.lastPathComponent
            let parent = path == "/" ? "/" : abbreviatePath(url.deletingLastPathComponent().path, home: normalizedHome)
            return QuickSearchResultItem(
                path: path,
                name: name,
                displayParentPath: parent,
                isDirectory: true,
                isPackage: FileSearchIndexPolicy.isPackageName(name),
                kind: .favorite
            )
        }
    }

    private static func existingDirectories(from candidates: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in candidates {
            let path = FileSearchIndexPolicy.normalizePath(raw)
            guard !path.isEmpty, seen.insert(path).inserted else { continue }
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                result.append(path)
            }
        }
        return result
    }

    // MARK: - 路径直达与补全

    public static func pathItems(for rawInput: String, home: String, limit: Int = 60) -> [QuickSearchResultItem] {
        let normalizedHome = FileSearchIndexPolicy.normalizePath(home)
        var items: [QuickSearchResultItem] = []
        var exactPathNormalized: String?

        if let target = try? DirectoryPath.resolve(rawInput, home: normalizedHome) {
            let url: URL
            let isDir: Bool
            switch target {
            case .directory(let u):
                url = u
                isDir = true
            case .file(let u):
                url = u
                isDir = false
            }
            let path = FileSearchIndexPolicy.normalizePath(url.path)
            exactPathNormalized = path
            let name = path == "/" ? "/" : url.lastPathComponent
            let parent = path == "/" ? "/" : abbreviatePath(url.deletingLastPathComponent().path, home: normalizedHome)
            items.append(QuickSearchResultItem(
                path: path,
                name: name,
                displayParentPath: parent,
                isDirectory: isDir,
                isPackage: isDir && FileSearchIndexPolicy.isPackageName(name),
                kind: .exactPath
            ))
        }

        guard let expanded = expandedPathInput(rawInput, home: normalizedHome) else {
            return items
        }

        let parentDir: String
        let prefix: String
        if expanded == "/" {
            parentDir = "/"
            prefix = ""
        } else if expanded.hasSuffix("/") {
            parentDir = FileSearchIndexPolicy.normalizePath(expanded)
            prefix = ""
        } else if let lastSlash = expanded.lastIndex(of: "/") {
            parentDir = lastSlash == expanded.startIndex ? "/" : String(expanded[..<lastSlash])
            prefix = String(expanded[expanded.index(after: lastSlash)...])
        } else {
            return items
        }

        guard let entries = BulkDirectoryScanner.entries(atPath: parentDir) else {
            return items
        }

        let lowerPrefix = prefix.lowercased()
        let showHidden = prefix.hasPrefix(".")

        struct RankedEntry {
            let entry: BulkDirectoryScanner.Entry
            let isPrefix: Bool
        }

        var matched: [RankedEntry] = []
        for entry in entries {
            if !showHidden && (entry.isHidden || entry.name.hasPrefix(".")) { continue }
            if lowerPrefix.isEmpty {
                matched.append(RankedEntry(entry: entry, isPrefix: true))
            } else {
                let lowerName = entry.name.lowercased()
                if lowerName.hasPrefix(lowerPrefix) {
                    matched.append(RankedEntry(entry: entry, isPrefix: true))
                } else if lowerName.contains(lowerPrefix) {
                    matched.append(RankedEntry(entry: entry, isPrefix: false))
                }
            }
        }

        matched.sort { a, b in
            if a.isPrefix != b.isPrefix { return a.isPrefix }
            if a.entry.isDirectory != b.entry.isDirectory { return a.entry.isDirectory }
            return a.entry.name.localizedStandardCompare(b.entry.name) == .orderedAscending
        }

        let displayParent = abbreviatePath(parentDir, home: normalizedHome)
        for ranked in matched {
            if items.count >= limit { break }
            let entry = ranked.entry
            let fullPath = parentDir == "/" ? "/\(entry.name)" : "\(parentDir)/\(entry.name)"
            if fullPath == exactPathNormalized { continue }
            items.append(QuickSearchResultItem(
                path: fullPath,
                name: entry.name,
                displayParentPath: displayParent,
                isDirectory: entry.isDirectory,
                isPackage: entry.isPackage,
                kind: .pathCompletion,
                mtime: entry.modTime
            ))
        }

        return items
    }

    /// 计算 Tab 补全后的输入路径；优先使用当前选中的路径项，非包目录自动追加末尾 `/` 方便继续深入。
    public static func tabCompletionPath(
        for rawInput: String,
        home: String,
        selectedItem: QuickSearchResultItem?
    ) -> String? {
        let normalizedHome = FileSearchIndexPolicy.normalizePath(home)
        let candidate: QuickSearchResultItem?
        if let selectedItem, selectedItem.kind == .exactPath || selectedItem.kind == .pathCompletion {
            candidate = selectedItem
        } else {
            let items = pathItems(for: rawInput, home: normalizedHome, limit: 10)
            candidate = items.first(where: { $0.kind == .pathCompletion }) ?? items.first
        }
        guard let target = candidate else { return nil }

        let prefersTilde = stripQuotes(rawInput.trimmingCharacters(in: .whitespacesAndNewlines)).hasPrefix("~")
        var display = prefersTilde ? abbreviatePath(target.path, home: normalizedHome) : target.path
        if target.isDirectory && !target.isPackage && !display.hasSuffix("/") {
            display += "/"
        }
        return display
    }

    // MARK: - 高亮与路径格式化

    /// 返回文件名中应高亮的合并后非重叠区间（不区分大小写）。
    public static func highlightRanges(in name: String, forQuery rawQuery: String) -> [Range<String.Index>] {
        let parsed = ParsedFileQuery.parse(rawQuery)
        var terms = parsed.nameTokens
        for ext in parsed.requiredExtensions {
            terms.append(".\(ext)")
        }
        guard !terms.isEmpty, !name.isEmpty else { return [] }

        var rawRanges: [Range<String.Index>] = []
        for term in terms where !term.isEmpty {
            var searchStart = name.startIndex
            while searchStart < name.endIndex,
                  let range = name.range(of: term, options: [.caseInsensitive, .diacriticInsensitive], range: searchStart..<name.endIndex) {
                rawRanges.append(range)
                searchStart = range.upperBound
            }
        }
        guard !rawRanges.isEmpty else { return [] }

        let sorted = rawRanges.sorted {
            if $0.lowerBound != $1.lowerBound { return $0.lowerBound < $1.lowerBound }
            return $0.upperBound < $1.upperBound
        }

        var merged: [Range<String.Index>] = [sorted[0]]
        for range in sorted.dropFirst() {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                let upper = max(last.upperBound, range.upperBound)
                merged[merged.count - 1] = last.lowerBound..<upper
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    public static func abbreviatePath(_ path: String, home: String) -> String {
        let normalizedHome = FileSearchIndexPolicy.normalizePath(home)
        if path == normalizedHome { return "~" }
        if !normalizedHome.isEmpty && path.hasPrefix(normalizedHome + "/") {
            return "~" + path.dropFirst(normalizedHome.count)
        }
        return path
    }

    private static func expandedPathInput(_ rawInput: String, home: String) -> String? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let unquoted = stripQuotes(trimmed)

        if unquoted.lowercased().hasPrefix("file://"), let url = URL(string: unquoted), url.isFileURL {
            return url.path
        }

        let unescaped = unescapeShellPath(unquoted)
        if unescaped == "~" {
            return home
        }
        if unescaped.hasPrefix("~/") {
            return home + unescaped.dropFirst()
        }
        if unescaped.hasPrefix("/") {
            return unescaped
        }
        return nil
    }

    private static func stripQuotes(_ text: String) -> String {
        let pairs: [(Character, Character)] = [
            ("\"", "\""), ("'", "'"), ("“", "”"), ("‘", "’"), ("「", "」")
        ]
        guard text.count >= 2, let first = text.first, let last = text.last,
              pairs.contains(where: { $0.0 == first && $0.1 == last }) else {
            return text
        }
        return String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
    }

    private static func unescapeShellPath(_ text: String) -> String {
        guard text.contains("\\") else { return text }
        var out = ""
        out.reserveCapacity(text.count)
        var escaped = false
        for ch in text {
            if escaped {
                out.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else {
                out.append(ch)
            }
        }
        if escaped { out.append("\\") }
        return out
    }
}
