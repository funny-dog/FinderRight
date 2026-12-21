import Foundation
import FinderRightKit

private func L(_ key: String) -> String { NSLocalizedString(key, comment: "hidden items") }

extension FinderRightService {

    /// 已隐藏文件读写与找回列表刷新的共享串行队列，避免旧刷新覆盖新操作。
    static let hiddenFilesQueue = DispatchQueue(label: "com.finderright.app.hiddenfiles", qos: .userInitiated)

    /// 隐藏记录库发生变更后通知已打开的管理列表刷新。
    static let hiddenFilesDidChangeNotification = Notification.Name("FinderRightHiddenFilesDidChange")

    static func makeHiddenFilesCoordinator() -> HiddenFilesCoordinator {
        HiddenFilesCoordinator(
            store: HiddenFileStore.shared,
            isPathAllowed: { Self.isPathAllowed($0, role: .source) }
        )
    }

    func setItemsHidden(_ req: IPCRequest) -> IPCResponse {
        SharedConfig.shared.reload()
        guard SharedConfig.shared.isActionEnabled(MenuFeatureCatalog.hideItems) else {
            return IPCResponse(id: req.id, success: false, message: L("此功能已关闭，请在设置中启用"))
        }
        guard let hidden = req.payload["hidden"]?.boolValue else {
            return IPCResponse(id: req.id, success: false, message: L("隐藏请求缺少目标状态"))
        }
        guard let items = req.payload["items"]?.stringArrayValue,
              ItemVisibility.validateRawPaths(items) else {
            return IPCResponse(id: req.id, success: false, message: L("隐藏请求包含无效路径"))
        }
        // 防御性整批校验：即使绕过 handle() 直接调用，任一越界仍整批拒绝且零写入。
        for path in items {
            if let reason = denialMessage(for: path, role: .source) {
                serviceLog("setItemsHidden 路径越界被拦截 [count=\(items.count)]")
                return IPCResponse(id: req.id, success: false, message: reason)
            }
        }

        let coordinator = Self.makeHiddenFilesCoordinator()
        guard Self.runGuarded(on: Self.hiddenFilesQueue, work: {
            let outcome = hidden
                ? coordinator.hideItems(rawPaths: items)
                : coordinator.unhideItems(rawPaths: items)
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.hiddenFilesDidChangeNotification, object: nil)
                let feedback = Self.hiddenOutcomeFeedback(outcome, hidden: hidden)
                ClipboardToast.show(message: feedback.message, style: feedback.style)
            }
        }) else {
            return Self.exitInProgressResponse(req)
        }

        return IPCResponse(id: req.id, success: true, message: nil)
    }

    static func hiddenOutcomeFeedback(
        _ outcome: HiddenBatchOutcome,
        hidden: Bool
    ) -> (message: String, style: ClipboardToast.Style) {
        if let storageError = outcome.storageError {
            return (L(storageError.messageKey), .failure)
        }

        if outcome.changed == 0 {
            if outcome.failed > 0 {
                let reason = outcome.primaryFailureMessageKey.map(L) ?? L("修改隐藏标记失败")
                let key = hidden ? "未能隐藏 %d 项：%@" : "未能取消隐藏 %d 项：%@"
                return (String(format: L(key), outcome.failed, reason), .failure)
            }
            if outcome.skipped > 0 {
                let reason = outcome.primarySkipReason.map { L($0.messageKey) } ?? L("已是目标状态")
                return (String(format: L("未改动，已跳过 %d 项：%@"), outcome.skipped, reason), .partial)
            }
            return (L("未找到可处理的项目"), .partial)
        }

        var parts: [String] = []
        if hidden {
            parts.append(String(format: L("已隐藏 %d 项，可在「设置 → 扩展功能 → 访达增强」找回。"), outcome.changed))
        } else {
            parts.append(String(format: L("已取消隐藏 %d 项。"), outcome.changed))
        }

        var hasWarning = false
        if hidden && outcome.bookmarkFailedCount > 0 {
            hasWarning = true
            parts.append(L("部分项目创建定位书签失败，移动后可能无法自动定位。"))
        }
        if outcome.skipped > 0 {
            hasWarning = true
            let reason = outcome.primarySkipReason.map { L($0.messageKey) } ?? ""
            if reason.isEmpty {
                parts.append(String(format: L("跳过 %d 项。"), outcome.skipped))
            } else {
                parts.append(String(format: L("跳过 %d 项（%@）。"), outcome.skipped, reason))
            }
        }
        if outcome.failed > 0 {
            hasWarning = true
            let reason = outcome.primaryFailureMessageKey.map(L) ?? ""
            if reason.isEmpty {
                parts.append(String(format: L("失败 %d 项。"), outcome.failed))
            } else {
                parts.append(String(format: L("失败 %d 项（%@）。"), outcome.failed, reason))
            }
        }

        return (parts.joined(separator: " "), hasWarning ? .partial : .success)
    }
}
