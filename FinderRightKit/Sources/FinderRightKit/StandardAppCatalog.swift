import CoreServices
import Foundation

// MARK: - 标准应用轻量元数据模型

/// 标准应用目录（`/Applications`、`/System/Applications`、`~/Applications`）下的 `.app` 元数据。
/// 独立于百万级文件树，仅缓存几十至几百个应用，用于 Tier 1 强分层、中文显示名与英文首字母缩写匹配。
public struct StandardAppEntry: Equatable {
    public let path: String
    public let fileName: String
    public let baseName: String
    public let localizedName: String?
    public let alternateNames: [String]
    public let acronyms: [String]
    public let mtime: UInt32

    public init(
        path: String,
        fileName: String,
        localizedName: String? = nil,
        alternateNames: [String] = [],
        mtime: UInt32 = 0
    ) {
        let normalizedPath = FileSearchIndexPolicy.normalizePath(path)
        let cleanFileName = fileName.isEmpty
            ? URL(fileURLWithPath: normalizedPath).lastPathComponent
            : fileName
        let cleanBaseName = StandardAppCatalog.strippingAppExtension(cleanFileName)

        let cleanedLocalized: String? = {
            guard let raw = localizedName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { return nil }
            let stripped = StandardAppCatalog.strippingAppExtension(raw)
            guard !stripped.isEmpty,
                  stripped.caseInsensitiveCompare(cleanBaseName) != .orderedSame else { return nil }
            return stripped
        }()

        var seenAlt = Set<String>()
        var cleanedAlts: [String] = []
        let baseLower = cleanBaseName.lowercased()
        let fileLower = cleanFileName.lowercased()
        let locLower = cleanedLocalized?.lowercased()
        for raw in alternateNames {
            let trimmed = StandardAppCatalog.strippingAppExtension(
                raw.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            let lower = trimmed.lowercased()
            guard !trimmed.isEmpty,
                  lower != baseLower,
                  lower != fileLower,
                  lower != locLower,
                  seenAlt.insert(lower).inserted else { continue }
            cleanedAlts.append(trimmed)
        }

        self.path = normalizedPath
        self.fileName = cleanFileName
        self.baseName = cleanBaseName
        self.localizedName = cleanedLocalized
        self.alternateNames = cleanedAlts
        self.acronyms = StandardAppCatalog.acronyms(for: [cleanBaseName] + cleanedAlts)
        self.mtime = mtime
    }
}

// MARK: - 标准应用扫描与 Tier 1 分层匹配

public enum StandardAppCatalog {
    public typealias MetadataProvider = (_ url: URL) -> (localizedName: String?, alternateNames: [String])

    static func strippingAppExtension(_ name: String) -> String {
        if name.count > 4 && name.lowercased().hasSuffix(".app") {
            return String(name.dropLast(4))
        }
        return name
    }

    // MARK: - 英文分词与驼峰切分（缩写与词边界共用）

    private static func isASCIIUpper(_ c: Character) -> Bool {
        guard let ascii = c.asciiValue else { return false }
        return ascii >= 65 && ascii <= 90
    }

    private static func isASCIILower(_ c: Character) -> Bool {
        guard let ascii = c.asciiValue else { return false }
        return ascii >= 97 && ascii <= 122
    }

    private static func isASCIIAlnum(_ c: Character) -> Bool {
        guard let ascii = c.asciiValue else { return false }
        return (ascii >= 48 && ascii <= 57) || (ascii >= 65 && ascii <= 90) || (ascii >= 97 && ascii <= 122)
    }

    /// 按空白、`-`、`_`、`.` 及其他非字母数字分隔符切分单词（保留中文字符）。
    private static func separatorWords(in text: String) -> [String] {
        var words: [String] = []
        var current = ""
        for ch in text {
            if ch.isWhitespace || ch == "-" || ch == "_" || ch == "." || ch == "/" || ch == "(" || ch == ")" {
                if !current.isEmpty {
                    words.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            words.append(current)
        }
        return words
    }

    /// 对单个词执行驼峰切分，例如 `FinderRight` -> `["Finder", "Right"]`、`VSCode` -> `["VS", "Code"]`、`IntelliJ` -> `["Intelli", "J"]`。
    private static func camelSegments(in word: String) -> [String] {
        let chars = Array(word)
        guard !chars.isEmpty else { return [] }
        var segments: [String] = []
        var start = 0
        for i in 1..<chars.count {
            let prev = chars[i - 1]
            let curr = chars[i]
            let isLowerToUpper = isASCIILower(prev) && isASCIIUpper(curr)
            let isAcronymBoundary = i + 1 < chars.count
                && isASCIIUpper(prev)
                && isASCIIUpper(curr)
                && isASCIILower(chars[i + 1])
            if isLowerToUpper || isAcronymBoundary {
                segments.append(String(chars[start..<i]))
                start = i
            }
        }
        segments.append(String(chars[start...]))
        return segments
    }

    /// 返回用于词边界匹配的单词集合（含分隔符词与驼峰子段，均为小写）。
    private static func boundaryWords(in text: String) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for word in separatorWords(in: text) {
            let lowerWord = word.lowercased()
            if seen.insert(lowerWord).inserted {
                result.append(lowerWord)
            }
            for seg in camelSegments(in: word) {
                let lowerSeg = seg.lowercased()
                if seen.insert(lowerSeg).inserted {
                    result.append(lowerSeg)
                }
            }
        }
        return result
    }

    /// 为一组英文应用名提取首字母缩写（去重保序，纯 ASCII，长度 >= 2）。
    /// - 规则 A（仅分隔符分词）：`"Google Chrome"` -> `"gc"`，`"Visual Studio Code"` -> `"vsc"`，`"IntelliJ IDEA"` -> `"ii"`
    /// - 规则 B（分隔符 + 驼峰切分）：`"FinderRight"` -> `"fr"`，`"WeChat"` -> `"wc"`，`"VSCode"` -> `"vsc"`，`"IntelliJ IDEA"` -> `"iji"`
    public static func acronyms(for names: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []

        func record(_ chars: [Character]) {
            guard chars.count >= 2 else { return }
            let value = String(chars).lowercased()
            if seen.insert(value).inserted {
                result.append(value)
            }
        }

        for name in names {
            let sepWords = separatorWords(in: name)
            if sepWords.count >= 2 {
                let initials = sepWords.compactMap { word -> Character? in
                    guard let first = word.first, isASCIIAlnum(first) else { return nil }
                    return first
                }
                record(initials)
            }

            let camelWords = sepWords.flatMap { camelSegments(in: $0) }
            if camelWords.count >= 2 {
                let initials = camelWords.compactMap { seg -> Character? in
                    guard let first = seg.first, isASCIIAlnum(first) else { return nil }
                    return first
                }
                record(initials)
            }
        }

        return result
    }

    // MARK: - 元数据探测与目录扫描

    /// 默认元数据提取：优先 Spotlight `MDItem`（系统级本地化显示名与别名），缺失时回退 `InfoPlist.strings` 中文表，再回退 `displayName`。
    public static func defaultMetadataProvider(at url: URL) -> (localizedName: String?, alternateNames: [String]) {
        var localized: String?
        var alternates: [String] = []

        if let mdItem = MDItemCreateWithURL(kCFAllocatorDefault, url as CFURL) {
            if let display = MDItemCopyAttribute(mdItem, kMDItemDisplayName) as? String {
                let trimmed = display.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    localized = trimmed
                }
            }
            if let rawAlts = MDItemCopyAttribute(mdItem, "kMDItemAlternateNames" as CFString) as? [String] {
                alternates = rawAlts
            }
        }

        let baseName = strippingAppExtension(url.lastPathComponent)
        let localizedStripped = localized.map { strippingAppExtension($0) }
        if localizedStripped == nil || localizedStripped?.caseInsensitiveCompare(baseName) == .orderedSame {
            if let zhName = localizedNameFromInfoPlistStrings(appURL: url) {
                localized = zhName
            }
        }

        if localized == nil {
            let fallback = FileManager.default.displayName(atPath: url.path)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !fallback.isEmpty {
                localized = fallback
            }
        }

        return (localized, alternates)
    }

    private static func localizedNameFromInfoPlistStrings(appURL: URL) -> String? {
        for lproj in ["zh-Hans.lproj", "zh_CN.lproj", "zh-Hans-CN.lproj"] {
            let stringsURL = appURL.appendingPathComponent("Contents/Resources/\(lproj)/InfoPlist.strings")
            guard let dict = NSDictionary(contentsOf: stringsURL) as? [String: Any] else { continue }
            for key in ["CFBundleDisplayName", "CFBundleName"] {
                if let value = dict[key] as? String {
                    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        return trimmed
                    }
                }
            }
        }
        return nil
    }

    public static func entry(
        atPath path: String,
        metadataProvider: MetadataProvider = defaultMetadataProvider
    ) -> StandardAppEntry? {
        let normalized = FileSearchIndexPolicy.normalizePath(path)
        guard normalized.hasPrefix("/") else { return nil }
        let url = URL(fileURLWithPath: normalized, isDirectory: true)
        let fileName = url.lastPathComponent
        guard FileSearchIndexPolicy.isApplicationName(fileName) else { return nil }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: normalized, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }

        let meta = metadataProvider(url)
        let mtime = FileSearchIndexPolicy.fileModTime(atPath: normalized)

        return StandardAppEntry(
            path: normalized,
            fileName: fileName,
            localizedName: meta.localizedName,
            alternateNames: meta.alternateNames,
            mtime: mtime
        )
    }

    /// 扫描指定标准应用目录（最多深入 `maxDepth` 层非包普通目录，支持 `.app` 软链，跳过隐藏目录与成环软链）。
    public static func scan(
        directories: [String],
        maxDepth: Int = 2,
        metadataProvider: MetadataProvider = defaultMetadataProvider
    ) -> [StandardAppEntry] {
        let fm = FileManager.default
        var seenApps = Set<String>()
        var results: [StandardAppEntry] = []
        var stack: [(dir: String, depth: Int)] = []

        var seenRoots = Set<String>()
        for raw in directories {
            let dir = FileSearchIndexPolicy.normalizePath(raw)
            guard dir.hasPrefix("/"), seenRoots.insert(dir).inserted else { continue }
            stack.append((dir, 0))
        }

        while let current = stack.popLast() {
            guard let children = try? fm.contentsOfDirectory(atPath: current.dir) else { continue }
            for name in children.sorted() {
                if name.hasPrefix(".") { continue }
                let childPath = FileSearchIndexPolicy.joinPath(current.dir, name)

                if FileSearchIndexPolicy.isApplicationName(name) {
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: childPath, isDirectory: &isDir),
                       isDir.boolValue,
                       seenApps.insert(childPath).inserted,
                       let appEntry = entry(atPath: childPath, metadataProvider: metadataProvider) {
                        results.append(appEntry)
                    }
                    continue
                }

                guard current.depth < maxDepth, !FileSearchIndexPolicy.isPackageName(name) else { continue }
                // 不跟随普通目录软链深入，避免目录成环
                guard let attrs = try? fm.attributesOfItem(atPath: childPath),
                      let fileType = attrs[.type] as? FileAttributeType,
                      fileType == .typeDirectory else { continue }
                stack.append((childPath, current.depth + 1))
            }
        }

        results.sort {
            let cmp = $0.baseName.localizedStandardCompare($1.baseName)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return $0.path < $1.path
        }
        return results
    }

    /// 扫描标准应用目录；传入 `allowedRoots` 时仅扫描落在任一允许根路径下的目录（用于测试隔离）。
    public static func scan(
        home: String,
        allowedRoots: [String]? = nil,
        maxDepth: Int = 2,
        metadataProvider: MetadataProvider = defaultMetadataProvider
    ) -> [StandardAppEntry] {
        var dirs = FileSearchIndexPolicy.standardApplicationDirectories(home: home)
        if let allowedRoots {
            let normalizedAllowed = allowedRoots.map(FileSearchIndexPolicy.normalizePath)
            let allowedPrefixes = normalizedAllowed.map(FileSearchIndexPolicy.pathPrefix(for:))
            dirs = dirs.filter { dir in
                for idx in normalizedAllowed.indices {
                    if FileSearchIndexPolicy.isPath(dir, equalToOrUnder: normalizedAllowed[idx], prefix: allowedPrefixes[idx]) {
                        return true
                    }
                }
                return false
            }
        }
        return scan(directories: dirs, maxDepth: maxDepth, metadataProvider: metadataProvider)
    }

    // MARK: - App 优先判定与 Tier 1 强匹配打分

    /// 判断当前查询是否应将标准应用 `.app` 排在普通文件之上（Tier 1）。
    /// 显式带文件扩展名、过滤前缀（`ext:` / `file:` / `dir:`）、路径片段或点号开头的隐藏项查询不走 App 优先。
    public static func shouldPrioritizeApplications(parsed: ParsedFileQuery) -> Bool {
        guard !parsed.isEmpty, !parsed.nameTokens.isEmpty else { return false }
        if !parsed.requiredExtensions.isEmpty { return false }
        if parsed.onlyFiles || parsed.onlyDirectories { return false }
        if !parsed.pathTokens.isEmpty { return false }
        for token in parsed.nameTokens {
            if token.hasPrefix(".") { return false }
            if token.contains(".") && !token.lowercased().hasSuffix(".app") {
                return false
            }
        }
        return true
    }

    private enum TokenMatchKind: Int, Comparable {
        case pinyinBoundary = 1
        case acronymPrefix = 2
        case pinyinPrefix = 3
        case acronymExact = 4
        case pinyinInitialsExact = 5
        case altBoundaryOrPrefix = 6
        case primaryWordPrefix = 7
        case primaryWordExact = 8
        case pinyinFullExact = 9
        case primaryPrefix = 10
        case altExact = 11
        case primaryExact = 12

        static func < (lhs: TokenMatchKind, rhs: TokenMatchKind) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    /// 判断单条标准应用是否符合 Tier 1 强命中条件（精确 / 前缀 / 词边界 / 中文名 / 别名 / ≥2 字母首字母缩写 / 中文拼音）。
    /// 单词中间的普通子串（如 `rom` 之于 `Google Chrome`）返回 `nil`，不抢占普通文件结果。
    public static func tier1MatchScore(
        for entry: StandardAppEntry,
        parsed: ParsedFileQuery,
        pinyinSnapshot: [UInt32: [String]]? = nil
    ) -> Int? {
        guard !parsed.nameTokens.isEmpty else { return nil }

        let primaryRawTargets = [entry.baseName] + (entry.localizedName.map { [$0] } ?? [])
        let primaryLower = ([entry.baseName, entry.fileName] + (entry.localizedName.map { [$0] } ?? []))
            .map { $0.lowercased() }
        let altLower = entry.alternateNames.map { $0.lowercased() }
        let primaryBoundaryWords = primaryRawTargets.flatMap { boundaryWords(in: $0) }
        let altBoundaryWords = entry.alternateNames.flatMap { boundaryWords(in: $0) }
        let primaryBasePrefixTargets = primaryRawTargets.map { $0.lowercased() }
        let hasHanTarget = primaryRawTargets.contains(where: { PinyinMatcher.containsHan($0) })
        let resolvedSnapshot: [UInt32: [String]]? = (hasHanTarget && pinyinSnapshot == nil)
            ? PinyinMatcher.sharedSnapshot()
            : pinyinSnapshot

        func matchKind(for rawToken: String) -> TokenMatchKind? {
            let token = rawToken.lowercased()
            guard !token.isEmpty else { return nil }

            var best: TokenMatchKind?
            func promote(_ kind: TokenMatchKind) {
                if best == nil || kind > best! {
                    best = kind
                }
            }

            if primaryLower.contains(token) {
                promote(.primaryExact)
            }
            if altLower.contains(token) {
                promote(.altExact)
            }
            if primaryBasePrefixTargets.contains(where: { $0.hasPrefix(token) }) {
                promote(.primaryPrefix)
            }
            if primaryBoundaryWords.contains(token) {
                promote(.primaryWordExact)
            }
            if primaryBoundaryWords.contains(where: { $0.hasPrefix(token) }) {
                promote(.primaryWordPrefix)
            }
            if altLower.contains(where: { $0.hasPrefix(token) })
                || altBoundaryWords.contains(where: { $0.hasPrefix(token) }) {
                promote(.altBoundaryOrPrefix)
            }
            if token.count >= 2 && token.allSatisfy(isASCIIAlnum) {
                if entry.acronyms.contains(token) {
                    promote(.acronymExact)
                } else if entry.acronyms.contains(where: { $0.hasPrefix(token) }) {
                    promote(.acronymPrefix)
                }
            }
            if hasHanTarget && PinyinMatcher.isEligibleToken(rawToken) {
                for target in primaryRawTargets where PinyinMatcher.containsHan(target) {
                    guard let hit = PinyinMatcher.match(text: target, token: rawToken, snapshot: resolvedSnapshot) else {
                        continue
                    }
                    switch hit.kind {
                    case .fullExact:
                        promote(.pinyinFullExact)
                    case .initialsExact:
                        promote(.pinyinInitialsExact)
                    case .prefixFull, .prefixInitials:
                        promote(.pinyinPrefix)
                    case .boundary:
                        if token.count >= 3 {
                            promote(.pinyinBoundary)
                        }
                    }
                }
            }

            return best
        }

        let baseLengthBonus = max(0, 40 - entry.baseName.utf8.count)

        if parsed.nameTokens.count == 1 {
            guard let kind = matchKind(for: parsed.nameTokens[0]) else { return nil }
            let base: Int
            switch kind {
            case .primaryExact: base = 1000
            case .altExact: base = 950
            case .primaryPrefix: base = 800
            case .pinyinFullExact: base = 780
            case .primaryWordExact: base = 760
            case .primaryWordPrefix, .altBoundaryOrPrefix: base = 700
            case .pinyinInitialsExact: base = 680
            case .acronymExact: base = 650
            case .pinyinPrefix: base = 560
            case .acronymPrefix: base = 550
            case .pinyinBoundary: base = 520
            }
            return base + baseLengthBonus
        }

        // 多词查询：每个词都必须命中前缀 / 词边界 / ≥2 字母缩写 / 中文拼音
        for token in parsed.nameTokens {
            guard matchKind(for: token) != nil else { return nil }
        }
        let firstToken = parsed.nameTokens[0].lowercased()
        let startsPrimary = primaryBasePrefixTargets.contains(where: { $0.hasPrefix(firstToken) })
        return 720 + (startsPrimary ? 80 : 0) + baseLengthBonus
    }
}
