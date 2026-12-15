import Foundation
import Darwin

/// 文件在某一时刻的身份与状态，用来判断撤销时它是否还是当初那份、有没有被改过。
///
/// 使用 POSIX `lstat` 与 `getattrlistbulk` 读取：不跟随符号链接，链接本身（哪怕指向不存在的目标）也能取到，
/// 且避免大目录采集时的海量 `URL`/`NSDictionary` 桥接与逐项 `stat` 开销。
/// 跨卷移动等于复制，文件编号会变，所以必须在操作**完成后**、在新位置上取指纹。
public struct FileFingerprint: Equatable {
    public enum ValidationStatus: Equatable {
        case matched
        case missing
        case modified
    }

    public let fileNumber: UInt64
    public let device: Int
    public let isDirectory: Bool
    public let modificationDate: Date?
    /// 只对普通文件有意义；文件夹为 nil
    public let size: UInt64?
    /// 目录的直接子项，键为文件名；每项递归包含自己的子项。非目录或手工构造的浅指纹为 nil。
    public let descendants: [String: FileFingerprint]?

    private static let bulkBufferSize = 128 * 1024

    public init(fileNumber: UInt64, device: Int, isDirectory: Bool, modificationDate: Date?, size: UInt64?,
                descendants: [String: FileFingerprint]? = nil) {
        self.fileNumber = fileNumber
        self.device = device
        self.isDirectory = isDirectory
        self.modificationDate = modificationDate
        self.size = size
        self.descendants = descendants
    }

    /// 不存在、读不到属性或目录任一层无法完整读取时返回 nil
    public static func capture(_ url: URL) -> FileFingerprint? {
        capture(url, useBulk: true)
    }

    /// 供回归测试验证不支持 `getattrlistbulk` 的文件系统兼容回退路径。
    public static func captureUsingCompatibleFallback(_ url: URL) -> FileFingerprint? {
        capture(url, useBulk: false)
    }

    private static func capture(_ url: URL, useBulk: Bool) -> FileFingerprint? {
        let path = url.path
        guard let root = statFingerprint(atPath: path) else { return nil }
        guard root.isDirectory else { return root }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bulkBufferSize, alignment: 8)
        defer { buffer.deallocate() }
        guard let descendants = captureDescendants(atPath: path, buffer: buffer, bufferSize: bulkBufferSize, useBulk: useBulk) else {
            return nil
        }
        return FileFingerprint(
            fileNumber: root.fileNumber,
            device: root.device,
            isDirectory: true,
            modificationDate: root.modificationDate,
            size: nil,
            descendants: descendants
        )
    }

    /// 只读取项目本身，供存在性修订使用；真正执行撤销仍使用完整递归指纹。
    public static func captureIdentity(_ url: URL) -> FileFingerprint? {
        statFingerprint(atPath: url.path)
    }

    /// 原地流式比对磁盘状态与当前指纹：首层或任一子项不匹配时立即早退，不构造整棵临时指纹树。
    public func validateOnDisk(at url: URL) -> ValidationStatus {
        validateOnDisk(at: url, useBulk: true)
    }

    /// 供回归测试验证兼容回退路径下的流式校验行为。
    public func validateOnDiskUsingCompatibleFallback(at url: URL) -> ValidationStatus {
        validateOnDisk(at: url, useBulk: false)
    }

    private func validateOnDisk(at url: URL, useBulk: Bool) -> ValidationStatus {
        let rootPath = url.path
        guard let currentRoot = Self.statFingerprint(atPath: rootPath) else {
            return .missing
        }
        guard currentRoot.fileNumber == fileNumber,
              currentRoot.device == device,
              currentRoot.isDirectory == isDirectory,
              currentRoot.modificationDate == modificationDate,
              currentRoot.size == size else {
            return .modified
        }
        guard isDirectory else {
            return descendants == nil ? .matched : .modified
        }
        guard let expectedRootDescendants = descendants else {
            return .modified
        }

        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Self.bulkBufferSize, alignment: 8)
        defer { buffer.deallocate() }

        var stack: [(path: String, expected: [String: FileFingerprint])] = [(rootPath, expectedRootDescendants)]
        while let (dirPath, expected) = stack.popLast() {
            var matchedCount = 0
            var subdirsToCheck: [(path: String, expected: [String: FileFingerprint])] = []
            var mismatch = false

            let readOK = Self.forEachDirectoryChild(
                atPath: dirPath,
                buffer: buffer,
                bufferSize: Self.bulkBufferSize,
                useBulk: useBulk
            ) { child in
                guard let expectedChild = expected[child.name] else {
                    mismatch = true
                    return false
                }
                guard child.fileNumber == expectedChild.fileNumber,
                      child.device == expectedChild.device,
                      child.isDirectory == expectedChild.isDirectory,
                      child.modificationDate == expectedChild.modificationDate,
                      child.size == expectedChild.size else {
                    mismatch = true
                    return false
                }
                matchedCount += 1
                if child.isDirectory {
                    guard let subExpected = expectedChild.descendants else {
                        mismatch = true
                        return false
                    }
                    subdirsToCheck.append((PathFormatter.joinPath(dirPath, child.name), subExpected))
                } else if expectedChild.descendants != nil {
                    mismatch = true
                    return false
                }
                return true
            }

            if !readOK || mismatch || matchedCount != expected.count {
                return .modified
            }
            if !subdirsToCheck.isEmpty {
                stack.append(contentsOf: subdirsToCheck)
            }
        }
        return .matched
    }

    @inline(__always)
    private static func modificationDate(from ts: timespec) -> Date {
        Date(timeIntervalSince1970: Double(ts.tv_sec) + Double(ts.tv_nsec) / 1_000_000_000.0)
    }

    private static func statFingerprint(atPath path: String) -> FileFingerprint? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        let isDir = (st.st_mode & S_IFMT) == S_IFDIR
        return FileFingerprint(
            fileNumber: st.st_ino,
            device: Int(st.st_dev),
            isDirectory: isDir,
            modificationDate: modificationDate(from: st.st_mtimespec),
            size: isDir ? nil : UInt64(max(0, st.st_size)),
            descendants: nil
        )
    }

    private struct BulkChild {
        let name: String
        let fileNumber: UInt64
        let device: Int
        let isDirectory: Bool
        let modificationDate: Date
        let size: UInt64?
    }

    private static func captureDescendants(
        atPath dirPath: String,
        buffer: UnsafeMutableRawPointer,
        bufferSize: Int,
        useBulk: Bool
    ) -> [String: FileFingerprint]? {
        var result: [String: FileFingerprint] = [:]
        var pendingDirs: [(name: String, fileNumber: UInt64, device: Int, modificationDate: Date)] = []

        let readOK = forEachDirectoryChild(atPath: dirPath, buffer: buffer, bufferSize: bufferSize, useBulk: useBulk) { child in
            if child.isDirectory {
                pendingDirs.append((child.name, child.fileNumber, child.device, child.modificationDate))
            } else {
                result[child.name] = FileFingerprint(
                    fileNumber: child.fileNumber,
                    device: child.device,
                    isDirectory: false,
                    modificationDate: child.modificationDate,
                    size: child.size,
                    descendants: nil
                )
            }
            return true
        }
        guard readOK else { return nil }

        // 先完成当前目录读取并关闭目录 fd，再递归子目录，既保证只占 1 个 fd 又可安全复用同一缓冲区
        for dir in pendingDirs {
            guard let subDescendants = captureDescendants(
                atPath: PathFormatter.joinPath(dirPath, dir.name),
                buffer: buffer,
                bufferSize: bufferSize,
                useBulk: useBulk
            ) else {
                return nil
            }
            result[dir.name] = FileFingerprint(
                fileNumber: dir.fileNumber,
                device: dir.device,
                isDirectory: true,
                modificationDate: dir.modificationDate,
                size: nil,
                descendants: subDescendants
            )
        }
        return result
    }

    private static func statBulkChild(atPath dirPath: String, name: String) -> BulkChild? {
        guard let fallback = statFingerprint(atPath: PathFormatter.joinPath(dirPath, name)),
              let fallbackDate = fallback.modificationDate else {
            return nil
        }
        return BulkChild(
            name: name,
            fileNumber: fallback.fileNumber,
            device: fallback.device,
            isDirectory: fallback.isDirectory,
            modificationDate: fallbackDate,
            size: fallback.size
        )
    }

    @inline(__always)
    private static func isBulkUnsupportedError(_ code: Int32) -> Bool {
        code == ENOTSUP || code == EOPNOTSUPP || code == ENOSYS || code == EINVAL
    }

    /// 优先使用 `getattrlistbulk` 批量读取目录直接子项（本地 APFS 快路径）；
    /// 若目标卷不支持 `getattrlistbulk`（首批返回 `ENOTSUP`/`ENOSYS`/`EINVAL`），自动在同一个 `O_NOFOLLOW` fd 上
    /// 回退到 `fdopendir`/`readdir` + `lstat` 兼容路径；权限错误、I/O 错误或读取不完整时均返回 `false`。
    private static func forEachDirectoryChild(
        atPath dirPath: String,
        buffer: UnsafeMutableRawPointer,
        bufferSize: Int,
        useBulk: Bool,
        body: (BulkChild) -> Bool
    ) -> Bool {
        let fd = open(dirPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        var fdOwnedByDirStream = false
        defer {
            if !fdOwnedByDirStream {
                close(fd)
            }
        }

        if useBulk {
            var attrList = attrlist()
            attrList.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
            // 按 <sys/attr.h> 位掩码升序设置：
            // RETURNED_ATTRS -> NAME -> DEVID -> OBJTYPE -> MODTIME -> FILEID ; fileattr: DATALENGTH
            attrList.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
                | attrgroup_t(ATTR_CMN_NAME)
                | attrgroup_t(ATTR_CMN_DEVID)
                | attrgroup_t(ATTR_CMN_OBJTYPE)
                | attrgroup_t(ATTR_CMN_MODTIME)
                | attrgroup_t(ATTR_CMN_FILEID)
            attrList.fileattr = attrgroup_t(ATTR_FILE_DATALENGTH)

            var emittedAny = false

            while true {
                let count = withUnsafeMutablePointer(to: &attrList) { listPtr in
                    getattrlistbulk(fd, listPtr, buffer, bufferSize, 0)
                }
                if count == 0 { return true }
                if count < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    if !emittedAny && isBulkUnsupportedError(err) {
                        break
                    }
                    return false
                }

                emittedAny = true
                var cursor = buffer
                for _ in 0..<count {
                    let entryLength = Int(cursor.loadUnaligned(as: UInt32.self))
                    guard entryLength > 0 else { return false }
                    var field = cursor.advanced(by: MemoryLayout<UInt32>.size)
                    let returned = field.loadUnaligned(as: attribute_set_t.self)
                    field = field.advanced(by: MemoryLayout<attribute_set_t>.size)

                    var name = ""
                    if returned.commonattr & attrgroup_t(ATTR_CMN_NAME) != 0 {
                        let ref = field.loadUnaligned(as: attrreference_t.self)
                        let namePtr = field.advanced(by: Int(ref.attr_dataoffset))
                            .assumingMemoryBound(to: CChar.self)
                        name = String(cString: namePtr)
                        field = field.advanced(by: MemoryLayout<attrreference_t>.size)
                    }

                    var hasDev = false
                    var device: dev_t = 0
                    if returned.commonattr & attrgroup_t(ATTR_CMN_DEVID) != 0 {
                        device = field.loadUnaligned(as: dev_t.self)
                        hasDev = true
                        field = field.advanced(by: MemoryLayout<dev_t>.size)
                    }

                    var hasObjType = false
                    var objectType: UInt32 = 0
                    if returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 {
                        objectType = field.loadUnaligned(as: UInt32.self)
                        hasObjType = true
                        field = field.advanced(by: MemoryLayout<fsobj_type_t>.size)
                    }

                    var hasModTime = false
                    var modTime = timespec()
                    if returned.commonattr & attrgroup_t(ATTR_CMN_MODTIME) != 0 {
                        modTime = field.loadUnaligned(as: timespec.self)
                        hasModTime = true
                        field = field.advanced(by: MemoryLayout<timespec>.size)
                    }

                    var hasFileId = false
                    var fileId: UInt64 = 0
                    if returned.commonattr & attrgroup_t(ATTR_CMN_FILEID) != 0 {
                        fileId = field.loadUnaligned(as: UInt64.self)
                        hasFileId = true
                        field = field.advanced(by: MemoryLayout<UInt64>.size)
                    }

                    var dataLength: off_t?
                    if returned.fileattr & attrgroup_t(ATTR_FILE_DATALENGTH) != 0 {
                        dataLength = field.loadUnaligned(as: off_t.self)
                        field = field.advanced(by: MemoryLayout<off_t>.size)
                    }

                    if !name.isEmpty, name != ".", name != ".." {
                        let isDir = hasObjType && objectType == UInt32(VDIR.rawValue)
                        let child: BulkChild
                        if hasDev && hasObjType && hasModTime && hasFileId && (isDir || dataLength != nil) {
                            child = BulkChild(
                                name: name,
                                fileNumber: fileId,
                                device: Int(device),
                                isDirectory: isDir,
                                modificationDate: modificationDate(from: modTime),
                                size: isDir ? nil : UInt64(max(0, dataLength ?? 0))
                            )
                        } else {
                            // 极少数特殊文件（如 FIFO / Socket 或缺省属性文件系统）退回 lstat 保证完全一致
                            guard let fallbackChild = statBulkChild(atPath: dirPath, name: name) else {
                                return false
                            }
                            child = fallbackChild
                        }
                        if !body(child) {
                            return true
                        }
                    }
                    cursor = cursor.advanced(by: entryLength)
                }
            }
        }

        // 兼容回退路径（不支持 getattrlistbulk 的网络盘/FUSE/外置卷）：使用 fdopendir + readdir + lstat
        _ = lseek(fd, 0, SEEK_SET)
        guard let dir = fdopendir(fd) else { return false }
        fdOwnedByDirStream = true
        defer { closedir(dir) }

        while true {
            errno = 0
            guard let entryPtr = readdir(dir) else {
                return errno == 0
            }
            var entry = entryPtr.pointee
            let name = withUnsafePointer(to: &entry.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(entry.d_namlen) + 1) { cStr in
                    String(cString: cStr)
                }
            }
            if name.isEmpty || name == "." || name == ".." { continue }
            guard let child = statBulkChild(atPath: dirPath, name: name) else {
                return false
            }
            if !body(child) {
                return true
            }
        }
    }

    /// 编号、设备、类型、修改时间一致才算同一份未改动的项目；普通文件另比大小。
    /// 目录递归比较所有子项；任一层读不到时 capture 返回 nil，撤销会跳过而不是移动整棵目录。
    public func matches(_ other: FileFingerprint) -> Bool {
        fileNumber == other.fileNumber && device == other.device && isDirectory == other.isDirectory
            && modificationDate == other.modificationDate && size == other.size
            && descendants == other.descendants
    }

    /// 只比编号与设备：是不是同一个项目，不管内容改没改。
    /// 用来区分「被移走 / 删掉后原路径换成了别的项目」与「还在原处只是被改过」
    public func isSameItem(as other: FileFingerprint) -> Bool {
        fileNumber == other.fileNumber && device == other.device
    }
}

/// 操作完成时访达「编辑 → 撤销」项的样子。之后访达每做一次可撤销操作，标题都会变；
/// 撤销后又回到原来的标题。⌘Z 时与它比较，即可判断 FinderRight 的操作是不是最近的那次。
public struct FinderUndoSnapshot: Equatable {
    public let title: String
    public let enabled: Bool

    public init(title: String, enabled: Bool) {
        self.title = title
        self.enabled = enabled
    }
}

/// FinderRight 最近一次可撤销操作的完整记录（只存内存）。
public struct UndoRecord: Equatable {

    public enum Kind: String, Codable {
        case move, copy, cut, paste, createFile, compress, decompress, symlink, convertImage, scaleImage, rename
    }

    public struct Item: Equatable {
        /// 操作后项目所在位置
        public let current: URL
        /// 操作前的位置；只有移动类（move / paste）有，撤销时移回这里
        public let original: URL?
        /// 操作完成时在 current 上取的指纹
        public let fingerprint: FileFingerprint

        public init(current: URL, original: URL?, fingerprint: FileFingerprint) {
            self.current = current
            self.original = original
            self.fingerprint = fingerprint
        }
    }

    public let kind: Kind
    /// 显示用名称：移动 / 复制 / 粘贴为目标文件夹名，新建 / 压缩 / 解压为产物名，剪切为空
    public let name: String
    public let items: [Item]
    /// 剪切专用：这次剪切之前的完整剪切队列，撤销时原样写回
    public let cutQueueBefore: [String]?
    /// 操作完成时读到的访达撤销项；读不到（未授权等）时为 nil，此时 ⌘Z 一律交还访达
    public let finderSnapshot: FinderUndoSnapshot?
    /// 显示用项数；剪切没有 items（不动文件），由登记方给出本次新增的项数
    public var displayCount: Int?
    /// 所属批量任务的稳定唯一标识；供「撤销本批」按身份原子领取，避免误撤销其他批次
    public let batchId: UUID?

    public init(kind: Kind, name: String, items: [Item], cutQueueBefore: [String]?,
                finderSnapshot: FinderUndoSnapshot?, displayCount: Int? = nil, batchId: UUID? = nil) {
        self.kind = kind
        self.name = name
        self.items = items
        self.cutQueueBefore = cutQueueBefore
        self.finderSnapshot = finderSnapshot
        self.displayCount = displayCount
        self.batchId = batchId
    }

    public var count: Int { displayCount ?? items.count }

    /// 撤销方式：移动类移回原处，其余（复制品、新建的文件、压缩包、解压产物、符号链接）送进废纸篓
    public var restoresByMoving: Bool {
        kind == .move || kind == .paste || kind == .rename
    }

    /// 去掉已经不在原处的项（被移进废纸篓、删除、改名或挪走）后的记录；没有可撤销的内容时返回 nil。
    /// 原处只是被改过的项保留，撤销时照常跳过并说明原因。
    ///
    /// - cutQueue: 当前剪切队列，须已剔除不存在的路径；只用于剪切记录。
    ///   剪切新增的项都已不在队列里时，撤销剪切不会再改变什么，记录作废
    /// - locate: 读取路径上项目的浅身份指纹（默认 `FileFingerprint.captureIdentity`）
    public func pruningRemovedItems(cutQueue: [String],
                                    locate: (URL) -> FileFingerprint? = FileFingerprint.captureIdentity) -> UndoRecord? {
        if kind == .cut {
            let before = cutQueueBefore ?? []
            let beforeSet = Set(before)
            let addedCount = cutQueue.reduce(into: 0) { count, path in
                if !beforeSet.contains(path) { count += 1 }
            }
            guard addedCount > 0 else { return nil }
            // 之前就在队列里、后来被移走的项也不能在撤销时被写回队列
            let currentSet = Set(cutQueue)
            let keptBefore = before.filter { currentSet.contains($0) }
            return UndoRecord(kind: kind, name: name, items: items, cutQueueBefore: keptBefore,
                              finderSnapshot: finderSnapshot, displayCount: addedCount, batchId: batchId)
        }
        let kept = items.filter { item in
            locate(item.current).map { $0.isSameItem(as: item.fingerprint) } ?? false
        }
        guard !kept.isEmpty else { return nil }
        guard kept.count != items.count else { return self }
        return UndoRecord(kind: kind, name: name, items: kept, cutQueueBefore: cutQueueBefore,
                          finderSnapshot: finderSnapshot, displayCount: displayCount, batchId: batchId)
    }
}
