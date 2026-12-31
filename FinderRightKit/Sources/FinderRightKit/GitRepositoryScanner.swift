import Foundation

public struct GitRepositoryItem: Identifiable, Equatable, Hashable {
    public let id: String
    public let url: URL
    public let name: String
    public let path: String
    public let displayPath: String
    public var branch: String
    public var statusDescription: String?
    public var isClean: Bool?
    public var lastModified: Date?

    public init(
        url: URL,
        branch: String = "",
        statusDescription: String? = nil,
        isClean: Bool? = nil,
        lastModified: Date? = nil
    ) {
        let standard = url.standardizedFileURL
        self.url = standard
        self.id = standard.path
        self.path = standard.path
        self.name = standard.lastPathComponent
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if standard.path == home {
            self.displayPath = "~"
        } else if standard.path.hasPrefix(home + "/") {
            self.displayPath = "~" + standard.path.dropFirst(home.count)
        } else {
            self.displayPath = standard.path
        }
        self.branch = branch
        self.statusDescription = statusDescription
        self.isClean = isClean
        self.lastModified = lastModified
    }
}

public enum GitRepositoryScanner {
    public static let defaultSkipNames: Set<String> = [
        "Library", ".Trash", ".cache", ".npm", ".cargo", ".rustup", ".gem",
        "OrbStack", ".orbstack", "Pods", "node_modules", "DerivedData", ".build",
        ".gemini", ".codex", ".workbuddy", ".qoder", ".workbuddy-ai", ".dsh",
        ".local", ".swiftpm", "Applications"
    ]

    /// 读取仓库的当前分支名称（纯文件读取，极速）
    public static func readBranch(at repoURL: URL) -> String {
        let gitPath = repoURL.appendingPathComponent(".git").path
        var headURL: URL?
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: gitPath, isDirectory: &isDir) {
            if isDir.boolValue {
                headURL = repoURL.appendingPathComponent(".git/HEAD")
            } else if let content = try? String(contentsOfFile: gitPath, encoding: .utf8),
                      content.hasPrefix("gitdir:") {
                let relative = content.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                let resolved = URL(fileURLWithPath: relative, relativeTo: repoURL).standardizedFileURL
                headURL = resolved.appendingPathComponent("HEAD")
            }
        }
        guard let headURL,
              let head = (try? String(contentsOf: headURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines),
              !head.isEmpty else {
            return ""
        }
        if head.hasPrefix("ref: refs/heads/") {
            return String(head.dropFirst("ref: refs/heads/".count))
        }
        if head.count >= 7 {
            return String(head.prefix(7))
        }
        return head
    }

    /// 快速检查仓库状态（工作区干净还是有改动，与明细视图共用 -z 与 --untracked-files=all 口径）
    public static func readStatusSummary(at root: URL) -> (isClean: Bool, description: String)? {
        guard let output = try? LocalGit.run(at: root, ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=dirty"]),
              output.status == 0 else {
            return nil
        }
        if output.data.isEmpty {
            return (true, NSLocalizedString("工作区干净", comment: ""))
        }
        var tokens = output.data.split(separator: 0, omittingEmptySubsequences: false)
        if tokens.last?.isEmpty == true { tokens.removeLast() }
        guard let entries = try? GitStatusSnapshot.parseEntries(tokens: tokens[...]) else {
            return nil
        }
        if entries.isEmpty {
            return (true, NSLocalizedString("工作区干净", comment: ""))
        }
        let desc = String(format: NSLocalizedString("%d 个改动", comment: ""), entries.count)
        return (false, desc)
    }

    /// 在指定根目录下扫描 Git 仓库
    public static func scan(
        roots: [URL] = [FileManager.default.homeDirectoryForCurrentUser],
        maxDepth: Int = 6,
        skipNames: Set<String> = defaultSkipNames
    ) -> [GitRepositoryItem] {
        scan(
            roots: roots,
            maxDepth: maxDepth,
            skipNames: skipNames,
            concurrency: DiskUsage.defaultConcurrency,
            progressInterval: 0.14,
            isCancelled: { false },
            onBatch: nil
        )
    }

    /// 并发流式扫描 Git 仓库：
    /// - 复用 `BulkDirectoryAttributes` 一次系统调用同时判定 `.git` 与枚举子目录，配合 4 路工作窃取池并行遍历；
    /// - 提供 `onBatch` 时按 `progressInterval` 节流流式回传新发现的仓库，前端可即时展示并操作。
    public static func scan(
        roots: [URL] = [FileManager.default.homeDirectoryForCurrentUser],
        maxDepth: Int = 6,
        skipNames: Set<String> = defaultSkipNames,
        concurrency: Int = DiskUsage.defaultConcurrency,
        progressInterval: TimeInterval = 0.14,
        isCancelled: @escaping () -> Bool = { false },
        onBatch: (([GitRepositoryItem]) -> Void)?
    ) -> [GitRepositoryItem] {
        guard !roots.isEmpty, !isCancelled() else { return [] }

        struct DirTask {
            let path: String
            let depth: Int
        }

        final class SharedScanState {
            private let lock = NSLock()
            private var visited = Set<String>()
            private var allFound: [GitRepositoryItem] = []
            private var pendingBatch: [GitRepositoryItem] = []
            private var lastEmitTime: CFAbsoluteTime = 0

            func claim(_ path: String) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                return visited.insert(path).inserted
            }

            func record(_ item: GitRepositoryItem, progressInterval: TimeInterval, wantsBatch: Bool) -> [GitRepositoryItem]? {
                lock.lock()
                defer { lock.unlock() }
                allFound.append(item)
                guard wantsBatch else { return nil }
                pendingBatch.append(item)
                let now = CFAbsoluteTimeGetCurrent()
                if progressInterval <= 0 || now - lastEmitTime >= progressInterval {
                    lastEmitTime = now
                    let batch = pendingBatch
                    pendingBatch.removeAll(keepingCapacity: true)
                    return batch
                }
                return nil
            }

            func flushPending() -> [GitRepositoryItem] {
                lock.lock()
                defer { lock.unlock() }
                let batch = pendingBatch
                pendingBatch.removeAll(keepingCapacity: false)
                return batch
            }

            func finalItems() -> [GitRepositoryItem] {
                lock.lock()
                defer { lock.unlock() }
                return allFound
            }
        }

        func makeRepoItem(atPath path: String) -> GitRepositoryItem {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            let branch = readBranch(at: url)
            let attrs = try? FileManager.default.attributesOfItem(atPath: path)
            let mtime = attrs?[.modificationDate] as? Date
            return GitRepositoryItem(url: url, branch: branch, lastModified: mtime)
        }

        let state = SharedScanState()
        let pool = WorkStealingPool<DirTask>(workerLimit: concurrency, shouldStop: isCancelled)
        let initialTasks = roots.map { DirTask(path: $0.standardizedFileURL.path, depth: 1) }

        pool.run(initialItems: initialTasks) { startTask, shareIfNeeded in
            var localStack: [DirTask] = [startTask]
            var shareCooldown = 0
            var isFirst = true

            while let current = localStack.popLast() {
                if isCancelled() { return }
                guard state.claim(current.path) else {
                    isFirst = false
                    continue
                }
                guard let entries = try? BulkDirectoryAttributes.entries(atPath: current.path) else {
                    isFirst = false
                    continue
                }
                let wasFirst = isFirst
                isFirst = false

                if entries.contains(where: { $0.name == ".git" }) {
                    let repo = makeRepoItem(atPath: current.path)
                    if let batch = state.record(repo, progressInterval: progressInterval, wantsBatch: onBatch != nil),
                       !isCancelled() {
                        onBatch?(batch)
                    }
                    continue // 发现仓库后不再深入其子目录
                }

                guard current.depth <= maxDepth else { continue }

                for entry in entries where entry.isDirectory {
                    let name = entry.name
                    if name.hasPrefix(".") || skipNames.contains(name) || name.hasPrefix(".venv") {
                        continue
                    }
                    localStack.append(DirTask(
                        path: PathFormatter.joinPath(current.path, name),
                        depth: current.depth + 1
                    ))
                }

                shareIfNeeded(&localStack, &shareCooldown, wasFirst)
            }
        }

        if isCancelled() { return [] }
        if let onBatch {
            let remaining = state.flushPending()
            if !remaining.isEmpty && !isCancelled() {
                onBatch(remaining)
            }
        }

        return state.finalItems().sorted { a, b in
            if let dateA = a.lastModified, let dateB = b.lastModified, dateA != dateB {
                return dateA > dateB
            }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
}
