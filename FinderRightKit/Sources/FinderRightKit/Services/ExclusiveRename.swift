import Foundation

/// 以 RENAME_EXCL 原子改名到第一个未被占用的候选名：查重与改名之间不存在覆盖窗口。
/// 压缩产物（ZipCompressor）、解压产物（ExtractedOutput）、批量重命名与撤销共用。
public enum ExclusiveRename {

    public struct Failure: LocalizedError {
        public let message: String
        public let isDestinationExists: Bool
        public var errorDescription: String? { message }

        public init(message: String, isDestinationExists: Bool = false) {
            self.message = message
            self.isDestinationExists = isDestinationExists
        }
    }

    /// 两阶段改名/撤销回滚的结果。
    public enum RollbackOutcome: Equatable {
        /// 已安全恢复回原路径
        case restoredOriginal
        /// 原路径已被占用，已安全恢复到同目录的可见编号路径
        case relocated(URL)
        /// 回滚也失败，文件仍留在隐藏临时路径
        case failed(tempURL: URL, errorMessage: String)
    }

    /// 原子无覆盖移动到指定精确路径；跨卷或文件系统不支持 `RENAME_EXCL` 时退回「先检查不存在再移动」。
    public static func moveWithoutOverwriting(_ source: URL, to destination: URL,
                                              fileManager: FileManager = .default) throws {
        if fileManager === FileManager.default {
            if renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 {
                return
            }
            let err = errno
            switch err {
            case EEXIST, ENOTEMPTY:
                throw Failure(message: String(cString: strerror(err)), isDestinationExists: true)
            case ENOTSUP, EINVAL, EXDEV:
                break
            default:
                throw Failure(message: String(cString: strerror(err)))
            }
        }
        // attributesOfItem 不跟随符号链接，悬空链接也能正确检测为已存在，避免冲突覆盖
        guard (try? fileManager.attributesOfItem(atPath: destination.path)) == nil else {
            throw Failure(message: String(cString: strerror(EEXIST)), isDestinationExists: true)
        }
        do {
            try fileManager.moveItem(at: source, to: destination)
        } catch {
            let nsError = error as NSError
            let isExists = (nsError.domain == NSCocoaErrorDomain && nsError.code == CocoaError.fileWriteFileExists.rawValue)
                || (nsError.domain == NSPOSIXErrorDomain && (nsError.code == Int(EEXIST) || nsError.code == Int(ENOTEMPTY)))
            throw Failure(message: error.localizedDescription, isDestinationExists: isExists)
        }
    }

    /// - Parameter name: 第 n 次尝试的文件名（n 从 0 开始）
    @discardableResult
    public static func move(_ source: URL, into directory: URL,
                            fileManager: FileManager = .default,
                            name: (Int) -> String) throws -> URL {
        for n in 0..<10_000 {
            let candidate = directory.appendingPathComponent(name(n))
            do {
                try moveWithoutOverwriting(source, to: candidate, fileManager: fileManager)
                return candidate
            } catch let failure as Failure where failure.isDestinationExists {
                continue
            }
        }
        throw Failure(message: NSLocalizedString("可用文件名已耗尽", comment: ""))
    }

    /// 将项目原子暂存到同目录隐藏临时名（`.<prefix>-<UUID>`），供两阶段改名与撤销共用。
    @discardableResult
    public static func stage(_ source: URL, prefix: String, fileManager: FileManager = .default) throws -> URL {
        let directory = source.deletingLastPathComponent()
        let token = UUID().uuidString
        return try move(source, into: directory, fileManager: fileManager) { n in
            n == 0 ? ".\(prefix)-\(token)" : ".\(prefix)-\(token)-\(n)"
        }
    }

    /// 原子移动到目录中的首选名；若目标已存在则按 `UniqueName` 规则追加编号（普通非包目录保留全名）。
    @discardableResult
    public static func moveWithConflictResolution(_ source: URL, into directory: URL,
                                                  preferredName: String, isDirectory: Bool,
                                                  fileManager: FileManager = .default) throws -> URL {
        let (base, ext) = UniqueName.splitName(preferredName, isDirectory: isDirectory)
        return try move(source, into: directory, fileManager: fileManager) { n in
            n == 0 ? preferredName : UniqueName.candidateName(baseName: base, ext: ext, counter: n)
        }
    }

    /// 将暂存的临时文件安全回滚到原路径；原路径被占用时落到同目录可见编号名，绝不覆盖，回滚失败保留原临时路径。
    public static func rollbackStaged(_ temp: URL, to original: URL, isDirectory: Bool,
                                      fileManager: FileManager = .default) -> RollbackOutcome {
        let directory = original.deletingLastPathComponent()
        let preferredName = original.lastPathComponent
        do {
            let restored = try moveWithConflictResolution(
                temp, into: directory, preferredName: preferredName, isDirectory: isDirectory, fileManager: fileManager
            )
            if restored.standardizedFileURL == original.standardizedFileURL {
                return .restoredOriginal
            }
            return .relocated(restored)
        } catch {
            return .failed(tempURL: temp, errorMessage: error.localizedDescription)
        }
    }

    /// 格式化两阶段改名/撤销回滚异常的用户可读说明（含实际路径与手动恢复提示）。
    public static func rollbackFailureDescription(cause: String, rollback: RollbackOutcome,
                                                  localize: (String) -> String) -> String {
        switch rollback {
        case .restoredOriginal:
            return cause
        case .relocated(let restoredURL):
            return String(format: localize("%@（原位置已被占用，文件已安全恢复到“%@”）"),
                          cause, restoredURL.path)
        case .failed(let tempURL, let rollbackError):
            return String(format: localize("%@（恢复失败：%@；文件暂存于隐藏临时路径“%@”，请在访达按 ⇧⌘. 显示隐藏文件后手动改回原名）"),
                          cause, rollbackError, tempURL.path)
        }
    }
}
