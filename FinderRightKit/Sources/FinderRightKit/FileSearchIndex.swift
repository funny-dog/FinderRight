import Foundation
import Darwin

// MARK: - 索引策略与剪枝规则

/// 本地文件名索引的默认范围、包目录识别与噪音目录剪枝规则。
public enum FileSearchIndexPolicy {

    /// 默认索引目录（按顺序过滤出实际存在的非符号链接目录并去重）
    public static func defaultRoots(home: String) -> [String] {
        resolveExistingRootDirectories([home, "/Applications", "/System/Applications"]).map(\.path)
    }

    @inline(__always)
    public static func joinPath(_ parent: String, _ name: String) -> String {
        PathFormatter.joinPath(parent, name)
    }

    @inline(__always)
    public static func pathPrefix(for root: String) -> String {
        PathFormatter.pathPrefix(for: root)
    }

    /// 统一路径前缀匹配与相对路径截取语义：
    /// 字节一致时走 UTF-8 快路径；遇 NFC/NFD 等价等 Unicode 规范等价路径时按 Character 精确定位，
    /// 避免字节长度差导致错误截断、误过滤或索引越界。
    @inline(__always)
    public static func relativeSubstring(of path: String, underPrefix prefix: String) -> Substring? {
        let pathUTF8 = path.utf8
        let prefixUTF8 = prefix.utf8
        if pathUTF8.count >= prefixUTF8.count, pathUTF8.starts(with: prefixUTF8) {
            let idx = pathUTF8.index(pathUTF8.startIndex, offsetBy: prefixUTF8.count)
            return path[idx...]
        }
        var pIdx = path.startIndex
        var preIdx = prefix.startIndex
        while preIdx < prefix.endIndex {
            guard pIdx < path.endIndex, path[pIdx] == prefix[preIdx] else { return nil }
            pIdx = path.index(after: pIdx)
            preIdx = prefix.index(after: preIdx)
        }
        return path[pIdx...]
    }

    static func resolveExistingRootDirectories(_ candidates: [String]) -> [(path: String, device: dev_t)] {
        var seen = Set<String>()
        var result: [(path: String, device: dev_t)] = []
        for raw in candidates {
            let path = normalizePath(raw)
            guard !path.isEmpty, seen.insert(path).inserted else { continue }
            var st = stat()
            guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { continue }
            result.append((path, st.st_dev))
        }
        return result
    }

    public static let maxNodeCount = 1_500_000
    public static let maxDepth = 48

    /// 视为单一文件包、不深入内部扫描的后缀（小写）
    public static let packageExtensions: Set<String> = [
        "app", "framework", "xcframework", "kext", "bundle", "plugin", "appex",
        "photoslibrary", "musiclibrary", "tvlibrary",
        "xcodeproj", "xcworkspace", "playground",
        "rtfd", "key", "pages", "numbers",
    ]

    /// 跳过深入的构建产物、依赖与碎文件缓存目录名
    public static let excludedDirectoryNames: Set<String> = [
        ".git", "node_modules", ".build", "DerivedData", "Pods", "Carthage",
        "__pycache__", ".pytest_cache", ".mypy_cache", ".venv", "venv", ".tox",
        ".gradle", ".cargo", ".rustup", ".npm", ".pnpm-store", ".yarn",
        ".cache", "Caches", ".Trash", "Trash",
        "site-packages", ".conda", ".nvm", ".pyenv", ".rbenv", ".m2", ".ivy2",
        ".android", ".tmp", ".system_generated",
        "Code Cache", "CachedData", "GPUCache", "IndexedDB", "Service Worker",
        "blob_storage", "DawnCache", "DawnGraphiteCache", "DawnWebGPUCache",
        "CacheStorage", "Crashpad", "ShaderCache",
    ]

    /// `~/Library` 下允许深入的子目录白名单（iCloud Drive 与云盘目录）
    public static let libraryAllowedChildren: Set<String> = [
        "Mobile Documents", "CloudStorage",
    ]

    /// 根据扩展名判断是否属于 macOS 文件包
    public static func isPackageName(_ name: String) -> Bool {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        let extStart = name.index(after: dot)
        guard extStart < name.endIndex else { return false }
        return packageExtensions.contains(name[extStart...].lowercased())
    }

    /// 预规范化的目录剪枝与 FSEvents 路径过滤器，避免在高频回调或冷扫描循环中重复规范化与拼接字符串。
    public struct PathMatcher {
        public let roots: [String]
        let rootPrefixes: [String]
        public let home: String
        let goPath: String
        let libraryPath: String
        public let includeHiddenDirectories: Bool

        public init(roots: [String], home: String, includeHiddenDirectories: Bool = false) {
            let normalizedRoots = roots.map(FileSearchIndexPolicy.normalizePath)
            let normalizedHome = FileSearchIndexPolicy.normalizePath(home)
            self.roots = normalizedRoots
            self.rootPrefixes = normalizedRoots.map(FileSearchIndexPolicy.pathPrefix(for:))
            self.home = normalizedHome
            self.goPath = "\(normalizedHome)/go"
            self.libraryPath = "\(normalizedHome)/Library"
            self.includeHiddenDirectories = includeHiddenDirectories
        }

        @inline(__always)
        public func shouldDescend(intoDirectoryNamed name: String, parentPath: String, depth: Int) -> Bool {
            FileSearchIndexPolicy.shouldDescend(
                intoDirectoryNamed: name,
                parentPath: parentPath,
                depth: depth,
                goPath: goPath,
                libraryPath: libraryPath,
                includeHiddenDirectories: includeHiddenDirectories
            )
        }

        /// 匹配规范化路径所属的根目录与相对子路径（等于根目录本身时 `relative` 为空串）。
        func matchRoot(forNormalizedPath normalized: String) -> (index: Int, root: String, relative: Substring)? {
            for idx in roots.indices {
                let root = roots[idx]
                if normalized == root {
                    return (idx, root, normalized[normalized.endIndex...])
                }
                if let rel = FileSearchIndexPolicy.relativeSubstring(of: normalized, underPrefix: rootPrefixes[idx]) {
                    return (idx, root, rel)
                }
            }
            return nil
        }

        public func shouldProcessEventPath(_ path: String) -> Bool {
            shouldProcessNormalizedEventPath(FileSearchIndexPolicy.normalizePath(path)) != nil
        }

        /// 校验规范化路径是否在允许索引的范围内，并返回匹配到的根与相对路径，供调用方复用结果避免重复匹配。
        func shouldProcessNormalizedEventPath(_ normalized: String) -> (index: Int, root: String, relative: Substring)? {
            guard let matched = matchRoot(forNormalizedPath: normalized) else { return nil }
            if matched.relative.isEmpty { return matched }

            var currentParent = matched.root
            var componentCount = 0
            for sub in matched.relative.split(separator: "/") {
                componentCount += 1
                guard componentCount <= FileSearchIndexPolicy.maxDepth else { return nil }
                let component = String(sub)
                if !shouldDescend(intoDirectoryNamed: component, parentPath: currentParent, depth: 0) {
                    return nil
                }
                currentParent = FileSearchIndexPolicy.joinPath(currentParent, component)
            }
            return matched
        }
    }

    @inline(__always)
    private static func shouldDescend(
        intoDirectoryNamed name: String,
        parentPath: String,
        depth: Int,
        goPath: String,
        libraryPath: String,
        includeHiddenDirectories: Bool
    ) -> Bool {
        guard depth < maxDepth else { return false }
        if excludedDirectoryNames.contains(name) { return false }
        if isPackageName(name) { return false }
        if parentPath == goPath && name == "pkg" {
            return false
        }
        if parentPath == libraryPath && !libraryAllowedChildren.contains(name) {
            return false
        }
        if !includeHiddenDirectories && name.hasPrefix(".") {
            return false
        }
        return true
    }

    /// 给定目录路径和当前深度，判断是否允许进入扫描其直接子项
    public static func shouldDescend(
        intoDirectoryNamed name: String,
        parentPath: String,
        depth: Int,
        home: String,
        includeHiddenDirectories: Bool = false
    ) -> Bool {
        let normalizedHome = normalizePath(home)
        return shouldDescend(
            intoDirectoryNamed: name,
            parentPath: parentPath,
            depth: depth,
            goPath: "\(normalizedHome)/go",
            libraryPath: "\(normalizedHome)/Library",
            includeHiddenDirectories: includeHiddenDirectories
        )
    }

    /// 判断 FSEvents 报出的目录路径是否应被索引覆盖（排除剪枝目录及 `~/Library` 非白名单路径）
    public static func shouldProcessEventPath(
        _ path: String,
        roots: [String],
        home: String,
        includeHiddenDirectories: Bool = false
    ) -> Bool {
        PathMatcher(roots: roots, home: home, includeHiddenDirectories: includeHiddenDirectories)
            .shouldProcessEventPath(path)
    }

    public static func normalizePath(_ path: String) -> String {
        PathFormatter.trimmingTrailingSlashes(path)
    }
}

// MARK: - 高速批量目录读取

/// 使用 `getattrlistbulk` 一次系统调用读回目录直接子项的名称、设备号、类型、修改时间与隐藏标记。
public enum BulkDirectoryScanner {

    public struct Entry: Equatable {
        public let name: String
        public let device: dev_t
        public let isDirectory: Bool
        public let isSymlink: Bool
        public let isHidden: Bool
        public let isPackage: Bool
        public let modTime: UInt32
    }

    public static let defaultBufferSize = 256 * 1024

    public static func entries(atPath path: String) -> [Entry]? {
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: defaultBufferSize, alignment: 8)
        defer { buffer.deallocate() }
        return entries(atPath: path, buffer: buffer, bufferSize: defaultBufferSize)
    }

    public static func entries(
        atPath path: String,
        buffer: UnsafeMutableRawPointer,
        bufferSize: Int
    ) -> [Entry]? {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var attrList = attrlist()
        attrList.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        // 严格按 <sys/attr.h> 位掩码升序设置，解析顺序亦保持一致：
        // RETURNED_ATTRS -> NAME (0x1) -> DEVID (0x2) -> OBJTYPE (0x8) -> MODTIME (0x400) -> FLAGS (0x40000)
        attrList.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
            | attrgroup_t(ATTR_CMN_NAME)
            | attrgroup_t(ATTR_CMN_DEVID)
            | attrgroup_t(ATTR_CMN_OBJTYPE)
            | attrgroup_t(ATTR_CMN_MODTIME)
            | attrgroup_t(ATTR_CMN_FLAGS)

        var result: [Entry] = []
        while true {
            let count = withUnsafeMutablePointer(to: &attrList) { listPtr in
                getattrlistbulk(fd, listPtr, buffer, bufferSize, 0)
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                return result.isEmpty ? nil : result
            }
            var cursor = buffer
            for _ in 0..<count {
                let entryLength = Int(cursor.loadUnaligned(as: UInt32.self))
                guard entryLength > 0 else { break }
                var field = cursor.advanced(by: MemoryLayout<UInt32>.size)
                let returned = field.loadUnaligned(as: attribute_set_t.self)
                field = field.advanced(by: MemoryLayout<attribute_set_t>.size)

                var name = ""
                if returned.commonattr & attrgroup_t(ATTR_CMN_NAME) != 0 {
                    let reference = field.loadUnaligned(as: attrreference_t.self)
                    let namePtr = field.advanced(by: Int(reference.attr_dataoffset))
                        .assumingMemoryBound(to: CChar.self)
                    name = String(cString: namePtr)
                    field = field.advanced(by: MemoryLayout<attrreference_t>.size)
                }

                var device: dev_t = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_DEVID) != 0 {
                    device = field.loadUnaligned(as: dev_t.self)
                    field = field.advanced(by: MemoryLayout<dev_t>.size)
                }

                var objectType: UInt32 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 {
                    objectType = field.loadUnaligned(as: UInt32.self)
                    field = field.advanced(by: MemoryLayout<fsobj_type_t>.size)
                }

                var modTime: UInt32 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_MODTIME) != 0 {
                    let ts = field.loadUnaligned(as: timespec.self)
                    if ts.tv_sec > 0 {
                        modTime = UInt32(min(UInt64(ts.tv_sec), UInt64(UInt32.max)))
                    }
                    field = field.advanced(by: MemoryLayout<timespec>.size)
                }

                var flags: UInt32 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_FLAGS) != 0 {
                    flags = field.loadUnaligned(as: UInt32.self)
                    field = field.advanced(by: MemoryLayout<UInt32>.size)
                }

                if !name.isEmpty, name != ".", name != ".." {
                    let isDir = objectType == UInt32(VDIR.rawValue)
                    let isSymlink = objectType == UInt32(VLNK.rawValue)
                    let isHidden = name.hasPrefix(".") || (flags & UInt32(UF_HIDDEN)) != 0
                    let isPackage = isDir && FileSearchIndexPolicy.isPackageName(name)
                    result.append(Entry(
                        name: name,
                        device: device,
                        isDirectory: isDir,
                        isSymlink: isSymlink,
                        isHidden: isHidden,
                        isPackage: isPackage,
                        modTime: modTime
                    ))
                }
                cursor = cursor.advanced(by: entryLength)
            }
        }
        return result
    }
}

// MARK: - 查询结果与解析

public struct FileSearchMatch: Equatable {
    public let path: String
    public let name: String
    public let parentPath: String
    public let isDirectory: Bool
    public let isPackage: Bool
    public let isHidden: Bool
    public let mtime: UInt32
    public let score: Int
}

public struct ParsedFileQuery: Equatable {
    public let nameTokens: [String]
    public let pathTokens: [String]
    public let requiredExtensions: [String]
    public let onlyDirectories: Bool
    public let onlyFiles: Bool

    public var isEmpty: Bool {
        nameTokens.isEmpty && pathTokens.isEmpty && requiredExtensions.isEmpty && !onlyDirectories && !onlyFiles
    }

    public static func parse(_ raw: String) -> ParsedFileQuery {
        let parts = raw.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var nameTokens: [String] = []
        var pathTokens: [String] = []
        var requiredExtensions: [String] = []
        var onlyDirectories = false
        var onlyFiles = false

        for part in parts {
            let lower = part.lowercased()
            if lower == "dir:" || lower == "folder:" {
                onlyDirectories = true
            } else if lower == "file:" {
                onlyFiles = true
            } else if lower.hasPrefix("ext:"), lower.count > 4 {
                var ext = String(lower.dropFirst(4))
                while ext.hasPrefix(".") { ext.removeFirst() }
                if !ext.isEmpty { requiredExtensions.append(ext) }
            } else if lower.contains("/") {
                let cleaned = lower.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if !cleaned.isEmpty {
                    pathTokens.append(cleaned)
                } else {
                    nameTokens.append(lower)
                }
            } else {
                nameTokens.append(lower)
            }
        }

        return ParsedFileQuery(
            nameTokens: nameTokens,
            pathTokens: pathTokens,
            requiredExtensions: requiredExtensions,
            onlyDirectories: onlyDirectories,
            onlyFiles: onlyFiles
        )
    }
}

// MARK: - 增量更新快照

/// 在锁外完成磁盘读取，随后原子提交到内存索引。
public enum DirectoryUpdateSnapshot {
    case removed(path: String)
    case present(
        path: String,
        entries: [BulkDirectoryScanner.Entry],
        newSubtrees: [String: [BulkDirectoryScanner.Entry]],
        recursive: Bool
    )
    /// 子树改动超出单次增量扫描预算，需降级为全量重建。
    case needsFullRebuild
}

// MARK: - 紧凑内存文件索引（引用类型，消除值拷贝开销）

/// 面向百万级本地文件的紧凑内存索引：单份 UTF-8 名称池 + 24 字节无填充节点 + 4 核可取消并行检索 + `FRIDX003` 二进制快照。
public final class FileSearchIndex {

    public enum NodeFlag {
        public static let isDirectory: UInt8 = 1 << 0
        public static let isHidden: UInt8    = 1 << 1
        public static let isPackage: UInt8   = 1 << 2
        public static let isDeleted: UInt8   = 1 << 3
        public static let isRoot: UInt8      = 1 << 4
    }

    public enum ASCIIFlag {
        public static let pureASCII: UInt8 = 1 << 0
    }

    /// 严格 24 字节紧凑布局：parent/firstChild/nextSibling/nameOffset/mtime (5×4) + nameLength (2) + flags (1) + asciiFlags (1)。
    public struct Node {
        public var parent: Int32
        public var firstChild: Int32
        public var nextSibling: Int32
        public var nameOffset: UInt32
        public var mtime: UInt32
        public var nameLength: UInt16
        public var flags: UInt8
        public var asciiFlags: UInt8
    }

    public private(set) var roots: [String]
    public private(set) var rootDevices: [dev_t]
    public private(set) var home: String
    public private(set) var includeHiddenDirectories: Bool
    public let maxNodeCount: Int
    public private(set) var nodes: [Node]
    public private(set) var rootNodeIndices: [Int32]
    public private(set) var nameBytes: [UInt8]
    public private(set) var activeCount: Int
    public private(set) var deletedCount: Int

    public var estimatedMemoryBytes: Int64 {
        Int64(nodes.count * MemoryLayout<Node>.stride + nameBytes.count)
    }

    public init(
        roots: [String] = [],
        rootDevices: [dev_t] = [],
        home: String = "",
        includeHiddenDirectories: Bool = false,
        maxNodeCount: Int = FileSearchIndexPolicy.maxNodeCount
    ) {
        self.roots = roots.map(FileSearchIndexPolicy.normalizePath)
        self.rootDevices = rootDevices
        self.home = FileSearchIndexPolicy.normalizePath(home)
        self.includeHiddenDirectories = includeHiddenDirectories
        self.maxNodeCount = max(0, maxNodeCount)
        self.nodes = []
        self.rootNodeIndices = []
        self.nameBytes = []
        self.activeCount = 0
        self.deletedCount = 0
    }

    // MARK: - 节点追加与容量收缩

    @discardableResult
    func appendNode(parent: Int32, name: String, flags: UInt8, mtime: UInt32) -> Int32 {
        let idx = Int32(nodes.count)
        let nameOffset = UInt32(nameBytes.count)

        let utf8 = name.utf8
        let clampedNameLen = min(utf8.count, Int(UInt16.max))
        var pureASCII = true
        if clampedNameLen == utf8.count {
            nameBytes.append(contentsOf: utf8)
            for b in utf8 where b >= 0x80 {
                pureASCII = false
                break
            }
        } else {
            let slice = utf8.prefix(clampedNameLen)
            nameBytes.append(contentsOf: slice)
            for b in slice where b >= 0x80 {
                pureASCII = false
                break
            }
        }
        let asciiFlags: UInt8 = pureASCII ? ASCIIFlag.pureASCII : 0

        return appendNodeHeader(
            idx: idx,
            parent: parent,
            nameOffset: nameOffset,
            nameLength: UInt16(clampedNameLen),
            flags: flags,
            asciiFlags: asciiFlags,
            mtime: mtime
        )
    }

    @discardableResult
    private func appendNodeRaw(
        parent: Int32,
        sourceBytes: UnsafeBufferPointer<UInt8>,
        start: Int,
        length: Int,
        flags: UInt8,
        asciiFlags: UInt8,
        mtime: UInt32
    ) -> Int32 {
        let idx = Int32(nodes.count)
        let nameOffset = UInt32(nameBytes.count)
        let clampedLen = min(length, Int(UInt16.max))
        if clampedLen > 0, let base = sourceBytes.baseAddress, start >= 0, start + clampedLen <= sourceBytes.count {
            nameBytes.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: start), count: clampedLen))
        }
        return appendNodeHeader(
            idx: idx,
            parent: parent,
            nameOffset: nameOffset,
            nameLength: UInt16(clampedLen),
            flags: flags,
            asciiFlags: asciiFlags,
            mtime: mtime
        )
    }

    @inline(__always)
    private func appendNodeHeader(
        idx: Int32,
        parent: Int32,
        nameOffset: UInt32,
        nameLength: UInt16,
        flags: UInt8,
        asciiFlags: UInt8,
        mtime: UInt32
    ) -> Int32 {
        var nextSibling: Int32 = -1
        if parent >= 0 {
            let p = Int(parent)
            nextSibling = nodes[p].firstChild
            nodes[p].firstChild = idx
        }

        nodes.append(Node(
            parent: parent,
            firstChild: -1,
            nextSibling: nextSibling,
            nameOffset: nameOffset,
            mtime: mtime,
            nameLength: nameLength,
            flags: flags,
            asciiFlags: asciiFlags
        ))

        if (flags & NodeFlag.isRoot) == 0 {
            activeCount += 1
        } else {
            rootNodeIndices.append(idx)
        }
        return idx
    }

    private func shrinkToFit() {
        if nodes.capacity > nodes.count + 4096 {
            var exactNodes: [Node] = []
            exactNodes.reserveCapacity(nodes.count)
            exactNodes.append(contentsOf: nodes)
            nodes = exactNodes
        }

        if nameBytes.capacity > nameBytes.count + 65_536 {
            var exactBytes: [UInt8] = []
            exactBytes.reserveCapacity(nameBytes.count)
            exactBytes.append(contentsOf: nameBytes)
            nameBytes = exactBytes
        }
    }

    public func nodeName(at index: Int) -> String {
        let node = nodes[index]
        let start = Int(node.nameOffset)
        let end = start + Int(node.nameLength)
        guard start >= 0, end <= nameBytes.count else { return "" }
        return String(decoding: nameBytes[start..<end], as: UTF8.self)
    }

    public func fullPath(forNodeAt index: Int) -> String {
        var segments: [String] = []
        var cursor = index
        var guardSteps = 0
        while cursor >= 0 && cursor < nodes.count && guardSteps < 128 {
            let node = nodes[cursor]
            segments.append(nodeName(at: cursor))
            if (node.flags & NodeFlag.isRoot) != 0 || node.parent < 0 {
                break
            }
            cursor = Int(node.parent)
            guardSteps += 1
        }
        guard let rootSegment = segments.popLast() else { return "" }
        if segments.isEmpty { return rootSegment }
        var path = rootSegment
        for seg in segments.reversed() {
            if path != "/" { path += "/" }
            path += seg
        }
        return path
    }

    public func parentPath(forNodeAt index: Int) -> String {
        let parent = Int(nodes[index].parent)
        guard parent >= 0 else { return fullPath(forNodeAt: index) }
        return fullPath(forNodeAt: parent)
    }

    // MARK: - 并发冷建索引

    /// 使用 `getattrlistbulk` 4 路并发冷扫描指定根目录（同挂载点 `st_dev` 不跨越）并装配紧凑索引。
    public static func build(
        roots: [String],
        home: String,
        includeHiddenDirectories: Bool = false,
        concurrency: Int = 4,
        maxNodes: Int = FileSearchIndexPolicy.maxNodeCount,
        isCancelled: @escaping () -> Bool = { false },
        onProgress: ((Int) -> Void)? = nil
    ) -> FileSearchIndex? {
        let normalizedHome = FileSearchIndexPolicy.normalizePath(home)
        let resolvedRoots = FileSearchIndexPolicy.resolveExistingRootDirectories(roots)
        let uniqueRoots = resolvedRoots.map(\.path)
        let uniqueDevices = resolvedRoots.map(\.device)

        let clampedMaxNodes = max(0, maxNodes)
        let index = FileSearchIndex(
            roots: uniqueRoots,
            rootDevices: uniqueDevices,
            home: normalizedHome,
            includeHiddenDirectories: includeHiddenDirectories,
            maxNodeCount: clampedMaxNodes
        )
        guard !uniqueRoots.isEmpty, clampedMaxNodes > 0 else { return index }

        struct PendingDir {
            let rootIdx: Int
            let path: String
            let depth: Int
            let isHiddenBranch: Bool
        }

        struct ScannedBatch {
            let dirPath: String
            let isHiddenBranch: Bool
            let entries: [BulkDirectoryScanner.Entry]
        }

        let lock = NSLock()
        var visibleQueue: [PendingDir] = []
        var hiddenQueue: [PendingDir] = []
        for (i, rootPath) in uniqueRoots.enumerated() {
            visibleQueue.append(PendingDir(rootIdx: i, path: rootPath, depth: 0, isHiddenBranch: false))
        }
        var activeWorkers = 0
        var activeVisibleWorkers = 0
        var totalEstimated = 0
        var lastReported = 0
        var batchesByRoot: [[ScannedBatch]] = Array(repeating: [], count: uniqueRoots.count)
        let matcher = FileSearchIndexPolicy.PathMatcher(
            roots: uniqueRoots,
            home: normalizedHome,
            includeHiddenDirectories: includeHiddenDirectories
        )
        let workerSemaphore = DispatchSemaphore(value: 0)
        let workerCount = max(1, min(concurrency, 8))
        let group = DispatchGroup()

        for _ in 0..<workerCount {
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                defer { group.leave() }
                let scanBuffer = UnsafeMutableRawPointer.allocate(byteCount: BulkDirectoryScanner.defaultBufferSize, alignment: 8)
                defer { scanBuffer.deallocate() }
                var localBatches: [[ScannedBatch]] = Array(repeating: [], count: uniqueRoots.count)
                while true {
                    if isCancelled() { break }
                    lock.lock()
                    while !isCancelled() {
                        if !visibleQueue.isEmpty { break }
                        if activeVisibleWorkers == 0 && !hiddenQueue.isEmpty { break }
                        if visibleQueue.isEmpty && hiddenQueue.isEmpty && activeWorkers == 0 { break }
                        lock.unlock()
                        workerSemaphore.wait()
                        lock.lock()
                    }
                    if isCancelled() || (visibleQueue.isEmpty && hiddenQueue.isEmpty && activeWorkers == 0) {
                        lock.unlock()
                        for _ in 0..<workerCount { workerSemaphore.signal() }
                        break
                    }
                    let task: PendingDir
                    if !visibleQueue.isEmpty {
                        task = visibleQueue.removeLast()
                        activeWorkers += 1
                        activeVisibleWorkers += 1
                    } else {
                        task = hiddenQueue.removeLast()
                        activeWorkers += 1
                    }
                    let overBudget = totalEstimated >= maxNodes
                    lock.unlock()

                    func releaseWorker(isHiddenBranch: Bool) {
                        lock.lock()
                        activeWorkers -= 1
                        if !isHiddenBranch { activeVisibleWorkers -= 1 }
                        let wakeAll = visibleQueue.isEmpty && activeVisibleWorkers == 0
                        lock.unlock()
                        if wakeAll {
                            for _ in 0..<workerCount { workerSemaphore.signal() }
                        } else {
                            workerSemaphore.signal()
                        }
                    }

                    if overBudget {
                        releaseWorker(isHiddenBranch: task.isHiddenBranch)
                        continue
                    }

                    if let entries = BulkDirectoryScanner.entries(
                        atPath: task.path,
                        buffer: scanBuffer,
                        bufferSize: BulkDirectoryScanner.defaultBufferSize
                    ) {
                        localBatches[task.rootIdx].append(
                            ScannedBatch(dirPath: task.path, isHiddenBranch: task.isHiddenBranch, entries: entries)
                        )
                        var visibleChildren: [PendingDir] = []
                        var hiddenChildren: [PendingDir] = []
                        let nextDepth = task.depth + 1
                        let rootDev = uniqueDevices[task.rootIdx]
                        for entry in entries where entry.isDirectory && !entry.isSymlink {
                            // 同挂载点保护：避免跨进 OrbStack/FUSE/外置卷等独立文件系统
                            guard entry.device == 0 || entry.device == rootDev else { continue }
                            if matcher.shouldDescend(
                                intoDirectoryNamed: entry.name,
                                parentPath: task.path,
                                depth: nextDepth
                            ) {
                                let childPath = FileSearchIndexPolicy.joinPath(task.path, entry.name)
                                let childHidden = task.isHiddenBranch || entry.name.hasPrefix(".")
                                let pending = PendingDir(
                                    rootIdx: task.rootIdx,
                                    path: childPath,
                                    depth: nextDepth,
                                    isHiddenBranch: childHidden
                                )
                                if childHidden {
                                    hiddenChildren.append(pending)
                                } else {
                                    visibleChildren.append(pending)
                                }
                            }
                        }
                        lock.lock()
                        totalEstimated += entries.count
                        if totalEstimated >= maxNodes {
                            visibleQueue.removeAll()
                            hiddenQueue.removeAll()
                        } else {
                            if !visibleChildren.isEmpty { visibleQueue.append(contentsOf: visibleChildren) }
                            if !hiddenChildren.isEmpty { hiddenQueue.append(contentsOf: hiddenChildren) }
                        }
                        let shouldReport = totalEstimated - lastReported >= 5_000
                        let snapshotCount = totalEstimated
                        if shouldReport { lastReported = snapshotCount }
                        activeWorkers -= 1
                        if !task.isHiddenBranch { activeVisibleWorkers -= 1 }
                        let wakeAll = visibleQueue.isEmpty && activeVisibleWorkers == 0
                        let wakeSignals = wakeAll ? workerCount : max(1, min(workerCount, visibleChildren.count + hiddenChildren.count))
                        lock.unlock()
                        for _ in 0..<wakeSignals { workerSemaphore.signal() }
                        if shouldReport {
                            onProgress?(snapshotCount)
                        }
                    } else {
                        releaseWorker(isHiddenBranch: task.isHiddenBranch)
                    }
                }

                lock.lock()
                for i in 0..<uniqueRoots.count where !localBatches[i].isEmpty {
                    batchesByRoot[i].append(contentsOf: localBatches[i])
                }
                lock.unlock()
            }
        }

        group.wait()
        if isCancelled() { return nil }

        // 预先估算节点与名称字节容量，避免装配过程中多次指数扩容与末尾整块拷贝
        var estimatedNodes = uniqueRoots.count
        var estimatedNameBytes = uniqueRoots.reduce(0) { $0 + $1.utf8.count }
        for rootBatches in batchesByRoot {
            for batch in rootBatches {
                estimatedNodes += batch.entries.count
                for entry in batch.entries {
                    estimatedNameBytes += min(entry.name.utf8.count, Int(UInt16.max))
                }
            }
        }
        let targetNodeCap = min(estimatedNodes, clampedMaxNodes)
        index.nodes.reserveCapacity(targetNodeCap)
        if estimatedNodes <= clampedMaxNodes {
            index.nameBytes.reserveCapacity(estimatedNameBytes)
        } else {
            index.nameBytes.reserveCapacity(min(estimatedNameBytes, targetNodeCap * 28))
        }

        // 按树装配并在每棵树完成后立即释放临时批数组；优先装入可见目录，确保撞上限时只截断隐藏分支
        for (rootIdx, rootPath) in uniqueRoots.enumerated() {
            if isCancelled() { return nil }
            if index.nodes.count >= clampedMaxNodes { break }
            let rootNodeIdx = index.appendNode(
                parent: -1,
                name: rootPath,
                flags: NodeFlag.isDirectory | NodeFlag.isRoot,
                mtime: 0
            )
            var dirNodeMap: [String: Int32] = [rootPath: rootNodeIdx]
            dirNodeMap.reserveCapacity(batchesByRoot[rootIdx].count + 1)

            batchesByRoot[rootIdx].sort { a, b in
                if a.isHiddenBranch != b.isHiddenBranch { return !a.isHiddenBranch }
                return a.dirPath.count < b.dirPath.count
            }

            let rootDev = uniqueDevices[rootIdx]
            for batch in batchesByRoot[rootIdx] {
                if index.nodes.count >= clampedMaxNodes { break }
                if isCancelled() { return nil }
                guard let parentIdx = dirNodeMap[batch.dirPath] else { continue }
                for entry in batch.entries {
                    if index.nodes.count >= clampedMaxNodes { break }
                    let childIdx = index.appendNode(
                        parent: parentIdx,
                        name: entry.name,
                        flags: Self.nodeFlags(for: entry),
                        mtime: entry.modTime
                    )
                    if entry.isDirectory && !entry.isSymlink && !entry.isPackage,
                       (entry.device == 0 || entry.device == rootDev) {
                        dirNodeMap[FileSearchIndexPolicy.joinPath(batch.dirPath, entry.name)] = childIdx
                    }
                }
            }
            batchesByRoot[rootIdx].removeAll(keepingCapacity: false)
        }

        index.shrinkToFit()
        onProgress?(index.activeCount)
        return index
    }

    // MARK: - 原地增量更新与压缩

    /// 查找指定完整路径对应的未删除节点下标
    public func nodeIndex(forPath path: String) -> Int32? {
        let normalized = FileSearchIndexPolicy.normalizePath(path)
        for rootIdx in rootNodeIndices {
            let r = Int(rootIdx)
            guard (nodes[r].flags & NodeFlag.isDeleted) == 0 else { continue }
            let rootPath = nodeName(at: r)
            if normalized == rootPath { return rootIdx }
            let prefix = FileSearchIndexPolicy.pathPrefix(for: rootPath)
            guard let rel = FileSearchIndexPolicy.relativeSubstring(of: normalized, underPrefix: prefix) else { continue }
            let parts = rel.split(separator: "/").map(String.init)
            var current = rootIdx
            var matched = true
            for part in parts {
                var child = nodes[Int(current)].firstChild
                var found: Int32?
                while child >= 0 {
                    let c = Int(child)
                    if (nodes[c].flags & NodeFlag.isDeleted) == 0 && nodeName(at: c) == part {
                        found = child
                        break
                    }
                    child = nodes[c].nextSibling
                }
                guard let next = found else {
                    matched = false
                    break
                }
                current = next
            }
            if matched { return current }
        }
        return nil
    }

    /// 返回某目录路径当前已索引的非包直接子目录名集合
    public func existingChildDirectoryNames(atPath path: String) -> Set<String> {
        guard let dirIdx = nodeIndex(forPath: path) else { return [] }
        return existingChildDirectoryNames(atNodeIndex: dirIdx)
    }

    /// 已知目录节点下标时直接收集非包直接子目录名，避免重复沿树查找。
    public func existingChildDirectoryNames(atNodeIndex dirIdx: Int32) -> Set<String> {
        var result = Set<String>()
        var child = nodes[Int(dirIdx)].firstChild
        while child >= 0 {
            let c = Int(child)
            let node = nodes[c]
            if (node.flags & NodeFlag.isDeleted) == 0,
               (node.flags & NodeFlag.isDirectory) != 0,
               (node.flags & NodeFlag.isPackage) == 0 {
                result.insert(nodeName(at: c))
            }
            child = node.nextSibling
        }
        return result
    }

    /// 查找指定路径或其最近已索引的祖先目录路径及节点下标（避免调用方二次沿树查找）。
    public func nearestIndexedNode(forPath path: String) -> (path: String, index: Int32)? {
        var cursor = FileSearchIndexPolicy.normalizePath(path)
        while !cursor.isEmpty {
            if let idx = nodeIndex(forPath: cursor) {
                return (cursor, idx)
            }
            let parent = (cursor as NSString).deletingLastPathComponent
            if parent == cursor { break }
            cursor = FileSearchIndexPolicy.normalizePath(parent)
        }
        return nil
    }

    /// 查找指定路径或其最近已索引的祖先目录路径（用于中间目录漏事件时向上补扫）。
    public func nearestIndexedPath(forPath path: String) -> String? {
        nearestIndexedNode(forPath: path)?.path
    }

    /// 在锁外执行单目录与子树的磁盘读取，生成待应用快照。
    /// - Parameter recursive: 为 `true` 时（例如 `MustScanSubDirs`）同时重扫已有子目录；超过目录预算时返回 `.needsFullRebuild`。
    public static func scanDirectoryUpdate(
        atPath path: String,
        roots: [String],
        rootDevices: [dev_t],
        home: String,
        includeHiddenDirectories: Bool,
        existingChildDirNames: Set<String>,
        recursive: Bool = false,
        maxVisitedDirs: Int = 20_000
    ) -> DirectoryUpdateSnapshot? {
        let normalized = FileSearchIndexPolicy.normalizePath(path)
        let matcher = FileSearchIndexPolicy.PathMatcher(
            roots: roots,
            home: home,
            includeHiddenDirectories: includeHiddenDirectories
        )
        guard let matched = matcher.shouldProcessNormalizedEventPath(normalized) else {
            return nil
        }

        var st = stat()
        guard lstat(normalized, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            return .removed(path: normalized)
        }

        let expectedDevice: dev_t? = matched.index < rootDevices.count ? rootDevices[matched.index] : nil
        if let expectedDevice, expectedDevice != 0, st.st_dev != expectedDevice {
            return nil
        }

        let scanBuffer = UnsafeMutableRawPointer.allocate(byteCount: BulkDirectoryScanner.defaultBufferSize, alignment: 8)
        defer { scanBuffer.deallocate() }

        guard let entries = BulkDirectoryScanner.entries(
            atPath: normalized,
            buffer: scanBuffer,
            bufferSize: BulkDirectoryScanner.defaultBufferSize
        ) else {
            return nil
        }

        func appendChildDirectories(
            from dirEntries: [BulkDirectoryScanner.Entry],
            parentPath: String,
            childDepth: Int,
            skipExisting: Bool,
            to stack: inout [(String, Int)]
        ) {
            for entry in dirEntries where entry.isDirectory && !entry.isSymlink {
                if let expectedDevice, expectedDevice != 0, entry.device != 0, entry.device != expectedDevice {
                    continue
                }
                if skipExisting && existingChildDirNames.contains(entry.name) {
                    continue
                }
                if matcher.shouldDescend(
                    intoDirectoryNamed: entry.name,
                    parentPath: parentPath,
                    depth: childDepth
                ) {
                    stack.append((FileSearchIndexPolicy.joinPath(parentPath, entry.name), childDepth))
                }
            }
        }

        var newSubtrees: [String: [BulkDirectoryScanner.Entry]] = [:]
        var stack: [(String, Int)] = []
        let baseDepth = matched.relative.isEmpty ? 0 : matched.relative.split(separator: "/").count
        appendChildDirectories(
            from: entries,
            parentPath: normalized,
            childDepth: baseDepth + 1,
            skipExisting: !recursive,
            to: &stack
        )

        var visitedDirs = 0
        while let (subPath, depth) = stack.popLast() {
            if visitedDirs >= maxVisitedDirs {
                if recursive {
                    return .needsFullRebuild
                }
                break
            }
            visitedDirs += 1
            guard let subEntries = BulkDirectoryScanner.entries(
                atPath: subPath,
                buffer: scanBuffer,
                bufferSize: BulkDirectoryScanner.defaultBufferSize
            ) else { continue }
            newSubtrees[subPath] = subEntries
            appendChildDirectories(from: subEntries, parentPath: subPath, childDepth: depth + 1, skipExisting: false, to: &stack)
        }

        return .present(path: normalized, entries: entries, newSubtrees: newSubtrees, recursive: recursive)
    }

    /// 便捷同步单目录更新（主要供单测调用）。
    @discardableResult
    public func updateDirectory(atPath path: String, recursive: Bool = false) -> Bool {
        let normalized = FileSearchIndexPolicy.normalizePath(path)
        let existing = existingChildDirectoryNames(atPath: normalized)
        guard let snapshot = Self.scanDirectoryUpdate(
            atPath: normalized,
            roots: roots,
            rootDevices: rootDevices,
            home: home,
            includeHiddenDirectories: includeHiddenDirectories,
            existingChildDirNames: existing,
            recursive: recursive
        ) else {
            return false
        }
        return applyDirectoryUpdate(snapshot)
    }

    /// 原地应用磁盘增量快照并在达到墓碑阈值时触发压缩；目录内容未变化时返回 `false`，且始终遵守 `maxNodeCount` 上限。
    @discardableResult
    public func applyDirectoryUpdate(_ snapshot: DirectoryUpdateSnapshot) -> Bool {
        switch snapshot {
        case .needsFullRebuild:
            return false

        case .removed(let path):
            guard let targetIdx = nodeIndex(forPath: path) else { return false }
            if (nodes[Int(targetIdx)].flags & NodeFlag.isRoot) != 0 {
                var child = nodes[Int(targetIdx)].firstChild
                guard child >= 0 else { return false }
                var removedAny = false
                while child >= 0 {
                    let next = nodes[Int(child)].nextSibling
                    if (nodes[Int(child)].flags & NodeFlag.isDeleted) == 0 {
                        removedAny = true
                    }
                    markSubtreeDeleted(child)
                    child = next
                }
                nodes[Int(targetIdx)].firstChild = -1
                if removedAny { compactIfNeeded() }
                return removedAny
            } else {
                unlinkFromParent(targetIdx)
                markSubtreeDeleted(targetIdx)
                compactIfNeeded()
                return true
            }

        case .present(let path, let entries, let newSubtrees, let recursive):
            let estimatedAdditions = entries.count + newSubtrees.values.reduce(0) { $0 + $1.count }
            if deletedCount > 0 && nodes.count + estimatedAdditions > maxNodeCount {
                compact()
            }
            guard let dirIdx = nodeIndex(forPath: path) else { return false }

            var hitCapacity = false
            var changed = syncDirectory(
                dirIdx: dirIdx,
                path: path,
                entries: entries,
                subtrees: newSubtrees,
                recursive: recursive,
                hitCapacity: &hitCapacity
            )

            // 若本次更新删除了旧项产生新墓碑且期间撞到 maxNodeCount，压缩一次回收空间后再补齐新增节点
            if hitCapacity && deletedCount > 0 {
                compact()
                if let refreshedIdx = nodeIndex(forPath: path) {
                    var secondHit = false
                    if syncDirectory(
                        dirIdx: refreshedIdx,
                        path: path,
                        entries: entries,
                        subtrees: newSubtrees,
                        recursive: recursive,
                        hitCapacity: &secondHit
                    ) {
                        changed = true
                    }
                }
            }

            if changed {
                compactIfNeeded()
            }
            return changed
        }
    }

    private func syncDirectory(
        dirIdx: Int32,
        path: String,
        entries: [BulkDirectoryScanner.Entry],
        subtrees: [String: [BulkDirectoryScanner.Entry]],
        recursive: Bool,
        hitCapacity: inout Bool
    ) -> Bool {
        var existingByName: [String: Int32] = [:]
        var child = nodes[Int(dirIdx)].firstChild
        while child >= 0 {
            let c = Int(child)
            if (nodes[c].flags & NodeFlag.isDeleted) == 0 {
                existingByName[nodeName(at: c)] = child
            }
            child = nodes[c].nextSibling
        }

        var changed = false
        var seenNames = Set<String>()
        for entry in entries {
            seenNames.insert(entry.name)
            let desiredFlags = Self.nodeFlags(for: entry)

            if let existingIdx = existingByName[entry.name] {
                let e = Int(existingIdx)
                let oldIsDir = (nodes[e].flags & NodeFlag.isDirectory) != 0
                let oldIsPkg = (nodes[e].flags & NodeFlag.isPackage) != 0
                if oldIsDir == entry.isDirectory && oldIsPkg == entry.isPackage {
                    let rootFlag = nodes[e].flags & NodeFlag.isRoot
                    let newFlags = desiredFlags | rootFlag
                    if nodes[e].flags != newFlags || nodes[e].mtime != entry.modTime {
                        nodes[e].flags = newFlags
                        nodes[e].mtime = entry.modTime
                        changed = true
                    }
                    if recursive && entry.isDirectory && !entry.isSymlink && !entry.isPackage {
                        let childPath = FileSearchIndexPolicy.joinPath(path, entry.name)
                        if let subEntries = subtrees[childPath] {
                            if syncDirectory(
                                dirIdx: existingIdx,
                                path: childPath,
                                entries: subEntries,
                                subtrees: subtrees,
                                recursive: true,
                                hitCapacity: &hitCapacity
                            ) {
                                changed = true
                            }
                        }
                    }
                    continue
                } else {
                    unlinkFromParent(existingIdx)
                    markSubtreeDeleted(existingIdx)
                    changed = true
                }
            }

            guard nodes.count < maxNodeCount else {
                hitCapacity = true
                continue
            }
            let addedIdx = appendNode(
                parent: dirIdx,
                name: entry.name,
                flags: desiredFlags,
                mtime: entry.modTime
            )
            changed = true
            if entry.isDirectory && !entry.isSymlink && !entry.isPackage {
                attachSubtree(
                    parentIdx: addedIdx,
                    path: FileSearchIndexPolicy.joinPath(path, entry.name),
                    newSubtrees: subtrees,
                    hitCapacity: &hitCapacity
                )
            }
        }

        for (name, oldIdx) in existingByName where !seenNames.contains(name) {
            unlinkFromParent(oldIdx)
            markSubtreeDeleted(oldIdx)
            changed = true
        }

        return changed
    }

    private static func nodeFlags(for entry: BulkDirectoryScanner.Entry) -> UInt8 {
        var flags: UInt8 = 0
        if entry.isDirectory { flags |= NodeFlag.isDirectory }
        if entry.isHidden { flags |= NodeFlag.isHidden }
        if entry.isPackage { flags |= NodeFlag.isPackage }
        return flags
    }

    private func attachSubtree(
        parentIdx: Int32,
        path: String,
        newSubtrees: [String: [BulkDirectoryScanner.Entry]],
        hitCapacity: inout Bool
    ) {
        guard let entries = newSubtrees[path] else { return }
        for entry in entries {
            guard nodes.count < maxNodeCount else {
                hitCapacity = true
                return
            }
            let childIdx = appendNode(parent: parentIdx, name: entry.name, flags: Self.nodeFlags(for: entry), mtime: entry.modTime)
            if entry.isDirectory && !entry.isSymlink && !entry.isPackage {
                attachSubtree(
                    parentIdx: childIdx,
                    path: FileSearchIndexPolicy.joinPath(path, entry.name),
                    newSubtrees: newSubtrees,
                    hitCapacity: &hitCapacity
                )
            }
        }
    }

    private func unlinkFromParent(_ targetIdx: Int32) {
        let parentIdx = nodes[Int(targetIdx)].parent
        guard parentIdx >= 0 else { return }
        let p = Int(parentIdx)
        if nodes[p].firstChild == targetIdx {
            nodes[p].firstChild = nodes[Int(targetIdx)].nextSibling
            nodes[Int(targetIdx)].nextSibling = -1
            return
        }
        var prev = nodes[p].firstChild
        while prev >= 0 {
            let pr = Int(prev)
            if nodes[pr].nextSibling == targetIdx {
                nodes[pr].nextSibling = nodes[Int(targetIdx)].nextSibling
                nodes[Int(targetIdx)].nextSibling = -1
                return
            }
            prev = nodes[pr].nextSibling
        }
    }

    private func markSubtreeDeleted(_ root: Int32) {
        var stack: [Int32] = [root]
        while let current = stack.popLast() {
            let idx = Int(current)
            guard idx >= 0, idx < nodes.count else { continue }
            if (nodes[idx].flags & NodeFlag.isDeleted) == 0 {
                nodes[idx].flags |= NodeFlag.isDeleted
                if (nodes[idx].flags & NodeFlag.isRoot) == 0 {
                    activeCount = max(0, activeCount - 1)
                }
                deletedCount += 1
            }
            var child = nodes[idx].firstChild
            while child >= 0 {
                let next = nodes[Int(child)].nextSibling
                stack.append(child)
                child = next
            }
            nodes[idx].firstChild = -1
            nodes[idx].nextSibling = -1
        }
    }

    private func compactIfNeeded() {
        guard deletedCount > max(5_000, nodes.count / 10) else { return }
        compact()
    }

    /// 原地清除已删除墓碑节点与孤立字节，并按精确容量重建数组。
    public func compact() {
        let oldNodes = nodes
        let oldBytes = nameBytes
        let oldRoots = rootNodeIndices

        var survivingNodeCount = 0
        var survivingByteCount = 0
        for node in oldNodes where (node.flags & NodeFlag.isDeleted) == 0 {
            survivingNodeCount += 1
            survivingByteCount += Int(node.nameLength)
        }

        nodes = []
        nodes.reserveCapacity(survivingNodeCount)
        rootNodeIndices = []
        rootNodeIndices.reserveCapacity(oldRoots.count)
        nameBytes = []
        nameBytes.reserveCapacity(survivingByteCount)
        activeCount = 0
        deletedCount = 0

        var stack: [(oldIdx: Int32, newParent: Int32)] = []
        stack.reserveCapacity(min(survivingNodeCount, 1024))
        for rootIdx in oldRoots.reversed() {
            let r = Int(rootIdx)
            guard (oldNodes[r].flags & NodeFlag.isDeleted) == 0 else { continue }
            stack.append((rootIdx, -1))
        }

        oldBytes.withUnsafeBufferPointer { oldBytesBuf in
            while let item = stack.popLast() {
                let old = Int(item.oldIdx)
                let oldNode = oldNodes[old]
                guard (oldNode.flags & NodeFlag.isDeleted) == 0 else { continue }
                let newIdx = appendNodeRaw(
                    parent: item.newParent,
                    sourceBytes: oldBytesBuf,
                    start: Int(oldNode.nameOffset),
                    length: Int(oldNode.nameLength),
                    flags: oldNode.flags,
                    asciiFlags: oldNode.asciiFlags,
                    mtime: oldNode.mtime
                )
                var c = oldNode.firstChild
                while c >= 0 {
                    if (oldNodes[Int(c)].flags & NodeFlag.isDeleted) == 0 {
                        stack.append((c, newIdx))
                    }
                    c = oldNodes[Int(c)].nextSibling
                }
            }
        }
        shrinkToFit()
    }

    // MARK: - 4 核并行 + 可中途取消极速搜索

    /// 在单份字节池上进行 4 核并行扫描，支持中途取消和相关性排序 Top-K 返回。
    public func search(
        query rawQuery: String,
        limit: Int = 60,
        now: Date = Date(),
        isCancelled: @escaping () -> Bool = { false }
    ) -> [FileSearchMatch] {
        let parsed = ParsedFileQuery.parse(rawQuery)
        guard !parsed.isEmpty, limit > 0, !nodes.isEmpty, !isCancelled() else { return [] }

        let nameTokenBytes: [[UInt8]] = parsed.nameTokens.map { Array($0.utf8) }
        let extTokenBytes: [[UInt8]] = parsed.requiredExtensions.map { Array(("." + $0).utf8) }
        let tokenNeedsUnicodeCaseFold: [Bool] = parsed.nameTokens.map { Self.hasCaseFoldableNonASCII($0) }
        let pathTokens = parsed.pathTokens
        let nowSec = Int64(now.timeIntervalSince1970)
        let tokenCount = nameTokenBytes.count
        let singleQueryBytes = tokenCount == 1 ? nameTokenBytes[0] : nil

        struct Candidate {
            let nodeIndex: Int
            let score: Int
            let mtime: UInt32
            let nameLength: UInt16
        }

        @inline(__always)
        func isHigher(_ a: Candidate, than b: Candidate) -> Bool {
            if a.score != b.score { return a.score > b.score }
            if a.mtime != b.mtime { return a.mtime > b.mtime }
            return a.nameLength < b.nameLength
        }

        func insertCandidate(_ candidate: Candidate, into top: inout [Candidate]) {
            if top.count == limit {
                if let last = top.last, !isHigher(candidate, than: last) {
                    return
                }
            }
            var pos = top.count
            while pos > 0 && isHigher(candidate, than: top[pos - 1]) {
                pos -= 1
            }
            top.insert(candidate, at: pos)
            if top.count > limit {
                top.removeLast()
            }
        }

        @inline(__always)
        func findToken(
            _ tokenIdx: Int,
            haystack: UnsafePointer<UInt8>,
            length: Int,
            pureASCII: Bool
        ) -> Int? {
            if tokenNeedsUnicodeCaseFold[tokenIdx] && !pureASCII {
                return Self.findSubstringUnicodeCaseInsensitive(
                    haystack: haystack,
                    haystackLen: length,
                    needleToken: parsed.nameTokens[tokenIdx]
                )
            }
            return Self.findSubstringFoldedASCII(
                haystack: haystack,
                haystackLen: length,
                needleLower: nameTokenBytes[tokenIdx]
            )
        }

        func scanRange(
            start: Int,
            end: Int,
            nodesBuf: UnsafeBufferPointer<Node>,
            bytesBase: UnsafePointer<UInt8>,
            bytesTotal: Int
        ) -> [Candidate] {
            var localTop: [Candidate] = []
            localTop.reserveCapacity(limit + 1)
            let totalNodes = nodesBuf.count

            for i in start..<end {
                if (i & 2047) == 0 && isCancelled() {
                    return []
                }

                let node = nodesBuf[i]
                let flags = node.flags
                if (flags & (NodeFlag.isDeleted | NodeFlag.isRoot)) != 0 { continue }

                let isDir = (flags & NodeFlag.isDirectory) != 0
                if parsed.onlyDirectories && !isDir { continue }
                if parsed.onlyFiles && isDir { continue }

                let nOff = Int(node.nameOffset)
                let nLen = Int(node.nameLength)
                guard nOff + nLen <= bytesTotal else { continue }
                let namePtr = bytesBase.advanced(by: nOff)
                let nodePureASCII = (node.asciiFlags & ASCIIFlag.pureASCII) != 0

                if !extTokenBytes.isEmpty {
                    var extMatched = false
                    for extBytes in extTokenBytes {
                        if Self.hasSuffixFoldedASCII(haystack: namePtr, haystackLen: nLen, needleLower: extBytes) {
                            extMatched = true
                            break
                        }
                    }
                    if !extMatched { continue }
                }

                var matchedCountInName = 0
                var firstMatchPos = Int.max
                var matchedMask: UInt64 = 0
                var overflowMatched: [Bool]? = tokenCount > 64 ? Array(repeating: false, count: tokenCount) : nil

                if tokenCount > 0 {
                    for tIdx in 0..<tokenCount {
                        if let pos = findToken(tIdx, haystack: namePtr, length: nLen, pureASCII: nodePureASCII) {
                            matchedCountInName += 1
                            if pos < firstMatchPos { firstMatchPos = pos }
                            if tIdx < 64 {
                                matchedMask |= (UInt64(1) << tIdx)
                            } else {
                                overflowMatched?[tIdx] = true
                            }
                        }
                    }

                    // 至少有一个词命中文件自身名称，快速过滤绝大部分节点
                    if matchedCountInName == 0 { continue }

                    if matchedCountInName < tokenCount {
                        var ancestorsOK = true
                        for tIdx in 0..<tokenCount {
                            let alreadyInName = tIdx < 64
                                ? ((matchedMask & (UInt64(1) << tIdx)) != 0)
                                : (overflowMatched?[tIdx] ?? false)
                            if alreadyInName { continue }

                            var ancestorMatched = false
                            var p = node.parent
                            var steps = 0
                            while p >= 0 && Int(p) < totalNodes && steps < 64 {
                                let pNode = nodesBuf[Int(p)]
                                let pOff = Int(pNode.nameOffset)
                                let pLen = Int(pNode.nameLength)
                                if pOff + pLen <= bytesTotal {
                                    let pPtr = bytesBase.advanced(by: pOff)
                                    let pASCII = (pNode.asciiFlags & ASCIIFlag.pureASCII) != 0
                                    if findToken(tIdx, haystack: pPtr, length: pLen, pureASCII: pASCII) != nil {
                                        ancestorMatched = true
                                        break
                                    }
                                }
                                if (pNode.flags & NodeFlag.isRoot) != 0 { break }
                                p = pNode.parent
                                steps += 1
                            }
                            if !ancestorMatched {
                                ancestorsOK = false
                                break
                            }
                        }
                        if !ancestorsOK { continue }
                    }
                }

                if !pathTokens.isEmpty {
                    let lowerPath = Self.lowerFullPath(
                        forNodeAt: i,
                        nodes: nodesBuf,
                        bytesBase: bytesBase,
                        bytesTotal: bytesTotal
                    )
                    var pathOK = true
                    for pToken in pathTokens where !lowerPath.contains(pToken) {
                        pathOK = false
                        break
                    }
                    if !pathOK { continue }
                }

                // 相关性打分
                var score = 0
                if let q = singleQueryBytes {
                    if q.count == nLen && firstMatchPos == 0 {
                        score += 1000
                    } else if firstMatchPos == 0, q.count < nLen, namePtr[q.count] == 46 { // '.' 去后缀全匹配
                        score += 950
                    } else if firstMatchPos == 0 {
                        score += 400
                    } else if firstMatchPos > 0 && firstMatchPos < nLen {
                        let prevFolded = Self.foldASCII(namePtr[firstMatchPos - 1])
                        let isSeparator = prevFolded == 45 || prevFolded == 95 || prevFolded == 46 || prevFolded == 32
                        var isCamel = false
                        if !isSeparator {
                            let curr = namePtr[firstMatchPos]
                            let prev = namePtr[firstMatchPos - 1]
                            if curr >= 65 && curr <= 90 && prev >= 97 && prev <= 122 {
                                isCamel = true
                            }
                        }
                        if isSeparator || isCamel {
                            score += 200
                        }
                    }
                } else if tokenCount > 0 {
                    if matchedCountInName == tokenCount {
                        score += 150
                    }
                    if firstMatchPos == 0 {
                        score += 250
                    }
                } else {
                    score += 100
                }

                if isDir || (flags & NodeFlag.isPackage) != 0 {
                    score += 30
                }
                if (flags & NodeFlag.isHidden) != 0 {
                    score -= 200
                }

                score += max(0, 60 - nLen)

                if node.mtime > 0 {
                    let age = nowSec - Int64(node.mtime)
                    if age >= 0 && age <= 7 * 86_400 {
                        score += 80
                    } else if age > 7 * 86_400 && age <= 30 * 86_400 {
                        score += 40
                    }
                }

                insertCandidate(
                    Candidate(nodeIndex: i, score: score, mtime: node.mtime, nameLength: node.nameLength),
                    into: &localTop
                )
            }

            return localTop
        }

        let totalNodes = nodes.count
        var mergedTop: [Candidate] = []

        nodes.withUnsafeBufferPointer { nodesBuf in
            nameBytes.withUnsafeBufferPointer { bytesBuf in
                guard let base = bytesBuf.baseAddress else { return }
                let bytesTotal = bytesBuf.count

                if totalNodes < 40_000 {
                    mergedTop = scanRange(start: 0, end: totalNodes, nodesBuf: nodesBuf, bytesBase: base, bytesTotal: bytesTotal)
                } else {
                    let workers = 4
                    let chunkSize = (totalNodes + workers - 1) / workers
                    var partials = [[Candidate]](repeating: [], count: workers)
                    partials.withUnsafeMutableBufferPointer { partialsBuf in
                        DispatchQueue.concurrentPerform(iterations: workers) { workerIdx in
                            let start = workerIdx * chunkSize
                            let end = min(totalNodes, start + chunkSize)
                            guard start < end else { return }
                            partialsBuf[workerIdx] = scanRange(
                                start: start,
                                end: end,
                                nodesBuf: nodesBuf,
                                bytesBase: base,
                                bytesTotal: bytesTotal
                            )
                        }
                    }
                    if isCancelled() { return }
                    mergedTop.reserveCapacity(limit + 1)
                    for part in partials {
                        for candidate in part {
                            insertCandidate(candidate, into: &mergedTop)
                        }
                    }
                }
            }
        }

        if isCancelled() { return [] }

        return mergedTop.map { c in
            let node = nodes[c.nodeIndex]
            return FileSearchMatch(
                path: fullPath(forNodeAt: c.nodeIndex),
                name: nodeName(at: c.nodeIndex),
                parentPath: parentPath(forNodeAt: c.nodeIndex),
                isDirectory: (node.flags & NodeFlag.isDirectory) != 0,
                isPackage: (node.flags & NodeFlag.isPackage) != 0,
                isHidden: (node.flags & NodeFlag.isHidden) != 0,
                mtime: node.mtime,
                score: c.score
            )
        }
    }

    private static func lowerFullPath(
        forNodeAt index: Int,
        nodes: UnsafeBufferPointer<Node>,
        bytesBase: UnsafePointer<UInt8>,
        bytesTotal: Int
    ) -> String {
        var parts: [String] = []
        var cursor = index
        var steps = 0
        while cursor >= 0 && cursor < nodes.count && steps < 128 {
            let n = nodes[cursor]
            let off = Int(n.nameOffset)
            let len = Int(n.nameLength)
            if off + len <= bytesTotal {
                let s = String(decoding: UnsafeBufferPointer(start: bytesBase.advanced(by: off), count: len), as: UTF8.self)
                parts.append(s.lowercased())
            }
            if (n.flags & NodeFlag.isRoot) != 0 || n.parent < 0 { break }
            cursor = Int(n.parent)
            steps += 1
        }
        guard let root = parts.popLast() else { return "" }
        if parts.isEmpty { return root }
        return (root == "/" ? "" : root) + "/" + parts.reversed().joined(separator: "/")
    }

    @inline(__always)
    private static func foldASCII(_ byte: UInt8) -> UInt8 {
        (byte >= 65 && byte <= 90) ? (byte | 0x20) : byte
    }

    @inline(__always)
    private static func hasSuffixFoldedASCII(
        haystack: UnsafePointer<UInt8>,
        haystackLen: Int,
        needleLower: [UInt8]
    ) -> Bool {
        let nLen = needleLower.count
        guard nLen > 0, haystackLen >= nLen else { return false }
        let start = haystackLen - nLen
        for i in 0..<nLen {
            if foldASCII(haystack[start + i]) != needleLower[i] { return false }
        }
        return true
    }

    @inline(__always)
    private static func findSubstringFoldedASCII(
        haystack: UnsafePointer<UInt8>,
        haystackLen: Int,
        needleLower: [UInt8]
    ) -> Int? {
        let nLen = needleLower.count
        if nLen == 0 { return 0 }
        if nLen > haystackLen { return nil }
        let first = needleLower[0]
        let limit = haystackLen - nLen
        var i = 0
        while i <= limit {
            if foldASCII(haystack[i]) == first {
                var j = 1
                while j < nLen && foldASCII(haystack[i + j]) == needleLower[j] {
                    j += 1
                }
                if j == nLen { return i }
            }
            i += 1
        }
        return nil
    }

    private static func hasCaseFoldableNonASCII(_ token: String) -> Bool {
        for scalar in token.unicodeScalars where !scalar.isASCII {
            let s = String(scalar)
            if s.lowercased() != s.uppercased() {
                return true
            }
        }
        return false
    }

    private static func findSubstringUnicodeCaseInsensitive(
        haystack: UnsafePointer<UInt8>,
        haystackLen: Int,
        needleToken: String
    ) -> Int? {
        let name = String(decoding: UnsafeBufferPointer(start: haystack, count: haystackLen), as: UTF8.self)
        guard let range = name.range(of: needleToken, options: .caseInsensitive) else { return nil }
        return name.utf8.distance(from: name.startIndex, to: range.lowerBound)
    }

    // MARK: - 二进制快照持久化 (FRIDX003)

    private static let snapshotMagic: [UInt8] = Array("FRIDX003".utf8) // 8 bytes
    private static let headerSize = 40
    private static let serializedNodeSize = 24

    /// 确定性 FNV-1a 64 位哈希（不随进程随机化，包含根目录集合与隐藏目录配置）。
    public static func stableConfigHash(roots: [String], includeHiddenDirectories: Bool) -> UInt64 {
        let joined = roots.map(FileSearchIndexPolicy.normalizePath).joined(separator: "\0")
            + "\0hidden:\(includeHiddenDirectories ? 1 : 0)"
        var hash: UInt64 = 14695981039346656037
        for byte in joined.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return hash
    }

    /// 序列化当前索引与最近 `lastEventId` 为紧凑二进制快照（单次分配 `Data` 直接写入，消除中间数组二次拷贝）。
    public func serialize(lastEventId: UInt64) -> Data {
        let totalSize = Self.headerSize
            + rootNodeIndices.count * 4
            + nodes.count * Self.serializedNodeSize
            + nameBytes.count

        var data = Data(count: totalSize)
        let configHash = Self.stableConfigHash(roots: roots, includeHiddenDirectories: includeHiddenDirectories)
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0

            // Header (40 bytes)
            Self.snapshotMagic.withUnsafeBytes { magicBuf in
                if let src = magicBuf.baseAddress {
                    memcpy(base, src, 8)
                }
            }
            offset = 8
            base.storeBytes(of: lastEventId.littleEndian, toByteOffset: offset, as: UInt64.self); offset += 8
            base.storeBytes(of: configHash.littleEndian, toByteOffset: offset, as: UInt64.self); offset += 8
            base.storeBytes(of: UInt32(nodes.count).littleEndian, toByteOffset: offset, as: UInt32.self); offset += 4
            base.storeBytes(of: UInt32(rootNodeIndices.count).littleEndian, toByteOffset: offset, as: UInt32.self); offset += 4
            base.storeBytes(of: UInt32(nameBytes.count).littleEndian, toByteOffset: offset, as: UInt32.self); offset += 4
            base.storeBytes(of: UInt32(0).littleEndian, toByteOffset: offset, as: UInt32.self); offset += 4

            for r in rootNodeIndices {
                base.storeBytes(of: UInt32(bitPattern: r).littleEndian, toByteOffset: offset, as: UInt32.self)
                offset += 4
            }

            // Nodes (24 bytes each)
            nodes.withUnsafeBufferPointer { nodesBuf in
                for i in 0..<nodesBuf.count {
                    let node = nodesBuf[i]
                    base.storeBytes(of: UInt32(bitPattern: node.parent).littleEndian, toByteOffset: offset, as: UInt32.self)
                    base.storeBytes(of: UInt32(bitPattern: node.firstChild).littleEndian, toByteOffset: offset + 4, as: UInt32.self)
                    base.storeBytes(of: UInt32(bitPattern: node.nextSibling).littleEndian, toByteOffset: offset + 8, as: UInt32.self)
                    base.storeBytes(of: node.nameOffset.littleEndian, toByteOffset: offset + 12, as: UInt32.self)
                    base.storeBytes(of: node.mtime.littleEndian, toByteOffset: offset + 16, as: UInt32.self)
                    base.storeBytes(of: node.nameLength.littleEndian, toByteOffset: offset + 20, as: UInt16.self)
                    base.storeBytes(of: node.flags, toByteOffset: offset + 22, as: UInt8.self)
                    base.storeBytes(of: node.asciiFlags, toByteOffset: offset + 23, as: UInt8.self)
                    offset += Self.serializedNodeSize
                }
            }

            if !nameBytes.isEmpty {
                nameBytes.withUnsafeBytes { nameBuf in
                    if let src = nameBuf.baseAddress {
                        memcpy(base.advanced(by: offset), src, nameBytes.count)
                    }
                }
            }
        }
        return data
    }

    /// 从快照数据恢复索引；若格式、校验、根目录集合或配置不匹配返回 `nil`。
    public static func deserialize(
        data: Data,
        expectedRoots: [String],
        home: String,
        includeHiddenDirectories: Bool = false,
        maxNodes: Int = FileSearchIndexPolicy.maxNodeCount
    ) -> (index: FileSearchIndex, lastEventId: UInt64)? {
        let clampedMaxNodes = max(0, maxNodes)
        let normalizedRoots = expectedRoots.map(FileSearchIndexPolicy.normalizePath)
        guard data.count >= headerSize else { return nil }
        return data.withUnsafeBytes { raw -> (FileSearchIndex, UInt64)? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            for i in 0..<8 {
                if base[i] != snapshotMagic[i] { return nil }
            }
            let lastEventId = readUInt64LE(base, offset: 8)
            let configHash = readUInt64LE(base, offset: 16)
            guard configHash == stableConfigHash(roots: normalizedRoots, includeHiddenDirectories: includeHiddenDirectories) else {
                return nil
            }

            let nodeCount = Int(readUInt32LE(base, offset: 24))
            let rootCount = Int(readUInt32LE(base, offset: 28))
            let nameCount = Int(readUInt32LE(base, offset: 32))

            guard nodeCount <= clampedMaxNodes,
                  rootCount <= nodeCount else { return nil }

            let rootIndicesBytes = rootCount * 4
            let nodesBytes = nodeCount * serializedNodeSize
            let expectedTotal = headerSize + rootIndicesBytes + nodesBytes + nameCount
            guard data.count == expectedTotal else { return nil }

            var cursor = headerSize
            var rootIndices: [Int32] = []
            rootIndices.reserveCapacity(rootCount)
            for _ in 0..<rootCount {
                let r = Int32(bitPattern: readUInt32LE(base, offset: cursor))
                guard r >= 0 && Int(r) < nodeCount else { return nil }
                rootIndices.append(r)
                cursor += 4
            }

            var nodes: [Node] = []
            nodes.reserveCapacity(nodeCount)
            var active = 0
            var deleted = 0
            for _ in 0..<nodeCount {
                let parent = Int32(bitPattern: readUInt32LE(base, offset: cursor))
                let firstChild = Int32(bitPattern: readUInt32LE(base, offset: cursor + 4))
                let nextSibling = Int32(bitPattern: readUInt32LE(base, offset: cursor + 8))
                let nameOffset = readUInt32LE(base, offset: cursor + 12)
                let mtime = readUInt32LE(base, offset: cursor + 16)
                let nameLength = readUInt16LE(base, offset: cursor + 20)
                let flags = base[cursor + 22]
                let asciiFlags = base[cursor + 23]
                cursor += serializedNodeSize

                guard parent >= -1 && Int(parent) < nodeCount,
                      firstChild >= -1 && Int(firstChild) < nodeCount,
                      nextSibling >= -1 && Int(nextSibling) < nodeCount,
                      Int(nameOffset) + Int(nameLength) <= nameCount else {
                    return nil
                }
                if (flags & NodeFlag.isDeleted) != 0 {
                    deleted += 1
                } else if (flags & NodeFlag.isRoot) == 0 {
                    active += 1
                }
                nodes.append(Node(
                    parent: parent,
                    firstChild: firstChild,
                    nextSibling: nextSibling,
                    nameOffset: nameOffset,
                    mtime: mtime,
                    nameLength: nameLength,
                    flags: flags,
                    asciiFlags: asciiFlags
                ))
            }

            var nameSlice: [UInt8] = []
            nameSlice.reserveCapacity(nameCount)
            nameSlice.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: cursor), count: nameCount))

            var devices: [dev_t] = []
            devices.reserveCapacity(normalizedRoots.count)
            for r in normalizedRoots {
                var st = stat()
                devices.append(lstat(r, &st) == 0 ? st.st_dev : 0)
            }

            let index = FileSearchIndex(
                roots: normalizedRoots,
                rootDevices: devices,
                home: home,
                includeHiddenDirectories: includeHiddenDirectories,
                maxNodeCount: clampedMaxNodes
            )
            index.nodes = nodes
            index.rootNodeIndices = rootIndices
            index.nameBytes = nameSlice
            index.activeCount = active
            index.deletedCount = deleted
            return (index, lastEventId)
        }
    }

    private static func readUInt16LE(_ base: UnsafePointer<UInt8>, offset: Int) -> UInt16 {
        UInt16(base[offset]) | (UInt16(base[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ base: UnsafePointer<UInt8>, offset: Int) -> UInt32 {
        UInt32(base[offset])
            | (UInt32(base[offset + 1]) << 8)
            | (UInt32(base[offset + 2]) << 16)
            | (UInt32(base[offset + 3]) << 24)
    }

    private static func readUInt64LE(_ base: UnsafePointer<UInt8>, offset: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 {
            v |= UInt64(base[offset + i]) << (i * 8)
        }
        return v
    }
}
