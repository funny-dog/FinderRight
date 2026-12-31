import Cocoa
import FinderSync
import FinderRightKit

// MARK: - FinderSync

class FinderSync: FIFinderSync {

    // MARK: - 静态图标与资源缓存（零 I/O、零解析延迟）
    static let cacheQueue = DispatchQueue(label: "com.finderright.app.sync.cache", qos: .utility)

    private static func getSymbolImage(named name: String) -> NSImage? {
        MenuIconRenderer.image(symbol: name, tint: .graphite, style: .modern)
    }

    private static func preloadSymbols() {
        let symbols = [
            "doc.badge.plus", "link", "link.circle", "character.cursor.ibeam", "arrow.right.circle",
            "terminal", "curlybraces", "scissors", "doc.on.clipboard", "xmark.circle",
            "arrowshape.turn.up.right", "plus.square.on.square", "star", "star.slash", "doc.zipper",
            "shippingbox.and.arrow.backward", "eye", "eye.slash", "number", "link.badge.plus", "printer"
        ]
        for s in symbols {
            _ = getSymbolImage(named: s)
        }
    }

    /// 冷启动打点：init 入口时间（进程被拉起后尽早记录）
    private static var initStartUptime: TimeInterval = 0
    private var didScheduleSymbolPreload = false
    /// 当前构建的新建文件菜单项缓存，供 newFile(_ sender:) 按 tag 索引
    var activeNewFileTemplates: [NewFileTemplateItem] = []
    var newFileDirectory: URL?
    var directoryTreeTarget: URL?
    var favoriteToggleTarget: URL?
    var permissionsTarget: URL?
    var activeDeveloperCommands: [DeveloperCommand] = []
    var commandSelection: [URL] = []
    var commandDirectory: URL?
    static let favoriteAvailability = FavoriteDirectoryAvailability()

    override init() {
        Self.initStartUptime = ProcessInfo.processInfo.systemUptime
        super.init()

        // 新卷可能是用户首次右键的位置，必须在枚举现有卷之前开始监听。
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            center.addObserver(self, selector: #selector(volumesChanged(_:)), name: name, object: nil)
        }
        let dirs = Self.buildMonitoredDirectories()
        FIFinderSyncController.default().directoryURLs = dirs

        // 注册剪切状态文件角标徽章（Finder 文件图标右下角显示）。
        // label 只是角标的辅助功能描述，界面上不可见，用字面量即可；菜单文案的本地化走 L()。
        logToFile("setBadgeImage registering: \(cutBadgeIdentifier)")
        FIFinderSyncController.default().setBadgeImage(createCutBadgeImage(), label: "已剪切", forBadgeIdentifier: cutBadgeIdentifier)
        logToFile("setBadgeImage registered for \(cutBadgeIdentifier)")

        // 服务快捷键剪切 / 粘贴由主 App 直接处理，扩展只能靠这条通知得知队列变化。
        // 必须在 init 注册：只用快捷键、从不展开右键菜单时，延后初始化永远不会执行。
        CutQueueChangeNotifier.observe { [weak self] in self?.handleCutQueueChanged() }

        // 后台预热编辑器与图标（派发即返回，不阻塞 init）
        DispatchQueue.global(qos: .utility).async {
            let config = SharedConfig.shared
            if config.isActionEnabled(MenuFeatureCatalog.openEditor) {
                Self.refreshInstalledEditorsAsync()
            }
            if config.isActionEnabled(MenuFeatureCatalog.moveTo) || config.isActionEnabled(MenuFeatureCatalog.copyTo) {
                _ = Self.favoriteAvailability.unavailablePaths(in: config.favoriteDirectories)
            }
        }

        let initMs = (ProcessInfo.processInfo.systemUptime - Self.initStartUptime) * 1000
        // 版本号写进日志：排查角标/回调问题时必须能区分「装的是哪一版扩展」
        let extVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
        logToFile("init done: pid=\(getpid()) v\(extVersion) \(String(format: "%.1f", initMs))ms monitoredDirs=\(dirs.map(\.path).sorted())")
    }

    // MARK: - 文件角标徽章回调

    /// ⚠️ 角标归属权：同一个目录被多个 Finder Sync 扩展注册时，Finder 只把
    /// requestBadgeIdentifier 交给**最先注册**该目录的扩展（即使它根本不用角标），
    /// 其余扩展只收到 beginObserving / 菜单回调，setBadgeIdentifier 也不会显示。
    /// 各扩展随 Finder 启动并发注册，先后顺序不确定，于是表现为「同一二进制有的会话
    /// 0 次回调、有的会话 200+ 次」。参考：Keka issue #608、FB7711264、Apple DTS 答复
    /// （Finder Sync 按「一个目录一个后备扩展」设计，重叠时归属不可靠）。
    ///
    /// 2026-10-02 实测：Keka 的 MonitoredURLs 与本扩展完全重叠（~/Desktop、~/Documents、
    /// ~/Downloads、/Volumes），是角标时有时无的直接原因；本扩展进程重启（例如重复
    /// `pluginkit -a`）会让我们成为最后注册者，重叠目录全部失去归属。
    ///
    /// 应对：收到本回调即证明持有该目录归属（记入 badgeProbe）；观察了目录却收不到时，
    /// 请主 App 短暂重启其他扩展取回归属（见 requestBadgeReclaimIfNeeded）。
    override func requestBadgeIdentifier(for url: URL) {
        withBadgeProbe { $0.recordBadgeRequest(itemPath: url.path) }
        // 热路径：大目录会为每个可见文件回调一次。不逐项写日志（性能 + 不留浏览记录）
        if currentCutQueuePaths().contains(normalizePath(url.path)) {
            logToFile("requestBadgeIdentifier: 剪切项 \(url.lastPathComponent)")
            setCutBadge(for: url)
            return
        }
        // 本进程从未打过剪切角标时，Finder 上不可能有我们的旧角标，无需逐个发清除消息
        cutBadgeLock.lock()
        let mayHaveStaleBadge = didSetCutBadge
        cutBadgeLock.unlock()
        if mayHaveStaleBadge {
            FIFinderSyncController.default().setBadgeIdentifier("", for: url)
        }
    }

    @objc private func volumesChanged(_ notification: Notification) {
        let controller = FIFinderSyncController.default()
        let current = controller.directoryURLs ?? []
        let updated = Self.monitoredDirectories(after: notification, current: current,
                                               scan: Self.buildMonitoredDirectories)
        // 重新注册可能改变角标归属，忽略不影响监控范围的通知。
        guard updated != current else { return }
        controller.directoryURLs = updated
        withBadgeProbe { $0.beginNewRegistrationEpoch() }
        logToFile("volumesChanged: \(notification.name.rawValue) directoryURLs \(current.count) → \(updated.count)")
    }

    static func monitoredDirectories(after notification: Notification, current: Set<URL>,
                                     scan: () -> Set<URL>) -> Set<URL> {
        // 卸载后旧 URL 已失效，即使同一路径很快又挂载，也要先撤销旧注册。
        // 通知中的 URL 和监控 URL 可能只有目录尾斜杠不同，按路径匹配。
        if notification.name == NSWorkspace.didUnmountNotification,
           let volume = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL {
            return current.filter { $0.path != volume.path }
        }
        return scan()
    }

    /// 构建需要监控的目录集合：用户主目录 + 桌面/下载/文稿 + 已挂载卷。
    ///
    /// ⚠️ 外接卷必须逐个注册：2026-10-02 实测只注册 `/Volumes` 时，Finder 对 `/Volumes/E`
    /// 等卷内目录**不会**回调 beginObserving / menu(for:)（目录匹配按卷进行，不跨卷继承）。
    /// 这也是挂载新卷时不得不重新设置 directoryURLs 的原因（见 volumesChanged）。
    ///
    /// FIFinderSync 只有当 Finder 当前目录在 directoryURLs 集合内（或其子目录内）时，
    /// 才会触发右键菜单与 requestBadgeIdentifier 回调。
    ///
    /// 这里显式列出 Desktop / Downloads / Documents 的真实路径，而不用
    /// `FileManager.urls(for:in:)`：沙箱 appex 里后者返回的是容器内私有路径
    /// （实测：…/Library/Containers/com.finderright.app.sync/Data/Desktop，且该目录并不存在），
    /// 注册等于没注册。真实目录本已被 home 覆盖，显式再列一次是无害的兜底。
    /// 注意：精确注册这些目录**不能**帮我们赢得角标归属 —— 其他扩展（如 Keka）注册了
    /// 完全相同的路径时仍是先注册者胜出（见 requestBadgeIdentifier 处的说明）。
    ///
    /// 注意：iCloud Drive、Google Drive 等云盘是 macOS 的 **File Provider 域**，目录归提供者
    /// 自己的扩展。Apple DTS 说明 Finder Sync 按「一个目录只归属一个扩展」设计，第三方扩展
    /// 本就不应期望在其中生效（https://github.com/aonez/Keka/issues/1327 中转述的 DTS 答复）。
    /// 实测：对这些路径的 directoryURLs 注册（含经安全书签授予目录访问后）不会触发
    /// `beginObservingDirectory` / `menu(for:)` 回调，且与完全磁盘访问无关 —— 那是文件权限，
    /// 这是扩展点按目录归属的路由。
    /// 因此这里不再尝试注册云盘路径；云盘文件夹的右键操作改由主 App 的 macOS Services 提供
    /// （见主 App 的 `ServicesProvider`）。
    private static func buildMonitoredDirectories() -> Set<URL> {
        let fm = FileManager.default
        let home = URL(fileURLWithPath: "/Users/\(NSUserName())")
        var dirs: Set<URL> = [
            home,
            home.appendingPathComponent("Desktop"),
            home.appendingPathComponent("Downloads"),
            home.appendingPathComponent("Documents")
        ]

        // 只读卷不注册：FinderSync 会把卷的侧边栏图标替换为主 App 图标，安装镜像改用 Services。
        if let volumes = fm.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeIsReadOnlyKey], options: [.skipHiddenVolumes]) {
            for vol in volumes {
                guard let isReadOnly = try? vol.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly else {
                    continue
                }
                if Self.shouldMonitorVolume(at: vol, isReadOnly: isReadOnly) {
                    dirs.insert(vol)
                }
            }
        }

        return dirs
    }

    static func shouldMonitorVolume(at url: URL, isReadOnly: Bool) -> Bool {
        let path = url.path
        return !isReadOnly && path != "/" && !path.hasPrefix("/System") && !path.hasPrefix("/private")
    }

    // MARK: - 上下文

    func currentContext() -> (directory: URL?, selectedItems: [URL], target: URL?) {
        let selected = FIFinderSyncController.default().selectedItemURLs() ?? []
        let target = FIFinderSyncController.default().targetedURL()
        let dir = target ?? selected.first?.deletingLastPathComponent()
        return (dir, selected, target)
    }

    func resolveWorkingDirectory() -> URL? {
        if let first = commandSelection.first {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: first.path, isDirectory: &isDir), isDir.boolValue {
                return first
            }
        }
        return commandDirectory ?? currentContext().directory
    }

    /// 按最近一次菜单上下文返回目标 URL：选中项菜单取 `commandSelection`，侧边栏或容器菜单取 `commandDirectory`。
    func resolveMenuTargetURLs() -> [URL] {
        if !commandSelection.isEmpty { return commandSelection }
        if let dir = commandDirectory { return [dir] }
        let (directory, selected, _) = currentContext()
        return selected.isEmpty ? [directory].compactMap { $0 } : selected
    }

    // MARK: - Directory Observation

    /// Finder 开始显示某个受监控目录时调用。目录内有剪切项、且本进程首次观察该目录时，顺带做一次角标归属探测：
    /// 持有归属的扩展会在同一秒内收到目录内可见项的 requestBadgeIdentifier，收不到则可能已丢失。
    override func beginObservingDirectory(at url: URL) {
        logToFile("beginObserving: \(url.path)")
        let dir = url.path
        // 用户刚进入目录，距离真正右键还有一段时间：顺手把这一层各项的大小预热进主 App 缓存。
        // 扩展本身读不到 ~/Documents 等目录（沙箱只放行 Downloads），必须借主 App 的权限。
        prefetchDiskUsage(in: url)
        // 只为确实含有剪切项的目录探测归属：没有剪切项就不需要角标，不应为此重启其他扩展
        guard BadgeOwnershipProbe.directory(dir, containsAnyOf: currentCutQueuePaths()) else { return }
        guard withBadgeProbe({ $0.beginProbe(directory: dir) }) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + badgeProbeDelay) { [weak self] in
            // 等待期间可能已粘贴或取消剪切，届时同样不再需要抢回
            guard BadgeOwnershipProbe.directory(dir, containsAnyOf: currentCutQueuePaths()) else { return }
            self?.requestBadgeReclaimIfNeeded(directory: dir, reason: "probe")
        }
    }

    /// 剪切队列被主 App 改写：对齐角标；快捷键剪切与右键剪切一样，需为新剪切项所在目录兜底抢回角标归属，
    /// 否则目录归属在别的 Finder Sync 扩展手里时角标根本不显示，看起来像「剪切没生效」。
    private func handleCutQueueChanged() {
        let added = reconcileCutBadgesWithQueue()
        let parents = Set(added.map { ($0 as NSString).deletingLastPathComponent })
        for dir in parents {
            requestBadgeReclaimIfNeeded(directory: dir, reason: "cut")
        }
    }

    /// 进入目录时请求主 App 预热这一层各项的大小。
    ///
    /// 为什么由主 App 做：扩展受沙箱限制，除 `~/Downloads` 外读不到大多数目录的内容
    /// （实测 `~/Documents`、`~/codes` 连目录列表都拿不到），因此只能把「目录路径」交给
    /// 主 App（有完全磁盘访问），由它列出子项并逐个计算、写入缓存。
    ///
    /// 时机价值：用户进入目录到真正右键通常有几秒，这段时间足够把结果算好；
    /// 右键时直接命中缓存，就是真正的「立即显示」，而不是「正在计算…」。
    private func prefetchDiskUsage(in directory: URL) {
        guard SharedConfig.shared.isActionEnabled(MenuFeatureCatalog.diskUsage) else { return }
        guard Self.shouldPrefetch(directory: directory.path) else { return }

        IPCClient.shared.callAsync(
            action: "prefetchDiskUsage",
            payload: ["directory": .string(directory.path)],
            timeout: 60
        ) { result in
            logToFile("prefetchDiskUsage \(directory.lastPathComponent): success=\(result.success) msg=\(result.message ?? "")")
        }
    }

    /// 同一目录在本次进程生命周期内只预热一次；数量上限防止浏览大量目录时无限增长
    private static var prefetchedDirectories: Set<String> = []
    private static let prefetchedLock = NSLock()

    private static func shouldPrefetch(directory: String) -> Bool {
        prefetchedLock.lock()
        defer { prefetchedLock.unlock() }
        if prefetchedDirectories.contains(directory) { return false }
        if prefetchedDirectories.count > 200 { prefetchedDirectories.removeAll() }
        prefetchedDirectories.insert(directory)
        return true
    }

    override func endObservingDirectory(at url: URL) {
        logToFile("endObserving: \(url.path)")
    }

    // MARK: - 角标归属抢回

    /// 目录归属未确认时，请主 App 短暂重启其他 Finder Sync 扩展以取回角标归属。
    ///
    /// - reason `probe`：目录观察后的被动探测。主 App 未运行时不发（IPC 会唤醒主 App，
    ///   不应因被动探测拉起用户主动退出的 App），留给剪切时兜底。
    /// - reason `cut`：剪切时兜底，剪切本身就会唤醒主 App。
    ///
    /// 配额与并发由 BadgeOwnershipProbe 约束：每进程至多受理一次、同一时刻一个在途请求；
    /// 探测撞上在途请求时稍后重试，确保同时观察的多个目录不会被漏判。
    func requestBadgeReclaimIfNeeded(directory: String, reason: String) {
        let (owned, inFlight, allowed) = withBadgeProbe {
            ($0.isOwned(directory: directory), $0.reclaimInFlight, $0.canRequestReclaim(directory: directory))
        }
        if owned {
            if reason == "probe" { logToFile("badgeProbe dir=\(directory) owned") }
            return
        }
        if inFlight {
            if reason == "probe" {
                DispatchQueue.main.asyncAfter(deadline: .now() + badgeProbeDelay) { [weak self] in
                    self?.requestBadgeReclaimIfNeeded(directory: directory, reason: reason)
                }
            }
            return
        }
        guard allowed else { return }

        SharedConfig.shared.reload()
        guard SharedConfig.shared.badgeOwnershipReclaim else {
            logToFile("badgeProbe dir=\(directory) lost（自动解决角标冲突已关闭）")
            return
        }
        if reason == "probe",
           NSRunningApplication.runningApplications(withBundleIdentifier: IPCBridge.mainAppBundleIdentifier).isEmpty {
            logToFile("badgeProbe dir=\(directory) lost（主 App 未运行，留待剪切时兜底）")
            return
        }

        withBadgeProbe { $0.noteReclaimAttempt() }
        logToFile("badgeReclaim request reason=\(reason) dir=\(directory)")
        IPCClient.shared.callAsync(action: BadgeReclaimIPC.action, payload: [
            "directory": .string(directory),
            "requester": .string(withBadgeProbe { $0.requesterId(pid: getpid()) }),
            "reason": .string(reason)
        ], timeout: 5) { r in
            let outcome = BadgeReclaimOutcome(success: r.success, message: r.message)
            withBadgeProbe { $0.noteReclaimResponse(directory: directory, outcome: outcome) }
            guard outcome == .accepted else {
                logToFile("badgeReclaim rejected dir=\(directory) msg=\(r.message ?? "")")
                return
            }
            logToFile("badgeReclaim accepted dir=\(directory)")
            DispatchQueue.main.asyncAfter(deadline: .now() + badgeReclaimVerifyDelay) {
                let regained = withBadgeProbe { $0.isOwned(directory: directory) }
                logToFile(regained
                    ? "badgeReclaim verified dir=\(directory)"
                    : "badgeReclaim still lost dir=\(directory)（可能来自 File Provider 域等无法处理的接管）")
            }
        }
    }

    // MARK: - Context Menu

    override func menu(for menuKind: FIMenuKind) -> NSMenu {
        let menuStart = ProcessInfo.processInfo.systemUptime
        // 读取主 App 设置界面最新写入的功能开关 / 终端 / 编辑器偏好
        let config = SharedConfig.shared
        config.reload()

        let (_, selected, target) = currentContext()

        // 先解析位置，再按位置确定目标目录（侧边栏右键时光标项在 selected.first，而 target 是当前窗口目录）
        let location: MenuTargetLocation
        let showsDiskUsage: Bool
        switch menuKind {
        case .contextualMenuForContainer:
            location = .container
            showsDiskUsage = true
        case .contextualMenuForSidebar:
            location = .sidebar
            showsDiskUsage = false
        case .contextualMenuForItems:
            location = .items
            showsDiskUsage = true
        case .toolbarItemMenu:
            location = .items
            showsDiskUsage = false
        @unknown default:
            location = .items
            showsDiskUsage = false
        }

        let directory = location.resolvedDirectory(target: target, selection: selected)
        let hasSelection = !selected.isEmpty
        let exts = selected.prefix(10).map { $0.pathExtension.lowercased() }.joined(separator: ",")
            + (selected.count > 10 ? "..." : "")
        logToFile("menu(for:) kind=\(menuKind.rawValue) selected=\(selected.count) exts=[\(exts)] dir=\(directory?.lastPathComponent ?? "nil")")

        let style = config.menuIconStyle

        // 剪切队列状态：剪切 / 粘贴 / 取消剪切的显示与文案都依赖它
        let cutPaths = currentCutQueuePaths()
        let hasCut = !cutPaths.isEmpty

        // 兜底刷新角标：对仍处于剪切队列的选中项再推一次角标标识，覆盖重绘时序问题
        if hasSelection, hasCut {
            var pushed = 0
            for url in selected.prefix(50) where cutPaths.contains(normalizePath(url.path)) {
                setCutBadge(for: url)
                pushed += 1
            }
            if pushed > 0 { logToFile("menu(for:) badge refresh: \(pushed) cut item(s)") }
        }

        typealias C = MenuFeatureCatalog
        var enabledFeatureIds = Set(C.all.lazy.map(\.id).filter(config.isActionEnabled))
        let hasPrinter = enabledFeatureIds.contains(C.print) && config.hasAvailablePrinters
        let selectionKind = SelectionKind.resolve(
            selected, location: location, enabled: enabledFeatureIds,
            hasPrinter: hasPrinter, textMaxBytes: config.copyFileContentMaxBytes
        )
        let isContainerContext = location == .container || location == .sidebar
        directoryTreeTarget = isContainerContext ? directory
            : (selectionKind == .singleFolder ? selected.first : nil)
        activeDeveloperCommands = config.developerToolsEnabled ? config.developerCommands : []
        commandSelection = isContainerContext ? [] : selected
        commandDirectory = directory

        // 剪切队列状态判断
        let cutState = hasCut ? CutState.evaluate(
            cutPaths: cutPaths,
            selectedPaths: selected.map(\.path),
            targetDirectory: directory?.path
        ) : CutState(count: 0, isSelectionSubsetOfCut: false)

        // 菜单标题、模板和剪贴板新建共用同一个目录，执行时不再跟随选区变化。
        let showBackgroundActions = menuKind == .contextualMenuForItems && config.showBackgroundActionsOnSelection
        let needsDirectory = enabledFeatureIds.contains(C.newFile)
            && (isContainerContext || selected.isEmpty || showBackgroundActions)
        newFileDirectory = needsDirectory ? location.newFileDirectory(target: target, selection: selected) : nil
        if newFileDirectory == nil { enabledFeatureIds.remove(C.newFile) }
        let newFileDirectoryName = newFileDirectory.map { url in
            showBackgroundActions && selectionKind == .singleFolder
                ? FileManager.default.displayName(atPath: url.path) : url.lastPathComponent
        }

        // 新建文件模板缓存与纯数据
        if newFileDirectory != nil {
            let hidden = config.hiddenNewFileTemplates
            activeNewFileTemplates = NewFileTemplateCatalog.resolvedTemplates(
                order: config.newFileOrder, customTemplates: config.customFileTemplates
            ).filter { !hidden.contains($0.id) }
        } else {
            activeNewFileTemplates = []
        }
        let templateData = activeNewFileTemplates.enumerated().map { index, item in
            let name = item.isCustom ? (item.name.isEmpty ? ".\(item.fileExtension)" : "\(item.name) (.\(item.fileExtension))") : item.name
            return MenuTemplateData(id: item.id, displayName: name, systemImage: item.systemImage, tint: item.tint, tag: index, isCustom: item.isCustom)
        }

        // 终端配置与纯数据
        let terminals = enabledFeatureIds.contains(C.openTerminal) ? TerminalCatalog.menuTerminals(
            selected: config.selectedTerminals,
            preferred: config.preferredTerminal,
            order: config.terminalOrder) : []
        self.terminalMenuIds = terminals.map(\.bundleIdentifier)
        let terminalData = terminals.enumerated().map { index, t in
            MenuTerminalData(bundleIdentifier: t.bundleIdentifier, name: t.name, icon: t.icon, tag: index)
        }

        // 编辑器配置与纯数据
        let needsEditors = enabledFeatureIds.contains(C.openEditor) && (hasSelection || location == .sidebar)
        let editors = needsEditors ? installedEditors() : []
        cacheEditorMenuIds(editors)
        let editorData = editors.enumerated().map { index, e in
            MenuEditorData(bundleIdentifier: e.id, name: e.name, icon: nil, tag: index)
        }

        // 常用目录配置与纯数据
        let needsMove = !commandSelection.isEmpty && enabledFeatureIds.contains(C.moveTo)
        let needsCopy = !commandSelection.isEmpty && enabledFeatureIds.contains(C.copyTo)
        let favoriteData = needsMove || needsCopy
            ? Self.favoriteMenuData(for: commandSelection, move: needsMove, copy: needsCopy) : []

        let undoState = enabledFeatureIds.contains(C.undo) ? UndoMenuState.read() : nil
        let undoTitle = undoState.flatMap {
            $0.showsInContextMenu ? UndoText.menuTitle(for: $0, localize: self.L) : nil
        }
        let imageState: ImageMenuState? = location == .items
            && enabledFeatureIds.contains(C.imageTools)
            ? ImageMenuState.evaluate(selection: selected) : nil

        // 磁盘占用文案必须先算好再构建菜单：菜单由 Finder 进程复制后绘制，
        // 返回之后再改标题不会刷新。算不出来时显示「正在计算」，主 App 会继续算完并缓存。
        // 未开启该功能时直接跳过，绝不在右键菜单弹出路径上发起同步 IPC 阻塞。
        let isDiskUsageEnabled = showsDiskUsage && enabledFeatureIds.contains(C.diskUsage)
        let diskUsage = isDiskUsageEnabled ? diskUsageItem(for: selected, directory: directory, location: location) : nil

        let isPermissionsEnabled = enabledFeatureIds.contains(C.filePermissions)
        let filePermissions = isPermissionsEnabled ? filePermissionsItem(for: selected, directory: directory, location: location) : nil
        self.permissionsTarget = filePermissions?.target

        let resolvedHome = IPCBridge.realUserHomeDirectory.resolvingSymlinksInPath().path
        let resolvedTmp = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath().path
        let allowsDirectorySource = directory.map {
            PathAccessPolicy.isAllowed($0.resolvingSymlinksInPath().path, role: .source, home: resolvedHome, temporaryDirectory: resolvedTmp)
        } ?? true
        let allowsSelectionSource = commandSelection.allSatisfy {
            PathAccessPolicy.isAllowed($0.resolvingSymlinksInPath().path, role: .source, home: resolvedHome, temporaryDirectory: resolvedTmp)
        }
        let selectionHiddenState: SelectionHiddenState
        if location == .items,
           !commandSelection.isEmpty,
           allowsSelectionSource,
           enabledFeatureIds.contains(C.hideItems) {
            selectionHiddenState = ItemVisibility.inspectSelectionState(urls: commandSelection)
        } else {
            selectionHiddenState = .none
        }

        let favoriteToggleState: FavoriteDirectoryToggleState
        if let targetDir = directoryTreeTarget,
           enabledFeatureIds.contains(C.toggleFavoriteDirectory),
           PathAccessPolicy.isAllowed(
               targetDir.resolvingSymlinksInPath().path,
               role: .destination,
               home: resolvedHome,
               temporaryDirectory: resolvedTmp
           ) {
            favoriteToggleState = FavoriteDirectories.contains(targetDir.path, in: config.favoriteDirectories)
                ? .canRemove : .canAdd
            self.favoriteToggleTarget = targetDir
        } else {
            favoriteToggleState = .none
            self.favoriteToggleTarget = nil
        }

        let input = MenuBuildInput(
            location: location,
            selection: selectionKind,
            enabledFeatureIds: enabledFeatureIds,
            menuOrder: config.menuOrder,
            developerMenuOrder: config.developerMenuOrder,
            developerCommands: activeDeveloperCommands,
            cutState: cutState,
            undoTitle: undoTitle,
            newFileTemplates: templateData,
            newFileFromClipboard: newFileDirectory != nil && config.newFileFromClipboard,
            showBackgroundActionsOnSelection: showBackgroundActions,
            newFileDirectoryName: newFileDirectoryName,
            terminals: terminalData,
            editors: editorData,
            favoriteDirectories: favoriteData,
            imageMenuState: imageState,
            diskUsageTitle: diskUsage?.title,
            diskUsageToolTip: diskUsage?.toolTip,
            isDiskUsageInteractive: diskUsage?.isInteractive ?? false,
            filePermissionsTitle: filePermissions?.title,
            filePermissionsToolTip: filePermissions?.toolTip,
            hasAvailablePrinters: hasPrinter,
            allowsDirectorySource: allowsDirectorySource,
            allowsSelectionSource: allowsSelectionSource,
            selectionHiddenState: selectionHiddenState,
            favoriteToggleState: favoriteToggleState
        )

        let nodes = MenuTreeBuilder.buildMenuTree(input: input)
        let usesNativeShortcuts = menuKind == .toolbarItemMenu
        let showShortcuts = !usesNativeShortcuts && config.showMenuShortcuts
        let shortcuts = usesNativeShortcuts || showShortcuts ? config.shortcuts : [:]
        let menu = renderMenu(nodes: nodes, editors: editors, style: style,
                              shortcuts: shortcuts, showShortcuts: showShortcuts,
                              usesNativeShortcuts: usesNativeShortcuts)

        // 冷启动打点：仅首次菜单记录 init→首菜单间隔与菜单构建耗时，之后执行延后初始化
        if !didScheduleSymbolPreload {
            didScheduleSymbolPreload = true
            let sinceInitMs = (menuStart - Self.initStartUptime) * 1000
            let buildMs = (ProcessInfo.processInfo.systemUptime - menuStart) * 1000
            logToFile("coldStart: initToFirstMenu=\(String(format: "%.1f", sinceInitMs))ms firstMenuBuild=\(String(format: "%.1f", buildMs))ms")
            DispatchQueue.main.async { Self.preloadSymbols() }
        }
        return menu
    }

    private static func favoriteMenuData(for selected: [URL], move: Bool, copy: Bool) -> [MenuFavoriteData] {
        let favorites = SharedConfig.shared.orderedFavoriteDirectories
        guard !favorites.isEmpty else { return [] }
        let unavailable = Self.favoriteAvailability.unavailablePaths(in: favorites)
        let names = FavoriteDirectories.displayNames(for: favorites, home: IPCBridge.realUserHomeDirectory.path)
        return zip(favorites, names).enumerated().map { index, pair in
            let (path, name) = pair
            let isUnav = unavailable.contains(path)
            let canTransfer = move && !isUnav && selected.contains {
                FileTransferCheck.check(source: normalizePath($0.path), destinationDirectory: path, mode: .move) == .ok
            }
            let canCopy = copy && !isUnav && selected.contains {
                FileTransferCheck.check(source: normalizePath($0.path), destinationDirectory: path, mode: .copy) == .ok
            }
            return MenuFavoriteData(path: path, displayName: name, isUnavailable: isUnav, canTransfer: canTransfer, tag: index, canCopy: canCopy)
        }
    }

    // MARK: - 磁盘占用

    /// 计算要显示在菜单里的磁盘占用文案、悬浮提示与是否可交互。返回 nil 表示这次不显示该行。
    ///
    /// 用短超时同步等主 App：菜单由 Finder 进程复制后绘制，返回后再改标题不会刷新，
    /// 所以必须在返回菜单前拿到结果。算不完就显示「正在计算」，主 App 会继续算完并缓存。
    private func diskUsageItem(
        for selected: [URL],
        directory: URL?,
        location: MenuTargetLocation
    ) -> (title: String, toolTip: String, isInteractive: Bool)? {
        guard let url = DiskUsage.target(location: location, selected: selected, directory: directory) else { return nil }

        let started = ProcessInfo.processInfo.systemUptime
        let result = IPCClient.shared.call(
            action: "diskUsage",
            payload: ["path": .string(url.path)],
            timeout: Self.diskUsageTimeout
        )
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - started) * 1000
        let bytes = result.success ? result.message.flatMap { Int64($0) } : nil

        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)

        if let bytes {
            logToFile("diskUsage hit: \(DiskUsage.formatted(bytes)) in \(String(format: "%.0f", elapsedMs))ms")
            let tip = isDir.boolValue ? String(format: L("%@\n点击查看子项占用排行"), url.path) : url.path
            return (String(format: L("占用：%@"), DiskUsage.formatted(bytes)), tip, isDir.boolValue)
        }
        logToFile("diskUsage pending: \(String(format: "%.0f", elapsedMs))ms path=\(url.lastPathComponent)")
        let tip = isDir.boolValue
            ? L("目录较大，点击打开占用详情，或稍后再次右键")
            : url.path
        return (L("占用：正在计算…"), tip, isDir.boolValue)
    }

    /// 解析要显示在菜单中的文件权限
    private func filePermissionsItem(
        for selected: [URL],
        directory: URL?,
        location: MenuTargetLocation
    ) -> (title: String, toolTip: String, target: URL)? {
        let targetURL: URL?
        if location == .container || location == .sidebar {
            targetURL = directory
        } else if selected.count == 1 {
            targetURL = selected.first
        } else {
            targetURL = nil
        }
        guard let url = targetURL, let perm = FilePermissions.permissions(at: url.path) else { return nil }
        return (perm.menuTitle(localize: self.L), perm.toolTip(localize: self.L), url)
    }

    /// 单次磁盘占用请求的等待上限。常规目录实测 0–70 ms，留到 250 ms 仍几乎无感；
    /// 再大就会让右键菜单出现可感知的迟滞。
    static let diskUsageTimeout: TimeInterval = 0.25

    // MARK: - 菜单构建与渲染

    private static let englishBundle: Bundle? = {
        guard let path = Bundle.main.path(forResource: "en", ofType: "lproj") else { return nil }
        return Bundle(path: path)
    }()

    /// 本地化菜单标题（按 SharedConfig.appLanguage 选择资源或系统本地化）
    func L(_ title: String) -> String {
        switch SharedConfig.shared.appLanguage {
        case "en":
            return Self.englishBundle?.localizedString(forKey: title, value: nil, table: nil) ?? title
        case "zh-Hans":
            return title
        default:
            return NSLocalizedString(title, comment: "menu item")
        }
    }

    func selector(for actionId: String) -> Selector? {
        switch actionId {
        case "newFile": return #selector(self.newFile(_:))
        case "newFileFromClipboard": return #selector(self.newFileFromClipboard(_:))
        case "copyPath": return #selector(self.copyPath(_:))
        case "showDiskUsageDetail": return #selector(self.showDiskUsageDetail(_:))
        case "showCutQueueDetail": return #selector(self.showCutQueueDetail(_:))
        case "copyProjectRelativePath": return #selector(self.copyProjectRelativePath(_:))
        case "copyDirectoryTree": return #selector(self.copyDirectoryTree(_:))
        case "runCustomCommand": return #selector(self.runCustomCommand(_:))
        case "compareFiles": return #selector(self.compareFiles(_:))
        case "gitStatus": return #selector(self.gitStatus(_:))
        case "copyFileName": return #selector(self.copyFileName(_:))
        case "copyFileContent": return #selector(self.copyFileContent(_:))
        case "copyAdaptiveLink": return #selector(self.copyAdaptiveLink(_:))
        case "copyFileHash": return #selector(self.copyFileHash(_:))
        case "goToDirectory": return #selector(self.goToDirectory(_:))
        case "openTerminal": return #selector(self.openTerminal(_:))
        case "openEditor": return #selector(self.openEditorWith(_:))
        case "cutFiles": return #selector(self.cutFiles(_:))
        case "removeFromCutQueue": return #selector(self.removeFromCutQueue(_:))
        case "cancelCut": return #selector(self.cancelCut(_:))
        case "pasteFiles": return #selector(self.pasteFiles(_:))
        case "moveToFavorite": return #selector(self.moveToFavorite(_:))
        case "copyToFavorite": return #selector(self.copyToFavorite(_:))
        case "moveToOther": return #selector(self.moveToOther(_:))
        case "copyToOther": return #selector(self.copyToOther(_:))
        case "addFavoriteDirectory": return #selector(self.addFavoriteDirectory(_:))
        case "removeFavoriteDirectory": return #selector(self.removeFavoriteDirectory(_:))
        case "batchRename": return #selector(self.batchRename(_:))
        case "hideSelectedItems": return #selector(self.hideSelectedItems(_:))
        case "unhideSelectedItems": return #selector(self.unhideSelectedItems(_:))
        case "manageFavorites": return #selector(self.manageFavorites(_:))
        case "createSymlink": return #selector(self.createSymlink(_:))
        case "archiveOperation": return #selector(self.archiveOperation(_:))
        case "convertImage": return #selector(self.convertImage(_:))
        case "scaleImage": return #selector(self.scaleImage(_:))
        case "printFiles": return #selector(self.printFiles(_:))
        case "toggleHiddenFiles": return #selector(self.toggleHiddenFiles(_:))
        case "undoLast": return #selector(self.undoLast(_:))
        case "copyFilePermissions": return #selector(self.copyFilePermissions(_:))
        case "lineCount": return #selector(self.lineCount(_:))
        default: return nil
        }
    }

    /// 将 Kit 纯数据树渲染为 NSMenu
    func renderMenu(title: String = "FinderRight", nodes: [MenuDataNode], editors: [KnownEditor] = [],
                    style: MenuIconStyle, shortcuts: [String: ActionShortcut], showShortcuts: Bool,
                    usesNativeShortcuts: Bool = false) -> NSMenu {
        let menu = NSMenu(title: title)
        menu.autoenablesItems = false
        let rows = nodes.map { (title: $0.localizedTitle(L), shortcut: $0.shortcut(in: shortcuts)) }
        let titles = showShortcuts ? MenuShortcutLayout.titles(for: rows) : rows.map(\.title)
        for (index, node) in nodes.enumerated() {
            let itemShortcut = usesNativeShortcuts ? rows[index].shortcut : nil
            switch node.kind {
            case .separator:
                menu.addItem(.separator())
            case .action(let actionId, let tag):
                let item = makeItem(from: node, action: selector(for: actionId), tag: tag, style: style,
                                    title: titles[index], shortcut: itemShortcut)
                if case .action(let actionId, let index) = node.kind,
                   actionId == "openEditor", editors.indices.contains(index), style != .none {
                    item.image = editorMenuIcon(for: editors[index].id)
                }
                // 磁盘占用行用主题色图标：菜单文字颜色由 Finder 决定（会丢弃 attributedTitle
                // 的颜色），主题色只能落在图标上
                if node.id == MenuFeatureCatalog.diskUsage, style != .none {
                    let accent = FRThemeID.current.palette.accent.resolved(for: NSApp.effectiveAppearance)
                    item.image = MenuIconRenderer.image(symbol: "internaldrive", color: accent, style: style)
                }
                menu.addItem(item)
            case .submenu(let children):
                let item = makeItem(from: node, action: nil, tag: 0, style: style,
                                    title: titles[index], shortcut: itemShortcut)
                let subMenu = renderMenu(title: rows[index].title, nodes: children, editors: editors, style: style,
                                         shortcuts: shortcuts, showShortcuts: showShortcuts,
                                         usesNativeShortcuts: usesNativeShortcuts)
                item.setSubmenuOrSingleAction(subMenu)
                menu.addItem(item)
            }
        }
        return menu
    }

    /// 根据纯数据节点生成 NSMenuItem
    private func makeItem(
        from node: MenuDataNode,
        action: Selector?,
        tag: Int,
        style: MenuIconStyle,
        title: String,
        shortcut: ActionShortcut?
    ) -> NSMenuItem {
        let key = shortcut?.key ?? ""
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        item.tag = tag
        if let shortcut, !key.isEmpty {
            item.keyEquivalentModifierMask = NSEvent.ModifierFlags(rawValue: UInt(shortcut.modifiers))
        } else {
            item.keyEquivalentModifierMask = []
        }

        item.isEnabled = node.isEnabled
        item.toolTip = node.toolTip

        if let systemImage = node.systemImage {
            switch style {
            case .none:
                item.image = nil
            case .modern where node.themeColor == nil || !node.isExplicitTheme:
                item.image = Self.getSymbolImage(named: systemImage)
            case .modern, .tinted, .tile:
                if let themeColor = node.themeColor {
                    item.image = MenuIconRenderer.image(symbol: systemImage, theme: themeColor, style: style)
                } else {
                    item.image = MenuIconRenderer.image(symbol: systemImage, tint: node.tint, style: style)
                }
            }
        }

        return item
    }

    /// 「打开终端」子菜单项对应的终端 id，按 tag 索引
    var terminalMenuIds: [String] = []

}
