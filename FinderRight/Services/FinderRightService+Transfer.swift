import Foundation
import AppKit
import FinderRightKit

private func L(_ key: String) -> String { NSLocalizedString(key, comment: "notification") }

extension Notification.Name {
    /// 右键菜单增删常用目录后通知设置页「常用目录」即时刷新
    static let favoriteDirectoriesDidChange = Notification.Name("com.finderright.favoriteDirectoriesDidChange")
}

// MARK: - 移动到 / 复制到

extension FinderRightService {

    /// 右键菜单将文件夹添加到常用目录或从中移出。
    /// `directory` 已由 handle() 按 `.destination` 策略通过白名单校验，与设置页添加保持同一安全边界。
    func toggleFavoriteDirectory(_ req: IPCRequest) -> IPCResponse {
        guard let rawPath = req.payload["directory"]?.stringValue else {
            return IPCResponse(id: req.id, success: false, message: "toggleFavoriteDirectory 参数缺失")
        }
        let remove = req.payload["remove"]?.boolValue ?? false
        SharedConfig.shared.reload()
        guard SharedConfig.shared.isActionEnabled(MenuFeatureCatalog.toggleFavoriteDirectory) else {
            return IPCResponse(id: req.id, success: false, message: L("此功能已关闭，请在设置中启用"))
        }

        let path = FavoriteDirectories.normalizedPath(rawPath)
        let name = URL(fileURLWithPath: path).lastPathComponent
        let current = SharedConfig.shared.favoriteDirectories

        if remove {
            guard let updated = FavoriteDirectories.removing(path, from: current) else {
                let message = String(format: L("「%@」已不在常用目录中"), name)
                DispatchQueue.main.async { ClipboardToast.show(message: message, style: .success) }
                return IPCResponse(id: req.id, success: true, message: message)
            }
            SharedConfig.shared.favoriteDirectories = updated
            let remaining = Set(updated.map(FavoriteDirectories.normalizedPath))
            let cleanedLastUsed = SharedConfig.shared.favoriteLastUsed.filter {
                remaining.contains(FavoriteDirectories.normalizedPath($0.key))
            }
            if cleanedLastUsed.count != SharedConfig.shared.favoriteLastUsed.count {
                SharedConfig.shared.favoriteLastUsed = cleanedLastUsed
            }
            DispatchQueue.main.async {
                QuickSearchHomeCache.shared.prewarm()
                NotificationCenter.default.post(name: .favoriteDirectoriesDidChange, object: nil)
                ClipboardToast.show(message: String(format: L("已移出常用目录：%@"), name), style: .success)
            }
            return IPCResponse(id: req.id, success: true, message: nil)
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
            return IPCResponse(id: req.id, success: false, message: String(format: L("目录不存在：%@"), name))
        }
        guard let updated = FavoriteDirectories.adding(path, to: current) else {
            DispatchQueue.main.async {
                ClipboardToast.show(message: String(format: L("已在常用目录中：%@"), name), style: .success)
            }
            return IPCResponse(id: req.id, success: true, message: nil)
        }
        SharedConfig.shared.favoriteDirectories = updated
        DispatchQueue.main.async {
            QuickSearchHomeCache.shared.prewarm()
            NotificationCenter.default.post(name: .favoriteDirectoriesDidChange, object: nil)
            ClipboardToast.show(message: String(format: L("已添加到常用目录：%@"), name), style: .success)
        }
        return IPCResponse(id: req.id, success: true, message: nil)
    }

    // MARK: - 移动到 / 复制到

    /// 移动 / 复制专用串行队列：同一时刻只做一批，避免并发移动同一批文件
    static let transferQueue = DispatchQueue(label: "com.finderright.app.transfer", qos: .userInitiated)

    /// 当前正在展示的目标文件夹选择框（主线程访问），防止重复点击弹出多个面板
    private static var activeDestinationPanel: NSOpenPanel?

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

    /// 弹出系统目录选择框，由用户亲选任意目标文件夹后再执行移动或复制。
    /// items 已由 handle() 按源路径白名单校验；目的地不经 IPC 传入，而是用户确认后在主 App 侧按目标路径白名单校验。
    func chooseTransferDestination(_ req: IPCRequest) -> IPCResponse {
        guard let items = req.payload["items"]?.stringArrayValue, !items.isEmpty,
              let modeRaw = req.payload["mode"]?.stringValue,
              let mode = FileTransferCheck.Mode(rawValue: modeRaw) else {
            return IPCResponse(id: req.id, success: false, message: "chooseTransferDestination 参数缺失")
        }
        SharedConfig.shared.reload()
        let feature = mode == .move ? MenuFeatureCatalog.moveTo : MenuFeatureCatalog.copyTo
        guard SharedConfig.shared.isActionEnabled(feature) else {
            return IPCResponse(id: req.id, success: false, message: L("此功能已关闭，请在设置中启用"))
        }
        DispatchQueue.main.async {
            Self.presentFolderPickerAndTransfer(items: items, mode: mode)
        }
        return IPCResponse(id: req.id, success: true, message: nil)
    }

    /// 主线程弹出系统文件夹选择器并在用户确认后入队传输任务。
    static func presentFolderPickerAndTransfer(items: [String], mode: FileTransferCheck.Mode) {
        if let existing = activeDestinationPanel {
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = mode == .move ? L("移动") : L("复制")
        let messageFormat = mode == .move
            ? L("选择要移动 %d 个项目的目标文件夹")
            : L("选择要复制 %d 个项目的目标文件夹")
        panel.message = String(format: messageFormat, items.count)
        if let first = items.first {
            let parent = URL(fileURLWithPath: first).deletingLastPathComponent()
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDir), isDir.boolValue {
                panel.directoryURL = parent
            }
        }
        if panel.directoryURL == nil {
            panel.directoryURL = IPCBridge.realUserHomeDirectory
        }
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let previousApp = NSWorkspace.shared.frontmostApplication
        let shouldRestorePrevious = previousApp != nil
            && previousApp?.processIdentifier != NSRunningApplication.current.processIdentifier
        let shouldActivateSelf = !TransientWindowManager.hasVisibleStandardWindow()
        if shouldActivateSelf {
            NSApp.activate(ignoringOtherApps: true)
        }

        activeDestinationPanel = panel
        panel.begin { response in
            Self.activeDestinationPanel = nil
            if shouldActivateSelf, shouldRestorePrevious, let previousApp,
               !previousApp.isTerminated, !TransientWindowManager.hasVisibleStandardWindow() {
                previousApp.activate(options: [.activateIgnoringOtherApps])
            }
            guard response == .OK, let destURL = panel.url else { return }
            let destination = destURL.standardizedFileURL.path
            if let reason = Self.denialMessage(for: destination, role: .destination) {
                ClipboardToast.show(message: reason, style: .failure)
                return
            }
            guard TransferBatchManager.shared.enqueue(
                sourcePaths: items,
                destDir: URL(fileURLWithPath: destination),
                mode: mode
            ) != nil else {
                Self.reportExitInProgress()
                return
            }
            SharedConfig.shared.reload()
            let normalizedDestination = FavoriteDirectories.normalizedPath(destination)
            if let matched = SharedConfig.shared.favoriteDirectories.first(where: {
                FavoriteDirectories.normalizedPath($0) == normalizedDestination
            }) {
                SharedConfig.shared.markFavoriteUsed(matched)
            }
        }
        panel.makeKeyAndOrderFront(nil)
    }
}
