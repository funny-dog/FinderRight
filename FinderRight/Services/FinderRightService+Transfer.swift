import Foundation
import FinderRightKit

private func L(_ key: String) -> String { NSLocalizedString(key, comment: "notification") }

// MARK: - 移动到 / 复制到常用目录

extension FinderRightService {

    // MARK: - 移动到 / 复制到常用目录

    /// 移动 / 复制专用串行队列：同一时刻只做一批，避免并发移动同一批文件
    static let transferQueue = DispatchQueue(label: "com.finderright.app.transfer", qos: .userInitiated)

    /// 把选中项移动或复制到常用目录。
    /// items / destination 已由 handle() 的路径白名单校验；这里再要求 destination 必须是设置里的常用目录之一，
    /// 使这条 IPC 只能把文件送往用户亲自添加过的目录
    func transferItems(_ req: IPCRequest) -> IPCResponse {
        guard let items = req.payload["items"]?.stringArrayValue, !items.isEmpty,
              let destination = req.payload["destination"]?.stringValue,
              let modeRaw = req.payload["mode"]?.stringValue,
              let mode = FileTransferCheck.Mode(rawValue: modeRaw) else {
            return IPCResponse(id: req.id, success: false, message: "transferItems 参数缺失")
        }
        SharedConfig.shared.reload()
        guard SharedConfig.shared.favoriteDirectories.contains(destination) else {
            serviceLog("目标不在常用目录列表中，已拒绝: \(destination)")
            return IPCResponse(id: req.id, success: false, message: L("目标不是常用目录"))
        }
        guard TransferBatchManager.shared.enqueue(
            sourcePaths: items,
            destDir: URL(fileURLWithPath: destination),
            mode: mode
        ) != nil else {
            return Self.exitInProgressResponse(req)
        }
        // 确认受理后再计入最近使用排序，避免退出拒绝时污染排序
        SharedConfig.shared.markFavoriteUsed(destination)
        return IPCResponse(id: req.id, success: true, message: "已受理，正在后台处理")
    }
}
