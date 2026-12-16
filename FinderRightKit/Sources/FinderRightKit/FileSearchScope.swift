import Foundation
import Darwin

// MARK: - 索引范围与排除规则数据模型

/// 单个索引根目录配置；外置卷会记录系统卷 UUID，避免同路径挂载不同磁盘时误认。
public struct FileSearchIndexRoot: Codable, Equatable, Identifiable {
    public var path: String
    public var volumeUUID: String?

    public var id: String { path }

    public init(path: String, volumeUUID: String? = nil) {
        self.path = FileSearchIndexPolicy.normalizePath(path)
        let trimmedUUID = volumeUUID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.volumeUUID = (trimmedUUID?.isEmpty == false) ? trimmedUUID : nil
    }
}

/// 自定义排除规则类型。
public enum FileSearchExcludeKind: String, Codable, Equatable {
    /// 按完整目录路径排除该目录及全部后代
    case path
    /// 按目录名排除所有同名目录（如 build、dist、vendor）
    case directoryName
}

/// 单条自定义排除规则。
public struct FileSearchExcludeRule: Codable, Equatable, Identifiable {
    public var kind: FileSearchExcludeKind
    public var value: String

    public var id: String { "\(kind.rawValue):\(value)" }

    public init?(kind: FileSearchExcludeKind, value: String) {
        switch kind {
        case .path:
            guard !value.isEmpty else { return nil }
            let normalized = FileSearchIndexPolicy.normalizePath(value)
            guard normalized.hasPrefix("/") else { return nil }
            self.kind = .path
            self.value = normalized
        case .directoryName:
            let cleaned = value
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !cleaned.isEmpty,
                  cleaned != ".",
                  cleaned != "..",
                  !cleaned.contains("/") else { return nil }
            self.kind = .directoryName
            self.value = cleaned
        }
    }
}

/// 快速搜索索引范围与排除配置。
///
/// `customRoots == nil` 表示尚未自定义，沿用默认范围（主目录、/Applications、/System/Applications）；
/// `customRoots == []` 表示用户主动清空了索引范围，两者严格区分。
public struct FileSearchIndexConfiguration: Codable, Equatable {
    public var customRoots: [FileSearchIndexRoot]?
    public var excludeRules: [FileSearchExcludeRule]

    public static let `default` = FileSearchIndexConfiguration(customRoots: nil, excludeRules: [])

    public init(customRoots: [FileSearchIndexRoot]? = nil, excludeRules: [FileSearchExcludeRule] = []) {
        self.customRoots = customRoots.map(Self.normalizedRoots)
        self.excludeRules = Self.normalizedExcludeRules(excludeRules)
    }

    public var isUsingDefaultRoots: Bool {
        customRoots == nil
    }

    /// 返回当前生效的配置根列表（保留顺序并去重，不包含可用性过滤）。
    public func configuredRoots(home: String) -> [FileSearchIndexRoot] {
        if let customRoots {
            return Self.normalizedRoots(customRoots)
        }
        return Self.defaultRootEntries(home: home)
    }

    /// 返回升级前一致的默认索引根目录。
    public static func defaultRootEntries(home: String) -> [FileSearchIndexRoot] {
        normalizedRoots(FileSearchIndexPolicy.defaultRootPaths(home: home).map { FileSearchIndexRoot(path: $0) })
    }

    /// 规范化并去重后的自定义排除路径（按目录长度升序折叠父子重叠，移除被祖先路径覆盖的子路径）。
    public var customExcludedPaths: [String] {
        let raw = excludeRules.compactMap { rule -> String? in
            guard rule.kind == .path else { return nil }
            return FileSearchIndexPolicy.normalizePath(rule.value)
        }
        return Self.collapseOverlappingPaths(raw)
    }

    /// 自定义排除目录名集合。
    public var customExcludedDirectoryNames: Set<String> {
        var result = Set<String>()
        for rule in excludeRules where rule.kind == .directoryName {
            result.insert(rule.value)
        }
        return result
    }

    /// 规范化根目录列表：去尾斜杠、忽略空路径或非绝对路径、按路径去重（保留靠前项的卷标识，若前者无卷标识后者有则补充）。
    public static func normalizedRoots(_ roots: [FileSearchIndexRoot]) -> [FileSearchIndexRoot] {
        var indexByPath: [String: Int] = [:]
        var result: [FileSearchIndexRoot] = []
        for entry in roots {
            let normalizedPath = FileSearchIndexPolicy.normalizePath(entry.path)
            guard normalizedPath.hasPrefix("/") else { continue }
            let clean = FileSearchIndexRoot(path: normalizedPath, volumeUUID: entry.volumeUUID)
            if let existingIdx = indexByPath[normalizedPath] {
                if result[existingIdx].volumeUUID == nil, let uuid = clean.volumeUUID {
                    result[existingIdx].volumeUUID = uuid
                }
            } else {
                indexByPath[normalizedPath] = result.count
                result.append(clean)
            }
        }
        return result
    }

    /// 规范化并去重自定义排除规则。
    public static func normalizedExcludeRules(_ rules: [FileSearchExcludeRule]) -> [FileSearchExcludeRule] {
        var seen = Set<String>()
        var result: [FileSearchExcludeRule] = []
        for rule in rules {
            guard let clean = FileSearchExcludeRule(kind: rule.kind, value: rule.value) else { continue }
            if seen.insert(clean.id).inserted {
                result.append(clean)
            }
        }
        return result
    }

    /// 折叠存在父子包含关系的路径列表（保证目录边界：/Projects/test 不会覆盖 /Projects/testing）。
    public static func collapseOverlappingPaths(_ paths: [String]) -> [String] {
        let normalized = Array(Set(paths.map(FileSearchIndexPolicy.normalizePath).filter { $0.hasPrefix("/") }))
            .sorted { a, b in
                if a.count != b.count { return a.count < b.count }
                return a < b
            }
        var kept: [String] = []
        var keptPrefixes: [String] = []
        for path in normalized {
            var covered = false
            for idx in kept.indices {
                if FileSearchIndexPolicy.isPath(path, equalToOrUnder: kept[idx], prefix: keptPrefixes[idx]) {
                    covered = true
                    break
                }
            }
            if !covered {
                kept.append(path)
                keptPrefixes.append(FileSearchIndexPolicy.pathPrefix(for: path))
            }
        }
        return kept
    }

    /// 判断路径本身是否被自定义排除规则命中（自定义排除优先于索引包含范围）。
    public func isPathExcludedByCustomRules(_ path: String) -> Bool {
        let matcher = FileSearchIndexPolicy.PathMatcher(
            roots: [],
            home: "",
            includeHiddenDirectories: false,
            customExcludedPaths: customExcludedPaths,
            customExcludedDirectoryNames: customExcludedDirectoryNames
        )
        return matcher.isCustomExcludedRoot(FileSearchIndexPolicy.normalizePath(path))
    }

    /// 在已有配置上添加新目录；若当前处于默认状态，先显式展开默认目录再追加。
    public mutating func addRoots(_ additions: [FileSearchIndexRoot], home: String) {
        var list = configuredRoots(home: home)
        list.append(contentsOf: additions)
        customRoots = Self.normalizedRoots(list)
    }

    /// 移除指定路径的目录；若当前处于默认状态，先显式展开默认目录再移除（允许移除主目录或清空）。
    public mutating func removeRoot(path: String, home: String) {
        let normalized = FileSearchIndexPolicy.normalizePath(path)
        var list = configuredRoots(home: home)
        list.removeAll { $0.path == normalized }
        customRoots = Self.normalizedRoots(list)
    }

    /// 主动清空全部索引目录（与「未配置使用默认」严格区分）。
    public mutating func clearRoots() {
        customRoots = []
    }

    /// 恢复默认索引范围（保留自定义排除规则不变）。
    public mutating func restoreDefaultRoots() {
        customRoots = nil
    }

    /// 添加自定义排除规则（自动规范化与去重）。
    @discardableResult
    public mutating func addExcludeRule(_ rule: FileSearchExcludeRule) -> Bool {
        guard !excludeRules.contains(where: { $0.id == rule.id }) else { return false }
        excludeRules.append(rule)
        excludeRules = Self.normalizedExcludeRules(excludeRules)
        return true
    }

    /// 移除指定排除规则。
    public mutating func removeExcludeRule(id: String) {
        excludeRules.removeAll { $0.id == id }
    }
}

// MARK: - 外置卷信息与目录可用性评估

/// 路径对应的文件系统与卷信息（可注入测试替身）。
public struct FileSearchVolumeProbe: Equatable {
    public enum AccessState: Equatable {
        case directory(device: dev_t)
        case missing
        case inaccessible
    }

    public let access: AccessState
    public let volumeUUID: String?
    public let isRootVolume: Bool

    public init(access: AccessState, volumeUUID: String? = nil, isRootVolume: Bool = true) {
        self.access = access
        self.volumeUUID = volumeUUID
        self.isRootVolume = isRootVolume
    }
}

/// 单个索引根目录的实时状态。
public enum FileSearchRootAvailability: Equatable {
    case available(device: dev_t)
    case unmounted
    case missing
    case inaccessible
    case excluded

    public var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }
}

/// 索引范围解析结果：包含可供冷扫/FSEvents 使用的最终根路径、设备号、卷指纹及每个配置项的状态。
public struct FileSearchResolvedScope: Equatable {
    public let activeRoots: [String]
    public let activeDevices: [dev_t]
    public let volumeFingerprints: [String]
    public let statuses: [String: FileSearchRootAvailability]
    public let customExcludedPaths: [String]
    public let customExcludedDirectoryNames: Set<String>

    public init(
        activeRoots: [String],
        activeDevices: [dev_t],
        volumeFingerprints: [String],
        statuses: [String: FileSearchRootAvailability],
        customExcludedPaths: [String],
        customExcludedDirectoryNames: Set<String>
    ) {
        self.activeRoots = activeRoots
        self.activeDevices = activeDevices
        self.volumeFingerprints = volumeFingerprints
        self.statuses = statuses
        self.customExcludedPaths = customExcludedPaths
        self.customExcludedDirectoryNames = customExcludedDirectoryNames
    }
}

/// 卷探测与有效索引范围解析器（纯逻辑可测试，系统实现基于 `lstat`/`open`/`URLResourceValues`）。
public enum FileSearchScopeResolver {
    public typealias ProbeHandler = (_ normalizedPath: String) -> FileSearchVolumeProbe

    /// 采集用户刚选中的目录的卷标识；非系统启动卷记录 `volumeUUID` 以便卸载/换盘识别。
    public static func makeRootEntry(
        for path: String,
        probe: ProbeHandler = systemProbe
    ) -> FileSearchIndexRoot {
        let normalized = FileSearchIndexPolicy.normalizePath(path)
        let info = probe(normalized)
        let uuid: String? = info.isRootVolume ? nil : info.volumeUUID
        return FileSearchIndexRoot(path: normalized, volumeUUID: uuid)
    }

    /// 系统默认卷探测实现：检查目录存在性、非符号链接、可读权限与卷 UUID。
    public static func systemProbe(at normalizedPath: String) -> FileSearchVolumeProbe {
        var st = stat()
        if lstat(normalizedPath, &st) != 0 {
            let err = errno
            if err == EACCES || err == EPERM {
                return FileSearchVolumeProbe(access: .inaccessible, volumeUUID: nil, isRootVolume: !isExternalVolumePath(normalizedPath))
            }
            return FileSearchVolumeProbe(access: .missing, volumeUUID: nil, isRootVolume: !isExternalVolumePath(normalizedPath))
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            return FileSearchVolumeProbe(access: .missing, volumeUUID: nil, isRootVolume: !isExternalVolumePath(normalizedPath))
        }

        let url = URL(fileURLWithPath: normalizedPath, isDirectory: true)
        let values = try? url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeIsRootFileSystemKey])
        let isRoot = values?.volumeIsRootFileSystem ?? !isExternalVolumePath(normalizedPath)
        let uuid = values?.volumeUUIDString

        let fd = open(normalizedPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        if fd < 0 {
            let err = errno
            if err == EACCES || err == EPERM {
                return FileSearchVolumeProbe(access: .inaccessible, volumeUUID: uuid, isRootVolume: isRoot)
            }
            return FileSearchVolumeProbe(access: .missing, volumeUUID: uuid, isRootVolume: isRoot)
        }
        close(fd)
        return FileSearchVolumeProbe(access: .directory(device: st.st_dev), volumeUUID: uuid, isRootVolume: isRoot)
    }

    public static func isExternalVolumePath(_ normalizedPath: String) -> Bool {
        normalizedPath == "/Volumes" || normalizedPath.hasPrefix("/Volumes/")
    }

    private static func evaluateAvailability(
        of root: FileSearchIndexRoot,
        matcher: FileSearchIndexPolicy.PathMatcher,
        probe: ProbeHandler
    ) -> FileSearchRootAvailability {
        let normalized = FileSearchIndexPolicy.normalizePath(root.path)
        if matcher.isCustomExcludedRoot(normalized) {
            return .excluded
        }

        let info = probe(normalized)
        switch info.access {
        case .missing:
            return (root.volumeUUID != nil || isExternalVolumePath(normalized)) ? .unmounted : .missing
        case .inaccessible:
            return .inaccessible
        case .directory(let device):
            if let expectedUUID = root.volumeUUID {
                guard let currentUUID = info.volumeUUID, currentUUID == expectedUUID else {
                    return .unmounted
                }
            }
            return .available(device: device)
        }
    }

    /// 折叠同设备（同 `st_dev`）上可被祖先目录扫描策略完整覆盖的父子目录重叠；
    /// 保留不同文件系统上的独立挂载点、中间路径含符号链接/跨设备挂载点/不可访问目录的子根，
    /// 以及因父目录剪枝策略（Library 白名单、隐藏目录开关、内置排除、包目录或深度限制）无法到达的显式子目录。
    public static func collapseSameDeviceRoots(
        _ candidates: [(path: String, device: dev_t)],
        matcher: FileSearchIndexPolicy.PathMatcher,
        canTraverseDirectory: (_ directoryPath: String, _ expectedDevice: dev_t) -> Bool = { _, _ in true }
    ) -> [(path: String, device: dev_t)] {
        let sortedByDepth = candidates.sorted { a, b in
            if a.path.count != b.path.count { return a.path.count < b.path.count }
            return a.path < b.path
        }

        var keptSet = Set<String>()
        var keptEntries: [(path: String, device: dev_t, prefix: String)] = []
        for candidate in sortedByDepth {
            guard !keptSet.contains(candidate.path) else { continue }
            var coveredByAncestor = false
            for ancestor in keptEntries {
                guard ancestor.device != 0, ancestor.device == candidate.device else { continue }
                guard let rel = FileSearchIndexPolicy.relativeSubstring(of: candidate.path, underPrefix: ancestor.prefix),
                      !rel.isEmpty else { continue }
                if canAncestorScanReach(
                    ancestorPath: ancestor.path,
                    ancestorDevice: ancestor.device,
                    relativeSubpath: rel,
                    matcher: matcher,
                    canTraverseDirectory: canTraverseDirectory
                ) {
                    coveredByAncestor = true
                    break
                }
            }
            if !coveredByAncestor {
                keptSet.insert(candidate.path)
                keptEntries.append((candidate.path, candidate.device, FileSearchIndexPolicy.pathPrefix(for: candidate.path)))
            }
        }
        var emitted = Set<String>()
        return candidates.filter { keptSet.contains($0.path) && emitted.insert($0.path).inserted }
    }

    /// 判断祖先根按当前扫描剪枝策略与文件系统拓扑逐级向下遍历时，是否能完整抵达相对子路径对应的子目录。
    private static func canAncestorScanReach(
        ancestorPath: String,
        ancestorDevice: dev_t,
        relativeSubpath: Substring,
        matcher: FileSearchIndexPolicy.PathMatcher,
        canTraverseDirectory: (_ directoryPath: String, _ expectedDevice: dev_t) -> Bool
    ) -> Bool {
        let components = relativeSubpath.split(separator: "/")
        var currentParent = ancestorPath
        var depth = 1
        for (idx, sub) in components.enumerated() {
            let component = String(sub)
            guard matcher.shouldDescend(intoDirectoryNamed: component, parentPath: currentParent, depth: depth) else {
                return false
            }
            let nextPath = FileSearchIndexPolicy.joinPath(currentParent, component)
            if idx < components.count - 1 {
                guard canTraverseDirectory(nextPath, ancestorDevice) else {
                    return false
                }
            }
            currentParent = nextPath
            depth += 1
        }
        return true
    }

    /// 解析最终生效的扫描根目录：
    /// 1. 应用自定义排除规则（自定义排除优先于包含范围）；
    /// 2. 逐个独立探测可用性，单个外置卷异常不影响其他目录；
    /// 3. 仅在同设备且祖先扫描策略能完整覆盖子目录时折叠父子重叠，保留不同文件系统上的独立挂载点及被父目录剪枝阻断的显式工作区。
    public static func resolve(
        configuration: FileSearchIndexConfiguration,
        home: String,
        includeHiddenDirectories: Bool = false,
        probe: ProbeHandler = systemProbe
    ) -> FileSearchResolvedScope {
        let configured = configuration.configuredRoots(home: home)
        let customExcludedPaths = configuration.customExcludedPaths
        let customExcludedDirectoryNames = configuration.customExcludedDirectoryNames
        let matcher = FileSearchIndexPolicy.PathMatcher(
            roots: [],
            home: home,
            includeHiddenDirectories: includeHiddenDirectories,
            customExcludedPaths: customExcludedPaths,
            customExcludedDirectoryNames: customExcludedDirectoryNames,
            preCollapsedExcludedPaths: true
        )

        var statuses: [String: FileSearchRootAvailability] = [:]
        var candidates: [(path: String, device: dev_t)] = []
        var uuidByPath: [String: String] = [:]

        for root in configured {
            let availability = evaluateAvailability(of: root, matcher: matcher, probe: probe)
            statuses[root.path] = availability
            if case .available(let dev) = availability {
                candidates.append((root.path, dev))
                if let uuid = root.volumeUUID {
                    uuidByPath[root.path] = uuid
                }
            }
        }

        let collapsed = collapseSameDeviceRoots(candidates, matcher: matcher) { intermediatePath, expectedDev in
            if case .directory(let dev) = probe(intermediatePath).access {
                return dev == expectedDev
            }
            return false
        }
        var orderedRoots: [String] = []
        var orderedDevices: [dev_t] = []
        var fingerprints: [String] = []
        orderedRoots.reserveCapacity(collapsed.count)
        orderedDevices.reserveCapacity(collapsed.count)

        for item in collapsed {
            orderedRoots.append(item.path)
            orderedDevices.append(item.device)
            if let uuid = uuidByPath[item.path] {
                fingerprints.append("\(item.path)=\(uuid)")
            }
        }

        return FileSearchResolvedScope(
            activeRoots: orderedRoots,
            activeDevices: orderedDevices,
            volumeFingerprints: fingerprints,
            statuses: statuses,
            customExcludedPaths: customExcludedPaths,
            customExcludedDirectoryNames: customExcludedDirectoryNames
        )
    }

    /// 判断一次卷挂载/卸载事件是否可能影响当前配置的索引根目录。
    public static func isPath(_ path: String, affectedByVolume volumePath: String, volumePrefix: String) -> Bool {
        if FileSearchIndexPolicy.isPath(path, equalToOrUnder: volumePath, prefix: volumePrefix) {
            return true
        }
        // 若根路径本身是该挂载点的祖先（如极端情况下配置了 /Volumes），也需要重新评估
        let rootPrefix = FileSearchIndexPolicy.pathPrefix(for: path)
        return FileSearchIndexPolicy.relativeSubstring(of: volumePath, underPrefix: rootPrefix) != nil
    }

    public static func isVolumeEventRelevant(
        volumePath: String,
        configuration: FileSearchIndexConfiguration,
        home: String
    ) -> Bool {
        let normalizedVolume = FileSearchIndexPolicy.normalizePath(volumePath)
        guard !normalizedVolume.isEmpty else { return false }
        let volumePrefix = FileSearchIndexPolicy.pathPrefix(for: normalizedVolume)
        return configuration.configuredRoots(home: home).contains {
            isPath($0.path, affectedByVolume: normalizedVolume, volumePrefix: volumePrefix)
        }
    }
}
