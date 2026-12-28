import SwiftUI
import AppKit
import FinderRightKit

// MARK: - 数据模型

final class DiskUsageModel: ObservableObject {
    @Published private(set) var targetURL: URL?
    @Published private(set) var history: [URL] = []
    @Published private(set) var breakdown: DiskUsageBreakdown?
    @Published private(set) var partialItems: [DiskUsageItem] = []
    @Published private(set) var pendingDirectories: [DiskUsageProgress.PendingDirectory] = []
    @Published private(set) var accumulatedBytes: Int64 = 0
    @Published private(set) var isDirectoryEnumerationFinished: Bool = false
    @Published private(set) var volumeInfo: String?
    @Published private(set) var volumeUsageRatio: Double?
    @Published private(set) var isLoading: Bool = false
    @Published private(set) var error: String?
    @Published var copiedFeedback: Bool = false
    @Published private(set) var hasExternalChanges: Bool = false

    var canGoBack: Bool { !history.isEmpty }
    var hasPartialContent: Bool { !partialItems.isEmpty || !pendingDirectories.isEmpty }

    /// 后台增量合并间隔（100–200 ms 窗口内合并，首批仍即时推送）
    var progressMergeInterval: TimeInterval = 0.14
    /// 可选扫描注入点（供无头测试以确定性同步点验证流式交付与迟到回调防护）
    var scannerForTesting: ((URL, @escaping () -> Bool, @escaping (DiskUsageProgress) -> Void) -> DiskUsageBreakdown?)?

    private let queue = DispatchQueue(label: "com.finderright.app.disk-usage-scan", qos: .userInitiated)
    private let mergeQueue = DispatchQueue(label: "com.finderright.app.disk-usage-merge", qos: .userInitiated)
    private let watcherQueue = DispatchQueue(label: "com.finderright.app.disk-usage-watch", qos: .utility)
    private var watcher: SubtreeWatcher?
    private var scanRevision = 0
    private var completedRevision = 0
    private var scanOperation: BlockOperation?

    // 仅在 mergeQueue 串行访问，避免持锁触发 UI 或整表拷贝排序
    private var activeMergeRevision = 0
    private var pendingAppendItems: [DiskUsageItem] = []
    private var seenPartialPaths: Set<String> = []
    private var seenPartialBytes: Int64 = 0
    private var finishedDirectoryPaths: Set<String> = []
    private var pendingDirectoryOrder: [DiskUsageProgress.PendingDirectory] = []
    private var pendingDirectoryIndexByPath: [String: Int] = [:]
    private var highestAppliedSequence: UInt64 = 0
    private var latestAccumulatedBytes: Int64 = 0
    private var latestEnumerationFinished = false
    private var hasEmittedFirstBatch = false
    private var scheduledFlushWork: DispatchWorkItem?

    func open(at url: URL) {
        history.removeAll()
        navigate(to: url)
    }

    func enterDirectory(_ url: URL) {
        if let current = targetURL {
            history.append(current)
        }
        navigate(to: url)
    }

    func goBack() {
        guard let previous = history.popLast() else { return }
        navigate(to: previous)
    }

    private func watchChanges(at url: URL, revision: Int) {
        // 每轮扫描独立接收事件，刷新或切换目录前排队的回调不能标记新结果。
        watcher = SubtreeWatcher(queue: watcherQueue, fileEvents: true) { [weak self] changes in
            guard Self.hasRelevantExternalChange(changes, watching: url) else { return }
            DispatchQueue.main.async {
                guard let self, self.scanRevision == revision, !self.hasExternalChanges else { return }
                self.hasExternalChanges = true
                self.watcher?.stop()
            }
        }
        watcher?.watch([DiskUsage.canonicalPath(for: url)])
    }

    /// 过滤后台常驻写入噪声：浏览主目录（或其上级）时忽略 `~/Library` 与子路径隐藏目录（`.*`），
    /// 主动进入这些目录时照常响应变更。
    static func hasRelevantExternalChange(
        _ changes: [FSEventChange],
        watching rootURL: URL,
        homePath: String = IPCBridge.realUserHomeDirectory.path
    ) -> Bool {
        func normalize(_ path: String) -> String {
            let trimmed = URL(fileURLWithPath: path).standardizedFileURL.path
            if FileManager.default.fileExists(atPath: trimmed) {
                return DiskUsage.canonicalPath(forPath: trimmed)
            }
            var current = URL(fileURLWithPath: trimmed)
            var tail: [String] = []
            while current.path != "/" && !FileManager.default.fileExists(atPath: current.path) {
                let parent = current.deletingLastPathComponent()
                if parent.path == current.path { break }
                tail.append(current.lastPathComponent)
                current = parent
            }
            var resolved = URL(fileURLWithPath: DiskUsage.canonicalPath(forPath: current.path))
            for part in tail.reversed() {
                resolved.appendPathComponent(part)
            }
            return resolved.path
        }

        let root = normalize(rootURL.path)
        let home = normalize(homePath)
        let homeLibrary = home == "/" ? "/Library" : home + "/Library"

        func isSameOrDescendant(_ path: String, of base: String) -> Bool {
            path == base || path.hasPrefix(base == "/" ? "/" : base + "/")
        }

        let watchingInsideLibrary = isSameOrDescendant(root, of: homeLibrary)

        for change in changes {
            if change.requiresFullReset {
                return true
            }
            let eventPath = normalize(change.path)
            if !watchingInsideLibrary && isSameOrDescendant(eventPath, of: homeLibrary) {
                continue
            }
            if eventPath != root && isSameOrDescendant(eventPath, of: root) {
                let prefixLength = root == "/" ? 1 : root.count + 1
                let relative = eventPath.dropFirst(prefixLength)
                if relative.split(separator: "/").contains(where: { $0.hasPrefix(".") }) {
                    continue
                }
                // 上层目录只展示子目录合计。直接查看数据库所在目录时仍提示辅助文件的增删。
                if relative.contains("/"), isSQLiteBackgroundWrite(eventPath) { continue }
            }
            return true
        }
        return false
    }

    /// SQLite 后台连接可能反复创建并移除空 WAL 和初始的 32 KiB 共享内存文件。
    /// 仅在同名数据库存在时忽略这类事件，保留主库写入、非空 WAL 和共享内存增长提示。
    private static func isSQLiteBackgroundWrite(_ path: String) -> Bool {
        guard path.hasSuffix("-shm") || path.hasSuffix("-wal") else { return false }
        let database = String(path.dropLast(4))
        guard ["sqlite", "sqlite3", "db", "db3"].contains((database as NSString).pathExtension.lowercased()),
              case .regularFile = DiskUsage.probe(atPath: database) else { return false }
        switch DiskUsage.probe(atPath: path) {
        case .regularFile(let bytes): return path.hasSuffix("-shm") ? bytes <= 32 * 1024 : bytes == 0
        case .directory: return false
        case nil: return true // 短命辅助文件可能在收到事件前就已消失。
        }
    }

    private func navigate(to url: URL) {
        targetURL = url
        breakdown = nil
        resetPartialState()
        error = nil
        volumeInfo = nil
        volumeUsageRatio = nil
        hasExternalChanges = false
        refresh()
    }

    func refresh() {
        guard let url = targetURL else { return }
        scanRevision += 1
        let revision = scanRevision
        scanOperation?.cancel()
        watcher?.stop()
        breakdown = nil
        resetPartialState()
        isLoading = true
        error = nil
        hasExternalChanges = false

        resetMergeState(for: revision)
        updateVolumeInfo(for: url)

        let startCacheRevision = FinderRightService.currentDiskUsageCacheRevision()
        let customScanner = scannerForTesting
        let operation = BlockOperation()
        operation.addExecutionBlock { [weak self, weak operation] in
            guard let self, let operation, !operation.isCancelled else { return }
            let rootStamp = DiskUsageStamp.captureDirectory(atPath: url.path)
            let isCancelledCheck: () -> Bool = { [weak operation] in
                operation?.isCancelled ?? true
            }
            let progressHandler: (DiskUsageProgress) -> Void = { [weak self, weak operation] progress in
                guard let self, let operation, !operation.isCancelled else { return }
                self.enqueueProgress(progress, revision: revision, operation: operation)
            }

            let breakdown: DiskUsageBreakdown?
            if let customScanner {
                breakdown = customScanner(url, isCancelledCheck, progressHandler)
            } else {
                breakdown = DiskUsage.inspectDirectChildren(
                    at: url,
                    isCancelled: isCancelledCheck,
                    onProgress: progressHandler
                )
            }

            // 先在 mergeQueue 封口该 revision 并取消挂起的合并 flush，确保迟到批次绝不覆盖终态
            self.finalizeMerge(for: revision)

            if let breakdown, !operation.isCancelled {
                FinderRightService.recordDiskUsageBreakdown(
                    breakdown,
                    rootStamp: rootStamp,
                    since: startCacheRevision
                )
            }

            DispatchQueue.main.async { [weak self] in
                guard let self, self.scanRevision == revision, !operation.isCancelled else { return }
                self.completedRevision = revision
                self.isLoading = false
                self.resetPartialState()
                if let breakdown {
                    self.breakdown = breakdown
                    self.watchChanges(at: url, revision: revision)
                } else {
                    self.error = NSLocalizedString("无法统计该目录的磁盘占用，请检查读取权限", comment: "")
                }
            }
        }
        scanOperation = operation
        queue.async { operation.start() }
    }

    private func resetPartialState() {
        partialItems = []
        pendingDirectories = []
        accumulatedBytes = 0
        isDirectoryEnumerationFinished = false
    }

    private func resetMergeState(for revision: Int) {
        mergeQueue.async { [weak self] in
            guard let self else { return }
            self.scheduledFlushWork?.cancel()
            self.scheduledFlushWork = nil
            self.activeMergeRevision = revision
            self.pendingAppendItems.removeAll(keepingCapacity: false)
            self.seenPartialPaths.removeAll(keepingCapacity: false)
            self.seenPartialBytes = 0
            self.finishedDirectoryPaths.removeAll(keepingCapacity: false)
            self.pendingDirectoryOrder.removeAll(keepingCapacity: false)
            self.pendingDirectoryIndexByPath.removeAll(keepingCapacity: false)
            self.highestAppliedSequence = 0
            self.latestAccumulatedBytes = 0
            self.latestEnumerationFinished = false
            self.hasEmittedFirstBatch = false
        }
    }

    private func finalizeMerge(for revision: Int) {
        mergeQueue.sync {
            if self.activeMergeRevision == revision {
                self.activeMergeRevision = 0
                self.scheduledFlushWork?.cancel()
                self.scheduledFlushWork = nil
                self.pendingAppendItems.removeAll(keepingCapacity: false)
            }
        }
    }

    private func removePendingDirectoryOnMergeQueue(_ path: String) {
        guard let idx = pendingDirectoryIndexByPath.removeValue(forKey: path) else { return }
        let lastIdx = pendingDirectoryOrder.count - 1
        if idx != lastIdx {
            let moved = pendingDirectoryOrder[lastIdx]
            pendingDirectoryOrder[idx] = moved
            pendingDirectoryIndexByPath[moved.path] = idx
        }
        pendingDirectoryOrder.removeLast()
    }

    private func enqueueProgress(_ progress: DiskUsageProgress, revision: Int, operation: BlockOperation) {
        let interval = progressMergeInterval
        mergeQueue.async { [weak self, weak operation] in
            guard let self, let operation, !operation.isCancelled,
                  self.activeMergeRevision == revision else { return }

            // 1. 无论本包是否滞后，始终保留尚未见过的唯一完成项（不丢失、不重复）
            for item in progress.completedItems {
                if self.seenPartialPaths.insert(item.path).inserted {
                    self.pendingAppendItems.append(item)
                    self.seenPartialBytes += item.bytes
                }
                if item.isDirectory {
                    self.finishedDirectoryPaths.insert(item.path)
                    self.removePendingDirectoryOnMergeQueue(item.path)
                }
            }

            // 2. 已结束目录路径不可逆移除，绝不重新变回待处理
            for path in progress.finishedDirectoryPaths {
                self.finishedDirectoryPaths.insert(path)
                self.removePendingDirectoryOnMergeQueue(path)
            }

            // 3. 增量或快照待处理目录的单调更新
            if progress.usesIncrementalPending {
                for dir in progress.addedPendingDirectories {
                    guard !self.finishedDirectoryPaths.contains(dir.path),
                          self.pendingDirectoryIndexByPath[dir.path] == nil else { continue }
                    self.pendingDirectoryIndexByPath[dir.path] = self.pendingDirectoryOrder.count
                    self.pendingDirectoryOrder.append(dir)
                }
            } else {
                let isStaleBySequence = progress.sequence > 0 && progress.sequence < self.highestAppliedSequence
                let isStaleUnsequenced = progress.sequence == 0 && (
                    (!progress.isDirectoryEnumerationFinished && self.latestEnumerationFinished)
                    || progress.accumulatedBytes < self.latestAccumulatedBytes
                )
                if !isStaleBySequence && !isStaleUnsequenced {
                    self.pendingDirectoryOrder.removeAll(keepingCapacity: true)
                    self.pendingDirectoryIndexByPath.removeAll(keepingCapacity: true)
                    for dir in progress.pendingDirectories {
                        guard !self.finishedDirectoryPaths.contains(dir.path),
                              self.pendingDirectoryIndexByPath[dir.path] == nil else { continue }
                        self.pendingDirectoryIndexByPath[dir.path] = self.pendingDirectoryOrder.count
                        self.pendingDirectoryOrder.append(dir)
                    }
                }
            }

            if progress.sequence > self.highestAppliedSequence {
                self.highestAppliedSequence = progress.sequence
            }

            // 4. 累计字节与枚举完成标记严格单调，同一轮内绝不倒退
            self.latestAccumulatedBytes = max(self.latestAccumulatedBytes, progress.accumulatedBytes, self.seenPartialBytes)
            self.latestEnumerationFinished = self.latestEnumerationFinished || progress.isDirectoryEnumerationFinished

            if !self.hasEmittedFirstBatch || interval <= 0 {
                self.hasEmittedFirstBatch = true
                self.flushMergedProgressOnMergeQueue(revision: revision, operation: operation)
                return
            }

            if self.scheduledFlushWork == nil {
                let work = DispatchWorkItem { [weak self, weak operation] in
                    guard let self, let operation else { return }
                    self.scheduledFlushWork = nil
                    self.flushMergedProgressOnMergeQueue(revision: revision, operation: operation)
                }
                self.scheduledFlushWork = work
                self.mergeQueue.asyncAfter(deadline: .now() + interval, execute: work)
            }
        }
    }

    private func flushMergedProgressOnMergeQueue(revision: Int, operation: BlockOperation) {
        guard !operation.isCancelled, activeMergeRevision == revision else { return }
        let appended = pendingAppendItems
        pendingAppendItems.removeAll(keepingCapacity: true)
        let pendingDirs = pendingDirectoryOrder
        let bytes = latestAccumulatedBytes
        let enumDone = latestEnumerationFinished

        DispatchQueue.main.async { [weak self, weak operation] in
            guard let self, let operation, !operation.isCancelled,
                  self.scanRevision == revision,
                  self.completedRevision < revision,
                  self.isLoading else { return }
            if !appended.isEmpty {
                self.partialItems.append(contentsOf: appended)
            }
            self.pendingDirectories = pendingDirs
            self.accumulatedBytes = bytes
            self.isDirectoryEnumerationFinished = enumDone
        }
    }

    private func updateVolumeInfo(for url: URL) {
        if let values = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey, .volumeLocalizedNameKey]) {
            let total = Int64(values.volumeTotalCapacity ?? 0)
            let free = Int64(values.volumeAvailableCapacityForImportantUsage ?? 0)
            let name = values.volumeLocalizedName ?? NSLocalizedString("磁盘", comment: "")
            let used = max(0, total - free)
            volumeUsageRatio = total > 0 ? Double(used) / Double(total) : 0
            volumeInfo = String(
                format: NSLocalizedString("%@ · 剩余 %@ / %@", comment: ""),
                name,
                DiskUsage.formatted(free),
                DiskUsage.formatted(total)
            )
        }
    }

    func copyPath(to pasteboard: NSPasteboard = .general) {
        guard let path = targetURL?.path else { return }
        pasteboard.clearContents()
        pasteboard.setString(path, forType: .string)
        withAnimation(.easeInOut(duration: 0.2)) {
            copiedFeedback = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            withAnimation(.easeInOut(duration: 0.2)) {
                self?.copiedFeedback = false
            }
        }
    }

    func cancel() {
        scanRevision += 1
        completedRevision = scanRevision
        scanOperation?.cancel()
        scanOperation = nil
        resetMergeState(for: 0)
        resetPartialState()
        watcher?.stop()
        watcher = nil
        history.removeAll()
        hasExternalChanges = false
        isLoading = false
    }
}

// MARK: - 主视图

struct DiskUsageView: View {
    @ObservedObject var model: DiskUsageModel
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(FRThemeID.storageKey) private var themeRaw = FRThemeID.midnight.rawValue

    private var showsFooterBar: Bool {
        model.breakdown != nil || (model.isLoading && model.hasPartialContent)
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            FRDivider()
            contentArea
            if showsFooterBar {
                FRDivider()
                footerBar
            }
        }
        .frame(minWidth: 480, minHeight: 340)
        .frWindowBackground()
        .id(themeRaw)
    }

    // MARK: - 顶栏

    private var headerBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                if model.canGoBack {
                    Button(action: { model.goBack() }) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 12, weight: .semibold))
                            .accessibilityHidden(true)
                    }
                    .buttonStyle(.frSecondary)
                    .keyboardShortcut("[", modifiers: .command)
                    .help(NSLocalizedString("返回上一级 (⌘[)", comment: ""))
                    .accessibilityIdentifier("diskUsage.back")
                    .accessibilityLabel(Text("返回上一级"))
                }

                FRIconChip(systemName: "internaldrive.fill", size: 34)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(model.targetURL?.lastPathComponent ?? NSLocalizedString("磁盘占用", comment: ""))
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(FRTheme.text)
                            .lineLimit(1)
                        if model.copiedFeedback {
                            FRChip(text: Text(NSLocalizedString("已复制路径", comment: "")), kind: .ok)
                        } else if model.hasExternalChanges && !model.isLoading {
                            Button(action: { model.refresh() }) {
                                FRChip(text: Text(NSLocalizedString("内容已变更，点击刷新", comment: "")), kind: .warn)
                            }
                            .buttonStyle(.plain)
                            .help(NSLocalizedString("重新统计 (⌘R)", comment: ""))
                            .accessibilityIdentifier("diskUsage.staleRefresh")
                        }
                    }

                    HStack(spacing: 4) {
                        Text(model.targetURL?.path ?? "")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundColor(FRTheme.mute)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        FRIconButton(systemName: "doc.on.doc", help: "复制完整路径") {
                            model.copyPath()
                        }
                        .accessibilityIdentifier("diskUsage.copyPath")
                    }
                }

                Spacer(minLength: 12)

                VStack(alignment: .trailing, spacing: 2) {
                    if let breakdown = model.breakdown {
                        Text(breakdown.formattedTotalSize)
                            .font(.system(size: 18, weight: .bold))
                            .foregroundColor(FRTheme.text)
                    } else if model.isLoading {
                        if !model.partialItems.isEmpty {
                            FRWorkingText(
                                Text(String(
                                    format: NSLocalizedString("已统计 %@", comment: ""),
                                    DiskUsage.formatted(model.accumulatedBytes)
                                )),
                                color: FRTheme.text
                            )
                            .font(.system(size: 14, weight: .semibold, design: .monospaced))
                        } else {
                            FRWorkingText(Text(NSLocalizedString("正在统计…", comment: "")))
                                .font(.system(size: 13, weight: .medium))
                        }
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityIdentifier("diskUsage.status")
                .accessibilityLabel(Text("磁盘占用状态"))
                .accessibilityValue(Text(verbatim: statusAccessibilityValue))

                Button(action: { model.refresh() }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .medium))
                        .accessibilityHidden(true)
                }
                .buttonStyle(.frSecondary)
                .disabled(model.isLoading)
                .keyboardShortcut("r", modifiers: .command)
                .help(NSLocalizedString("重新统计 (⌘R)", comment: ""))
                .accessibilityIdentifier("diskUsage.refresh")
                .accessibilityLabel(Text("重新统计"))
            }

            if let volumeInfo = model.volumeInfo {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(volumeInfo)
                            .font(.system(size: 11.5))
                            .foregroundColor(FRTheme.mute)
                        Spacer()
                    }
                    if let ratio = model.volumeUsageRatio {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(FRTheme.segmentedTrack)
                                    .frame(height: 4)
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(FRTheme.accentFill(for: colorScheme))
                                    .frame(width: max(2, geo.size.width * CGFloat(ratio)), height: 4)
                            }
                        }
                        .frame(height: 4)
                        .accessibilityHidden(true)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private var statusAccessibilityValue: String {
        if let error = model.error {
            return String(format: NSLocalizedString("统计失败：%@", comment: ""), error)
        }
        if let breakdown = model.breakdown {
            if breakdown.items.isEmpty {
                return NSLocalizedString("已完成：此文件夹为空", comment: "")
            }
            return String(
                format: NSLocalizedString("已完成：共 %@，%d 个子项", comment: ""),
                breakdown.formattedTotalSize,
                breakdown.items.count
            )
        }
        if model.isLoading {
            if !model.partialItems.isEmpty {
                return String(
                    format: NSLocalizedString("正在统计：已统计 %@（%d 项）", comment: ""),
                    DiskUsage.formatted(model.accumulatedBytes),
                    model.partialItems.count
                )
            }
            if !model.pendingDirectories.isEmpty {
                return String(
                    format: NSLocalizedString("正在统计：%d 个文件夹扫描中", comment: ""),
                    model.pendingDirectories.count
                )
            }
            return NSLocalizedString("正在统计直接子项占用…", comment: "")
        }
        return NSLocalizedString("就绪", comment: "")
    }

    // MARK: - 主体列表

    private var contentArea: some View {
        Group {
            if model.isLoading && model.breakdown == nil {
                if model.hasPartialContent {
                    streamingItemList(
                        completed: model.partialItems,
                        pending: model.pendingDirectories
                    )
                } else {
                    FRWorkingText(Text(NSLocalizedString("正在统计直接子项占用…", comment: "")))
                        .font(.system(size: 12.5, weight: .medium))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else if let error = model.error {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 28))
                        .foregroundColor(FRTheme.danger)
                        .accessibilityHidden(true)
                    Text(error)
                        .font(.system(size: 12))
                        .foregroundColor(FRTheme.mute)
                    Button(NSLocalizedString("重试", comment: "")) { model.refresh() }
                        .buttonStyle(.frSecondary)
                        .accessibilityIdentifier("diskUsage.retry")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let breakdown = model.breakdown {
                if breakdown.items.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "folder")
                            .font(.system(size: 32))
                            .foregroundColor(FRTheme.mute)
                            .accessibilityHidden(true)
                        Text(NSLocalizedString("此文件夹为空", comment: ""))
                            .font(.system(size: 12))
                            .foregroundColor(FRTheme.mute)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    finalItemList(breakdown.items)
                }
            }
        }
    }

    private func listHeader(showsPercentageColumn: Bool) -> some View {
        HStack(spacing: 8) {
            Text(NSLocalizedString("名称", comment: ""))
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(FRTheme.mute)
            Spacer()
            Text(showsPercentageColumn ? NSLocalizedString("占比", comment: "") : NSLocalizedString("状态", comment: ""))
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(FRTheme.mute)
                .frame(width: 118, alignment: .trailing)
            Text(NSLocalizedString("大小", comment: ""))
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(FRTheme.mute)
                .frame(width: 75, alignment: .trailing)
            Text("") // 占位给操作按钮
                .frame(width: 26)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(FRTheme.card)
    }

    private func finalItemList(_ items: [DiskUsageItem]) -> some View {
        itemList(items: items, pending: [], showsPercentage: true)
    }

    private func streamingItemList(
        completed: [DiskUsageItem],
        pending: [DiskUsageProgress.PendingDirectory]
    ) -> some View {
        itemList(items: completed, pending: pending, showsPercentage: false)
    }

    private func itemList(
        items: [DiskUsageItem],
        pending: [DiskUsageProgress.PendingDirectory],
        showsPercentage: Bool
    ) -> some View {
        VStack(spacing: 0) {
            listHeader(showsPercentageColumn: showsPercentage)
            FRDivider()

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(items) { item in
                        DiskUsageRow(
                            item: item,
                            showsPercentage: showsPercentage,
                            onDrillDown: item.isDirectory ? {
                                model.enterDirectory(URL(fileURLWithPath: item.path, isDirectory: true))
                            } : nil
                        )
                        FRDivider().padding(.leading, 40)
                    }

                    ForEach(pending) { dir in
                        DiskUsagePendingRow(
                            directory: dir,
                            onDrillDown: {
                                model.enterDirectory(URL(fileURLWithPath: dir.path, isDirectory: true))
                            }
                        )
                        FRDivider().padding(.leading, 40)
                    }
                }
            }
            .accessibilityIdentifier("diskUsage.list")
        }
    }

    // MARK: - 底栏

    private var footerBar: some View {
        HStack {
            if let breakdown = model.breakdown {
                Text(String(
                    format: NSLocalizedString("共 %d 个子项（%d 个文件夹，%d 个文件）", comment: ""),
                    breakdown.items.count,
                    breakdown.directDirectoryCount,
                    breakdown.directFileCount
                ))
                .font(.system(size: 12))
                .foregroundColor(FRTheme.mute)
            } else if model.isLoading && model.hasPartialContent {
                if !model.isDirectoryEnumerationFinished {
                    FRWorkingText(Text(String(
                        format: NSLocalizedString("已统计 %d 项（目录扫描中…）", comment: ""),
                        model.partialItems.count
                    )))
                    .font(.system(size: 12))
                } else if !model.pendingDirectories.isEmpty {
                    FRWorkingText(Text(String(
                        format: NSLocalizedString("已统计 %d 项，%d 个文件夹正在统计…", comment: ""),
                        model.partialItems.count,
                        model.pendingDirectories.count
                    )))
                    .font(.system(size: 12))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}

// MARK: - 已完成子项行

private struct DiskUsageRow: View {
    let item: DiskUsageItem
    let showsPercentage: Bool
    var onDrillDown: (() -> Void)? = nil
    @FRState private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var rowStableHash: String {
        QuickSearchActionCatalog.stableHash(item.path)
    }

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: item.isDirectory ? "folder.fill" : fileSymbol(for: item.name))
                    .font(.system(size: 14))
                    .foregroundColor(item.isDirectory ? FRTheme.accentText : FRTheme.mute)
                    .frame(width: 18)
                    .accessibilityHidden(true)

                Text(item.name)
                    .font(.system(size: 12.5))
                    .foregroundColor(FRTheme.text)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if item.isDirectory {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(FRTheme.mute.opacity(isHovered ? 0.9 : 0.45))
                        .accessibilityHidden(true)
                }

                Spacer(minLength: 8)

                if showsPercentage {
                    // 进度占比条与百分比（仅在终态显示，不伪造未完成目录的百分比）
                    HStack(spacing: 6) {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(FRTheme.segmentedTrack)
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(FRTheme.accentFill(for: colorScheme))
                                    .frame(width: max(1, geo.size.width * CGFloat(item.percentage)))
                            }
                        }
                        .frame(width: 60, height: 6)
                        .accessibilityHidden(true)

                        Text(String(format: "%.1f%%", item.percentage * 100))
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundColor(FRTheme.mute)
                            .frame(width: 46, alignment: .trailing)
                    }
                    .frame(width: 118, alignment: .trailing)
                } else {
                    Text(NSLocalizedString("已统计", comment: ""))
                        .font(.system(size: 11))
                        .foregroundColor(FRTheme.mute)
                        .frame(width: 118, alignment: .trailing)
                }

                Text(item.formattedSize)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundColor(FRTheme.text)
                    .frame(width: 75, alignment: .trailing)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                onDrillDown?()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("diskUsage.item.\(rowStableHash)")
            .accessibilityLabel(Text(verbatim: item.name))
            .accessibilityValue(Text(verbatim: showsPercentage
                ? "\(item.formattedSize)，\(String(format: "%.1f%%", item.percentage * 100))"
                : String(format: NSLocalizedString("已统计 %@", comment: ""), item.formattedSize)))
            .accessibilityAddTraits(item.isDirectory ? .isButton : .isStaticText)
            .accessibilityAction {
                onDrillDown?()
            }

            FRIconButton(systemName: "arrow.up.forward.app", help: "在访达中定位") {
                revealInFinder(path: item.path)
            }
            .accessibilityIdentifier("diskUsage.reveal.\(rowStableHash)")
            .accessibilityLabel(Text(verbatim: String(format: NSLocalizedString("在访达中显示 %@", comment: ""), item.name)))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(isHovered ? FRTheme.hover : Color.clear)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isHovered)
    }

    private func revealInFinder(path: String) {
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func fileSymbol(for name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "svg":
            return "photo"
        case "mp4", "mov", "mkv", "avi":
            return "film"
        case "mp3", "wav", "m4a", "flac":
            return "music.note"
        case "zip", "tar", "gz", "7z", "rar", "bz2", "xz":
            return "archivebox"
        case "swift", "py", "js", "ts", "rs", "go", "c", "cpp", "h", "java", "sh":
            return "chevron.left.forwardslash.chevron.right"
        case "pdf":
            return "doc.richtext"
        default:
            return "doc"
        }
    }
}

// MARK: - 统计中子目录行（不显示为 0 或空目录）

private struct DiskUsagePendingRow: View {
    let directory: DiskUsageProgress.PendingDirectory
    let onDrillDown: () -> Void
    @FRState private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var rowStableHash: String {
        QuickSearchActionCatalog.stableHash(directory.path)
    }

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 14))
                    .foregroundColor(FRTheme.accentText.opacity(0.75))
                    .frame(width: 18)
                    .accessibilityHidden(true)

                Text(directory.name)
                    .font(.system(size: 12.5))
                    .foregroundColor(FRTheme.text)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(FRTheme.mute.opacity(isHovered ? 0.9 : 0.45))
                    .accessibilityHidden(true)

                Spacer(minLength: 8)

                Text(NSLocalizedString("正在统计…", comment: ""))
                    .font(.system(size: 11))
                    .foregroundColor(FRTheme.mute)
                    .frame(width: 118, alignment: .trailing)

                Text(verbatim: "—")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(FRTheme.mute)
                    .frame(width: 75, alignment: .trailing)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onDrillDown)
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("diskUsage.pending.\(rowStableHash)")
            .accessibilityLabel(Text(verbatim: directory.name))
            .accessibilityValue(Text("正在统计"))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onDrillDown() }

            FRIconButton(systemName: "arrow.up.forward.app", help: "在访达中定位") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: directory.path)])
            }
            .accessibilityIdentifier("diskUsage.reveal.\(rowStableHash)")
            .accessibilityLabel(Text(verbatim: String(format: NSLocalizedString("在访达中显示 %@", comment: ""), directory.name)))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(isHovered ? FRTheme.hover : Color.clear)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isHovered)
    }
}

// MARK: - 控制器

final class DiskUsageController: NSObject, NSWindowDelegate {
    static let shared = DiskUsageController()
    private var window: NSWindow?
    private var model: DiskUsageModel?

    private static let defaultSize = CGSize(width: 560, height: 420)
    private static let minimumSize = CGSize(width: 480, height: 340)

    func show(at url: URL) {
        if window == nil {
            let model = DiskUsageModel()
            let window = FRTransientPanel(
                contentRect: NSRect(origin: .zero, size: Self.defaultSize),
                minSize: Self.minimumSize,
                autosaveKey: "diskUsage")
            window.closesOnEscape = true
            window.title = NSLocalizedString("磁盘空间占用", comment: "")
            window.setAccessibilityIdentifier("diskUsage.panel")
            window.delegate = self
            window.contentView = NSHostingView(rootView: DiskUsageView(model: model))
            self.model = model
            self.window = window
        }

        model?.open(at: url)
        if let window { TransientWindowManager.shared.present(window) }
    }

    func close() {
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        model?.cancel()
        model = nil
        window = nil
    }
}
