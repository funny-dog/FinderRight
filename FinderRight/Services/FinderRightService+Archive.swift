import Foundation
import AppKit
import FinderRightKit

private func L(_ key: String) -> String { NSLocalizedString(key, comment: "notification") }

// MARK: - 压缩 / 解压

extension FinderRightService {

    func compressZip(_ req: IPCRequest) -> IPCResponse {
        guard let items = req.payload["items"]?.stringArrayValue, let first = items.first else {
            return IPCResponse(id: req.id, success: false, message: "compressZip 参数缺失")
        }
        let dir = URL(fileURLWithPath: first).deletingLastPathComponent()
        let name = items.count == 1
            ? UniqueName.splitName(for: URL(fileURLWithPath: first)).baseName
            : "Archive"
        let itemURLs = items.map { URL(fileURLWithPath: $0) }

        // 异步派发到归档专用队列，IPC 立即返回「已受理」。最终文件名在任务完成时才原子确定
        // （见 ZipCompressor），排队中的同名压缩任务不会互相覆盖
        let subject = Self.subject(forPaths: items)
        guard Self.runGuarded(on: Self.archiveQueue, work: { [weak self] in
            do {
                let zip = try ZipCompressor.compress(items: itemURLs, into: dir, baseName: name)
                self?.registerUndo(.compress, name: zip.lastPathComponent, items: [(zip, nil)])
                DispatchQueue.main.async {
                    NSWorkspace.shared.activateFileViewerSelecting([zip])
                }
                self?.serviceLog("compressZip succeeded: \(zip.path)")
                RecentOperations.shared.record(OperationRecord(kind: .compress, subject: subject, results: [zip], location: dir))
            } catch {
                self?.serviceLog("compressZip failed: \(error)")
                RecentOperations.shared.record(OperationRecord(
                    kind: .compress, subject: subject, failure: Self.describe(compressError: error), location: dir))
            }
        }) else {
            return Self.exitInProgressResponse(req)
        }

        return IPCResponse(id: req.id, success: true, message: "已受理压缩任务，正在后台处理")
    }

    func decompress(_ req: IPCRequest) -> IPCResponse {
        guard let archive = req.payload["archive"]?.stringValue else {
            return IPCResponse(id: req.id, success: false, message: "decompress 参数缺失")
        }
        let url = URL(fileURLWithPath: archive)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return IPCResponse(id: req.id, success: false, message: String(format: L("压缩文件不存在：%@"), archive))
        }

        // 通过 TransferBatchManager 派发到 archiveQueue，支持进度展示、实时终止子进程并清理暂存目录
        guard TransferBatchManager.shared.enqueueDecompress(
            archiveURL: url,
            askPassword: { archiveName, retrying in
                ArchivePasswordPrompt.ask(archiveName: archiveName, retrying: retrying)
            },
            onRevealOutput: { placed in
                DispatchQueue.main.async {
                    NSWorkspace.shared.activateFileViewerSelecting([placed])
                }
            }
        ) != nil else {
            return Self.exitInProgressResponse(req)
        }

        return IPCResponse(id: req.id, success: true, message: "已受理解压任务，正在后台处理")
    }

    private static func describe(compressError error: Error) -> String {
        guard let failure = error as? ZipCompressor.Failure else { return error.localizedDescription }
        switch failure {
        case .nothingToCompress:
            return L("没有可压缩的项目")
        case .stagingFailed(let message), .finalizeFailed(let message):
            return message
        case .toolFailed(let status, let stderr):
            return OperationRecord.summary(of: stderr) ?? String(format: L("压缩工具退出码 %d"), status)
        }
    }
}
