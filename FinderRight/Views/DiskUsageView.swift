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
    /// 最近一批流式刷新刚落定的条目路径（仅在流式扫描期间实时更新）
    @Published private(set) var latestStreamBatchPaths: Set<String> = []
    /// 最近一批流式刷新中正在持续增长字节的进行中子目录路径
    @Published private(set) var latestGrowingPendingPaths: Set<String> = []
    /// 流式扫描转入终态时，保留最后一批刚落定条目的路径用于短暂收尾淡出（非流式秒完目录为空）
    @Published private(set) var finalSettlingPaths: Set<String> = []

    var canGoBack: Bool { !history.isEmpty }
    var hasPartialContent: Bool { !partialItems.isEmpty || !pendingDirectories.isEmpty }

    /// 后台增量合并间隔（100–200 ms 窗口内合并，首批仍即时推送）
    var progressMergeInterval: TimeInterval = 0.14
    /// 流式期间按占用降序维护可见排序的条目上限；超出时只前置统计中/新完成目录，避免超巨扁平目录排序开销
    static let streamingSortLimit = 500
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
    private var pendingDirectoryBytesByPath: [String: Int64] = [:]
    private var pendingDirectoryBytesTotal: Int64 = 0
    private var pendingUpdatedPathsInBatch: Set<String> = []
    private var highestAppliedSequence: UInt64 = 0
    private var latestAccumulatedBytes: Int64 = 0
    private var latestEnumerationFinished = false
    private var hasEmittedFirstBatch = false
    private var scheduledFlushWork: DispatchWorkItem?
    private var clearSettlingWork: DispatchWorkItem?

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
        for change in changes {
            if change.requiresFullReset {
                return true
            }
            if DiskUsage.isRelevantChange(
                eventPath: change.path,
                watching: rootURL.path,
                homePath: homePath,
                ignoreLibraryVolatileSubtrees: false
            ) {
                return true
            }
        }
        return false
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

            // 先在 mergeQueue 封口该 revision 并取消挂起的合并 flush，确保迟到批次绝不覆盖终态；
            // 同时回收尚未 flush 的最后一批完成项，用于终态收尾高亮最慢落定的目录。
            let trailingBatchPaths = self.finalizeMerge(for: revision)

            if let breakdown, !operation.isCancelled {
                FinderRightService.recordDiskUsageBreakdown(
                    breakdown,
                    rootStamp: rootStamp,
                    since: startCacheRevision
                )
            }

            DispatchQueue.main.async { [weak self] in
                guard let self, self.scanRevision == revision, !operation.isCancelled else { return }
                let hadStreamedContent = self.hasPartialContent
                let settlingPaths: Set<String> = hadStreamedContent
                    ? (trailingBatchPaths.isEmpty ? self.latestStreamBatchPaths : trailingBatchPaths)
                    : []
                self.completedRevision = revision
                self.isLoading = false
                self.resetPartialState()
                if let breakdown {
                    self.breakdown = breakdown
                    self.scheduleFinalSettlingHighlight(settlingPaths, revision: revision)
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
        latestStreamBatchPaths = []
        latestGrowingPendingPaths = []
        clearSettlingWork?.cancel()
        clearSettlingWork = nil
        finalSettlingPaths = []
    }

    private func scheduleFinalSettlingHighlight(_ paths: Set<String>, revision: Int) {
        clearSettlingWork?.cancel()
        clearSettlingWork = nil
        guard !paths.isEmpty else {
            finalSettlingPaths = []
            return
        }
        finalSettlingPaths = paths
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.scanRevision == revision else { return }
            withAnimation(.easeOut(duration: 0.28)) {
                self.finalSettlingPaths = []
            }
        }
        clearSettlingWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.48, execute: work)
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
            self.pendingDirectoryBytesByPath.removeAll(keepingCapacity: false)
            self.pendingDirectoryBytesTotal = 0
            self.pendingUpdatedPathsInBatch.removeAll(keepingCapacity: false)
            self.highestAppliedSequence = 0
            self.latestAccumulatedBytes = 0
            self.latestEnumerationFinished = false
            self.hasEmittedFirstBatch = false
        }
    }

    private func finalizeMerge(for revision: Int) -> Set<String> {
        mergeQueue.sync {
            if self.activeMergeRevision == revision {
                let trailing = Set(self.pendingAppendItems.map(\.path))
                self.activeMergeRevision = 0
                self.scheduledFlushWork?.cancel()
                self.scheduledFlushWork = nil
                self.pendingAppendItems.removeAll(keepingCapacity: false)
                return trailing
            }
            return []
        }
    }

    private func removePendingDirectoryOnMergeQueue(_ path: String) {
        if let oldBytes = pendingDirectoryBytesByPath.removeValue(forKey: path) {
            pendingDirectoryBytesTotal -= oldBytes
        }
        pendingUpdatedPathsInBatch.remove(path)
        guard let idx = pendingDirectoryIndexByPath.removeValue(forKey: path) else { return }
        let lastIdx = pendingDirectoryOrder.count - 1
        if idx != lastIdx {
            let moved = pendingDirectoryOrder[lastIdx]
            pendingDirectoryOrder[idx] = moved
            pendingDirectoryIndexByPath[moved.path] = idx
        }
        pendingDirectoryOrder.removeLast()
    }

    private func applyPendingBytesOnMergeQueue(_ bytes: Int64, forPath path: String) {
        guard bytes > 0, let idx = pendingDirectoryIndexByPath[path] else { return }
        let existing = pendingDirectoryOrder[idx]
        let prevBytes = pendingDirectoryBytesByPath[path] ?? existing.partialBytes
        guard bytes > prevBytes else { return }
        pendingDirectoryBytesByPath[path] = bytes
        pendingDirectoryBytesTotal += (bytes - prevBytes)
        pendingDirectoryOrder[idx] = DiskUsageProgress.PendingDirectory(
            name: existing.name,
            path: existing.path,
            partialBytes: bytes
        )
        pendingUpdatedPathsInBatch.insert(path)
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
                    let initialBytes = max(0, dir.partialBytes)
                    self.pendingDirectoryIndexByPath[dir.path] = self.pendingDirectoryOrder.count
                    self.pendingDirectoryOrder.append(dir)
                    if initialBytes > 0 {
                        self.pendingDirectoryBytesByPath[dir.path] = initialBytes
                        self.pendingDirectoryBytesTotal += initialBytes
                        self.pendingUpdatedPathsInBatch.insert(dir.path)
                    }
                }
            } else {
                let isStaleBySequence = progress.sequence > 0 && progress.sequence < self.highestAppliedSequence
                let isStaleUnsequenced = progress.sequence == 0 && (
                    (!progress.isDirectoryEnumerationFinished && self.latestEnumerationFinished)
                    || progress.accumulatedBytes < self.latestAccumulatedBytes
                )
                if !isStaleBySequence && !isStaleUnsequenced {
                    let previousBytes = self.pendingDirectoryBytesByPath
                    self.pendingDirectoryOrder.removeAll(keepingCapacity: true)
                    self.pendingDirectoryIndexByPath.removeAll(keepingCapacity: true)
                    self.pendingDirectoryBytesByPath.removeAll(keepingCapacity: true)
                    self.pendingDirectoryBytesTotal = 0
                    for dir in progress.pendingDirectories {
                        guard !self.finishedDirectoryPaths.contains(dir.path),
                              self.pendingDirectoryIndexByPath[dir.path] == nil else { continue }
                        let mergedBytes = max(previousBytes[dir.path] ?? 0, dir.partialBytes)
                        let normalized = DiskUsageProgress.PendingDirectory(
                            name: dir.name,
                            path: dir.path,
                            partialBytes: mergedBytes
                        )
                        self.pendingDirectoryIndexByPath[dir.path] = self.pendingDirectoryOrder.count
                        self.pendingDirectoryOrder.append(normalized)
                        if mergedBytes > 0 {
                            self.pendingDirectoryBytesByPath[dir.path] = mergedBytes
                            self.pendingDirectoryBytesTotal += mergedBytes
                            if mergedBytes > (previousBytes[dir.path] ?? 0) {
                                self.pendingUpdatedPathsInBatch.insert(dir.path)
                            }
                        }
                    }
                }
            }

            // 3.5 合并进行中子目录的部分字节增量（单调不回退）
            for (path, bytes) in progress.pendingDirectoryBytes {
                self.applyPendingBytesOnMergeQueue(bytes, forPath: path)
            }

            if progress.sequence > self.highestAppliedSequence {
                self.highestAppliedSequence = progress.sequence
            }

            // 4. 累计字节与枚举完成标记严格单调，同一轮内绝不倒退
            self.latestAccumulatedBytes = max(
                self.latestAccumulatedBytes,
                progress.accumulatedBytes,
                self.seenPartialBytes + self.pendingDirectoryBytesTotal
            )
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
        let growingPending = pendingUpdatedPathsInBatch
        pendingUpdatedPathsInBatch.removeAll(keepingCapacity: true)
        let bytes = latestAccumulatedBytes
        let enumDone = latestEnumerationFinished

        DispatchQueue.main.async { [weak self, weak operation] in
            guard let self, let operation, !operation.isCancelled,
                  self.scanRevision == revision,
                  self.completedRevision < revision,
                  self.isLoading else { return }
            if !appended.isEmpty {
                if self.partialItems.count + appended.count > Self.streamingSortLimit {
                    // 超大扁平目录避免全表排序：仅将新算完的子目录置前，保证耗时结果依然在视口可见
                    let newDirs = appended.filter(\.isDirectory)
                    let newFiles = appended.filter { !$0.isDirectory }
                    if !newDirs.isEmpty {
                        self.partialItems.insert(contentsOf: newDirs, at: 0)
                    }
                    if !newFiles.isEmpty {
                        self.partialItems.append(contentsOf: newFiles)
                    }
                } else {
                    self.partialItems.append(contentsOf: appended)
                }
                self.latestStreamBatchPaths = Set(appended.map(\.path))
            } else if !growingPending.isEmpty {
                self.latestStreamBatchPaths = []
            }
            self.latestGrowingPendingPaths = growingPending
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
                        if !model.partialItems.isEmpty || model.accumulatedBytes > 0 {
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
                    VStack(spacing: 0) {
                        listHeader(showsPercentageColumn: false)
                        FRDivider()
                        DiskUsageSkeletonArea()
                    }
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
        itemList(
            items: items,
            pending: [],
            showsPercentage: true,
            highlightedPaths: reduceMotion ? [] : model.finalSettlingPaths,
            growingPendingPaths: []
        )
    }

    private func streamingItemList(
        completed: [DiskUsageItem],
        pending: [DiskUsageProgress.PendingDirectory]
    ) -> some View {
        itemList(
            items: completed,
            pending: pending,
            showsPercentage: false,
            highlightedPaths: model.latestStreamBatchPaths,
            growingPendingPaths: model.latestGrowingPendingPaths
        )
    }

    private enum DiskUsageStreamEntry: Identifiable {
        case completed(DiskUsageItem)
        case pending(DiskUsageProgress.PendingDirectory)

        var id: String { path }

        var path: String {
            switch self {
            case .completed(let item): return item.path
            case .pending(let dir): return dir.path
            }
        }

        var name: String {
            switch self {
            case .completed(let item): return item.name
            case .pending(let dir): return dir.name
            }
        }

        var bytes: Int64 {
            switch self {
            case .completed(let item): return item.bytes
            case .pending(let dir): return dir.partialBytes
            }
        }

        var isPending: Bool {
            if case .pending = self { return true }
            return false
        }
    }

    private func itemList(
        items: [DiskUsageItem],
        pending: [DiskUsageProgress.PendingDirectory],
        showsPercentage: Bool,
        highlightedPaths: Set<String>,
        growingPendingPaths: Set<String>
    ) -> some View {
        let isStreaming = !showsPercentage && model.isLoading
        let entries = Self.buildUnifiedEntries(items: items, pending: pending, isStreaming: isStreaming)
        let entryPaths = entries.map(\.path)
        let activePendingPaths: Set<String> = {
            guard isStreaming else { return [] }
            var paths = growingPendingPaths
            for dir in pending where dir.partialBytes > 0 || pending.count <= 4 {
                paths.insert(dir.path)
            }
            return paths
        }()

        return VStack(spacing: 0) {
            listHeader(showsPercentageColumn: showsPercentage)
            FRDivider()

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                        let framePosition = Self.framePosition(
                            at: index,
                            paths: entryPaths,
                            highlightedPaths: entry.isPending ? activePendingPaths : highlightedPaths
                        )
                        switch entry {
                        case .completed(let item):
                            DiskUsageRow(
                                item: item,
                                showsPercentage: showsPercentage,
                                isStreaming: isStreaming,
                                framePosition: framePosition,
                                onDrillDown: item.isDirectory ? {
                                    model.enterDirectory(URL(fileURLWithPath: item.path, isDirectory: true))
                                } : nil
                            )
                        case .pending(let dir):
                            DiskUsagePendingRow(
                                directory: dir,
                                framePosition: framePosition,
                                onDrillDown: {
                                    model.enterDirectory(URL(fileURLWithPath: dir.path, isDirectory: true))
                                }
                            )
                        }
                        if framePosition != .top && framePosition != .middle {
                            FRDivider().padding(.leading, 40)
                        }
                    }
                }
                .animation(reduceMotion || !isStreaming ? nil : .easeOut(duration: 0.18), value: entryPaths)
            }
            .accessibilityIdentifier("diskUsage.list")
        }
    }

    private static func buildUnifiedEntries(
        items: [DiskUsageItem],
        pending: [DiskUsageProgress.PendingDirectory],
        isStreaming: Bool
    ) -> [DiskUsageStreamEntry] {
        guard isStreaming else {
            return items.map { .completed($0) }
        }
        // 超大扁平目录避免全表重排：将正在统计的文件夹按当前大小降序置于顶部，保证始终可见
        if items.count + pending.count > DiskUsageModel.streamingSortLimit {
            let sortedPending = pending.sorted {
                if $0.partialBytes != $1.partialBytes { return $0.partialBytes > $1.partialBytes }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            return sortedPending.map { .pending($0) } + items.map { .completed($0) }
        }
        var combined: [DiskUsageStreamEntry] = []
        combined.reserveCapacity(items.count + pending.count)
        combined.append(contentsOf: items.map { .completed($0) })
        combined.append(contentsOf: pending.map { .pending($0) })
        combined.sort { lhs, rhs in
            if lhs.bytes != rhs.bytes { return lhs.bytes > rhs.bytes }
            if lhs.isPending != rhs.isPending { return lhs.isPending }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        return combined
    }

    private static func framePosition(
        at index: Int,
        paths: [String],
        highlightedPaths: Set<String>
    ) -> DiskUsageRowFramePosition {
        guard !highlightedPaths.isEmpty, highlightedPaths.contains(paths[index]) else {
            return .none
        }
        let prevHighlighted = index > 0 && highlightedPaths.contains(paths[index - 1])
        let nextHighlighted = index + 1 < paths.count && highlightedPaths.contains(paths[index + 1])
        switch (prevHighlighted, nextHighlighted) {
        case (false, false): return .single
        case (false, true): return .top
        case (true, true): return .middle
        case (true, false): return .bottom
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

// MARK: - 流式选区框位置

private enum DiskUsageRowFramePosition: Equatable {
    case none
    case single
    case top
    case middle
    case bottom
}

// MARK: - 已完成子项行

private struct DiskUsageRow: View {
    let item: DiskUsageItem
    let showsPercentage: Bool
    var isStreaming: Bool = false
    var framePosition: DiskUsageRowFramePosition = .none
    var onDrillDown: (() -> Void)? = nil
    @FRState private var isHovered = false
    @FRState private var appeared = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var rowStableHash: String {
        QuickSearchActionCatalog.stableHash(item.path)
    }

    private var isHighlighted: Bool {
        framePosition != .none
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
                } else if isHighlighted {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(FRTheme.onAccent.opacity(0.9))
                            .frame(width: 4, height: 4)
                        Text(NSLocalizedString("刚更新", comment: ""))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(FRTheme.onAccent)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(FRTheme.accentFill(for: colorScheme)))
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
        .diskUsageRowFrame(
            position: framePosition,
            isHovered: isHovered,
            dashed: false,
            colorScheme: colorScheme,
            reduceMotion: reduceMotion
        )
        .opacity((!isStreaming || reduceMotion || appeared) ? 1 : 0.25)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onAppear {
            guard isStreaming && !reduceMotion && !appeared else {
                appeared = true
                return
            }
            withAnimation(.easeOut(duration: 0.18)) {
                appeared = true
            }
        }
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

// MARK: - 统计中子目录行（零定时器，按后台增量实时刷新字节数）

private struct DiskUsagePendingRow: View {
    let directory: DiskUsageProgress.PendingDirectory
    var framePosition: DiskUsageRowFramePosition = .none
    let onDrillDown: () -> Void
    @FRState private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var rowStableHash: String {
        QuickSearchActionCatalog.stableHash(directory.path)
    }

    private var isGrowing: Bool {
        framePosition != .none
    }

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 14))
                    .foregroundColor(FRTheme.accentText.opacity(isGrowing ? 0.92 : 0.68))
                    .frame(width: 18)
                    .accessibilityHidden(true)

                Text(directory.name)
                    .font(.system(size: 12.5))
                    .foregroundColor(FRTheme.text.opacity(0.88))
                    .lineLimit(1)
                    .truncationMode(.middle)

                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(FRTheme.mute.opacity(isHovered ? 0.9 : 0.45))
                    .accessibilityHidden(true)

                Spacer(minLength: 8)

                if isGrowing {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(FRTheme.accentText)
                            .frame(width: 5, height: 5)
                        Text(NSLocalizedString("正在统计…", comment: ""))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(FRTheme.accentText)
                    }
                    .frame(width: 118, alignment: .trailing)
                } else {
                    Text(NSLocalizedString("正在统计…", comment: ""))
                        .font(.system(size: 11))
                        .foregroundColor(FRTheme.mute)
                        .frame(width: 118, alignment: .trailing)
                }

                if directory.partialBytes > 0 {
                    Text(verbatim: "\(DiskUsage.formatted(directory.partialBytes))+")
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundColor(FRTheme.text.opacity(0.78))
                        .monospacedDigit()
                        .frame(width: 75, alignment: .trailing)
                } else {
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(FRTheme.mute.opacity(colorScheme == .dark ? 0.2 : 0.14))
                        .frame(width: 44, height: 8)
                        .frame(width: 75, alignment: .trailing)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onDrillDown)
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("diskUsage.pending.\(rowStableHash)")
            .accessibilityLabel(Text(verbatim: directory.name))
            .accessibilityValue(Text(verbatim: directory.partialBytes > 0
                ? String(format: NSLocalizedString("已统计 %@", comment: ""), DiskUsage.formatted(directory.partialBytes))
                : NSLocalizedString("正在统计", comment: "")))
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
        .diskUsageRowFrame(
            position: framePosition,
            isHovered: isHovered,
            dashed: true,
            colorScheme: colorScheme,
            reduceMotion: reduceMotion
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
    }
}

private extension View {
    /// 统一的流式选区框与悬停背景修饰：已完成行用实线框，统计中行用虚线框，连续行无缝衔接
    func diskUsageRowFrame(
        position: DiskUsageRowFramePosition,
        isHovered: Bool,
        dashed: Bool,
        colorScheme: ColorScheme,
        reduceMotion: Bool
    ) -> some View {
        let isHighlighted = position != .none
        let fillOpacity: Double = dashed
            ? (colorScheme == .dark ? 0.065 : 0.04)
            : (colorScheme == .dark ? 0.09 : 0.055)
        let strokeStyle = dashed
            ? StrokeStyle(lineWidth: 1.25, dash: [4, 3])
            : StrokeStyle(lineWidth: 1.5)

        return self
            .background(
                ZStack {
                    if isHighlighted {
                        DiskUsageConnectedFillShape(position: position, radius: 4)
                            .fill(FRTheme.accent.opacity(fillOpacity))
                            .padding(.horizontal, 6)
                    }
                    if isHovered {
                        FRTheme.hover
                    }
                }
            )
            .overlay(
                ZStack(alignment: .bottom) {
                    if position == .top || position == .middle {
                        FRDivider()
                            .opacity(0.45)
                            .padding(.leading, 40)
                            .padding(.trailing, 12)
                    }
                    if isHighlighted {
                        DiskUsageConnectedBorderShape(position: position, radius: 4)
                            .stroke(FRTheme.accentFill(for: colorScheme), style: strokeStyle)
                            .opacity(dashed ? 0.78 : 1)
                            .padding(.horizontal, 6)
                    }
                }
                .allowsHitTesting(false)
            )
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isHovered)
            .animation(reduceMotion ? nil : .easeOut(duration: dashed ? 0.18 : 0.2), value: position)
    }
}

// MARK: - 轻量静态骨架占位（首批数据前显示，无帧定时器开销）

private struct DiskUsageSkeletonArea: View {
    @Environment(\.colorScheme) private var colorScheme

    private static let nameWidths: [CGFloat] = [142, 98, 174, 118, 156, 88, 132, 108]
    private static let sizeWidths: [CGFloat] = [52, 44, 58, 46, 50, 42, 54, 48]

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                ForEach(0..<Self.nameWidths.count, id: \.self) { idx in
                    skeletonRow(index: idx)
                    FRDivider().padding(.leading, 40)
                }
                Spacer(minLength: 0)
            }

            // 静态指针 + 主题色状态胶囊（零持续重绘）
            ZStack(alignment: .topLeading) {
                DiskUsageCursorPointerShape()
                    .fill(FRTheme.accentFill(for: colorScheme))
                    .overlay(
                        DiskUsageCursorPointerShape()
                            .stroke(FRTheme.onAccent.opacity(0.9), lineWidth: 1)
                    )
                    .frame(width: 12, height: 14)
                    .shadow(color: FRTheme.accent.opacity(0.3), radius: 3, y: 1)

                HStack(spacing: 6) {
                    Circle()
                        .fill(FRTheme.onAccent.opacity(0.9))
                        .frame(width: 5, height: 5)
                    Text(NSLocalizedString("正在扫描目录…", comment: ""))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(FRTheme.onAccent)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Capsule().fill(FRTheme.accentFill(for: colorScheme)))
                .shadow(color: FRTheme.accent.opacity(colorScheme == .dark ? 0.35 : 0.24), radius: 8, y: 3)
                .offset(x: 9, y: 11)
            }
            .offset(x: 24, y: -12)
            .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(NSLocalizedString("正在统计直接子项占用…", comment: "")))
    }

    private func skeletonRow(index: Int) -> some View {
        let fill = FRTheme.mute.opacity(colorScheme == .dark ? 0.16 : 0.11)
        let secondaryFill = FRTheme.mute.opacity(colorScheme == .dark ? 0.12 : 0.08)

        return HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(fill)
                .frame(width: 16, height: 14)
                .frame(width: 18)

            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(fill)
                .frame(width: Self.nameWidths[index], height: 10)

            Spacer(minLength: 8)

            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(secondaryFill)
                .frame(width: 44, height: 9)
                .frame(width: 118, alignment: .trailing)

            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(fill)
                .frame(width: Self.sizeWidths[index], height: 10)
                .frame(width: 75, alignment: .trailing)

            Color.clear
                .frame(width: 26, height: 26)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }
}

// MARK: - 连续行贴合选区框形状（兼容 macOS 13）

private struct DiskUsageConnectedFillShape: Shape {
    let position: DiskUsageRowFramePosition
    var radius: CGFloat = 4

    func path(in rect: CGRect) -> Path {
        let r = min(radius, min(rect.width / 2, rect.height / 2))
        let topR: CGFloat = (position == .single || position == .top) ? r : 0
        let bottomR: CGFloat = (position == .single || position == .bottom) ? r : 0

        var path = Path()
        path.move(to: CGPoint(x: rect.minX + topR, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - topR, y: rect.minY))
        if topR > 0 {
            path.addArc(center: CGPoint(x: rect.maxX - topR, y: rect.minY + topR), radius: topR, startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
        }
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - bottomR))
        if bottomR > 0 {
            path.addArc(center: CGPoint(x: rect.maxX - bottomR, y: rect.maxY - bottomR), radius: bottomR, startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
        }
        path.addLine(to: CGPoint(x: rect.minX + bottomR, y: rect.maxY))
        if bottomR > 0 {
            path.addArc(center: CGPoint(x: rect.minX + bottomR, y: rect.maxY - bottomR), radius: bottomR, startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
        }
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + topR))
        if topR > 0 {
            path.addArc(center: CGPoint(x: rect.minX + topR, y: rect.minY + topR), radius: topR, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        }
        path.closeSubpath()
        return path
    }
}

private struct DiskUsageConnectedBorderShape: Shape {
    let position: DiskUsageRowFramePosition
    var radius: CGFloat = 4

    func path(in rect: CGRect) -> Path {
        let inset = rect.insetBy(dx: 0.75, dy: 0)
        let r = min(radius, min(inset.width / 2, inset.height / 2))
        var path = Path()

        switch position {
        case .none:
            break
        case .single:
            let box = rect.insetBy(dx: 0.75, dy: 0.75)
            path.addRoundedRect(in: box, cornerSize: CGSize(width: r, height: r))
        case .top:
            let topY = rect.minY + 0.75
            path.move(to: CGPoint(x: inset.minX, y: rect.maxY))
            path.addLine(to: CGPoint(x: inset.minX, y: topY + r))
            path.addArc(center: CGPoint(x: inset.minX + r, y: topY + r), radius: r, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
            path.addLine(to: CGPoint(x: inset.maxX - r, y: topY))
            path.addArc(center: CGPoint(x: inset.maxX - r, y: topY + r), radius: r, startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
            path.addLine(to: CGPoint(x: inset.maxX, y: rect.maxY))
        case .middle:
            path.move(to: CGPoint(x: inset.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: inset.minX, y: rect.maxY))
            path.move(to: CGPoint(x: inset.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: inset.maxX, y: rect.maxY))
        case .bottom:
            let bottomY = rect.maxY - 0.75
            path.move(to: CGPoint(x: inset.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: inset.minX, y: bottomY - r))
            path.addArc(center: CGPoint(x: inset.minX + r, y: bottomY - r), radius: r, startAngle: .degrees(180), endAngle: .degrees(90), clockwise: true)
            path.addLine(to: CGPoint(x: inset.maxX - r, y: bottomY))
            path.addArc(center: CGPoint(x: inset.maxX - r, y: bottomY - r), radius: r, startAngle: .degrees(90), endAngle: .degrees(0), clockwise: true)
            path.addLine(to: CGPoint(x: inset.maxX, y: rect.minY))
        }
        return path
    }
}

/// 协作光标指针形状（指向左上方）
private struct DiskUsageCursorPointerShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + rect.width * 0.08, y: rect.minY + rect.height * 0.06))
        path.addLine(to: CGPoint(x: rect.maxX * 0.94, y: rect.midY * 0.96))
        path.addLine(to: CGPoint(x: rect.midX * 1.02, y: rect.midY * 1.16))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.34, y: rect.maxY * 0.94))
        path.closeSubpath()
        return path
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
