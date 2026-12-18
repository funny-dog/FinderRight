import Foundation
import Darwin

/// 单项复制 / 移动 / 解压的实时字节进度快照。
public struct FileTransferByteProgress: Equatable {
    /// 当前项已处理字节数
    public let completedBytes: Int64
    /// 当前项预计总字节数（未知时为 nil；空文件或空目录为 0）
    public let totalBytes: Int64?

    public init(completedBytes: Int64, totalBytes: Int64?) {
        self.completedBytes = max(0, completedBytes)
        self.totalBytes = totalBytes.map { max(0, $0) }
    }

    /// 0...1 进度比例（仅 totalBytes > 0 时有效）
    public var fractionCompleted: Double? {
        guard let totalBytes, totalBytes > 0 else { return nil }
        return min(1.0, max(0.0, Double(completedBytes) / Double(totalBytes)))
    }
}

/// 可控的文件 / 目录复制与移动执行器。
///
/// - 同卷移动：优先使用 `renamex_np(RENAME_EXCL)` 原子重命名，零拷贝瞬间完成；
/// - 跨卷移动（`st_dev` 不同或 `EXDEV`）：先在目标卷暂存目录分块复制，全部完成并确认未取消后再原子落位并删除源文件；
///   中途取消或出错时仅清理未完成的暂存产物，**绝不删除或改动源文件**；
/// - 复制（单文件 / 符号链接 / 递归目录）：在目标目录同卷暂存目录分块流式写入，每块前后检查取消标志并回调字节进度，
///   取消后立即清理未完成半成品，正常完成后原子落位并保留权限、时间戳与扩展属性。
public enum FileTransferExecutor {

    public enum Failure: Error, LocalizedError, Equatable {
        case cancelled
        case unsupportedFileType(String)
        case failed(String)

        public var errorDescription: String? {
            switch self {
            case .cancelled:
                return NSLocalizedString("操作已取消", comment: "transfer")
            case .unsupportedFileType(let name):
                return String(format: NSLocalizedString("不支持复制特殊文件类型：%@", comment: "transfer"), name)
            case .failed(let message):
                return message
            }
        }
    }

    /// 默认分块大小：1 MiB。兼顾高顺序吞吐与毫秒级取消响应。
    public static let defaultChunkSize = 1024 * 1024

    /// 暂存阶段延迟恢复的用户锁定标记，避免阻塞原子改名、取消清理或失败回滚。
    private static let deferredBSDFlags = UInt32(UF_IMMUTABLE | UF_APPEND)

    private struct PendingDirectoryMetadata {
        let sourcePath: String
        let destinationPath: String
        let relativePath: String
        let statInfo: stat
    }

    private struct PendingBSDFlags {
        let relativePath: String
        let flags: UInt32
    }

    /// 将单个文件、符号链接或目录可控地复制或移动到 `destDir`。
    /// - Returns: 最终在 `destDir` 落盘的真实 URL（重名时按 `UniqueName` 规则自动编号）。
    @discardableResult
    public static func transferItem(
        from sourceURL: URL,
        into destDir: URL,
        mode: FileTransferCheck.Mode,
        chunkSize: Int = defaultChunkSize,
        fileManager: FileManager = .default,
        scratchRegistry: ScratchDirectoryRegistry = ScratchDirectoryRegistry(),
        forceCrossVolumeMove: Bool = false,
        isCancelled: () -> Bool = { false },
        onProgress: ((FileTransferByteProgress) -> Void)? = nil
    ) throws -> URL {
        if isCancelled() { throw Failure.cancelled }

        var srcStat = stat()
        guard lstat(sourceURL.path, &srcStat) == 0 else {
            throw Failure.failed(posixMessage(errno))
        }

        let fileType = srcStat.st_mode & S_IFMT
        guard fileType == S_IFREG || fileType == S_IFDIR || fileType == S_IFLNK else {
            throw Failure.unsupportedFileType(sourceURL.lastPathComponent)
        }

        let (baseName, ext) = UniqueName.splitName(for: sourceURL, fileManager: fileManager)
        let candidateName: (Int) -> String = { n in
            UniqueName.candidateName(baseName: baseName, ext: ext, counter: n)
        }

        // 同卷移动优先走原子改名，不额外占用目标盘空间
        if mode == .move && !forceCrossVolumeMove {
            var dstDirStat = stat()
            if stat(destDir.path, &dstDirStat) == 0, srcStat.st_dev == dstDirStat.st_dev {
                if let moved = try trySameVolumeAtomicMove(
                    sourceURL,
                    into: destDir,
                    fileManager: fileManager,
                    candidateName: candidateName
                ) {
                    if fileType == S_IFREG {
                        let size = Int64(srcStat.st_size)
                        onProgress?(FileTransferByteProgress(completedBytes: size, totalBytes: size))
                    }
                    return moved
                }
            }
        }

        // 分块复制路径（覆盖所有复制与跨卷移动）
        let totalBytes = try computeTotalBytes(
            at: sourceURL,
            initialStat: srcStat,
            isCancelled: isCancelled
        )
        if isCancelled() { throw Failure.cancelled }
        onProgress?(FileTransferByteProgress(completedBytes: 0, totalBytes: totalBytes))

        let scratch: URL
        do {
            scratch = try scratchRegistry.makeScratchDirectory(in: destDir)
        } catch {
            throw Failure.failed(error.localizedDescription)
        }
        defer { scratchRegistry.remove(scratch) }

        let stagedURL = scratch.appendingPathComponent("payload", isDirectory: fileType == S_IFDIR)
        let effectiveChunkSize = max(4 * 1024, chunkSize)
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: effectiveChunkSize, alignment: 8)
        defer { buffer.deallocate() }

        var copiedBytes: Int64 = 0
        var pendingDirMetadata: [PendingDirectoryMetadata] = []
        var pendingBSDFlags: [PendingBSDFlags] = []

        try copyNode(
            from: sourceURL,
            to: stagedURL,
            relativePath: "",
            precomputedStat: srcStat,
            buffer: buffer,
            bufferSize: effectiveChunkSize,
            totalBytes: totalBytes,
            copiedBytes: &copiedBytes,
            pendingDirMetadata: &pendingDirMetadata,
            pendingBSDFlags: &pendingBSDFlags,
            fileManager: fileManager,
            isCancelled: isCancelled,
            onProgress: onProgress
        )

        if isCancelled() { throw Failure.cancelled }

        // `copyNode` 按后序追加目录（深层子目录在前、根目录在最后），直接正序遍历即可严格自底向上恢复；
        // 根目录元数据中的扩展属性/ACL 在原子改名前复制（此时源文件仍在），但写权限与锁定标记延后到落盘后恢复，
        // 避免只读根目录（如 0555）或锁定文件/目录触发 renamex_np 的 EACCES / EPERM。
        var rootDirMetadata: PendingDirectoryMetadata?
        for entry in pendingDirMetadata {
            if isCancelled() { throw Failure.cancelled }
            if entry.relativePath.isEmpty {
                rootDirMetadata = entry
                applyDirectoryMetadata(from: entry.sourcePath, to: entry.destinationPath, statInfo: entry.statInfo)
                if (entry.statInfo.st_flags & deferredBSDFlags) != 0 {
                    _ = lchflags(entry.destinationPath, entry.statInfo.st_flags & ~deferredBSDFlags)
                }
                if (entry.statInfo.st_mode & 0o700) != 0o700 {
                    _ = chmod(entry.destinationPath, (entry.statInfo.st_mode & 0o7777) | 0o700)
                }
            } else {
                applyDirectoryMetadata(from: entry.sourcePath, to: entry.destinationPath, statInfo: entry.statInfo)
                if (entry.statInfo.st_flags & deferredBSDFlags) != 0 {
                    _ = lchflags(entry.destinationPath, entry.statInfo.st_flags & ~deferredBSDFlags)
                    pendingBSDFlags.append(PendingBSDFlags(relativePath: entry.relativePath, flags: entry.statInfo.st_flags))
                }
            }
        }

        if isCancelled() { throw Failure.cancelled }

        let placedURL: URL
        do {
            placedURL = try ExclusiveRename.move(
                stagedURL,
                into: destDir,
                fileManager: fileManager,
                name: candidateName
            )
        } catch {
            throw Failure.failed(error.localizedDescription)
        }

        // 跨卷移动：仅在目标已完整落盘后才删除源文件；删除失败时可靠移除新副本（含只读子目录）保持原状
        if mode == .move {
            do {
                try fileManager.removeItem(at: sourceURL)
            } catch {
                ScratchDirectoryRegistry.removeItemReliably(at: placedURL)
                throw Failure.failed(error.localizedDescription)
            }
        }

        // 落盘且跨卷删源成功后，按后序恢复延迟的锁定标记与根目录精确权限/时间戳
        for item in pendingBSDFlags {
            let targetPath = item.relativePath.isEmpty
                ? placedURL.path
                : placedURL.appendingPathComponent(item.relativePath).path
            _ = lchflags(targetPath, item.flags)
        }
        if let rootDir = rootDirMetadata {
            _ = chmod(placedURL.path, rootDir.statInfo.st_mode & 0o7777)
            var times = [rootDir.statInfo.st_atimespec, rootDir.statInfo.st_mtimespec]
            _ = utimensat(AT_FDCWD, placedURL.path, &times, AT_SYMLINK_NOFOLLOW)
            if (rootDir.statInfo.st_flags & deferredBSDFlags) != 0 {
                _ = lchflags(placedURL.path, rootDir.statInfo.st_flags)
            }
        }

        if let totalBytes, copiedBytes < totalBytes {
            onProgress?(FileTransferByteProgress(completedBytes: copiedBytes, totalBytes: copiedBytes))
        }
        return placedURL
    }

    // MARK: - 同卷原子移动

    /// 返回 nil 表示文件系统报 EXDEV（跨卷），应回退到分块复制+删源。
    private static func trySameVolumeAtomicMove(
        _ source: URL,
        into directory: URL,
        fileManager: FileManager,
        candidateName: (Int) -> String
    ) throws -> URL? {
        for n in 0..<10_000 {
            let candidate = directory.appendingPathComponent(candidateName(n))
            if fileManager === FileManager.default {
                if renamex_np(source.path, candidate.path, UInt32(RENAME_EXCL)) == 0 {
                    return candidate
                }
                let err = errno
                switch err {
                case EEXIST, ENOTEMPTY:
                    continue
                case EXDEV:
                    return nil
                case ENOTSUP, EINVAL:
                    if UniqueName.itemExists(atPath: candidate.path) {
                        continue
                    }
                    if rename(source.path, candidate.path) == 0 {
                        return candidate
                    }
                    let renameErr = errno
                    if renameErr == EXDEV { return nil }
                    if renameErr == EEXIST || renameErr == ENOTEMPTY { continue }
                    throw Failure.failed(posixMessage(renameErr))
                default:
                    throw Failure.failed(posixMessage(err))
                }
            } else {
                if UniqueName.itemExists(atPath: candidate.path) {
                    continue
                }
                do {
                    try fileManager.moveItem(at: source, to: candidate)
                    return candidate
                } catch {
                    let nsError = error as NSError
                    let isExists = (nsError.domain == NSCocoaErrorDomain && nsError.code == CocoaError.fileWriteFileExists.rawValue)
                        || (nsError.domain == NSPOSIXErrorDomain && (nsError.code == Int(EEXIST) || nsError.code == Int(ENOTEMPTY)))
                    if isExists { continue }
                    throw Failure.failed(error.localizedDescription)
                }
            }
        }
        throw Failure.failed(NSLocalizedString("可用文件名已耗尽", comment: ""))
    }

    // MARK: - 总字节数预估（不跟随符号链接）

    private static func computeTotalBytes(
        at url: URL,
        initialStat: stat,
        isCancelled: () -> Bool
    ) throws -> Int64? {
        let type = initialStat.st_mode & S_IFMT
        if type == S_IFREG {
            return Int64(initialStat.st_size)
        }
        if type == S_IFLNK {
            return 0
        }
        guard type == S_IFDIR else { return nil }

        var total: Int64 = 0
        var stack: [URL] = [url]
        while let dir = stack.popLast() {
            if isCancelled() { throw Failure.cancelled }
            guard let names = try? DirectoryEntries.names(in: dir) else {
                // 预扫描遇到不可读子目录时不提前失败，交由实际复制阶段报出精确错误
                return nil
            }
            for name in names {
                if isCancelled() { throw Failure.cancelled }
                let child = dir.appendingPathComponent(name)
                var st = stat()
                guard lstat(child.path, &st) == 0 else { return nil }
                switch st.st_mode & S_IFMT {
                case S_IFREG:
                    total += Int64(st.st_size)
                case S_IFDIR:
                    stack.append(child)
                default:
                    break
                }
            }
        }
        return total
    }

    // MARK: - 递归节点复制

    private static func copyNode(
        from source: URL,
        to destination: URL,
        relativePath: String,
        precomputedStat: stat? = nil,
        buffer: UnsafeMutableRawPointer,
        bufferSize: Int,
        totalBytes: Int64?,
        copiedBytes: inout Int64,
        pendingDirMetadata: inout [PendingDirectoryMetadata],
        pendingBSDFlags: inout [PendingBSDFlags],
        fileManager: FileManager,
        isCancelled: () -> Bool,
        onProgress: ((FileTransferByteProgress) -> Void)?
    ) throws {
        if isCancelled() { throw Failure.cancelled }

        var st = stat()
        if let precomputedStat {
            st = precomputedStat
        } else {
            guard lstat(source.path, &st) == 0 else {
                throw Failure.failed(posixMessage(errno))
            }
        }

        switch st.st_mode & S_IFMT {
        case S_IFREG:
            try copyRegularFile(
                from: source,
                to: destination,
                relativePath: relativePath,
                statInfo: st,
                buffer: buffer,
                bufferSize: bufferSize,
                totalBytes: totalBytes,
                copiedBytes: &copiedBytes,
                pendingBSDFlags: &pendingBSDFlags,
                isCancelled: isCancelled,
                onProgress: onProgress
            )

        case S_IFLNK:
            try copySymlink(
                from: source,
                to: destination,
                relativePath: relativePath,
                statInfo: st,
                pendingBSDFlags: &pendingBSDFlags,
                fileManager: fileManager
            )

        case S_IFDIR:
            guard mkdir(destination.path, 0o700) == 0 else {
                throw Failure.failed(posixMessage(errno))
            }
            let names: [String]
            do {
                names = try DirectoryEntries.names(in: source)
            } catch {
                throw Failure.failed(error.localizedDescription)
            }
            for name in names {
                if isCancelled() { throw Failure.cancelled }
                let childRelative = relativePath.isEmpty ? name : "\(relativePath)/\(name)"
                try copyNode(
                    from: source.appendingPathComponent(name),
                    to: destination.appendingPathComponent(name),
                    relativePath: childRelative,
                    buffer: buffer,
                    bufferSize: bufferSize,
                    totalBytes: totalBytes,
                    copiedBytes: &copiedBytes,
                    pendingDirMetadata: &pendingDirMetadata,
                    pendingBSDFlags: &pendingBSDFlags,
                    fileManager: fileManager,
                    isCancelled: isCancelled,
                    onProgress: onProgress
                )
            }
            pendingDirMetadata.append(
                PendingDirectoryMetadata(
                    sourcePath: source.path,
                    destinationPath: destination.path,
                    relativePath: relativePath,
                    statInfo: st
                )
            )

        default:
            throw Failure.unsupportedFileType(source.lastPathComponent)
        }
    }

    private static func copyRegularFile(
        from source: URL,
        to destination: URL,
        relativePath: String,
        statInfo: stat,
        buffer: UnsafeMutableRawPointer,
        bufferSize: Int,
        totalBytes: Int64?,
        copiedBytes: inout Int64,
        pendingBSDFlags: inout [PendingBSDFlags],
        isCancelled: () -> Bool,
        onProgress: ((FileTransferByteProgress) -> Void)?
    ) throws {
        let srcFD = open(source.path, O_RDONLY | O_NOFOLLOW)
        guard srcFD >= 0 else {
            throw Failure.failed(posixMessage(errno))
        }
        defer { _ = close(srcFD) }

        let dstFD = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard dstFD >= 0 else {
            throw Failure.failed(posixMessage(errno))
        }
        var dstClosed = false
        defer { if !dstClosed { _ = close(dstFD) } }

        while true {
            if isCancelled() { throw Failure.cancelled }
            let readCount = read(srcFD, buffer, bufferSize)
            if readCount < 0 {
                if errno == EINTR { continue }
                throw Failure.failed(posixMessage(errno))
            }
            if readCount == 0 {
                break
            }

            var writtenTotal = 0
            while writtenTotal < readCount {
                if isCancelled() { throw Failure.cancelled }
                let written = write(dstFD, buffer.advanced(by: writtenTotal), readCount - writtenTotal)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw Failure.failed(posixMessage(errno))
                }
                if written == 0 {
                    throw Failure.failed(posixMessage(EIO))
                }
                writtenTotal += written
            }

            copiedBytes += Int64(readCount)
            onProgress?(FileTransferByteProgress(completedBytes: copiedBytes, totalBytes: totalBytes))
        }

        if isCancelled() { throw Failure.cancelled }

        // 保留扩展属性、ACL、权限与时间戳；对不支持 xattr/ACL 的外置卷（如 exFAT/FAT32）退回基础权限与时间戳
        if fcopyfile(srcFD, dstFD, nil, copyfile_flags_t(COPYFILE_METADATA)) != 0 {
            _ = fchmod(dstFD, statInfo.st_mode & 0o7777)
            var times = [statInfo.st_atimespec, statInfo.st_mtimespec]
            _ = futimens(dstFD, &times)
        }
        if (statInfo.st_flags & deferredBSDFlags) != 0 {
            _ = fchflags(dstFD, statInfo.st_flags & ~deferredBSDFlags)
            pendingBSDFlags.append(PendingBSDFlags(relativePath: relativePath, flags: statInfo.st_flags))
        }

        dstClosed = true
        if close(dstFD) != 0 {
            throw Failure.failed(posixMessage(errno))
        }
    }

    private static func copySymlink(
        from source: URL,
        to destination: URL,
        relativePath: String,
        statInfo: stat,
        pendingBSDFlags: inout [PendingBSDFlags],
        fileManager: FileManager
    ) throws {
        do {
            let target = try fileManager.destinationOfSymbolicLink(atPath: source.path)
            try fileManager.createSymbolicLink(atPath: destination.path, withDestinationPath: target)
        } catch {
            throw Failure.failed(error.localizedDescription)
        }
        var times = [statInfo.st_atimespec, statInfo.st_mtimespec]
        _ = utimensat(AT_FDCWD, destination.path, &times, AT_SYMLINK_NOFOLLOW)
        if (statInfo.st_flags & deferredBSDFlags) != 0 {
            pendingBSDFlags.append(PendingBSDFlags(relativePath: relativePath, flags: statInfo.st_flags))
        }
    }

    private static func applyDirectoryMetadata(from sourcePath: String, to destinationPath: String, statInfo: stat) {
        if copyfile(sourcePath, destinationPath, nil, copyfile_flags_t(COPYFILE_METADATA | COPYFILE_NOFOLLOW)) != 0 {
            _ = chmod(destinationPath, statInfo.st_mode & 0o7777)
            var times = [statInfo.st_atimespec, statInfo.st_mtimespec]
            _ = utimensat(AT_FDCWD, destinationPath, &times, AT_SYMLINK_NOFOLLOW)
        }
    }

    private static func posixMessage(_ code: Int32) -> String {
        String(cString: strerror(code))
    }
}
