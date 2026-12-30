import Foundation
import UniformTypeIdentifiers

/// 复制文件内容的大小预设选项（KB）
public enum CopyFileContentSizePreset: Int, CaseIterable, Identifiable {
    case kb500 = 512
    case mb1 = 1024
    case mb2 = 2048
    case mb5 = 5120
    case mb10 = 10240

    public var id: Int { rawValue }

    public var titleKey: String {
        switch self {
        case .kb500: return "500 KB"
        case .mb1: return "1 MB (默认)"
        case .mb2: return "2 MB"
        case .mb5: return "5 MB"
        case .mb10: return "10 MB"
        }
    }
}

/// 读取文件内容的结果
public enum FileContentReadResult: Equatable {
    case success(String)
    case notRegularFile
    case fileTooLarge(size: Int64, limit: Int64)
    case readFailed
    case binaryFile
}

/// 快速复制文件文本内容读取器
public enum FileContentReader {
    /// 复制、比较与打印共用的文件类型和大小检查。
    public static func isEligible(url: URL, maxBytes: Int64) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let size = values.fileSize else {
            return false
        }
        return Int64(size) <= maxBytes
    }

    /// 菜单与快速搜索只排除明确的二进制格式，未知类型留到实际复制时校验编码。
    public static func isEligibleForCopying(url: URL, maxBytes: Int64) -> Bool {
        guard isEligible(url: url, maxBytes: maxBytes) else { return false }
        let ext = url.pathExtension.lowercased()
        // SVG 是文本，.ts 等源码扩展名也可能被系统识别为视频。
        if ext.isEmpty || ext == "svg" || LineCounter.isSupportedFile(url) { return true }
        if ext == "svgz" || OfficeTemplate(rawValue: ext) != nil || ArchiveKind.isArchive(fileName: url.lastPathComponent) {
            return false
        }
        guard let type = UTType(filenameExtension: ext), !type.conforms(to: .text) else { return true }
        return !type.conforms(to: .image) && !type.conforms(to: .audiovisualContent)
            && !type.conforms(to: .archive) && !type.conforms(to: .pdf)
    }

    /// 读取文件内容并转换为纯文本。若包含二进制空字节或无法按文本解码则拒绝
    public static func readText(from url: URL, maxBytes: Int64) -> FileContentReadResult {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let size = values.fileSize else {
            return .notRegularFile
        }

        let fileSize = Int64(size)
        guard fileSize <= maxBytes else {
            return .fileTooLarge(size: fileSize, limit: maxBytes)
        }

        if fileSize == 0 {
            return .success("")
        }

        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            return .readFailed
        }

        return decodeText(data)
    }

    /// 供有界读取等其他文本入口复用同一编码与二进制判定。
    public static func decodeText(_ data: Data) -> FileContentReadResult {

        // 1. 检查 UTF-16 BOM (FE FF 或 FF FE)
        if (data.starts(with: [0xFE, 0xFF]) || data.starts(with: [0xFF, 0xFE])),
           let text = String(data: data, encoding: .utf16),
           !text.contains("\0") {
            return .success(text)
        }

        // 2. 无 UTF-16 BOM 时，全文任意位置包含空字符 (0x00) 都视为二进制文件
        if data.contains(0) {
            return .binaryFile
        }

        // 3. 按 UTF-8 解码
        if let text = String(data: data, encoding: .utf8) {
            return .success(text)
        }

        return .binaryFile
    }
}
