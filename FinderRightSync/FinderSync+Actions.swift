import Cocoa
import FinderSync
import FinderRightKit

extension FinderSync {

    // MARK: - Actions

    @objc func newFileFromClipboard(_ sender: NSMenuItem) {
        guard let directory = newFileDirectory else { return }
        IPCClient.shared.callAsync(action: "createFileFromClipboard", payload: ["directory": .string(directory.path)]) { r in
            logToFile("newFileFromClipboard ipc result: success=\(r.success)")
            if !r.success {
                ClipboardToast.show(message: r.message ?? NSLocalizedString("新建文件失败", comment: ""), style: .failure)
            }
        }
    }

    @objc func newFile(_ sender: NSMenuItem) {
        guard let dir = newFileDirectory else {
            logToFile("newFile: no directory"); return
        }
        let index = sender.tag
        guard activeNewFileTemplates.indices.contains(index) else {
            logToFile("newFile: template index out of bounds (\(index))"); return
        }
        let item = activeNewFileTemplates[index]
        if item.isOffice {
            logToFile("newFile ipc (async) → dir=\(dir.lastPathComponent) template=\(item.fileExtension)")
            IPCClient.shared.callAsync(action: "createFile", payload: [
                "directory": .string(dir.path),
                "baseName": .string("untitled"),
                "template": .string(item.fileExtension)
            ]) { r in
                logToFile("newFile ipc result: success=\(r.success) msg=\(r.message ?? "")")
                if !r.success {
                    ClipboardToast.show(message: r.message ?? NSLocalizedString("新建文件失败", comment: ""), style: .failure)
                }
            }
            return
        }

        logToFile("newFile ipc (async) → dir=\(dir.lastPathComponent) tag=\(sender.tag) ext=\(item.fileExtension)")
        IPCClient.shared.callAsync(action: "createFile", payload: [
            "directory": .string(dir.path),
            "baseName": .string("untitled"),
            "ext": .string(item.fileExtension),
            "content": .string(item.content)
        ]) { r in
            logToFile("newFile ipc result: success=\(r.success) msg=\(r.message ?? "")")
            if !r.success {
                ClipboardToast.show(message: r.message ?? NSLocalizedString("新建文件失败", comment: ""), style: .failure)
            }
        }
    }

    @objc func copyPath(_ sender: NSMenuItem) {
        let urls = resolveMenuTargetURLs()
        guard !urls.isEmpty else { logToFile("copyPath: no items"); return }
        // 主目录必须用真实路径：沙箱扩展里 NSHomeDirectory() 指向自己的容器目录
        let format = SharedConfig.shared.copyPathFormat
        let path = PathFormatter.string(for: urls, format: format, home: IPCBridge.realUserHomeDirectory.path)
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(path, forType: .string) else {
            logToFile("copyPath: pasteboard write failed"); return
        }
        ClipboardToast.showCopied()
        logToFile("copyPath ok: count=\(urls.count) format=\(format.rawValue)")
    }

    @objc func copyFileName(_ sender: NSMenuItem) {
        let urls = currentContext().selectedItems
        guard !urls.isEmpty else { logToFile("copyFileName: no items"); return }
        let format = SharedConfig.shared.copyFileNameFormat
        let names = PathFormatter.fileNames(for: urls, format: format)
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(names, forType: .string) else {
            logToFile("copyFileName: pasteboard write failed"); return
        }
        ClipboardToast.showCopied()
        logToFile("copyFileName ok: count=\(urls.count) format=\(format.rawValue)")
    }

    @objc func showDiskUsageDetail(_ sender: NSMenuItem) {
        let (directory, selected, _) = currentContext()
        let location: MenuTargetLocation = selected.isEmpty ? .container : .items
        guard let url = DiskUsage.target(location: location, selected: selected, directory: directory) else { return }
        IPCClient.shared.callAsync(action: "showDiskUsageDetail", payload: ["path": .string(url.path)]) { response in
            if !response.success {
                ClipboardToast.show(message: response.message ?? NSLocalizedString("无法打开磁盘空间占用", comment: ""), style: .failure)
            }
        }
    }

    @objc func showCutQueueDetail(_ sender: NSMenuItem) {
        IPCClient.shared.callAsync(action: "showCutQueueDetail", payload: [:]) { response in
            if !response.success {
                ClipboardToast.show(message: response.message ?? NSLocalizedString("无法打开已剪切项目", comment: ""), style: .failure)
            }
        }
    }

    @objc func copyProjectRelativePath(_ sender: NSMenuItem) {
        let urls = currentContext().selectedItems
        guard !urls.isEmpty else { return }
        IPCClient.shared.callAsync(action: "copyProjectRelativePath", payload: ["items": .stringArray(urls.map(\.path))]) { r in
            logToFile("copyProjectRelativePath result: success=\(r.success)")
            if !r.success { ClipboardToast.show(message: r.message ?? NSLocalizedString("复制失败", comment: ""), style: .failure) }
        }
    }

    @objc func copyDirectoryTree(_ sender: NSMenuItem) {
        guard let directory = directoryTreeTarget else { return }
        IPCClient.shared.callAsync(action: "copyDirectoryTree", payload: ["directory": .string(directory.path)]) { r in
            logToFile("copyDirectoryTree result: success=\(r.success)")
            if !r.success { ClipboardToast.show(message: r.message ?? NSLocalizedString("复制失败", comment: ""), style: .failure) }
        }
    }

    @objc func runCustomCommand(_ sender: NSMenuItem) {
        guard activeDeveloperCommands.indices.contains(sender.tag), let directory = commandDirectory else { return }
        let command = activeDeveloperCommands[sender.tag]
        IPCClient.shared.callAsync(action: "runCustomCommand", payload: [
            "commandId": .string(command.id), "directory": .string(directory.path),
            "items": .stringArray(commandSelection.map(\.path))
        ]) { response in
            if !response.success {
                ClipboardToast.show(message: response.message ?? NSLocalizedString("命令执行失败", comment: ""), style: .failure)
            }
        }
    }

    @objc func gitStatus(_ sender: NSMenuItem) {
        guard let url = commandSelection.first ?? commandDirectory else { return }
        IPCClient.shared.callAsync(action: "gitStatus", payload: ["path": .string(url.path)]) { response in
            if !response.success {
                ClipboardToast.show(message: response.message ?? NSLocalizedString("无法打开 Git 状态", comment: ""), style: .failure)
            }
        }
    }

    @objc func compareFiles(_ sender: NSMenuItem) {
        let items = commandSelection
        let files = items.count <= 2 ? items.filter(FileHasher.isRegularFile) : []
        IPCClient.shared.callAsync(action: "compareFiles", payload: ["items": .stringArray(files.map(\.path))]) { response in
            if !response.success {
                ClipboardToast.show(message: response.message ?? NSLocalizedString("无法打开文件比较", comment: ""), style: .failure)
            }
        }
    }

    @objc func batchRename(_ sender: NSMenuItem) {
        let urls = currentContext().selectedItems
        guard urls.count > 1 else { return }
        IPCClient.shared.callAsync(action: "batchRename", payload: ["items": .stringArray(urls.map(\.path))]) { response in
            if !response.success {
                ClipboardToast.show(message: response.message ?? NSLocalizedString("无法打开批量重命名", comment: ""), style: .failure)
            }
        }
    }

    @objc func hideSelectedItems(_ sender: NSMenuItem) {
        setSelectedItemsHidden(true)
    }

    @objc func unhideSelectedItems(_ sender: NSMenuItem) {
        setSelectedItemsHidden(false)
    }

    private func setSelectedItemsHidden(_ hidden: Bool) {
        let expected = commandSelection
        let currentSelected = FIFinderSyncController.default().selectedItemURLs() ?? []
        let expectedPaths = Set(expected.map { ItemVisibility.canonicalEntryPath($0.path) })
        let currentPaths = Set(currentSelected.map { ItemVisibility.canonicalEntryPath($0.path) })
        // 选区已变化或为空时取消，绝不回退到当前目录；日志不写入文件路径。
        guard !expected.isEmpty, expected.count == currentSelected.count, expectedPaths == currentPaths else {
            logToFile("setItemsHidden cancelled: selection changed (expected=\(expected.count), current=\(currentSelected.count))")
            return
        }
        let paths = expected.map(\.path)
        logToFile("setItemsHidden ipc (async) → hidden=\(hidden) count=\(paths.count)")
        IPCClient.shared.callAsync(
            action: "setItemsHidden",
            payload: ["items": .stringArray(paths), "hidden": .bool(hidden)],
            timeout: 30
        ) { [weak self] r in
            logToFile("setItemsHidden ipc result: success=\(r.success)")
            if !r.success {
                let fallback = self?.L("隐藏或取消隐藏失败") ?? NSLocalizedString("隐藏或取消隐藏失败", comment: "")
                ClipboardToast.show(message: r.message ?? fallback, style: .failure)
            }
        }
    }

    @objc func copyFileContent(_ sender: NSMenuItem) {
        let urls = currentContext().selectedItems
        guard urls.count == 1, let url = urls.first else {
            logToFile("copyFileContent: not single item")
            return
        }
        logToFile("copyFileContent: sending ipc for \(url.path)")
        IPCClient.shared.callAsync(action: "copyFileContent", payload: ["path": .string(url.path)]) { r in
            logToFile("copyFileContent ipc result: success=\(r.success) msg=\(r.message ?? "")")
        }
    }

    @objc func copyAdaptiveLink(_ sender: NSMenuItem) {
        let urls = resolveMenuTargetURLs()
        guard !urls.isEmpty else {
            logToFile("copyAdaptiveLink: no items")
            return
        }
        logToFile("copyAdaptiveLink ipc (async) → count=\(urls.count)")
        IPCClient.shared.callAsync(action: "copyAdaptiveLink", payload: [
            "items": .stringArray(urls.map(\.path))
        ]) { r in
            logToFile("copyAdaptiveLink ipc result: success=\(r.success) msg=\(r.message ?? "")")
            if !r.success {
                ClipboardToast.show(message: r.message ?? NSLocalizedString("复制适应性链接失败", comment: ""), style: .failure)
            }
        }
    }

    @objc func copyFileHash(_ sender: NSMenuItem) {
        let urls = currentContext().selectedItems
        let algorithms = FileHasher.Algorithm.allCases
        guard !urls.isEmpty, algorithms.indices.contains(sender.tag) else {
            logToFile("copyFileHash: no items or algorithm index out of range (\(sender.tag))"); return
        }
        let algorithm = algorithms[sender.tag]
        logToFile("copyFileHash ipc (async) → \(algorithm.rawValue) count=\(urls.count)")
        IPCClient.shared.callAsync(action: "copyFileHash", payload: [
            "items": .stringArray(urls.map(\.path)),
            "algorithm": .string(algorithm.rawValue)
        ]) { r in
            logToFile("copyFileHash ipc result: success=\(r.success) msg=\(r.message ?? "")")
        }
    }

    @objc func createSymlink(_ sender: NSMenuItem) {
        let urls = currentContext().selectedItems
        guard !urls.isEmpty else { logToFile("createSymlink: no items"); return }
        logToFile("createSymlink ipc (async) → count=\(urls.count)")
        IPCClient.shared.callAsync(action: "createSymlink", payload: ["items": .stringArray(urls.map(\.path))]) { r in
            logToFile("createSymlink ipc result: success=\(r.success) msg=\(r.message ?? "")")
        }
    }

    @objc func openTerminal(_ sender: NSMenuItem) {
        guard let dir = resolveWorkingDirectory() else {
            logToFile("openTerminal: no dir"); return
        }
        guard terminalMenuIds.indices.contains(sender.tag) else {
            logToFile("openTerminal: bad tag \(sender.tag)"); return
        }
        let bundleId = terminalMenuIds[sender.tag]
        logToFile("openTerminal ipc (async) → dir=\(dir.lastPathComponent) bundle=\(bundleId)")
        IPCClient.shared.callAsync(action: "openTerminal", payload: [
            "directory": .string(dir.path),
            "bundleId": .string(bundleId)
        ]) { r in
            logToFile("openTerminal ipc result: success=\(r.success) msg=\(r.message ?? "")")
            if !r.success {
                ClipboardToast.show(message: r.message ?? NSLocalizedString("无法打开终端", comment: ""), style: .failure)
            }
        }
    }

    @objc func cutFiles(_ sender: NSMenuItem) {
        let urls = currentContext().selectedItems
        guard !urls.isEmpty else { logToFile("cutFiles: no items"); return }
        let paths = urls.map { $0.path }
        logToFile("cutFiles ipc (async) → count=\(paths.count)")

        // 1. 同步更新扩展内部内存集合，彻底消除异步 IPC 写磁盘与 Finder 刷新回调的时序竞争
        cutBadgeLock.lock()
        for p in paths {
            inMemoryCutPaths.insert(normalizePath(p))
        }
        cutBadgeLock.unlock()

        // 2. 立即给选中的文件打上剪切角标，提供即时视觉反馈
        for url in urls {
            logToFile("cutFiles setBadgeIdentifier for: \(url.path)")
            setCutBadge(for: url)
            setCutBadge(for: url.standardizedFileURL)
        }

        // 3. 剪切时兜底：所在目录尚未确认角标归属（探测没结论或主 App 当时未运行）时立即申请抢回。
        //    抢回成功后 Finder 会重新请求可见项角标，requestBadgeIdentifier 据内存队列给出剪切角标。
        if let parent = urls.first?.deletingLastPathComponent().path {
            requestBadgeReclaimIfNeeded(directory: parent, reason: "cut")
        }

        IPCClient.shared.callAsync(action: "cutFiles", payload: [
            "paths": .stringArray(paths)
        ]) { r in
            logToFile("cutFiles ipc result: success=\(r.success) msg=\(r.message ?? "")")
            guard r.success else {
                let persisted = persistedCutQueuePaths()
                let staleURLs = urls.filter { !persisted.contains(normalizePath($0.path)) }
                cutBadgeLock.lock()
                for url in staleURLs { inMemoryCutPaths.remove(normalizePath(url.path)) }
                cutBadgeLock.unlock()
                DispatchQueue.main.async {
                    for url in staleURLs {
                        FIFinderSyncController.default().setBadgeIdentifier("", for: url)
                        FIFinderSyncController.default().setBadgeIdentifier("", for: url.standardizedFileURL)
                    }
                }
                ClipboardToast.show(message: r.message ?? NSLocalizedString("剪切失败", comment: ""), style: .failure)
                return
            }

            // 主 App 已落盘：延迟再推一次角标，覆盖「菜单刚关闭、Finder 还没重绘」的时序。
            // 同样只在持有角标归属时有效（见 requestBadgeIdentifier 处的说明）。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                let stillCut = currentCutQueuePaths()
                var pushed = 0
                for url in urls where stillCut.contains(normalizePath(url.path)) {
                    setCutBadge(for: url)
                    pushed += 1
                }
                logToFile("cutFiles badge re-push: \(pushed)/\(urls.count) item(s) still cut")
            }
        }
    }

    @objc func removeFromCutQueue(_ sender: NSMenuItem) {
        let urls = currentContext().selectedItems
        guard !urls.isEmpty else { logToFile("removeFromCutQueue: no items"); return }
        let paths = urls.map { $0.path }
        let normalized = Set(paths.map(normalizePath))
        logToFile("removeFromCutQueue ipc (async) → count=\(paths.count)")

        cutBadgeLock.lock()
        inMemoryCutPaths.subtract(normalized)
        cutBadgeLock.unlock()

        for url in urls {
            FIFinderSyncController.default().setBadgeIdentifier("", for: url)
            FIFinderSyncController.default().setBadgeIdentifier("", for: url.standardizedFileURL)
        }

        IPCClient.shared.callAsync(action: "removeFromCutQueue", payload: [
            "paths": .stringArray(paths)
        ]) { [weak self] r in
            logToFile("removeFromCutQueue ipc result: success=\(r.success) msg=\(r.message ?? "")")
            guard !r.success else { return }
            DispatchQueue.main.async {
                reconcileCutBadgesWithQueue()
            }
            ClipboardToast.show(message: r.message ?? (self?.L("移除剪切项失败") ?? NSLocalizedString("移除剪切项失败", comment: "")), style: .failure)
        }
    }

    @objc func cancelCut(_ sender: NSMenuItem) {
        let cutPaths = currentCutQueuePaths()
        logToFile("cancelCut ipc (async) → clearing \(cutPaths.count) badges")

        // 立即清除内存队列中的待剪切路径
        cutBadgeLock.lock()
        inMemoryCutPaths.removeAll()
        cutBadgeLock.unlock()

        for path in cutPaths {
            let u = URL(fileURLWithPath: path)
            FIFinderSyncController.default().setBadgeIdentifier("", for: u)
            FIFinderSyncController.default().setBadgeIdentifier("", for: u.standardizedFileURL)
        }
        IPCClient.shared.callAsync(action: "cancelCut", payload: [:]) { r in
            logToFile("cancelCut ipc result: success=\(r.success) msg=\(r.message ?? "")")
            guard !r.success else { return }
            DispatchQueue.main.async {
                reconcileCutBadgesWithQueue()
            }
            ClipboardToast.show(message: r.message ?? NSLocalizedString("取消剪切失败", comment: ""), style: .failure)
        }
    }

    /// 撤销 FinderRight 的上一次操作。结果提示由主 App 弹出，扩展只记日志
    @objc func undoLast(_ sender: NSMenuItem) {
        IPCClient.shared.callAsync(action: "undoLast", payload: [:]) { r in
            logToFile("undoLast ipc result: success=\(r.success) msg=\(r.message ?? "")")
        }
    }

    @objc func pasteFiles(_ sender: NSMenuItem) {
        // 优先使用构建菜单时已按位置解析好的 commandDirectory（选中项/空白处为当前目录，侧边栏为光标所在目录），
        // 避免选子文件夹时误粘进去，同时确保侧边栏右键粘贴落到光标所在项。
        guard let destDir = commandDirectory ?? FIFinderSyncController.default().targetedURL() else {
            logToFile("pasteFiles: no destination directory"); return
        }
        let cutPaths = currentCutQueuePaths()
        logToFile("pasteFiles ipc (async) → destDir=\(destDir.lastPathComponent) pendingCutCount=\(cutPaths.count)")

        // 立即清除待粘贴源文件的剪切角标并清空内存队列
        cutBadgeLock.lock()
        inMemoryCutPaths.removeAll()
        cutBadgeLock.unlock()

        for path in cutPaths {
            let u = URL(fileURLWithPath: path)
            FIFinderSyncController.default().setBadgeIdentifier("", for: u)
            FIFinderSyncController.default().setBadgeIdentifier("", for: u.standardizedFileURL)
        }

        IPCClient.shared.callAsync(action: "pasteFiles", payload: [
            "destination": .string(destDir.path)
        ]) { r in
            logToFile("pasteFiles ipc result: success=\(r.success) msg=\(r.message ?? "")")
            guard !r.success else { return }
            DispatchQueue.main.async {
                reconcileCutBadgesWithQueue()
            }
            ClipboardToast.show(message: r.message ?? NSLocalizedString("粘贴失败", comment: ""), style: .failure)
        }
    }

    // MARK: - 移动到 / 复制到常用目录

    @objc func moveToFavorite(_ sender: NSMenuItem) {
        transferToFavorite(sender, mode: .move)
    }

    @objc func copyToFavorite(_ sender: NSMenuItem) {
        transferToFavorite(sender, mode: .copy)
    }

    @objc func moveToOther(_ sender: NSMenuItem) {
        transferToOtherFolder(mode: .move)
    }

    @objc func copyToOther(_ sender: NSMenuItem) {
        transferToOtherFolder(mode: .copy)
    }

    @objc func addFavoriteDirectory(_ sender: NSMenuItem) {
        toggleFavoriteDirectory(remove: false)
    }

    @objc func removeFavoriteDirectory(_ sender: NSMenuItem) {
        toggleFavoriteDirectory(remove: true)
    }

    private func toggleFavoriteDirectory(remove: Bool) {
        guard let target = favoriteToggleTarget else {
            logToFile("toggleFavoriteDirectory: no target"); return
        }
        logToFile("toggleFavoriteDirectory ipc (async) → remove=\(remove) dir=\(target.lastPathComponent)")
        IPCClient.shared.callAsync(action: "toggleFavoriteDirectory", payload: [
            "directory": .string(target.path),
            "remove": .bool(remove)
        ]) { r in
            logToFile("toggleFavoriteDirectory ipc result: success=\(r.success) msg=\(r.message ?? "")")
            if !r.success {
                ClipboardToast.show(message: r.message ?? self.L("更新常用目录失败"), style: .failure)
            }
        }
    }

    private func transferToOtherFolder(mode: FileTransferCheck.Mode) {
        let urls = currentContext().selectedItems
        guard !urls.isEmpty else {
            logToFile("chooseTransferDestination: no items"); return
        }
        logToFile("chooseTransferDestination ipc (async) → mode=\(mode.rawValue) count=\(urls.count)")
        IPCClient.shared.callAsync(action: "chooseTransferDestination", payload: [
            "items": .stringArray(urls.map(\.path)),
            "mode": .string(mode.rawValue)
        ]) { r in
            logToFile("chooseTransferDestination ipc result: success=\(r.success) msg=\(r.message ?? "")")
            if !r.success {
                ClipboardToast.show(message: r.message ?? NSLocalizedString("文件操作失败", comment: ""), style: .failure)
            }
        }
    }

    private func transferToFavorite(_ sender: NSMenuItem, mode: FileTransferCheck.Mode) {
        let urls = currentContext().selectedItems
        // 与构建菜单时同一顺序；菜单展开到点击之间不会有新的使用记录，顺序不变
        let favorites = SharedConfig.shared.orderedFavoriteDirectories
        guard !urls.isEmpty, favorites.indices.contains(sender.tag) else {
            logToFile("transferItems: no items or favorite index out of range (\(sender.tag))"); return
        }
        let destination = favorites[sender.tag]
        logToFile("transferItems ipc (async) → mode=\(mode.rawValue) count=\(urls.count) dest=\((destination as NSString).lastPathComponent)")
        IPCClient.shared.callAsync(action: "transferItems", payload: [
            "items": .stringArray(urls.map(\.path)),
            "destination": .string(destination),
            "mode": .string(mode.rawValue)
        ]) { r in
            logToFile("transferItems ipc result: success=\(r.success) msg=\(r.message ?? "")")
            if !r.success {
                ClipboardToast.show(message: r.message ?? NSLocalizedString("文件操作失败", comment: ""), style: .failure)
            }
        }
    }

    @objc func goToDirectory(_ sender: NSMenuItem) {
        guard let url = URL(string: "\(IPCBridge.urlScheme)://go-to-directory") else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        if let appURL = IPCBridge.containingAppURL(forExtensionAt: Bundle.main.bundleURL) {
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: cfg) { _, error in
                if let error { logToFile("goToDirectory: \(error.localizedDescription)") }
            }
        } else if !NSWorkspace.shared.open(url) {
            logToFile("goToDirectory: failed to open main app")
        }
    }

    /// 打开主 App 设置的「常用目录」页。与 IPC 唤醒一样定向投递给内嵌本扩展的主 App
    @objc func manageFavorites(_ sender: NSMenuItem) {
        guard let url = URL(string: "\(IPCBridge.urlScheme)://settings/favorites") else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        if let appURL = IPCBridge.containingAppURL(forExtensionAt: Bundle.main.bundleURL) {
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: cfg, completionHandler: nil)
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func archiveOperation(_ sender: NSMenuItem) {
        let urls = currentContext().selectedItems
        guard !urls.isEmpty else { logToFile("archiveOperation: no items"); return }
        let paths = urls.map(\.path)
        logToFile("archiveOperation ipc (async) → tag=\(sender.tag) count=\(paths.count)")

        switch sender.tag {
        case 0:
            IPCClient.shared.callAsync(action: "compressZip", payload: ["items": .stringArray(paths)], timeout: 30) { r in
                logToFile("compressZip ipc result: success=\(r.success) msg=\(r.message ?? "")")
                if !r.success {
                    ClipboardToast.show(message: r.message ?? NSLocalizedString("压缩失败", comment: ""), style: .failure)
                }
            }
        case 2:
            DispatchQueue.global(qos: .userInitiated).async {
                var firstErr: String?
                for p in paths {
                    let one = IPCClient.shared.call(action: "decompress",
                                                    payload: ["archive": .string(p)],
                                                    timeout: 30)
                    if !one.success, firstErr == nil { firstErr = one.message }
                }
                logToFile("decompress ipc result: success=\(firstErr == nil) msg=\(firstErr ?? "")")
                if let firstErr {
                    ClipboardToast.show(message: firstErr, style: .failure)
                }
            }
        default:
            return
        }
    }

    @objc func toggleHiddenFiles(_ sender: NSMenuItem) {
        logToFile("toggleHiddenFiles clicked (async)")
        IPCClient.shared.callAsync(action: "toggleHiddenFiles", payload: [:]) { r in
            logToFile("toggleHiddenFiles ipc result: success=\(r.success) msg=\(r.message ?? "")")
        }
    }

    @objc func convertImage(_ sender: NSMenuItem) {
        let urls = currentContext().selectedItems
        guard !urls.isEmpty else { return }
        let formats = ["png", "jpeg", "heic"]
        guard formats.indices.contains(sender.tag) else { return }
        let targetFormat = formats[sender.tag]
        let paths = urls.map(\.path)
        logToFile("convertImage ipc (async) → target=\(targetFormat) count=\(paths.count)")
        IPCClient.shared.callAsync(action: "convertImage", payload: [
            "items": .stringArray(paths),
            "format": .string(targetFormat)
        ]) { r in
            logToFile("convertImage ipc result: success=\(r.success) msg=\(r.message ?? "")")
            if !r.success {
                ClipboardToast.show(message: r.message ?? NSLocalizedString("图片处理失败", comment: ""), style: .failure)
            }
        }
    }

    @objc func scaleImage(_ sender: NSMenuItem) {
        let urls = currentContext().selectedItems
        guard !urls.isEmpty else { return }
        let maxPixel = sender.tag
        let paths = urls.map(\.path)
        logToFile("scaleImage ipc (async) → maxPixel=\(maxPixel) count=\(paths.count)")
        IPCClient.shared.callAsync(action: "scaleImage", payload: [
            "items": .stringArray(paths),
            "maxPixel": .int(maxPixel)
        ]) { r in
            logToFile("scaleImage ipc result: success=\(r.success) msg=\(r.message ?? "")")
            if !r.success {
                ClipboardToast.show(message: r.message ?? NSLocalizedString("图片处理失败", comment: ""), style: .failure)
            }
        }
    }

    @objc func printFiles(_ sender: NSMenuItem) {
        let urls = currentContext().selectedItems
        guard !urls.isEmpty else { return }
        let paths = urls.map(\.path)
        logToFile("printFiles ipc (async) → count=\(paths.count)")
        IPCClient.shared.callAsync(action: "printFiles", payload: [
            "items": .stringArray(paths)
        ]) { r in
            logToFile("printFiles ipc result: success=\(r.success) msg=\(r.message ?? "")")
            if !r.success {
                ClipboardToast.show(message: r.message ?? NSLocalizedString("打印失败", comment: ""), style: .failure)
            }
        }
    }

    @objc func copyFilePermissions(_ sender: NSMenuItem) {
        guard let url = permissionsTarget ?? currentContext().selectedItems.first ?? currentContext().directory else { return }
        guard let perm = FilePermissions.permissions(at: url.path) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(perm.octal, forType: .string)
        ClipboardToast.show(message: String(format: L("已复制权限：%@"), perm.octal), style: .success)
        logToFile("copyFilePermissions: \(perm.octal) for \(url.lastPathComponent)")
    }

    @objc func lineCount(_ sender: NSMenuItem) {
        guard let target = commandSelection.first ?? commandDirectory else { return }
        logToFile("lineCount ipc (async) → target=\(target.path)")
        IPCClient.shared.callAsync(action: "showLineCount", payload: ["path": .string(target.path)]) { r in
            logToFile("lineCount ipc result: success=\(r.success) msg=\(r.message ?? "")")
            if !r.success {
                ClipboardToast.show(message: r.message ?? NSLocalizedString("无法打开代码行数统计", comment: ""), style: .failure)
            }
        }
    }
}
