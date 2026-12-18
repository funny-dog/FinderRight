import Foundation
import Compression

/// .xz 单文件流式解压（进程内，基于系统 Compression 框架的 xz 解码器）。
///
/// macOS 不自带 xz 命令：旧实现会以「完全磁盘访问」身份执行用户可写的 /opt/homebrew/bin/xz，
/// 或调用 /usr/bin/python3——后者在未装开发者工具的机器上会弹出安装对话框。
public enum XZDecompressor {

    public enum Failure: Error, Equatable {
        case cancelled
    }

    /// - Throws: 取消时抛 `Failure.cancelled`；输入不是合法 .xz、被截断或为空时抛错（Compression 框架报 invalidData）
    public static func decompress(
        from source: URL,
        to output: FileHandle,
        chunkSize: Int = 64 * 1024,
        isCancelled: () -> Bool = { false },
        onProgress: ((FileTransferByteProgress) -> Void)? = nil
    ) throws {
        if isCancelled() { throw Failure.cancelled }
        let totalBytes = (try? FileManager.default.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.int64Value
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        var readBytes: Int64 = 0
        onProgress?(FileTransferByteProgress(completedBytes: 0, totalBytes: totalBytes))
        try withoutActuallyEscaping(isCancelled) { checkCancelled in
            let filter = try OutputFilter(.decompress, using: .lzma) { data in
                if checkCancelled() { throw Failure.cancelled }
                if let data { try output.write(contentsOf: data) }
            }
            while let chunk = try input.read(upToCount: chunkSize), !chunk.isEmpty {
                if checkCancelled() { throw Failure.cancelled }
                try filter.write(chunk)
                readBytes += Int64(chunk.count)
                onProgress?(FileTransferByteProgress(completedBytes: readBytes, totalBytes: totalBytes))
            }
            if checkCancelled() { throw Failure.cancelled }
            try filter.finalize()
        }
    }
}
