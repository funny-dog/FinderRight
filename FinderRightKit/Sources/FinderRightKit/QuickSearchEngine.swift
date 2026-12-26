import Foundation

// MARK: - 搜索模式与结果模型

public enum QuickSearchMode: Equatable {
    case favorites
    case path
    case files
}

public struct QuickSearchResultItem: Identifiable, Equatable {
    public enum Kind: Equatable {
        case pinned
        case recent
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
    public let isPinned: Bool
    public let localizedDisplayName: String?

    public var isApplication: Bool {
        isPackage && FileSearchIndexPolicy.isApplicationName(name)
    }

    public var opensDirectlyOnPrimarySubmit: Bool {
        isApplication
    }

    public init(
        path: String,
        name: String,
        displayParentPath: String,
        isDirectory: Bool,
        isPackage: Bool = false,
        kind: Kind,
        mtime: UInt32 = 0,
        isPinned: Bool = false,
        localizedDisplayName: String? = nil
    ) {
        self.id = path
        self.path = path
        self.name = name
        self.displayParentPath = displayParentPath
        self.isDirectory = isDirectory
        self.isPackage = isPackage
        self.kind = kind
        self.mtime = mtime
        self.isPinned = isPinned
        self.localizedDisplayName = localizedDisplayName
    }
}

// MARK: - 统一快速搜索引擎

/// 将「路径直达 + 路径补全 + 本地文件名索引搜索 + 常用目录」收敛为一个统一查询入口（纯逻辑，可单测）。
public enum QuickSearchEngine {

    public static func mode(for rawInput: String) -> QuickSearchMode {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .favorites }
        let cleaned = DirectoryPath.normalizedInput(trimmed)
        let lower = cleaned.lowercased()
        if cleaned == "~" || cleaned.hasPrefix("~/") || cleaned.hasPrefix("/")
            || lower.hasPrefix("file://") || trimmed.lowercased().hasPrefix("file://") {
            return .path
        }
        return .files
    }

    /// 统一搜索入口：强分层融合（Tier 0 置顶命中 > Tier 1 标准应用 > Tier 2 普通可见文件 > Tier 3 隐藏文件及隐藏目录内部子项）。
    public static func search(
        query rawInput: String,
        home: String,
        favoriteDirectories: [String],
        pinnedPaths: [String] = [],
        standardApps: [StandardAppEntry] = [],
        usage: QuickSearchUsage = QuickSearchUsage(),
        now: Date = Date(),
        recallScope: FileSearchIndexPolicy.PathMatcher? = nil,
        isCancelled: () -> Bool = { false },
        indexSearch: (_ query: String, _ limit: Int) -> [FileSearchMatch],
        limit: Int = 60
    ) -> (mode: QuickSearchMode, items: [QuickSearchResultItem]) {
        let normalizedHome = FileSearchIndexPolicy.normalizePath(home)
        let normalizedPinned = normalizedUniquePaths(pinnedPaths)
        let pinnedSet = Set(normalizedPinned)
        let appByPath = applicationsByPath(standardApps)

        switch mode(for: rawInput) {
        case .favorites:
            let page = homePage(home: normalizedHome, favoriteDirectories: favoriteDirectories,
                                pinnedPaths: normalizedPinned, appByPath: appByPath, usage: usage, now: now, limit: limit)
            return (.favorites, page.items)

        case .path:
            let items = pathItems(for: rawInput, home: normalizedHome, limit: limit).map { item in
                let isPinned = pinnedSet.contains(item.path)
                let localized = appByPath[item.path]?.localizedName
                guard isPinned || localized != nil else { return item }
                return QuickSearchResultItem(
                    path: item.path,
                    name: item.name,
                    displayParentPath: item.displayParentPath,
                    isDirectory: item.isDirectory,
                    isPackage: item.isPackage,
                    kind: item.kind,
                    mtime: item.mtime,
                    isPinned: isPinned,
                    localizedDisplayName: localized
                )
            }
            return (.path, items)

        case .files:
            let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
            let parsed = ParsedFileQuery.parse(trimmed)
            let prioritizeApps = StandardAppCatalog.shouldPrioritizeApplications(parsed: parsed)
            let pinyinSnapshot: [UInt32: [String]]? = parsed.nameTokens.contains(where: { PinyinMatcher.isEligibleToken($0) })
                ? PinyinMatcher.sharedSnapshot()
                : nil

            // Tier 0：手动置顶命中项（置顶 .app 同时支持本地化名/别名/缩写/拼音命中）
            let tier0Pinned = matchingPinnedItems(
                pinnedPaths: normalizedPinned,
                home: normalizedHome,
                parsedQuery: parsed,
                appByPath: appByPath,
                prioritizeApps: prioritizeApps,
                pinyinSnapshot: pinyinSnapshot,
                now: now,
                limit: limit
            )
            var emittedPaths = Set(tier0Pinned.map(\.path))

            // Tier 1：标准应用目录 .app 强命中
            var tier1Apps: [QuickSearchResultItem] = []
            if prioritizeApps && !standardApps.isEmpty && emittedPaths.count < limit {
                var scoredApps: [(score: Int, entry: StandardAppEntry)] = []
                for app in standardApps {
                    let normPath = FileSearchIndexPolicy.normalizePath(app.path)
                    guard !emittedPaths.contains(normPath),
                          let score = StandardAppCatalog.tier1MatchScore(
                              for: app,
                              parsed: parsed,
                              pinyinSnapshot: pinyinSnapshot
                          ) else { continue }
                    let entry = usage.entries[normPath]
                    if entry != nil && !FileManager.default.fileExists(atPath: normPath) { continue }
                    scoredApps.append((score + (entry?.bonus(at: now) ?? 0), app))
                }
                scoredApps.sort { lhs, rhs in
                    if lhs.score != rhs.score { return lhs.score > rhs.score }
                    let lLen = lhs.entry.baseName.utf8.count
                    let rLen = rhs.entry.baseName.utf8.count
                    if lLen != rLen { return lLen < rLen }
                    let cmp = lhs.entry.baseName.localizedStandardCompare(rhs.entry.baseName)
                    if cmp != .orderedSame { return cmp == .orderedAscending }
                    return lhs.entry.path < rhs.entry.path
                }
                let remaining = limit - emittedPaths.count
                for pair in scoredApps.prefix(remaining) {
                    let app = pair.entry
                    let parent = app.path == "/"
                        ? "/"
                        : abbreviatePath(URL(fileURLWithPath: app.path, isDirectory: true).deletingLastPathComponent().path, home: normalizedHome)
                    tier1Apps.append(QuickSearchResultItem(
                        path: app.path,
                        name: app.fileName,
                        displayParentPath: parent,
                        isDirectory: true,
                        isPackage: true,
                        kind: .indexedMatch,
                        mtime: app.mtime,
                        isPinned: false,
                        localizedDisplayName: app.localizedName
                    ))
                    emittedPaths.insert(app.path)
                }
            }

            // Tier 2 + Tier 3：常规索引结果（可见文件严格先于隐藏文件及隐藏目录内部子项）
            let remaining = limit - emittedPaths.count
            guard remaining > 0 else { return (.files, tier0Pinned + tier1Apps) }
            let matches = rankedMatches(
                indexSearch(trimmed, limit), excluding: emittedPaths, usage: usage,
                parsed: parsed, pinyinSnapshot: pinyinSnapshot, now: now,
                home: normalizedHome, scope: recallScope, isCancelled: isCancelled
            )
            let regularItems = matches.prefix(remaining).map { m in
                let normalizedPath = FileSearchIndexPolicy.normalizePath(m.path)
                return QuickSearchResultItem(
                    path: m.path,
                    name: m.name,
                    displayParentPath: abbreviatePath(m.parentPath, home: normalizedHome),
                    isDirectory: m.isDirectory,
                    isPackage: m.isPackage,
                    kind: .indexedMatch,
                    mtime: m.mtime,
                    isPinned: false,
                    localizedDisplayName: appByPath[normalizedPath]?.localizedName
                )
            }

            return (.files, tier0Pinned + tier1Apps + regularItems)
        }
    }

    private static func rankedMatches(
        _ indexed: [FileSearchMatch], excluding emitted: Set<String>, usage: QuickSearchUsage,
        parsed: ParsedFileQuery, pinyinSnapshot: [UInt32: [String]]?, now: Date,
        home: String, scope: FileSearchIndexPolicy.PathMatcher?, isCancelled: () -> Bool
    ) -> [FileSearchMatch] {
        var seen = emitted
        var matches = indexed.filter { match in
            let path = FileSearchIndexPolicy.normalizePath(match.path)
            guard seen.insert(path).inserted else { return false }
            return usage.entries[path] == nil || FileManager.default.fileExists(atPath: path)
        }
        guard !usage.entries.isEmpty, !parsed.isEmpty else { return matches }

        // 索引只返回前 limit 项。单独补算未入围的历史路径，保留索引已有结果的隐藏层标记。
        for path in usage.entries.keys.sorted() where !seen.contains(path) {
            if isCancelled() { return [] }
            let url = URL(fileURLWithPath: path, isDirectory: false)
            let name = url.lastPathComponent
            let parent = url.deletingLastPathComponent().path
            let root: String
            if let scope {
                guard let matched = scope.shouldProcessNormalizedEventPath(parent) else { continue }
                root = matched.root
            } else {
                root = home
            }
            var info = stat()
            guard lstat(path, &info) == 0 else { continue }
            let directory = (info.st_mode & S_IFMT) == S_IFDIR
            if scope?.isCustomExcludedEntry(named: name, parentPath: parent, isDirectory: directory) == true { continue }
            let package = directory && FileSearchIndexPolicy.isPackageName(name)
            let hidden = name.hasPrefix(".") || info.st_flags & UInt32(UF_HIDDEN) != 0
            let mtime = UInt32(clamping: info.st_mtimespec.tv_sec)
            guard let score = FileSearchIndex.matchScore(
                name: name, fullPath: path, isDirectory: directory, isPackage: package,
                isHidden: hidden, mtime: mtime, parsedQuery: parsed, pinyinSnapshot: pinyinSnapshot, now: now
            ) else { continue }
            let hiddenTier = !parsed.explicitlyQueryingHidden && (hidden || hasHiddenAncestor(parent, root: root))
            matches.append(FileSearchMatch(
                path: path, name: name, parentPath: parent, isDirectory: directory,
                isPackage: package, isHidden: hidden, mtime: mtime, score: score, isHiddenTier: hiddenTier
            ))
        }

        let ranked = matches.map { match in
            let entry = usage.entries[FileSearchIndexPolicy.normalizePath(match.path)]
            return (match: match, score: match.score + (entry?.bonus(at: now) ?? 0))
        }
        return ranked.sorted { lhs, rhs in
            let a = lhs.match, b = rhs.match
            if a.isHiddenTier != b.isHiddenTier { return !a.isHiddenTier }
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if a.mtime != b.mtime { return a.mtime > b.mtime }
            return a.name.utf8.count < b.name.utf8.count
        }.map(\.match)
    }

    private static func hasHiddenAncestor(_ parent: String, root: String) -> Bool {
        var url = URL(fileURLWithPath: parent, isDirectory: true)
        while url.path != "/" && url.path != root {
            if url.lastPathComponent.hasPrefix(".") { return true }
            var info = stat()
            if lstat(url.path, &info) == 0 && info.st_flags & UInt32(UF_HIDDEN) != 0 { return true }
            url.deleteLastPathComponent()
        }
        return false
    }

    // MARK: - 首页常用项

    public struct HomePage: Equatable {
        public let items: [QuickSearchResultItem]
        public let hasConfiguredFavorites: Bool
    }

    private static func applicationsByPath(_ standardApps: [StandardAppEntry]) -> [String: StandardAppEntry] {
        var appByPath: [String: StandardAppEntry] = [:]
        appByPath.reserveCapacity(standardApps.count)
        for app in standardApps {
            appByPath[FileSearchIndexPolicy.normalizePath(app.path)] = app
        }
        return appByPath
    }

    public static func homePage(
        home: String, favoriteDirectories: [String], pinnedPaths: [String] = [],
        standardApps: [StandardAppEntry] = [], usage: QuickSearchUsage = QuickSearchUsage(), limit: Int = 60
    ) -> HomePage {
        homePage(home: FileSearchIndexPolicy.normalizePath(home), favoriteDirectories: favoriteDirectories,
                 pinnedPaths: normalizedUniquePaths(pinnedPaths), appByPath: applicationsByPath(standardApps),
                 usage: usage, now: Date(), limit: limit)
    }

    private static func homePage(
        home: String, favoriteDirectories: [String], pinnedPaths: [String],
        appByPath: [String: StandardAppEntry], usage: QuickSearchUsage, now: Date, limit: Int
    ) -> HomePage {
        var items = homeItems(paths: pinnedPaths, home: home, appByPath: appByPath, limit: limit, kind: .pinned)
        let slots = min(8, limit) - items.count
        if slots > 0 {
            let pinned = Set(pinnedPaths)
            let paths = usage.recentPaths.filter { !pinned.contains($0) }
            let recent = homeItems(paths: paths, home: home, appByPath: appByPath,
                                   limit: min(2, slots), kind: .recent)
            items += recent
            // 前两项已跳过隐藏和失效路径。只对后续候选稳定排序，同分保留最近使用顺序。
            if slots > 2, recent.count == 2, let end = paths.firstIndex(of: recent[1].path) {
                let ranked = paths.dropFirst(end + 1).sorted {
                    (usage.entries[$0]?.bonus(at: now) ?? 0) > (usage.entries[$1]?.bonus(at: now) ?? 0)
                }
                items += homeItems(paths: ranked, home: home, appByPath: appByPath,
                                   limit: slots - recent.count, kind: .recent)
            }
        }
        let configured = existingDirectories(from: favoriteDirectories)
        if items.count < limit {
            let used = Set(items.map(\.path))
            let favorites = favoriteItems(configured: configured, home: home, limit: limit)
            items += favorites.filter { !used.contains($0.path) }.prefix(limit - items.count)
        }
        return HomePage(items: items, hasConfiguredFavorites: !configured.isEmpty)
    }

    private static func homeItems(
        paths: [String], home: String, appByPath: [String: StandardAppEntry],
        limit: Int, kind: QuickSearchResultItem.Kind
    ) -> [QuickSearchResultItem] {
        var items: [QuickSearchResultItem] = []
        let fm = FileManager.default
        for path in paths {
            if items.count >= limit { break }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir) else { continue }
            let url = URL(fileURLWithPath: path, isDirectory: isDir.boolValue)
            let name = path == "/" ? "/" : url.lastPathComponent
            let parent = url.deletingLastPathComponent().path
            if kind == .recent {
                var info = stat()
                guard !name.hasPrefix("."), lstat(path, &info) == 0,
                      info.st_flags & UInt32(UF_HIDDEN) == 0,
                      !hasHiddenAncestor(parent, root: home) else { continue }
            }
            let mtime = FileSearchIndexPolicy.fileModTime(atPath: path)
            items.append(QuickSearchResultItem(
                path: path,
                name: name,
                displayParentPath: abbreviatePath(parent, home: home),
                isDirectory: isDir.boolValue,
                isPackage: isDir.boolValue && FileSearchIndexPolicy.isPackageName(name),
                kind: kind,
                mtime: mtime,
                isPinned: kind == .pinned,
                localizedDisplayName: appByPath[path]?.localizedName
            ))
        }
        return items
    }

    private static func matchingPinnedItems(
        pinnedPaths: [String],
        home: String,
        parsedQuery: ParsedFileQuery,
        appByPath: [String: StandardAppEntry],
        prioritizeApps: Bool,
        pinyinSnapshot: [UInt32: [String]]?,
        now: Date,
        limit: Int
    ) -> [QuickSearchResultItem] {
        guard !pinnedPaths.isEmpty, !parsedQuery.isEmpty, limit > 0 else { return [] }
        let fm = FileManager.default
        var scored: [(score: Int, order: Int, item: QuickSearchResultItem)] = []
        for (order, path) in pinnedPaths.enumerated() {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir) else { continue }
            let url = URL(fileURLWithPath: path, isDirectory: isDir.boolValue)
            let name = path == "/" ? "/" : url.lastPathComponent
            let isDirectory = isDir.boolValue
            let isPackage = isDirectory && FileSearchIndexPolicy.isPackageName(name)
            let isHidden = name.hasPrefix(".")
            let mtime = FileSearchIndexPolicy.fileModTime(atPath: path)

            let fileScore = FileSearchIndex.matchScore(
                name: name,
                fullPath: path,
                isDirectory: isDirectory,
                isPackage: isPackage,
                isHidden: isHidden,
                mtime: mtime,
                parsedQuery: parsedQuery,
                pinyinSnapshot: pinyinSnapshot,
                now: now
            )
            let appEntry = appByPath[path]
            let appScore: Int? = (prioritizeApps && appEntry != nil)
                ? StandardAppCatalog.tier1MatchScore(for: appEntry!, parsed: parsedQuery, pinyinSnapshot: pinyinSnapshot)
                : nil

            let bestScore: Int?
            switch (fileScore, appScore) {
            case (let f?, let a?): bestScore = max(f, a)
            case (let f?, nil): bestScore = f
            case (nil, let a?): bestScore = a
            case (nil, nil): bestScore = nil
            }
            guard let finalScore = bestScore else { continue }

            let parent = path == "/" ? "/" : abbreviatePath(url.deletingLastPathComponent().path, home: home)
            scored.append((
                score: finalScore,
                order: order,
                item: QuickSearchResultItem(
                    path: path,
                    name: name,
                    displayParentPath: parent,
                    isDirectory: isDirectory,
                    isPackage: isPackage,
                    kind: .indexedMatch,
                    mtime: mtime,
                    isPinned: true,
                    localizedDisplayName: appEntry?.localizedName
                )
            ))
        }
        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.order < rhs.order
        }
        return scored.prefix(limit).map(\.item)
    }

    private static func normalizedUniquePaths(_ candidates: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in candidates {
            let path = FileSearchIndexPolicy.normalizePath(raw)
            guard path.hasPrefix("/"), seen.insert(path).inserted else { continue }
            result.append(path)
        }
        return result
    }

    // MARK: - 常用目录 / 快捷目录

    private static func favoriteItems(configured: [String], home normalizedHome: String, limit: Int) -> [QuickSearchResultItem] {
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

        guard let expanded = DirectoryPath.expandedPath(for: rawInput, home: normalizedHome) else {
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

        let prefersTilde = DirectoryPath.normalizedInput(rawInput).hasPrefix("~")
        var display = prefersTilde ? abbreviatePath(target.path, home: normalizedHome) : target.path
        if target.isDirectory && !target.isPackage && !display.hasSuffix("/") {
            display += "/"
        }
        return display
    }

    // MARK: - 高亮与路径格式化

    /// 提取查询词中用于文件名高亮的词项（供视图层按查询缓存，避免每行重复解析）。
    public static func highlightTerms(forQuery rawQuery: String) -> [String] {
        let parsed = ParsedFileQuery.parse(rawQuery)
        var terms = parsed.nameTokens
        terms.reserveCapacity(parsed.nameTokens.count + parsed.requiredExtensions.count)
        for ext in parsed.requiredExtensions {
            terms.append(".\(ext)")
        }
        return terms
    }

    /// 返回文件名中应高亮的合并后非重叠区间（不区分大小写）。
    public static func highlightRanges(in name: String, forQuery rawQuery: String) -> [Range<String.Index>] {
        highlightRanges(in: name, terms: highlightTerms(forQuery: rawQuery))
    }

    /// 使用预解析词项计算文件名高亮区间，供列表多行复用。
    public static func highlightRanges(in name: String, terms: [String]) -> [Range<String.Index>] {
        guard !terms.isEmpty, !name.isEmpty else { return [] }

        var rawRanges: [Range<String.Index>] = []
        let nameHasHan = PinyinMatcher.containsHan(name)
        var pinyinSnapshot: [UInt32: [String]]?
        for term in terms where !term.isEmpty {
            var foundLiteral = false
            var searchStart = name.startIndex
            while searchStart < name.endIndex,
                  let range = name.range(of: term, options: [.caseInsensitive, .diacriticInsensitive], range: searchStart..<name.endIndex) {
                rawRanges.append(range)
                foundLiteral = true
                searchStart = range.upperBound
            }
            if !foundLiteral && nameHasHan && PinyinMatcher.isEligibleToken(term) {
                let snap = pinyinSnapshot ?? PinyinMatcher.sharedSnapshot()
                pinyinSnapshot = snap
                if let pMatch = PinyinMatcher.match(text: name, token: term, snapshot: snap) {
                    rawRanges.append(pMatch.range)
                }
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
        PathFormatter.abbreviatingHome(path, home: home)
    }
}
