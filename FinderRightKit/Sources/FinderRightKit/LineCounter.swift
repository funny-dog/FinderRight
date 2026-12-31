import Foundation

/// 单门语言的代码行数统计结果
public struct LanguageStats: Identifiable, Equatable {
    public var id: String { language }
    public let language: String
    public var files: Int
    public var code: Int
    public var comment: Int
    public var blank: Int
    public var total: Int { code + comment + blank }

    public init(language: String, files: Int = 0, code: Int = 0, comment: Int = 0, blank: Int = 0) {
        self.language = language
        self.files = files
        self.code = code
        self.comment = comment
        self.blank = blank
    }
}

/// 代码行数流式扫描进度快照
public struct LineCountProgress: Equatable {
    public let languages: [LanguageStats]
    public let totalFiles: Int
    public let totalCode: Int
    public let totalComment: Int
    public let totalBlank: Int
    /// 本批次新增或行数增长的语言名集合
    public let updatedLanguages: Set<String>
    public var totalLines: Int { totalCode + totalComment + totalBlank }

    public init(
        languages: [LanguageStats],
        totalFiles: Int,
        totalCode: Int,
        totalComment: Int,
        totalBlank: Int,
        updatedLanguages: Set<String>
    ) {
        self.languages = languages
        self.totalFiles = totalFiles
        self.totalCode = totalCode
        self.totalComment = totalComment
        self.totalBlank = totalBlank
        self.updatedLanguages = updatedLanguages
    }
}

/// 代码行数统计总体汇总
public struct LineCountResult: Equatable {
    public let targetURL: URL
    public let languages: [LanguageStats]
    public let totalFiles: Int
    public let totalCode: Int
    public let totalComment: Int
    public let totalBlank: Int
    public var totalLines: Int { totalCode + totalComment + totalBlank }
    public let durationMs: Double

    public init(
        targetURL: URL,
        languages: [LanguageStats],
        totalFiles: Int,
        totalCode: Int,
        totalComment: Int,
        totalBlank: Int,
        durationMs: Double
    ) {
        self.targetURL = targetURL
        self.languages = languages
        self.totalFiles = totalFiles
        self.totalCode = totalCode
        self.totalComment = totalComment
        self.totalBlank = totalBlank
        self.durationMs = durationMs
    }

    /// 格式化为类似 cloc 的纯文本表格，便于复制分享
    public func formatTable() -> String {
        func padRight(_ text: String, width: Int) -> String {
            text.count >= width ? text : text + String(repeating: " ", count: width - text.count)
        }
        func padLeft(_ text: String, width: Int) -> String {
            text.count >= width ? text : String(repeating: " ", count: width - text.count) + text
        }
        func formatRow(_ language: String, _ files: String, _ blank: String, _ comment: String, _ code: String) -> String {
            [
                padRight(language, width: 20),
                padLeft(files, width: 10),
                padLeft(blank, width: 12),
                padLeft(comment, width: 12),
                padLeft(code, width: 12),
            ].joined(separator: " ")
        }

        let separator = String(repeating: "-", count: 70)
        let doubleSeparator = String(repeating: "=", count: 70)
        var lines: [String] = [
            separator,
            formatRow("Language", "Files", "Blank", "Comment", "Code"),
            doubleSeparator,
        ]
        for stat in languages {
            lines.append(formatRow(stat.language, "\(stat.files)", "\(stat.blank)", "\(stat.comment)", "\(stat.code)"))
        }
        lines.append(separator)
        lines.append(formatRow("SUM:", "\(totalFiles)", "\(totalBlank)", "\(totalComment)", "\(totalCode)"))
        lines.append(separator)
        lines.append("Total lines: \(totalLines) | Time: \(String(format: "%.1f", durationMs))ms")
        return lines.joined(separator: "\n")
    }
}

/// 纯 Swift 代码行数统计引擎
public enum LineCounter {

    /// 统计时跳过的常见依赖和编译产物目录
    public static let defaultIgnoredDirectoryNames: Set<String> = [
        ".git", ".svn", ".hg", "node_modules", "Pods", "Carthage",
        ".build", "build", "dist", "out", "DerivedData", ".gradle",
        ".idea", ".vscode", "vendor", "__pycache__", ".next", ".nuxt",
        "target", "bin", "obj", ".bundle", "coverage", ".pytest_cache"
    ]

    /// 常见文本文件最大读取上限（10MB），避免遍历误读巨型文件
    public static let maxFileSizeBytes: Int64 = 10 * 1024 * 1024

    struct CommentSpec {
        let linePrefixes: [String]
        let block: (start: String, end: String)?
        let hasStringLiterals: Bool
        let blockIsDocstring: Bool

        init(
            linePrefixes: [String],
            block: (start: String, end: String)?,
            hasStringLiterals: Bool = true,
            blockIsDocstring: Bool = false
        ) {
            self.linePrefixes = linePrefixes
            self.block = block
            self.hasStringLiterals = hasStringLiterals
            self.blockIsDocstring = blockIsDocstring
        }
    }

    private static let slashStarSpec = CommentSpec(linePrefixes: ["//"], block: ("/*", "*/"))
    private static let hashSpec = CommentSpec(linePrefixes: ["#"], block: nil)
    private static let pythonSpec = CommentSpec(linePrefixes: ["#"], block: ("\"\"\"", "\"\"\""), blockIsDocstring: true)
    private static let sqlSpec = CommentSpec(linePrefixes: ["--"], block: ("/*", "*/"))
    private static let dashDashSpec = CommentSpec(linePrefixes: ["--"], block: ("--[[", "]]"))
    private static let xmlSpec = CommentSpec(linePrefixes: [], block: ("<!--", "-->"), hasStringLiterals: false)
    private static let percentSpec = CommentSpec(linePrefixes: ["%"], block: nil, hasStringLiterals: false)
    private static let semicolonSpec = CommentSpec(linePrefixes: [";"], block: nil, hasStringLiterals: false)
    private static let noneSpec = CommentSpec(linePrefixes: [], block: nil, hasStringLiterals: false)

    private struct LanguageDef {
        let name: String
        let spec: CommentSpec
    }

    private static let extensionMap: [String: LanguageDef] = [
        "swift": LanguageDef(name: "Swift", spec: slashStarSpec),
        "c": LanguageDef(name: "C", spec: slashStarSpec),
        "h": LanguageDef(name: "C/C++ Header", spec: slashStarSpec),
        "cpp": LanguageDef(name: "C++", spec: slashStarSpec),
        "cc": LanguageDef(name: "C++", spec: slashStarSpec),
        "cxx": LanguageDef(name: "C++", spec: slashStarSpec),
        "hpp": LanguageDef(name: "C++", spec: slashStarSpec),
        "m": LanguageDef(name: "Objective-C", spec: slashStarSpec),
        "mm": LanguageDef(name: "Objective-C++", spec: slashStarSpec),
        "js": LanguageDef(name: "JavaScript", spec: slashStarSpec),
        "mjs": LanguageDef(name: "JavaScript", spec: slashStarSpec),
        "cjs": LanguageDef(name: "JavaScript", spec: slashStarSpec),
        "jsx": LanguageDef(name: "JavaScript (JSX)", spec: slashStarSpec),
        "ts": LanguageDef(name: "TypeScript", spec: slashStarSpec),
        "mts": LanguageDef(name: "TypeScript", spec: slashStarSpec),
        "cts": LanguageDef(name: "TypeScript", spec: slashStarSpec),
        "tsx": LanguageDef(name: "TypeScript (TSX)", spec: slashStarSpec),
        "py": LanguageDef(name: "Python", spec: pythonSpec),
        "go": LanguageDef(name: "Go", spec: slashStarSpec),
        "rs": LanguageDef(name: "Rust", spec: slashStarSpec),
        "java": LanguageDef(name: "Java", spec: slashStarSpec),
        "kt": LanguageDef(name: "Kotlin", spec: slashStarSpec),
        "kts": LanguageDef(name: "Kotlin", spec: slashStarSpec),
        "rb": LanguageDef(name: "Ruby", spec: hashSpec),
        "php": LanguageDef(name: "PHP", spec: slashStarSpec),
        "cs": LanguageDef(name: "C#", spec: slashStarSpec),
        "sh": LanguageDef(name: "Shell", spec: hashSpec),
        "bash": LanguageDef(name: "Shell", spec: hashSpec),
        "zsh": LanguageDef(name: "Shell", spec: hashSpec),
        "html": LanguageDef(name: "HTML", spec: xmlSpec),
        "htm": LanguageDef(name: "HTML", spec: xmlSpec),
        "css": LanguageDef(name: "CSS", spec: CommentSpec(linePrefixes: [], block: ("/*", "*/"))),
        "scss": LanguageDef(name: "SCSS", spec: slashStarSpec),
        "sass": LanguageDef(name: "Sass", spec: slashStarSpec),
        "less": LanguageDef(name: "Less", spec: slashStarSpec),
        "json": LanguageDef(name: "JSON", spec: noneSpec),
        "yaml": LanguageDef(name: "YAML", spec: hashSpec),
        "yml": LanguageDef(name: "YAML", spec: hashSpec),
        "toml": LanguageDef(name: "TOML", spec: hashSpec),
        "xml": LanguageDef(name: "XML", spec: xmlSpec),
        "plist": LanguageDef(name: "XML", spec: xmlSpec),
        "md": LanguageDef(name: "Markdown", spec: xmlSpec),
        "markdown": LanguageDef(name: "Markdown", spec: xmlSpec),
        "sql": LanguageDef(name: "SQL", spec: sqlSpec),
        "vue": LanguageDef(name: "Vue", spec: xmlSpec),
        "dart": LanguageDef(name: "Dart", spec: slashStarSpec),
        "lua": LanguageDef(name: "Lua", spec: dashDashSpec),
        "zig": LanguageDef(name: "Zig", spec: slashStarSpec),
        "scala": LanguageDef(name: "Scala", spec: slashStarSpec),
        "tex": LanguageDef(name: "TeX", spec: percentSpec),
        "ini": LanguageDef(name: "INI", spec: semicolonSpec),
    ]

    /// 判断单文件扩展名是否在支持的代码语言列表内（用于菜单快速过滤）
    public static func isSupportedFile(_ url: URL) -> Bool {
        extensionMap[url.pathExtension.lowercased()] != nil
    }

    /// 对目标目录或文件执行代码行数统计
    public static func count(
        at targetURL: URL,
        ignoredDirectories: Set<String> = defaultIgnoredDirectoryNames,
        isCancelled: @escaping () -> Bool = { false }
    ) -> LineCountResult? {
        count(
            at: targetURL,
            ignoredDirectories: ignoredDirectories,
            concurrency: DiskUsage.defaultConcurrency,
            progressInterval: 0.14,
            isCancelled: isCancelled,
            onProgress: nil
        )
    }

    /// 并发流式代码行数统计：
    /// - 目录遍历复用 `BulkDirectoryAttributes` 与 4 路有界工作窃取池，同时并发统计各源码文件行数；
    /// - 提供 `onProgress` 时按 `progressInterval` 节流推送累计语言排行与本批增量语言集合。
    public static func count(
        at targetURL: URL,
        ignoredDirectories: Set<String> = defaultIgnoredDirectoryNames,
        concurrency: Int = DiskUsage.defaultConcurrency,
        progressInterval: TimeInterval = 0.14,
        isCancelled: @escaping () -> Bool = { false },
        onProgress: ((LineCountProgress) -> Void)?
    ) -> LineCountResult? {
        let startTime = ProcessInfo.processInfo.systemUptime

        var statInfo = stat()
        guard lstat(targetURL.path, &statInfo) == 0 else { return nil }
        let fileType = statInfo.st_mode & S_IFMT

        if fileType == S_IFREG {
            let ext = targetURL.pathExtension.lowercased()
            guard let def = extensionMap[ext],
                  Int64(statInfo.st_size) <= maxFileSizeBytes,
                  let (c, m, b) = countLines(in: targetURL, spec: def.spec) else {
                return LineCountResult(
                    targetURL: targetURL,
                    languages: [],
                    totalFiles: 0,
                    totalCode: 0,
                    totalComment: 0,
                    totalBlank: 0,
                    durationMs: (ProcessInfo.processInfo.systemUptime - startTime) * 1000
                )
            }
            let stat = LanguageStats(language: def.name, files: 1, code: c, comment: m, blank: b)
            return LineCountResult(
                targetURL: targetURL,
                languages: [stat],
                totalFiles: 1,
                totalCode: c,
                totalComment: m,
                totalBlank: b,
                durationMs: (ProcessInfo.processInfo.systemUptime - startTime) * 1000
            )
        }

        guard fileType == S_IFDIR else { return nil }
        if isCancelled() { return nil }

        struct MutableLangCount {
            var files: Int = 0
            var code: Int = 0
            var comment: Int = 0
            var blank: Int = 0
        }

        final class SharedStats {
            private let lock = NSLock()
            private var merged: [String: MutableLangCount] = [:]
            private var updatedSinceEmit: Set<String> = []
            private var lastEmitTime: CFAbsoluteTime = 0

            func sortedSnapshotLocked() -> (languages: [LanguageStats], files: Int, code: Int, comment: Int, blank: Int) {
                var list: [LanguageStats] = []
                list.reserveCapacity(merged.count)
                var tFiles = 0, tCode = 0, tComment = 0, tBlank = 0
                for (lang, count) in merged where count.files > 0 {
                    list.append(LanguageStats(
                        language: lang,
                        files: count.files,
                        code: count.code,
                        comment: count.comment,
                        blank: count.blank
                    ))
                    tFiles += count.files
                    tCode += count.code
                    tComment += count.comment
                    tBlank += count.blank
                }
                list.sort {
                    if $0.code != $1.code { return $0.code > $1.code }
                    if $0.files != $1.files { return $0.files > $1.files }
                    return $0.language < $1.language
                }
                return (list, tFiles, tCode, tComment, tBlank)
            }

            func commit(
                _ local: inout [String: MutableLangCount],
                progressInterval: TimeInterval,
                wantsEmit: Bool
            ) -> LineCountProgress? {
                guard !local.isEmpty else { return nil }
                var snapshot: LineCountProgress?
                lock.lock()
                for (lang, delta) in local {
                    var current = merged[lang] ?? MutableLangCount()
                    current.files += delta.files
                    current.code += delta.code
                    current.comment += delta.comment
                    current.blank += delta.blank
                    merged[lang] = current
                    updatedSinceEmit.insert(lang)
                }
                if wantsEmit {
                    let now = CFAbsoluteTimeGetCurrent()
                    if progressInterval <= 0 || now - lastEmitTime >= progressInterval {
                        lastEmitTime = now
                        let built = sortedSnapshotLocked()
                        let changed = updatedSinceEmit
                        updatedSinceEmit.removeAll(keepingCapacity: true)
                        if !built.languages.isEmpty {
                            snapshot = LineCountProgress(
                                languages: built.languages,
                                totalFiles: built.files,
                                totalCode: built.code,
                                totalComment: built.comment,
                                totalBlank: built.blank,
                                updatedLanguages: changed
                            )
                        }
                    }
                }
                lock.unlock()
                local.removeAll(keepingCapacity: true)
                return snapshot
            }

            func finalResult() -> (languages: [LanguageStats], files: Int, code: Int, comment: Int, blank: Int) {
                lock.lock()
                defer { lock.unlock() }
                return sortedSnapshotLocked()
            }
        }

        func isPackageDirectory(atPath path: String, name: String) -> Bool {
            guard name.contains(".") else { return false }
            let url = URL(fileURLWithPath: path, isDirectory: true)
            return (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true
        }

        let sharedStats = SharedStats()
        let pool = WorkStealingPool<String>(workerLimit: concurrency, shouldStop: isCancelled)
        pool.run(initialItems: [targetURL.path]) { rootDir, shareIfNeeded in
            var localStats: [String: MutableLangCount] = [:]
            var filesSinceCheck = 0
            var lastLocalCommit: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
            var localStack = [rootDir]
            var shareCooldown = 0
            var isFirst = true

            while let dir = localStack.popLast() {
                if isCancelled() { return }
                guard let entries = try? BulkDirectoryAttributes.entries(atPath: dir) else {
                    isFirst = false
                    continue
                }
                let wasFirst = isFirst
                isFirst = false

                for entry in entries {
                    if isCancelled() { return }
                    let name = entry.name
                    if name.hasPrefix(".") { continue }

                    if entry.isDirectory {
                        if ignoredDirectories.contains(name) { continue }
                        let childPath = PathFormatter.joinPath(dir, name)
                        if isPackageDirectory(atPath: childPath, name: name) { continue }
                        localStack.append(childPath)
                    } else if entry.isRegularFile {
                        let ext = (name as NSString).pathExtension.lowercased()
                        guard let def = extensionMap[ext] else { continue }
                        let filePath = PathFormatter.joinPath(dir, name)
                        var st = stat()
                        guard lstat(filePath, &st) == 0,
                              (st.st_mode & S_IFMT) == S_IFREG,
                              Int64(st.st_size) <= maxFileSizeBytes else {
                            continue
                        }
                        guard let (c, m, b) = countLines(in: URL(fileURLWithPath: filePath), spec: def.spec) else { continue }

                        var acc = localStats[def.name] ?? MutableLangCount()
                        acc.files += 1
                        acc.code += c
                        acc.comment += m
                        acc.blank += b
                        localStats[def.name] = acc

                        if onProgress != nil {
                            filesSinceCheck += 1
                            if progressInterval <= 0 || filesSinceCheck >= 16 {
                                filesSinceCheck = 0
                                let now = CFAbsoluteTimeGetCurrent()
                                if progressInterval <= 0 || now - lastLocalCommit >= progressInterval {
                                    lastLocalCommit = now
                                    if let snapshot = sharedStats.commit(&localStats, progressInterval: progressInterval, wantsEmit: true),
                                       !isCancelled() {
                                        onProgress?(snapshot)
                                    }
                                }
                            }
                        }
                    }
                }

                shareIfNeeded(&localStack, &shareCooldown, wasFirst)
            }

            if !isCancelled(),
               let snapshot = sharedStats.commit(&localStats, progressInterval: progressInterval, wantsEmit: onProgress != nil),
               !isCancelled() {
                onProgress?(snapshot)
            }
        }

        if isCancelled() { return nil }

        let finalBuilt = sharedStats.finalResult()
        let durationMs = (ProcessInfo.processInfo.systemUptime - startTime) * 1000
        return LineCountResult(
            targetURL: targetURL,
            languages: finalBuilt.languages,
            totalFiles: finalBuilt.files,
            totalCode: finalBuilt.code,
            totalComment: finalBuilt.comment,
            totalBlank: finalBuilt.blank,
            durationMs: durationMs
        )
    }

    /// 统计单个文件的代码、注释和空行
    static func countLines(in fileURL: URL, spec: CommentSpec) -> (code: Int, comment: Int, blank: Int)? {
        guard let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe) else { return nil }
        guard let content = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .ascii) else {
            return nil
        }

        var code = 0
        var comment = 0
        var blank = 0
        var inBlock = false
        var inMultilineString = false

        content.enumerateLines { line, _ in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                blank += 1
                return
            }

            if spec.linePrefixes.isEmpty && spec.block == nil {
                code += 1
                return
            }

            var hasCodeOnLine = false
            var hasCommentOnLine = false
            var stringQuote: Character?
            var idx = trimmed.startIndex

            while idx < trimmed.endIndex {
                if inBlock, let block = spec.block {
                    hasCommentOnLine = true
                    if let endRange = trimmed[idx...].range(of: block.end) {
                        inBlock = false
                        idx = endRange.upperBound
                    } else {
                        break
                    }
                    continue
                }

                if inMultilineString, let block = spec.block {
                    hasCodeOnLine = true
                    if let endRange = trimmed[idx...].range(of: block.end) {
                        inMultilineString = false
                        idx = endRange.upperBound
                    } else {
                        break
                    }
                    continue
                }

                let ch = trimmed[idx]
                if let quote = stringQuote {
                    hasCodeOnLine = true
                    if ch == "\\" {
                        let next = trimmed.index(after: idx)
                        idx = next < trimmed.endIndex ? trimmed.index(after: next) : next
                    } else {
                        if ch == quote { stringQuote = nil }
                        idx = trimmed.index(after: idx)
                    }
                    continue
                }

                if ch.isWhitespace {
                    idx = trimmed.index(after: idx)
                    continue
                }

                // 先匹配块注释起始符（避免 Lua `--[[` 被行注释 `--` 提前吞掉，或 Python `"""` 被拆成空字符串）
                if let block = spec.block, trimmed[idx...].hasPrefix(block.start) {
                    if spec.blockIsDocstring && hasCodeOnLine {
                        inMultilineString = true
                    } else {
                        hasCommentOnLine = true
                        inBlock = true
                    }
                    idx = trimmed.index(idx, offsetBy: block.start.count)
                    continue
                }

                if spec.linePrefixes.contains(where: { trimmed[idx...].hasPrefix($0) }) {
                    hasCommentOnLine = true
                    break
                }

                hasCodeOnLine = true
                if spec.hasStringLiterals && (ch == "\"" || ch == "'") {
                    stringQuote = ch
                }
                idx = trimmed.index(after: idx)
            }

            if hasCodeOnLine {
                code += 1
            } else if hasCommentOnLine {
                comment += 1
            }
        }

        return (code, comment, blank)
    }
}
