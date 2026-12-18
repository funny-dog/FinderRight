import Foundation

/// 压缩等后台任务在用户目录里创建的隐藏临时目录的登记表（`archive-scratch.json`）。
///
/// 临时目录必须与输出放在同一个卷上（APFS 克隆、原子改名都要求同卷），所以只能建在用户目录里。
/// 正常流程由任务自己 remove；App 被强退或崩溃时，下次启动由 sweep 按登记清理，
/// 不让包含完整副本的隐藏目录永久留在用户文件夹里。
public struct ScratchDirectoryRegistry {

    public static let fileName = "archive-scratch.json"
    public static let namePrefix = ".finderright-scratch-"
    private static let lock = NSLock()

    public let registryDirectory: URL

    public init(registryDirectory: URL = IPCBridge.rootDirectory) {
        self.registryDirectory = registryDirectory
    }

    var registryURL: URL { registryDirectory.appendingPathComponent(Self.fileName) }

    /// 在 parent 下创建并登记一个新的临时目录。先登记再创建：反过来的话，创建后、登记前崩溃会留下无人认领的目录
    public func makeScratchDirectory(in parent: URL) throws -> URL {
        let scratch = parent.appendingPathComponent(Self.namePrefix + UUID().uuidString, isDirectory: true)
        try withLock {
            try save(load() + [scratch.path])
        }
        do {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        } catch {
            withLock {
                try? save(load().filter { $0 != scratch.path })
            }
            throw error
        }
        return scratch
    }

    /// 删除临时目录并注销登记；若删除失败且目录仍残留，保留登记供下次启动 `sweep` 继续清理。
    public func remove(_ scratch: URL) {
        Self.removeItemReliably(at: scratch)
        guard !UniqueName.itemExists(atPath: scratch.path) else { return }
        withLock {
            try? save(load().filter { $0 != scratch.path })
        }
    }

    /// 启动时调用：删除登记中仍存在的临时目录并清空登记，返回删除数量
    @discardableResult
    public func sweep() -> Int {
        withLock {
            var removed = 0
            var remaining: [String] = []
            for path in load() where Self.isOwnedScratch(path) {
                let url = URL(fileURLWithPath: path)
                if Self.removeItemReliably(at: url) {
                    removed += 1
                } else if UniqueName.itemExists(atPath: path) {
                    remaining.append(path)
                }
            }
            try? save(remaining)
            return removed
        }
    }

    /// 可靠删除文件或目录：若内部存在只读子目录或锁定标记（`UF_IMMUTABLE` / `UF_APPEND`）导致首次删除失败，
    /// 先递归清除锁定标记并补回目录属主写权限再删除，避免残留半成品目录。
    @discardableResult
    static func removeItemReliably(at url: URL) -> Bool {
        let fm = FileManager.default
        if (try? fm.removeItem(at: url)) != nil {
            return true
        }
        guard UniqueName.itemExists(atPath: url.path) else {
            return false
        }
        makeRemovableRecursively(at: url)
        return (try? fm.removeItem(at: url)) != nil
    }

    private static func makeRemovableRecursively(at url: URL) {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return }
        let restrictiveFlags = UInt32(UF_IMMUTABLE | UF_APPEND)
        if (st.st_flags & restrictiveFlags) != 0 {
            _ = lchflags(url.path, st.st_flags & ~restrictiveFlags)
        }
        let fileType = st.st_mode & S_IFMT
        guard fileType == S_IFDIR else { return }
        _ = chmod(url.path, (st.st_mode & 0o7777) | 0o700)
        guard let names = try? DirectoryEntries.names(in: url) else { return }
        for name in names {
            makeRemovableRecursively(at: url.appendingPathComponent(name))
        }
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        return try body()
    }

    /// 登记文件可被同用户进程篡改，而主 App 带「完全磁盘访问」：只删名字带本前缀、
    /// 且是真实目录（attributesOfItem 不跟随符号链接，链接会报 typeSymbolicLink）的路径
    static func isOwnedScratch(_ path: String) -> Bool {
        guard (path as NSString).lastPathComponent.hasPrefix(namePrefix),
              let type = try? FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType else {
            return false
        }
        return type == .typeDirectory
    }

    private func load() -> [String] {
        guard let data = try? Data(contentsOf: registryURL),
              let paths = try? JSONSerialization.jsonObject(with: data) as? [String] else {
            return []
        }
        return paths
    }

    private func save(_ paths: [String]) throws {
        guard !paths.isEmpty else {
            try? FileManager.default.removeItem(at: registryURL)
            return
        }
        try PrivateStorage.ensurePrivateDirectory(registryDirectory)
        try JSONSerialization.data(withJSONObject: paths).write(to: registryURL, options: .atomic)
    }
}
