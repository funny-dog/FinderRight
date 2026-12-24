import Foundation

public struct QuickSearchUsage: Codable, Equatable {
    public struct Entry: Codable, Equatable {
        public let count: Int
        public let lastUsedAt: Date
        fileprivate var hiddenFromRecents: Bool?

        public func bonus(at now: Date) -> Int {
            let base: Int
            switch count {
            case ...0: return 0
            case 1: base = 20
            case 2: base = 80
            case 3: base = 120
            case 4...7: base = 160
            default: base = 180
            }
            switch now.timeIntervalSince(lastUsedAt) {
            case ...86_400: return base
            case ...(7 * 86_400): return base * 4 / 5
            case ...(30 * 86_400): return base / 3
            default: return base / 20
            }
        }
    }

    public private(set) var entries: [String: Entry] = [:]

    public init() {}

    public mutating func record(_ rawPath: String, at now: Date = Date()) {
        let path = FileSearchIndexPolicy.normalizePath(rawPath)
        guard path.hasPrefix("/") else { return }
        let count = entries[path]?.count ?? 0
        entries[path] = Entry(count: count == Int.max ? count : count + 1, lastUsedAt: now)
        if entries.count > 200, let oldest = entries.min(by: {
            if $0.value.lastUsedAt != $1.value.lastUsedAt { return $0.value.lastUsedAt < $1.value.lastUsedAt }
            return $0.key < $1.key
        }) {
            entries.removeValue(forKey: oldest.key)
        }
    }

    fileprivate mutating func hideRecent(_ path: String) {
        entries[FileSearchIndexPolicy.normalizePath(path)]?.hiddenFromRecents = true
    }

    var recentPaths: [String] {
        entries.filter { $0.value.hiddenFromRecents != true }.sorted {
            if $0.value.lastUsedAt != $1.value.lastUsedAt { return $0.value.lastUsedAt > $1.value.lastUsedAt }
            return $0.key < $1.key
        }.map(\.key)
    }

    mutating func removeMissing() {
        entries = entries.filter { FileManager.default.fileExists(atPath: $0.key) }
    }
}

/// 单独保存，避免每次打开结果都重写共享设置。查询只读取内存快照。
public final class QuickSearchUsageStore {
    private let fileURL: URL
    private let lock = NSLock()
    private var cached: QuickSearchUsage?

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    private func load() -> QuickSearchUsage {
        if let cached { return cached }
        let usage = (try? PropertyListDecoder().decode(QuickSearchUsage.self, from: Data(contentsOf: fileURL)))
            ?? QuickSearchUsage()
        cached = usage
        return usage
    }

    public func snapshot() -> QuickSearchUsage {
        lock.lock()
        defer { lock.unlock() }
        return load()
    }

    public func record(_ path: String) {
        lock.lock()
        defer { lock.unlock() }
        var usage = load()
        usage.removeMissing()
        guard FileManager.default.fileExists(atPath: path) else { return }
        usage.record(path)
        save(usage)
    }

    public func hideRecent(_ path: String) {
        lock.lock()
        defer { lock.unlock() }
        var usage = load()
        usage.hideRecent(path)
        save(usage)
    }

    private func save(_ usage: QuickSearchUsage) {
        cached = usage
        do {
            try PrivateStorage.ensurePrivateDirectory(fileURL.deletingLastPathComponent())
            try PropertyListEncoder().encode(usage).write(to: fileURL, options: .atomic)
            PrivateStorage.restrictFile(fileURL)
        } catch {
            NSLog("[QuickSearch] 无法保存常用排序记录（%ld）", (error as NSError).code)
        }
    }

    public func clear() {
        lock.lock()
        defer { lock.unlock() }
        cached = QuickSearchUsage()
        try? FileManager.default.removeItem(at: fileURL)
    }
}
