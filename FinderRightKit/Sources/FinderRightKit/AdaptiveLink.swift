import Foundation
import AppKit
import Security
import UniformTypeIdentifiers

// MARK: - 适应性链接模型

/// 单条本地适应性链接记录，持久化于主 App 私有目录。
public struct AdaptiveLinkRecord: Codable, Equatable, Identifiable {
    public let id: String
    public var path: String
    public var displayName: String
    public var bookmarkData: Data
    public var volumeUUID: String?
    public var inode: UInt64?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String,
        path: String,
        displayName: String,
        bookmarkData: Data,
        volumeUUID: String? = nil,
        inode: UInt64? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.path = path
        self.displayName = displayName
        self.bookmarkData = bookmarkData
        self.volumeUUID = volumeUUID
        self.inode = inode
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

// MARK: - URL 编解码与校验

/// 适应性链接 URL 规则：`finderright://link/<id>`。
/// 只携带不透明随机 ID，不暴露原始路径，外部应用点击时严格校验 ID 字符集。
public enum AdaptiveLinkURL {
    public static let host = "link"

    public static func isValidId(_ id: String) -> Bool {
        guard id.count >= 8, id.count <= 64 else { return false }
        return id.unicodeScalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z")
                || (scalar >= "A" && scalar <= "Z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "_" || scalar == "-"
        }
    }

    public static func url(forId id: String) -> URL? {
        guard isValidId(id) else { return nil }
        return URL(string: "\(IPCBridge.urlScheme)://\(host)/\(id)")
    }

    public static func linkId(from url: URL) -> String? {
        guard url.scheme?.lowercased() == IPCBridge.urlScheme.lowercased(),
              url.host?.lowercased() == host,
              url.query == nil,
              url.fragment == nil else {
            return nil
        }
        let rawPath = url.path
        guard rawPath.hasPrefix("/") else { return nil }
        let trimmed = rawPath.dropFirst()
        let cleaned = trimmed.hasSuffix("/") ? trimmed.dropLast() : trimmed
        let id = String(cleaned)
        guard !id.contains("/"), isValidId(id) else { return nil }
        return id
    }
}

// MARK: - 剪贴板格式化（RTF + UTF-8 HTML + Markdown）

public struct AdaptiveLinkItem: Equatable {
    public let title: String
    public let url: URL

    public init(title: String, url: URL) {
        self.title = title
        self.url = url
    }
}

public struct AdaptiveLinkClipboardPayload: Equatable {
    public let markdown: String
    public let html: String
    public let htmlData: Data
    public let rtfData: Data?

    public init(markdown: String, html: String, rtfData: Data? = nil) {
        self.markdown = markdown
        self.html = html
        self.htmlData = Data(html.utf8)
        self.rtfData = rtfData
    }
}

/// 生成兼容 Apple 备忘录等原生富文本编辑器（RTF）、网页/Electron 笔记（UTF-8 HTML）
/// 以及 Obsidian / 纯文本编辑器（Markdown）的剪贴板载荷。
///
/// - `public.rtf`：Apple 备忘录等原生 Cocoa 编辑器优先读取 RTF，中文与自定义协议均可稳定呈现为可点击链接。
/// - `public.html`：显式前置 `<meta charset="utf-8">`，避免 AppKit/HTML 解析器按 ISO-8859-1 解码导致中文乱码。
/// - `public.utf8-plain-text`：标准 Markdown `[标题](url)`，供 Obsidian 与纯文本环境直接粘贴。
public enum AdaptiveLinkFormatter {
    public static func displayTitle(for url: URL) -> String {
        let raw = url.path == "/" ? "/" : url.lastPathComponent
        let sanitized = sanitizeTitle(raw)
        if !sanitized.isEmpty { return sanitized }
        let fallback = sanitizeTitle(url.path)
        return fallback.isEmpty ? "/" : fallback
    }

    public static func sanitizeTitle(_ raw: String) -> String {
        var result = ""
        result.reserveCapacity(raw.count)
        var lastWasSpace = false
        for scalar in raw.unicodeScalars {
            if scalar == "\r" || scalar == "\n" || scalar == "\t"
                || CharacterSet.controlCharacters.contains(scalar) {
                if !lastWasSpace {
                    result.append(" ")
                    lastWasSpace = true
                }
            } else {
                result.unicodeScalars.append(scalar)
                lastWasSpace = false
            }
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    /// Markdown 链接文本中只转义会破坏 `[...](...)` 结构的字符，保持中文与括号等可读。
    public static func escapeMarkdownText(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for ch in text {
            switch ch {
            case "\\", "[", "]":
                out.append("\\")
                out.append(ch)
            default:
                out.append(ch)
            }
        }
        return out
    }

    public static func escapeHTMLText(_ text: String) -> String {
        escapeHTML(text, escapeQuotes: false)
    }

    public static func escapeHTMLAttribute(_ text: String) -> String {
        escapeHTML(text, escapeQuotes: true)
    }

    private static func escapeHTML(_ text: String, escapeQuotes: Bool) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for ch in text {
            switch ch {
            case "&": out.append("&amp;")
            case "<": out.append("&lt;")
            case ">": out.append("&gt;")
            case "\"" where escapeQuotes: out.append("&quot;")
            case "'" where escapeQuotes: out.append("&#39;")
            default: out.append(ch)
            }
        }
        return out
    }

    public static func payload(for items: [AdaptiveLinkItem]) -> AdaptiveLinkClipboardPayload {
        guard !items.isEmpty else {
            return AdaptiveLinkClipboardPayload(markdown: "", html: "")
        }
        let markdownLines = items.map { item -> String in
            let cleanTitle = sanitizeTitle(item.title)
            let label = cleanTitle.isEmpty ? item.url.absoluteString : escapeMarkdownText(cleanTitle)
            return "[\(label)](\(item.url.absoluteString))"
        }
        let htmlAnchors = items.map { item -> String in
            let cleanTitle = sanitizeTitle(item.title)
            let label = cleanTitle.isEmpty ? item.url.absoluteString : cleanTitle
            let href = escapeHTMLAttribute(item.url.absoluteString)
            let text = escapeHTMLText(label)
            return "<a href=\"\(href)\">\(text)</a>"
        }
        let markdown = markdownLines.joined(separator: "\n")
        let html = "<meta charset=\"utf-8\">" + htmlAnchors.joined(separator: "<br>")
        let rtfAttributed = NSMutableAttributedString()
        for (index, item) in items.enumerated() {
            if index > 0 {
                rtfAttributed.append(NSAttributedString(string: "\n"))
            }
            let cleanTitle = sanitizeTitle(item.title)
            let label = cleanTitle.isEmpty ? item.url.absoluteString : cleanTitle
            rtfAttributed.append(NSAttributedString(string: label, attributes: [.link: item.url]))
        }
        let rtfData = try? rtfAttributed.data(
            from: NSRange(location: 0, length: rtfAttributed.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
        )
        return AdaptiveLinkClipboardPayload(markdown: markdown, html: html, rtfData: rtfData)
    }
}

// MARK: - 打开安全策略

public enum AdaptiveLinkOpenAction: Equatable {
    /// 用默认应用打开（PDF、文档、媒体、普通文件夹等）
    case openDefault
    /// 仅在访达中定位显示，不直接执行（应用、脚本、安装包、二进制可执行文件等）
    case revealInFinder
}

/// 外部笔记点击 `finderright://link/<id>` 时的安全打开策略。
/// 普通文档与文件夹直接打开；可执行程序、安装包与自动化工作流改为在访达中定位，防止误执行。
public enum AdaptiveLinkOpenPolicy {
    private static let revealExtensions: Set<String> = [
        "app", "command", "tool", "terminal", "workflow", "action",
        "pkg", "mpkg", "mobileconfig", "scpt", "scptd", "applescript",
        "appex", "prefpane", "jar", "inetloc", "webloc"
    ]

    private static let unsafeContentTypes: [UTType] = {
        var types: [UTType] = [
            .application, .applicationBundle, .applicationExtension,
            .unixExecutable, .executable, .appleScript, .osaScript, .osaScriptBundle
        ]
        for identifier in ["com.apple.terminal.shell-script", "com.sun.java-archive"] {
            if let extra = UTType(identifier) {
                types.append(extra)
            }
        }
        return types
    }()

    public static func action(for url: URL) -> AdaptiveLinkOpenAction {
        action(for: url, depth: 0)
    }

    private static func action(for url: URL, depth: Int) -> AdaptiveLinkOpenAction {
        if depth > 4 {
            return .revealInFinder
        }
        let ext = url.pathExtension.lowercased()
        if revealExtensions.contains(ext) {
            return .revealInFinder
        }
        guard let values = try? url.resourceValues(forKeys: [
            .isDirectoryKey, .isPackageKey, .isApplicationKey,
            .isSymbolicLinkKey, .isAliasFileKey, .contentTypeKey
        ]) else {
            return .openDefault
        }
        if values.isApplication == true {
            return .revealInFinder
        }
        // 符号链接与 Finder 替身必须解开检查真实目标，防止伪装成 .pdf 绕过执行拦截。
        if values.isSymbolicLink == true {
            let resolved = url.resolvingSymlinksInPath()
            guard FileManager.default.fileExists(atPath: resolved.path) else {
                return .revealInFinder
            }
            if resolved.standardizedFileURL.path != url.standardizedFileURL.path {
                return action(for: resolved, depth: depth + 1)
            }
            return .revealInFinder
        }
        if values.isAliasFile == true {
            guard let resolved = try? URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting]),
                  FileManager.default.fileExists(atPath: resolved.path) else {
                return .revealInFinder
            }
            if resolved.standardizedFileURL.path != url.standardizedFileURL.path {
                return action(for: resolved, depth: depth + 1)
            }
            return .revealInFinder
        }
        let isPlainDirectory = values.isDirectory == true && values.isPackage != true
        if isPlainDirectory {
            return .openDefault
        }
        if let type = values.contentType,
           unsafeContentTypes.contains(where: { type.conforms(to: $0) }) {
            return .revealInFinder
        }
        return .openDefault
    }
}

// MARK: - 解析结果与存储错误

public enum AdaptiveLinkResolution: Equatable {
    case resolved(url: URL, record: AdaptiveLinkRecord)
    case notFound
    case inTrash(url: URL, originalPath: String)
    case targetMissing(originalPath: String)
    case storageCorrupted
}

public enum AdaptiveLinkStoreError: Error, Equatable, LocalizedError {
    case targetNotFound(String)
    case bookmarkCreationFailed(String)
    case storageCorrupted
    case storageWriteFailed(String)

    public var errorDescription: String? {
        switch self {
        case .targetNotFound:
            return "目标文件或文件夹不存在"
        case .bookmarkCreationFailed(let detail):
            return detail
        case .storageCorrupted:
            return "适应性链接数据损坏"
        case .storageWriteFailed(let detail):
            return detail
        }
    }
}

// MARK: - 书签存储与解析引擎

/// 本地适应性链接存储引擎（存储于 `~/Library/Application Support/FinderRight/adaptive-links.json`）。
///
/// 基于 macOS 原生 URL Bookmark 追踪文件/文件夹移动与重命名；同文件重复创建复用已有 ID；
/// 文件被原子替换（inode 变更）时按原路径兜底恢复并自动刷新书签；检测并拦截误解析到废纸篓的情况。
public final class AdaptiveLinkStore {
    private struct StoredDatabase: Codable {
        var version: Int
        var records: [String: AdaptiveLinkRecord]
    }

    public static let sharedFileURL: URL = {
        let dir = IPCBridge.rootDirectory
        try? PrivateStorage.ensurePrivateDirectory(dir)
        return dir.appendingPathComponent("adaptive-links.json")
    }()

    public static let shared = AdaptiveLinkStore()

    private static let currentVersion = 1

    private struct FileStamp: Equatable {
        let mtime: Date?
        let size: UInt64?
        let inode: UInt64?
    }

    private let lock = NSRecursiveLock()
    private let fileURL: URL
    private let fileManager: FileManager
    private var records: [String: AdaptiveLinkRecord] = [:]
    private var lastLoadedStamp: FileStamp?
    private var isCorruptOnDisk = false

    public init(fileURL: URL = AdaptiveLinkStore.sharedFileURL, fileManager: FileManager = .default) {
        self.fileURL = fileURL
        self.fileManager = fileManager
        reloadLocked()
    }

    /// 为本地文件或文件夹创建适应性链接；若该目标已建过链接则复用原 ID 并刷新书签与路径。
    public func createOrUpdateLink(for url: URL, now: Date = Date()) throws -> AdaptiveLinkRecord {
        let created = try createOrUpdateLinks(for: [url], now: now)
        guard let first = created.first else {
            throw AdaptiveLinkStoreError.targetNotFound(url.standardizedFileURL.path)
        }
        return first
    }

    /// 批量为多个本地文件或文件夹创建/刷新适应性链接，全部成功后再一次性原子写盘。
    public func createOrUpdateLinks(for urls: [URL], now: Date = Date()) throws -> [AdaptiveLinkRecord] {
        guard !urls.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        reloadLocked()
        if isCorruptOnDisk {
            throw AdaptiveLinkStoreError.storageCorrupted
        }

        var workingRecords = records
        var orderedRecords = workingRecords.values.sorted {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.id < $1.id
        }
        var byCanonicalPath: [String: AdaptiveLinkRecord] = [:]
        var byIdentity: [FileIdentityKey: [AdaptiveLinkRecord]] = [:]
        byCanonicalPath.reserveCapacity(orderedRecords.count)
        for record in orderedRecords {
            let key = Self.canonicalEntryPath(record.path)
            if byCanonicalPath[key] == nil {
                byCanonicalPath[key] = record
            }
            if let uuid = record.volumeUUID, let inode = record.inode {
                byIdentity[FileIdentityKey(volumeUUID: uuid, inode: inode), default: []].append(record)
            }
        }

        var results: [AdaptiveLinkRecord] = []
        results.reserveCapacity(urls.count)

        for url in urls {
            let targetURL = url.standardizedFileURL
            guard fileManager.fileExists(atPath: targetURL.path) else {
                throw AdaptiveLinkStoreError.targetNotFound(targetURL.path)
            }

            let bookmarkData: Data
            do {
                bookmarkData = try targetURL.bookmarkData(
                    options: [],
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
            } catch {
                throw AdaptiveLinkStoreError.bookmarkCreationFailed(error.localizedDescription)
            }

            let identity = Self.fileIdentity(for: targetURL)
            let title = AdaptiveLinkFormatter.displayTitle(for: targetURL)
            let canonicalTarget = Self.canonicalEntryPath(targetURL.path)
            let existing = findExistingRecord(
                canonicalTargetPath: canonicalTarget,
                identity: identity,
                byCanonicalPath: byCanonicalPath,
                byIdentity: byIdentity
            )
            let id = existing?.id ?? generateUniqueId(in: workingRecords)
            let createdAt = existing?.createdAt ?? now

            let record = AdaptiveLinkRecord(
                id: id,
                path: targetURL.path,
                displayName: title,
                bookmarkData: bookmarkData,
                volumeUUID: identity.volumeUUID,
                inode: identity.inode,
                createdAt: createdAt,
                updatedAt: now
            )
            workingRecords[id] = record
            byCanonicalPath[canonicalTarget] = record
            if let uuid = identity.volumeUUID, let inode = identity.inode {
                let idKey = FileIdentityKey(volumeUUID: uuid, inode: inode)
                byIdentity[idKey, default: []].removeAll { $0.id == id }
                byIdentity[idKey, default: []].insert(record, at: 0)
            }
            orderedRecords.removeAll { $0.id == id }
            orderedRecords.insert(record, at: 0)
            results.append(record)
        }

        records = workingRecords
        try saveLocked()
        return results
    }

    /// 按 ID 解析目标当前位置；书签过期或路径变更时自动刷新并落盘。
    public func resolveLink(id: String, now: Date = Date()) -> AdaptiveLinkResolution {
        guard AdaptiveLinkURL.isValidId(id) else { return .notFound }
        lock.lock()
        defer { lock.unlock() }
        reloadLocked()
        if isCorruptOnDisk {
            return .storageCorrupted
        }
        guard var record = records[id] else {
            return .notFound
        }

        let originalWasInTrash = isInTrash(URL(fileURLWithPath: record.path))
        var isStale = false
        if let resolved = try? URL(
            resolvingBookmarkData: record.bookmarkData,
            options: [.withoutUI, .withoutMounting],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) {
            let standardized = resolved.standardizedFileURL
            if fileManager.fileExists(atPath: standardized.path) {
                if !originalWasInTrash && isInTrash(standardized) {
                    // 常见于编辑器原子保存：旧 inode 进废纸篓，原路径已写入新文件
                    if let recovered = resolveFallbackAtKnownPath(
                        record: record,
                        id: id,
                        originalWasInTrash: originalWasInTrash,
                        now: now,
                        returnInTrashIfMatches: false
                    ) {
                        return recovered
                    }
                    return .inTrash(url: standardized, originalPath: record.path)
                }

                if isStale || !Self.pathsEquivalent(standardized.path, record.path) {
                    record = refreshedRecord(record, url: standardized, now: now)
                    records[id] = record
                    try? saveLocked()
                }
                return .resolved(url: standardized, record: record)
            }
        }

        // 书签失效（例如原子替换导致旧 inode 消失）：尝试按上次已知路径恢复
        if let fallback = resolveFallbackAtKnownPath(
            record: record,
            id: id,
            originalWasInTrash: originalWasInTrash,
            now: now,
            returnInTrashIfMatches: true
        ) {
            return fallback
        }

        return .targetMissing(originalPath: record.path)
    }

    private func resolveFallbackAtKnownPath(
        record: AdaptiveLinkRecord,
        id: String,
        originalWasInTrash: Bool,
        now: Date,
        returnInTrashIfMatches: Bool
    ) -> AdaptiveLinkResolution? {
        guard fileManager.fileExists(atPath: record.path) else { return nil }
        let fallbackURL = URL(fileURLWithPath: record.path).standardizedFileURL
        if !originalWasInTrash && isInTrash(fallbackURL) {
            return returnInTrashIfMatches ? .inTrash(url: fallbackURL, originalPath: record.path) : nil
        }
        let updated = refreshedRecord(record, url: fallbackURL, now: now)
        records[id] = updated
        try? saveLocked()
        return .resolved(url: fallbackURL, record: updated)
    }

    public func record(forId id: String) -> AdaptiveLinkRecord? {
        lock.lock()
        defer { lock.unlock() }
        reloadLocked()
        guard !isCorruptOnDisk else { return nil }
        return records[id]
    }

    public func allRecords() -> [AdaptiveLinkRecord] {
        lock.lock()
        defer { lock.unlock() }
        reloadLocked()
        guard !isCorruptOnDisk else { return [] }
        return records.values.sorted { $0.updatedAt > $1.updatedAt }
    }

    @discardableResult
    public func removeLink(id: String) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        reloadLocked()
        if isCorruptOnDisk {
            throw AdaptiveLinkStoreError.storageCorrupted
        }
        guard records.removeValue(forKey: id) != nil else { return false }
        try saveLocked()
        return true
    }

    // MARK: - 内部实现

    private func currentFileStamp() -> FileStamp? {
        guard let attrs = try? fileManager.attributesOfItem(atPath: fileURL.path) else { return nil }
        return FileStamp(
            mtime: attrs[.modificationDate] as? Date,
            size: (attrs[.size] as? NSNumber)?.uint64Value,
            inode: (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
        )
    }

    private func reloadLocked() {
        guard fileManager.fileExists(atPath: fileURL.path) else {
            records = [:]
            lastLoadedStamp = nil
            isCorruptOnDisk = false
            return
        }
        let stamp = currentFileStamp()
        if let stamp, let lastLoadedStamp, stamp == lastLoadedStamp, !isCorruptOnDisk {
            return
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let db = try decoder.decode(StoredDatabase.self, from: data)
            records = db.records
            lastLoadedStamp = stamp
            isCorruptOnDisk = false
        } catch {
            NSLog("[AdaptiveLinkStore] 读取数据失败，保留磁盘原文件以免覆盖: %@", error.localizedDescription)
            isCorruptOnDisk = true
        }
    }

    private func saveLocked() throws {
        do {
            try PrivateStorage.ensurePrivateDirectory(fileURL.deletingLastPathComponent())
            let db = StoredDatabase(version: Self.currentVersion, records: records)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(db)
            try data.write(to: fileURL, options: .atomic)
            PrivateStorage.restrictFile(fileURL)
            lastLoadedStamp = currentFileStamp()
            isCorruptOnDisk = false
        } catch {
            throw AdaptiveLinkStoreError.storageWriteFailed(error.localizedDescription)
        }
    }

    private struct FileIdentityKey: Hashable {
        let volumeUUID: String
        let inode: UInt64
    }

    private func findExistingRecord(
        canonicalTargetPath: String,
        identity: (volumeUUID: String?, inode: UInt64?),
        byCanonicalPath: [String: AdaptiveLinkRecord],
        byIdentity: [FileIdentityKey: [AdaptiveLinkRecord]]
    ) -> AdaptiveLinkRecord? {
        // 1. 优先精确路径匹配：避免已删除的同 inode 硬链接记录抢占当前路径的既有记录。
        if let exact = byCanonicalPath[canonicalTargetPath] {
            return exact
        }
        // 2. 其次按 (volumeUUID, inode) 匹配已移动/重命名的记录（跳过仍存在于其他路径的硬链接）。
        if let volumeUUID = identity.volumeUUID, let inode = identity.inode,
           let candidates = byIdentity[FileIdentityKey(volumeUUID: volumeUUID, inode: inode)] {
            return candidates.first { !fileManager.fileExists(atPath: $0.path) }
        }
        return nil
    }

    private func generateUniqueId(in storeRecords: [String: AdaptiveLinkRecord]) -> String {
        for _ in 0..<32 {
            var bytes = [UInt8](repeating: 0, count: 8)
            let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            let candidate: String
            if status == errSecSuccess {
                candidate = bytes.map { String(format: "%02x", $0) }.joined()
            } else {
                candidate = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased()
            }
            if storeRecords[candidate] == nil {
                return candidate
            }
        }
        return UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    private func refreshedRecord(_ original: AdaptiveLinkRecord, url: URL, now: Date) -> AdaptiveLinkRecord {
        var updated = original
        updated.path = url.path
        updated.displayName = AdaptiveLinkFormatter.displayTitle(for: url)
        let identity = Self.fileIdentity(for: url)
        updated.volumeUUID = identity.volumeUUID
        updated.inode = identity.inode
        updated.updatedAt = now
        if let freshBookmark = try? url.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            updated.bookmarkData = freshBookmark
        }
        return updated
    }

    private func isInTrash(_ url: URL) -> Bool {
        var relationship: FileManager.URLRelationship = .other
        if (try? fileManager.getRelationship(
            &relationship,
            of: .trashDirectory,
            in: .allDomainsMask,
            toItemAt: url
        )) != nil, relationship == .contains {
            return true
        }
        let path = url.standardizedFileURL.path
        return path.contains("/.Trash/") || path.contains("/.Trashes/")
    }

    private static func fileIdentity(for url: URL) -> (volumeUUID: String?, inode: UInt64?) {
        var st = stat()
        let inode: UInt64? = lstat(url.path, &st) == 0 ? UInt64(st.st_ino) : nil
        let volumeUUID = (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
        return (volumeUUID, inode)
    }

    /// 比较两条路径是否指向同一目录项：仅规范化父目录的符号链接（消除 `/var` 与 `/private/var`）
    /// 与 Unicode NFD/NFC 差异，不解开末级目标自身的符号链接，避免符号链接劫持真实文件的链接记录。
    static func pathsEquivalent(_ lhs: String, _ rhs: String) -> Bool {
        canonicalEntryPath(lhs) == canonicalEntryPath(rhs)
    }

    private static func canonicalEntryPath(_ rawPath: String) -> String {
        let standardized = URL(fileURLWithPath: rawPath).standardizedFileURL
        if standardized.path == "/" { return "/" }
        let parent = standardized.deletingLastPathComponent().resolvingSymlinksInPath().path
            .precomposedStringWithCanonicalMapping
        let leaf = standardized.lastPathComponent.precomposedStringWithCanonicalMapping
        if parent == "/" { return "/" + leaf }
        return parent + "/" + leaf
    }
}
