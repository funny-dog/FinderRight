import Foundation
import Darwin

/// 目标文件的稳定物理身份（同一卷内由卷 UUID 与 inode 唯一标识）。
public struct FileIdentity: Hashable, Codable, Equatable {
    public let volumeUUID: String
    public let inode: UInt64

    public init(volumeUUID: String, inode: UInt64) {
        self.volumeUUID = volumeUUID
        self.inode = inode
    }
}

/// 单项跳过隐藏/取消隐藏的原因。
public enum ItemVisibilitySkipReason: Equatable {
    case dotName
    case symlink
    case specialFile
    case volumeRoot
    case multipleHardLinks
    case missingIdentity
    case alreadyInTargetState

    public var messageKey: String {
        switch self {
        case .dotName: return "点号开头的隐藏项不支持此操作"
        case .symlink: return "不支持符号链接"
        case .specialFile: return "不支持特殊文件类型"
        case .volumeRoot: return "不支持磁盘根目录"
        case .multipleHardLinks: return "不支持包含多个硬链接的文件"
        case .missingIdentity: return "无法获取文件唯一标识"
        case .alreadyInTargetState: return "已是目标状态"
        }
    }
}

/// 底层隐藏标记读写错误（不包含原始文件路径，避免日志泄露）。
public enum ItemVisibilityError: Error, Equatable, LocalizedError {
    case invalidRequest
    case notFound
    case permissionDenied
    case readOnlyVolume
    case unsupportedFilesystem
    case identityMismatch
    case verificationFailed
    case posix(Int32)

    public var messageKey: String {
        switch self {
        case .invalidRequest: return "请求参数无效"
        case .notFound: return "找不到目标文件或文件夹"
        case .permissionDenied: return "没有权限修改此项目"
        case .readOnlyVolume: return "所在磁盘为只读"
        case .unsupportedFilesystem: return "当前文件系统不支持隐藏标记"
        case .identityMismatch: return "目标文件已变化，已取消操作"
        case .verificationFailed: return "隐藏标记核验未通过"
        case .posix: return "修改隐藏标记失败"
        }
    }

    public var errorDescription: String? {
        messageKey
    }
}

/// 单项预检结果（执行前在主应用中获取）。
public struct ItemExecutionSnapshot: Equatable {
    public let canonicalPath: String
    public let standardizedURL: URL
    public let identity: FileIdentity
    public let isHidden: Bool
    public let isDirectory: Bool

    public init(
        canonicalPath: String,
        standardizedURL: URL,
        identity: FileIdentity,
        isHidden: Bool,
        isDirectory: Bool
    ) {
        self.canonicalPath = canonicalPath
        self.standardizedURL = standardizedURL
        self.identity = identity
        self.isHidden = isHidden
        self.isDirectory = isDirectory
    }
}

/// 单项预检返回值。
public enum ItemExecutionInspection: Equatable {
    case eligible(ItemExecutionSnapshot)
    case skipped(ItemVisibilitySkipReason)
    case failed(ItemVisibilityError)
}

/// 单项 `UF_HIDDEN` 写入结果。
public enum ItemFlagApplyResult: Equatable {
    case changed(FileIdentity)
    case skipped(ItemVisibilitySkipReason)
    case failed(ItemVisibilityError)
}

/// 选中项隐藏状态检测与 `UF_HIDDEN` 安全读写工具。
public enum ItemVisibility {

    /// 扩展侧菜单同步探测上限；超过此数量不逐项读取属性，改为子菜单明确选方向。
    public static let menuInspectionLimit = 50

    /// 菜单探测单项分类。
    public enum SelectionEntryProbe: Equatable {
        case unsupported
        case visible
        case hidden
        case unreadable
    }

    /// 校验 IPC 传入的原始路径列表：必须非空，每项均为不含空字符的绝对路径。
    public static func validateRawPaths(_ paths: [String]) -> Bool {
        guard !paths.isEmpty else { return false }
        return paths.allSatisfy { path in
            !path.isEmpty && path.hasPrefix("/") && !path.contains("\0")
        }
    }

    /// 规范化目录项路径（仅展开父目录符号链接与 Unicode NFD/NFC 差异，不解开末级目标自身）。
    public static func canonicalEntryPath(_ rawPath: String) -> String {
        let standardized = URL(fileURLWithPath: rawPath).standardizedFileURL
        if standardized.path == "/" { return "/" }
        let parent = standardized.deletingLastPathComponent().resolvingSymlinksInPath().path
            .precomposedStringWithCanonicalMapping
        let leaf = standardized.lastPathComponent.precomposedStringWithCanonicalMapping
        if parent == "/" { return "/" + leaf }
        return parent + "/" + leaf
    }

    /// 同步探测访达选区的聚合隐藏状态（不等待 IPC、不查记录库、不解析书签）。
    public static func inspectSelectionState(
        urls: [URL],
        probe: ((URL) -> SelectionEntryProbe)? = nil
    ) -> SelectionHiddenState {
        guard !urls.isEmpty else { return .none }
        guard urls.count <= menuInspectionLimit else { return .uncertain }

        let check = probe ?? defaultMenuProbe
        var visibleCount = 0
        var hiddenCount = 0

        for url in urls {
            switch check(url) {
            case .unreadable:
                return .uncertain
            case .unsupported:
                continue
            case .visible:
                visibleCount += 1
            case .hidden:
                hiddenCount += 1
            }
        }

        if visibleCount == 0 && hiddenCount == 0 {
            return .none
        }
        if hiddenCount == 0 {
            return .allVisible
        }
        if visibleCount == 0 {
            return .allHidden
        }
        return .mixed
    }

    private static func defaultMenuProbe(_ url: URL) -> SelectionEntryProbe {
        let standardized = url.standardizedFileURL
        if standardized.lastPathComponent.hasPrefix(".") {
            return .unsupported
        }

        var st = stat()
        guard lstat(standardized.path, &st) == 0 else {
            return .unreadable
        }

        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK {
            return .unsupported
        }
        guard fileType == S_IFREG || fileType == S_IFDIR else {
            return .unsupported
        }
        if fileType == S_IFREG && st.st_nlink > 1 {
            return .unsupported
        }
        if fileType == S_IFDIR && isVolumeRoot(url: standardized, statInfo: st) {
            return .unsupported
        }

        return (st.st_flags & UInt32(UF_HIDDEN)) != 0 ? .hidden : .visible
    }

    /// 执行前安全打开并读取目标状态（不跟随末级符号链接）。
    public static func inspectForExecution(at rawPath: String) -> ItemExecutionInspection {
        let standardized = URL(fileURLWithPath: rawPath).standardizedFileURL
        if standardized.path == "/" {
            return .skipped(.volumeRoot)
        }
        if standardized.lastPathComponent.hasPrefix(".") {
            return .skipped(.dotName)
        }

        switch openVerifiedDescriptor(at: standardized, expectedIdentity: nil) {
        case .success(let opened):
            defer { _ = close(opened.fd) }
            guard let identity = opened.identity else {
                return .skipped(.missingIdentity)
            }
            let canonical = canonicalEntryPath(standardized.path)
            return .eligible(ItemExecutionSnapshot(
                canonicalPath: canonical,
                standardizedURL: standardized,
                identity: identity,
                isHidden: (opened.statInfo.st_flags & UInt32(UF_HIDDEN)) != 0,
                isDirectory: (opened.statInfo.st_mode & S_IFMT) == S_IFDIR
            ))
        case .skipped(let reason):
            return .skipped(reason)
        case .failed(let error):
            return .failed(error)
        }
    }

    /// 供找回列表校验候选路径并读取实时身份、类型与隐藏状态。
    public static func probeCandidate(
        at url: URL
    ) -> Result<(url: URL, identity: FileIdentity, isHidden: Bool, isDirectory: Bool), CandidateProbeFailure> {
        let standardized = url.standardizedFileURL
        if standardized.path == "/" {
            return .failure(.unsupportedType)
        }
        if standardized.lastPathComponent.hasPrefix(".") {
            return .failure(.dotName)
        }

        switch openVerifiedDescriptor(at: standardized, expectedIdentity: nil) {
        case .success(let opened):
            defer { _ = close(opened.fd) }
            guard let identity = opened.identity else {
                return .failure(.missingIdentity)
            }
            return .success((
                url: standardized,
                identity: identity,
                isHidden: (opened.statInfo.st_flags & UInt32(UF_HIDDEN)) != 0,
                isDirectory: (opened.statInfo.st_mode & S_IFMT) == S_IFDIR
            ))
        case .skipped(let reason):
            switch reason {
            case .dotName: return .failure(.dotName)
            case .symlink, .specialFile, .volumeRoot, .multipleHardLinks: return .failure(.unsupportedType)
            case .missingIdentity: return .failure(.missingIdentity)
            case .alreadyInTargetState: return .failure(.unsupportedType)
            }
        case .failed(let error):
            switch error {
            case .notFound: return .failure(.missingOrOffline)
            case .permissionDenied: return .failure(.permissionDenied)
            default: return .failure(.missingOrOffline)
            }
        }
    }

    public enum CandidateProbeFailure: Equatable, Error {
        case missingOrOffline
        case permissionDenied
        case dotName
        case unsupportedType
        case missingIdentity
    }

    /// 检查给定路径和预期身份是否**确认仍然可见**（同身份且 `UF_HIDDEN == 0`）。
    public static func isConfirmedVisible(at rawPath: String, expectedIdentity: FileIdentity) -> Bool {
        let standardized = URL(fileURLWithPath: rawPath).standardizedFileURL
        switch openVerifiedDescriptor(at: standardized, expectedIdentity: expectedIdentity) {
        case .success(let opened):
            defer { _ = close(opened.fd) }
            return (opened.statInfo.st_flags & UInt32(UF_HIDDEN)) == 0
        default:
            return false
        }
    }

    /// 通过 `O_NOFOLLOW` 打开目标并仅修改 `UF_HIDDEN` 位，保留其他所有 BSD flags，写后 `fstat` 核对。
    public static func applyHiddenFlag(
        at rawPath: String,
        hidden: Bool,
        expectedIdentity: FileIdentity? = nil
    ) -> ItemFlagApplyResult {
        let standardized = URL(fileURLWithPath: rawPath).standardizedFileURL
        if standardized.path == "/" {
            return .skipped(.volumeRoot)
        }
        if standardized.lastPathComponent.hasPrefix(".") {
            return .skipped(.dotName)
        }

        switch openVerifiedDescriptor(at: standardized, expectedIdentity: expectedIdentity) {
        case .success(let opened):
            defer { _ = close(opened.fd) }
            guard let identity = opened.identity else {
                return .skipped(.missingIdentity)
            }

            let currentFlags = opened.statInfo.st_flags
            let isCurrentlyHidden = (currentFlags & UInt32(UF_HIDDEN)) != 0
            if isCurrentlyHidden == hidden {
                return .skipped(.alreadyInTargetState)
            }

            let targetFlags: UInt32 = hidden
                ? (currentFlags | UInt32(UF_HIDDEN))
                : (currentFlags & ~UInt32(UF_HIDDEN))

            if fchflags(opened.fd, targetFlags) != 0 {
                return .failed(mapPosixError(errno))
            }

            var afterStat = stat()
            guard fstat(opened.fd, &afterStat) == 0 else {
                return .failed(.verificationFailed)
            }
            let isHiddenAfter = (afterStat.st_flags & UInt32(UF_HIDDEN)) != 0
            guard isHiddenAfter == hidden else {
                return .failed(.verificationFailed)
            }
            return .changed(identity)

        case .skipped(let reason):
            return .skipped(reason)
        case .failed(let error):
            return .failed(error)
        }
    }

    // MARK: - 内部打开与校验

    private struct OpenedDescriptor {
        let fd: Int32
        let statInfo: stat
        let identity: FileIdentity?
    }

    private enum OpenDescriptorResult {
        case success(OpenedDescriptor)
        case skipped(ItemVisibilitySkipReason)
        case failed(ItemVisibilityError)
    }

    private static func openVerifiedDescriptor(
        at standardizedURL: URL,
        expectedIdentity: FileIdentity?
    ) -> OpenDescriptorResult {
        let path = standardizedURL.path
        var preStat = stat()
        guard lstat(path, &preStat) == 0 else {
            return .failed(mapPosixError(errno))
        }

        let preType = preStat.st_mode & S_IFMT
        if preType == S_IFLNK {
            return .skipped(.symlink)
        }
        guard preType == S_IFREG || preType == S_IFDIR else {
            return .skipped(.specialFile)
        }
        if preType == S_IFREG && preStat.st_nlink > 1 {
            return .skipped(.multipleHardLinks)
        }

        // 先尝试 O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC；
        // 对普通文件/目录均可安全用于 fstat、fstatfs 与 fchflags。
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            let err = errno
            if err == ELOOP {
                return .skipped(.symlink)
            }
            return .failed(mapPosixError(err))
        }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            let err = errno
            _ = close(fd)
            return .failed(mapPosixError(err))
        }

        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK {
            _ = close(fd)
            return .skipped(.symlink)
        }
        guard fileType == S_IFREG || fileType == S_IFDIR else {
            _ = close(fd)
            return .skipped(.specialFile)
        }
        if fileType == S_IFREG && st.st_nlink > 1 {
            _ = close(fd)
            return .skipped(.multipleHardLinks)
        }
        if fileType == S_IFDIR && isVolumeRoot(url: standardizedURL, statInfo: st) {
            _ = close(fd)
            return .skipped(.volumeRoot)
        }

        let identity = resolveIdentity(fd: fd, statInfo: st)
        if let expectedIdentity {
            guard let identity, identity == expectedIdentity else {
                _ = close(fd)
                return .failed(.identityMismatch)
            }
        }

        return .success(OpenedDescriptor(fd: fd, statInfo: st, identity: identity))
    }

    private static func isVolumeRoot(url: URL, statInfo: stat) -> Bool {
        if url.standardizedFileURL.path == "/" {
            return true
        }
        if let isVolume = (try? url.resourceValues(forKeys: [.isVolumeKey]))?.isVolume, isVolume {
            return true
        }
        let parent = url.standardizedFileURL.deletingLastPathComponent()
        if parent.path != url.standardizedFileURL.path {
            var parentStat = stat()
            if stat(parent.path, &parentStat) == 0, parentStat.st_dev != statInfo.st_dev {
                return true
            }
        }
        return false
    }

    private static func resolveIdentity(fd: Int32, statInfo: stat) -> FileIdentity? {
        var sfs = statfs()
        guard fstatfs(fd, &sfs) == 0 else {
            return nil
        }
        let mountPath = withUnsafePointer(to: &sfs.f_mntonname) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { cStr in
                String(cString: cStr)
            }
        }
        guard !mountPath.isEmpty else { return nil }
        let mountURL = URL(fileURLWithPath: mountPath)
        guard let uuid = (try? mountURL.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString,
              !uuid.isEmpty else {
            return nil
        }
        return FileIdentity(volumeUUID: uuid, inode: UInt64(statInfo.st_ino))
    }

    static func mapPosixError(_ code: Int32) -> ItemVisibilityError {
        switch code {
        case ENOENT, ENOTDIR:
            return .notFound
        case EACCES, EPERM:
            return .permissionDenied
        case EROFS:
            return .readOnlyVolume
        case ENOTSUP, EOPNOTSUPP, EINVAL:
            return .unsupportedFilesystem
        default:
            return .posix(code)
        }
    }
}
