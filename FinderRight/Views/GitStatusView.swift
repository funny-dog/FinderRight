import SwiftUI
import AppKit
import FinderRightKit

final class GitStatusModel: ObservableObject {
    @Published private(set) var sourceURL: URL?
    @Published private(set) var snapshot: GitStatusSnapshot?
    @Published private(set) var selectedPath: String?
    @Published private(set) var checkedPaths: Set<String> = []
    @Published private(set) var scope = GitDiffScope.unstaged
    @Published private(set) var comparison: GitFileComparison?
    @Published private(set) var error: String?
    @Published private(set) var diffError: String?
    @Published private(set) var isLoading = false
    @Published private(set) var isComparing = false
    @Published private(set) var directoryFilter: String?
    @Published private(set) var isPerforming = false
    @Published private(set) var actionError: String?
    @Published private(set) var actionMessage: String?
    @Published private(set) var commitPreview: GitCommitPreview?
    @Published var commitMessage = ""
    @Published private(set) var repositories: [GitRepositoryItem] = []
    @Published private(set) var recentlyDiscoveredRepoPaths: Set<String> = []
    @Published private(set) var isScanning = false
    @Published var repositorySearchQuery = ""
    private let queue = DispatchQueue(label: "com.finderright.app.git-status", qos: .userInitiated)
    private var statusRevision = 0
    private var diffRevision = 0
    private var scanRevision = 0
    private var statusOperation: BlockOperation?
    private var diffOperation: BlockOperation?
    private var scanOperation: BlockOperation?
    private var statusScanOperation: BlockOperation?
    private var clearRepoHighlightWork: DispatchWorkItem?

    var filteredRepositories: [GitRepositoryItem] {
        let query = repositorySearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return repositories }
        return repositories.filter {
            $0.name.lowercased().contains(query) ||
            $0.displayPath.lowercased().contains(query) ||
            $0.branch.lowercased().contains(query)
        }
    }

    var visibleEntries: [GitStatusEntry] {
        guard let snapshot else { return [] }
        guard let directoryFilter else { return snapshot.entries }
        return snapshot.entries.filter { entry in
            entry.path.hasPrefix(directoryFilter + "/") || entry.originalPath?.hasPrefix(directoryFilter + "/") == true
        }
    }

    var selectedEntry: GitStatusEntry? {
        visibleEntries.first { $0.path == selectedPath }
    }

    var checkedEntries: [GitStatusEntry] {
        visibleEntries.filter { checkedPaths.contains($0.path) }
    }

    var allVisibleChecked: Bool {
        !visibleEntries.isEmpty && visibleEntries.allSatisfy { checkedPaths.contains($0.path) }
    }

    var someVisibleChecked: Bool {
        !allVisibleChecked && !checkedEntries.isEmpty
    }

    var actionEntries: [GitStatusEntry] {
        checkedEntries.isEmpty ? (selectedEntry.map { [$0] } ?? []) : checkedEntries
    }

    var stageableEntries: [GitStatusEntry] {
        actionEntries.filter(\.hasUnstaged)
    }

    var unstageableEntries: [GitStatusEntry] {
        actionEntries.filter(\.hasStaged)
    }

    func open(at url: URL) {
        guard !isPerforming else { return }
        statusScanOperation?.cancel()
        statusScanOperation = nil
        actionError = nil
        actionMessage = nil
        commitPreview = nil
        commitMessage = ""
        sourceURL = url
        SharedConfig.shared.markGitRepositoryUsed(url.path)
        directoryFilter = nil
        selectedPath = nil
        checkedPaths.removeAll()
        snapshot = nil
        refresh(resetScope: true)
    }

    func closeRepository() {
        guard !isPerforming else { return }
        statusRevision += 1
        statusOperation?.cancel()
        statusScanOperation?.cancel()
        statusScanOperation = nil
        clearComparison()
        sourceURL = nil
        snapshot = nil
        directoryFilter = nil
        selectedPath = nil
        checkedPaths.removeAll()
        error = nil
        isLoading = false
        scanRepositories()
    }

    func scanRepositories() {
        guard !isPerforming else { return }
        scanRevision += 1
        let revision = scanRevision
        scanOperation?.cancel()
        statusScanOperation?.cancel()
        statusScanOperation = nil
        clearRepoHighlightWork?.cancel()
        clearRepoHighlightWork = nil
        recentlyDiscoveredRepoPaths = []
        isScanning = true

        let recentPaths = SharedConfig.shared.recentGitRepositories
        var initialList: [GitRepositoryItem] = []
        let fm = FileManager.default
        for path in recentPaths {
            let url = URL(fileURLWithPath: path)
            if fm.fileExists(atPath: url.appendingPathComponent(".git").path) {
                let branch = GitRepositoryScanner.readBranch(at: url)
                let attrs = try? fm.attributesOfItem(atPath: url.path)
                let mtime = attrs?[.modificationDate] as? Date
                initialList.append(GitRepositoryItem(url: url, branch: branch, lastModified: mtime))
            }
        }
        if !initialList.isEmpty {
            self.repositories = initialList
        }

        let operation = BlockOperation()
        operation.addExecutionBlock { [weak self, weak operation] in
            guard let operation, !operation.isCancelled else { return }
            let scanned = GitRepositoryScanner.scan(
                isCancelled: { operation.isCancelled },
                onBatch: { [weak self, weak operation] batch in
                    DispatchQueue.main.async {
                        guard let self, let operation, !operation.isCancelled,
                              self.scanRevision == revision, self.isScanning else { return }
                        var existingPaths = Set(self.repositories.map(\.path))
                        var addedPaths = Set<String>()
                        var updated = self.repositories
                        for item in batch {
                            if existingPaths.insert(item.path).inserted {
                                updated.append(item)
                                addedPaths.insert(item.path)
                            }
                        }
                        if !addedPaths.isEmpty {
                            self.repositories = updated
                            self.recentlyDiscoveredRepoPaths = addedPaths
                        }
                    }
                }
            )
            guard !operation.isCancelled else { return }

            var merged = initialList
            var seen = Set(initialList.map(\.path))
            for item in scanned {
                if seen.insert(item.path).inserted {
                    merged.append(item)
                }
            }

            DispatchQueue.main.async { [weak self] in
                guard let self, self.scanRevision == revision, !operation.isCancelled else { return }
                let existingStatus = Dictionary(
                    uniqueKeysWithValues: self.repositories.map { ($0.path, ($0.isClean, $0.statusDescription)) }
                )
                self.repositories = merged.map { item in
                    var copy = item
                    if let cached = existingStatus[item.path] {
                        copy.isClean = cached.0
                        copy.statusDescription = cached.1
                    }
                    return copy
                }
                self.isScanning = false
                if !self.recentlyDiscoveredRepoPaths.isEmpty {
                    let work = DispatchWorkItem { [weak self] in
                        guard let self, self.scanRevision == revision else { return }
                        withAnimation(.easeOut(duration: 0.28)) {
                            self.recentlyDiscoveredRepoPaths = []
                        }
                    }
                    self.clearRepoHighlightWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.48, execute: work)
                }
                self.refreshRepositoriesStatus()
            }
        }
        scanOperation = operation
        queue.async { operation.start() }
    }

    private func refreshRepositoriesStatus() {
        statusScanOperation?.cancel()
        let items = repositories
        guard !items.isEmpty else { return }
        let operation = BlockOperation()
        operation.addExecutionBlock { [weak self, weak operation] in
            for item in items {
                guard let self, let operation, !operation.isCancelled else { return }
                let status = GitRepositoryScanner.readStatusSummary(at: item.url)
                DispatchQueue.main.async {
                    guard !operation.isCancelled, self.statusScanOperation === operation else { return }
                    if let index = self.repositories.firstIndex(where: { $0.id == item.id }) {
                        self.repositories[index].isClean = status?.isClean
                        self.repositories[index].statusDescription = status?.description
                    }
                }
            }
        }
        statusScanOperation = operation
        DispatchQueue.global(qos: .utility).async { operation.start() }
    }

    func refresh(resetScope: Bool = false) {
        guard !isPerforming, let sourceURL else { return }
        statusRevision += 1
        let revision = statusRevision
        statusOperation?.cancel()
        clearComparison()
        error = nil
        isLoading = true
        let operation = BlockOperation()
        operation.addExecutionBlock { [weak self, weak operation] in
            guard let operation, !operation.isCancelled else { return }
            let result = Result { try GitStatusSnapshot.read(at: sourceURL) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.statusRevision == revision, !operation.isCancelled else { return }
                self.isLoading = false
                switch result {
                case .success(let snapshot):
                    self.snapshot = snapshot
                    if resetScope {
                        self.checkedPaths.removeAll()
                        let source = sourceURL.resolvingSymlinksInPath().standardizedFileURL
                        let root = snapshot.root.resolvingSymlinksInPath().standardizedFileURL
                        if source.path.hasPrefix(root.path + "/") {
                            let path = String(source.path.dropFirst(root.path.count + 1))
                            if (try? source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                                self.directoryFilter = path
                            } else {
                                self.selectedPath = path
                            }
                        }
                    } else {
                        self.checkedPaths.formIntersection(Set(snapshot.entries.map(\.path)))
                    }
                    self.select(self.visibleEntries.first(where: { $0.path == self.selectedPath })?.path ?? self.visibleEntries.first?.path)
                case .failure(let error):
                    self.snapshot = nil
                    self.checkedPaths.removeAll()
                    self.error = error.localizedDescription
                }
            }
        }
        statusOperation = operation
        if !FinderRightService.runGuarded(on: queue, work: { operation.start() }) {
            isLoading = false
            error = NSLocalizedString("FinderRight 正在退出，请稍后重试", comment: "")
        }
    }

    func showWholeRepository() {
        directoryFilter = nil
        select(selectedEntry?.path ?? visibleEntries.first?.path)
    }

    func select(_ path: String?) {
        guard !isPerforming else { return }
        selectedPath = path
        if let entry = selectedEntry {
            if scope == .staged && (!entry.hasStaged || entry.isConflict) { scope = .unstaged }
            if scope == .unstaged && !entry.hasUnstaged && !entry.isConflict { scope = .staged }
        }
        loadComparison()
    }

    func setScope(_ value: GitDiffScope) {
        scope = value
        loadComparison()
    }

    func toggleChecked(_ path: String) {
        guard !isPerforming else { return }
        if checkedPaths.contains(path) {
            checkedPaths.remove(path)
        } else {
            checkedPaths.insert(path)
        }
    }

    func toggleSelectAll() {
        guard !isPerforming, !visibleEntries.isEmpty else { return }
        if allVisibleChecked {
            checkedPaths.subtract(visibleEntries.map(\.path))
        } else {
            checkedPaths.formUnion(visibleEntries.map(\.path))
        }
    }

    func cancel() {
        guard !isPerforming else { return }
        statusRevision += 1
        statusOperation?.cancel()
        scanOperation?.cancel()
        statusScanOperation?.cancel()
        statusScanOperation = nil
        clearComparison()
        isLoading = false
        isScanning = false
    }

    var hasConflicts: Bool { snapshot?.entries.contains(where: \.isConflict) == true }
    var canCommit: Bool { !isLoading && !isPerforming && !hasConflicts && snapshot?.entries.contains(where: \.hasStaged) == true }

    func paths(for entries: [GitStatusEntry], unstaging: Bool = false) -> [String] {
        entries.flatMap { entry in
            let original = unstaging || entry.worktreeStatus == "R" || entry.worktreeStatus == "C" ? entry.originalPath : nil
            return [entry.path, original].compactMap { $0 }
        }
    }

    func prepareCommit() {
        guard !isLoading, !isPerforming, let root = snapshot?.root else { return }
        isPerforming = true
        actionError = nil
        actionMessage = nil
        if !FinderRightService.runGuarded(on: queue, work: { [self] in
            let result = Result { try GitLocalRepository.prepareCommit(at: root) }
            DispatchQueue.main.async { [self] in
                isPerforming = false
                switch result {
                case .success(let value): commitPreview = value
                case .failure(let error): actionError = error.localizedDescription
                }
            }
        }) { rejectAction() }
    }

    func dismissCommit() {
        guard !isPerforming else { return }
        commitPreview = nil
        actionError = nil
    }

    func perform(_ action: GitLocalAction, success: String, onSuccess: @escaping () -> Void = {}) {
        guard !isLoading, !isPerforming, let root = snapshot?.root else { return }
        isPerforming = true
        actionError = nil
        actionMessage = nil
        clearComparison()
        if !FinderRightService.runGuarded(on: queue, work: { [self] in
            let result = Result { try GitLocalRepository.perform(action, at: root) }
            DispatchQueue.main.async { [self] in
                isPerforming = false
                switch result {
                case .success(let output):
                    switch action {
                    case .fetch, .pull, .push:
                        actionMessage = output.isEmpty ? NSLocalizedString(success, comment: "") : output
                    case .stage, .unstage, .switchBranch, .createBranch, .commit:
                        actionMessage = NSLocalizedString(success, comment: "")
                    }
                    if case .commit = action { commitPreview = nil; commitMessage = "" }
                    onSuccess()
                case .failure(let error): actionError = error.localizedDescription
                }
                // 切换分支可能移除原来选中的目录，后续读取始终从仓库根目录开始。
                sourceURL = root
                refresh()
            }
        }) { rejectAction() }
    }

    private func rejectAction() {
        isPerforming = false
        actionError = NSLocalizedString("FinderRight 正在退出，请稍后重试", comment: "")
    }

    private func clearComparison() {
        diffRevision += 1
        diffOperation?.cancel()
        comparison = nil
        diffError = nil
        isComparing = false
    }

    private func loadComparison() {
        clearComparison()
        guard let root = snapshot?.root, let entry = selectedEntry else { return }
        let revision = diffRevision, scope = scope
        isComparing = true
        let operation = BlockOperation()
        operation.addExecutionBlock { [weak self, weak operation] in
            guard let operation, !operation.isCancelled else { return }
            let result = Result { try GitFileComparison.read(root: root, entry: entry, scope: scope) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.diffRevision == revision, !operation.isCancelled else { return }
                self.isComparing = false
                switch result {
                case .success(let value): self.comparison = value
                case .failure(let error): self.diffError = error.localizedDescription
                }
            }
        }
        diffOperation = operation
        if !FinderRightService.runGuarded(on: queue, work: { operation.start() }) {
            isComparing = false
            diffError = NSLocalizedString("FinderRight 正在退出，请稍后重试", comment: "")
        }
    }
}

enum GitStatusLayout {
    static let contentSize = NSSize(width: 600, height: 480)
    static let minimumContentSize = NSSize(width: 520, height: 380)
}

struct GitStatusView: View {
    @ObservedObject var model: GitStatusModel
    @FRState private var isTargeted = false
    @FRState private var showingNewBranch = false
    @FRState private var branchName = ""
    @AppStorage(FRThemeID.storageKey) private var themeRaw = FRThemeID.midnight.rawValue
    @FocusState private var repoSearchFocused: Bool
    @FocusState private var branchNameFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            FRDivider()
            if let snapshot = model.snapshot {
                if let filter = model.directoryFilter {
                    HStack {
                        Label(filter, systemImage: "folder").lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("整个仓库") { model.showWholeRepository() }.buttonStyle(.frLink)
                    }
                    .font(.system(size: 11.5)).foregroundColor(FRTheme.mute)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    FRDivider()
                }
                if model.visibleEntries.isEmpty {
                    message(snapshot.entries.isEmpty ? "工作区干净" : "当前目录没有改动", icon: "checkmark.circle", color: FRTheme.okText)
                } else {
                    GeometryReader { geometry in
                        VStack(spacing: 0) {
                            selectionBar
                            FRDivider()
                            List(selection: Binding(get: { model.selectedPath }, set: { model.select($0) })) {
                                ForEach(model.visibleEntries) { entry in
                                    entryRow(entry).tag(entry.path)
                                }
                            }
                            .listStyle(.plain).scrollContentBackground(.hidden)
                            .frame(height: min(160, geometry.size.height * 0.34))
                            .disabled(model.isLoading || model.isPerforming)
                            FRDivider()
                            comparisonPane
                        }
                    }
                }
            } else if model.isLoading {
                FRWorkingText(Text("正在读取仓库状态…"))
                    .font(.system(size: 12.5, weight: .medium))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = model.error {
                message(error, icon: "exclamationmark.triangle", color: FRTheme.danger)
            } else {
                repositoryListView
            }
            if model.snapshot != nil {
                FRDivider()
                actionBar
                GitActionFeedback(model: model)
            }
        }
        .sheet(isPresented: Binding(get: { model.commitPreview != nil }, set: { if !$0 { model.dismissCommit() } })) {
            GitCommitSheet(model: model)
        }
        .sheet(isPresented: $showingNewBranch) {
            newBranchSheet
        }
        .frame(minWidth: 520, minHeight: 380)
        .foregroundColor(FRTheme.text)
        .background {
            if isTargeted {
                FRTheme.selection
            } else {
                FRWindowBackground()
            }
        }
        .id(themeRaw)
        .dropDestination(for: URL.self) { urls, _ in
            guard !model.isPerforming, urls.count == 1, let url = urls.first, url.isFileURL else { return false }
            model.open(at: url)
            return true
        } isTargeted: { isTargeted = $0 }
    }

    private var header: some View {
        HStack(spacing: 10) {
            if model.sourceURL != nil {
                Button {
                    model.closeRepository()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                        Text("仓库列表")
                    }
                    .font(.system(size: 11))
                }
                .buttonStyle(.frLink)
                .help("返回所有 Git 仓库列表")
                .disabled(model.isPerforming)

                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: model.snapshot?.root.lastPathComponent ?? NSLocalizedString("Git 状态", comment: ""))
                        .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    if let snapshot = model.snapshot {
                        HStack(spacing: 6) {
                            Menu {
                                ForEach(snapshot.localBranches, id: \.self) { branch in
                                    Button { model.perform(.switchBranch(branch), success: "已切换分支") } label: {
                                        if branch == snapshot.branch { Label(branch, systemImage: "checkmark") }
                                        else { Text(verbatim: branch) }
                                    }
                                    .disabled(branch == snapshot.branch)
                                }
                                Divider()
                                Button("新建分支…") { showingNewBranch = true }
                            } label: {
                                Label(snapshot.branch, systemImage: "arrow.triangle.branch")
                                    .font(.system(size: 11)).foregroundColor(FRTheme.accentText).lineLimit(1)
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                            .disabled(model.isLoading || model.isPerforming)
                            .help("切换本地分支")

                            if model.hasConflicts {
                                statusBadge(NSLocalizedString("存在合并冲突", comment: ""),
                                            foreground: FRTheme.danger,
                                            background: FRTheme.danger.opacity(0.14))
                            }
                            if let upstream = snapshot.upstream {
                                Text(verbatim: "→ " + upstream)
                                    .font(.system(size: 11.5))
                                    .foregroundColor(FRTheme.mute)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if snapshot.behind > 0 {
                                    statusBadge("↓\(snapshot.behind)",
                                                foreground: FRTheme.warnText,
                                                background: FRTheme.warnBackground)
                                        .help(Text(verbatim: String(format: NSLocalizedString("远端有 %d 个新提交可拉取", comment: ""), snapshot.behind)))
                                }
                                if snapshot.ahead > 0 {
                                    statusBadge("↑\(snapshot.ahead)",
                                                foreground: FRTheme.accentText,
                                                background: FRTheme.selection)
                                        .help(Text(verbatim: String(format: NSLocalizedString("本地有 %d 个提交可推送", comment: ""), snapshot.ahead)))
                                }
                            } else if snapshot.hasRemote {
                                Text("未关联上游")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(FRTheme.mute)
                                    .lineLimit(1)
                            } else {
                                Text("仅本地")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(FRTheme.mute)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .help(Text(verbatim: model.snapshot?.root.path ?? ""))
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Git 仓库")
                        .font(.system(size: 13, weight: .semibold))
                    if model.isScanning {
                        FRWorkingText(Text("正在扫描设备上的仓库…"))
                            .font(.system(size: 11.5))
                    } else {
                        Text(verbatim: String(format: NSLocalizedString("已发现 %d 个仓库", comment: ""), model.repositories.count))
                            .font(.system(size: 11.5)).foregroundColor(FRTheme.mute)
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }

            Spacer()
            if model.isLoading && model.snapshot != nil && !model.isPerforming {
                FRWorkingText(Text("正在刷新…"))
                    .font(.system(size: 11.5, weight: .medium))
            }
            if model.sourceURL == nil {
                Button("选择项目…", action: chooseProject).buttonStyle(.frLink).disabled(model.isPerforming)
            }
            Button("刷新") {
                if model.sourceURL != nil {
                    model.refresh()
                } else {
                    model.scanRepositories()
                }
            }
            .buttonStyle(.frSecondary)
            .disabled(model.isLoading || model.isPerforming || (model.sourceURL == nil && model.isScanning))
            .keyboardShortcut("r", modifiers: .command)
        }
        .padding(12)
    }

    private func statusBadge(_ text: String, foreground: Color, background: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(foreground)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(background))
            .fixedSize()
    }

    private var selectionBar: some View {
        HStack(spacing: 8) {
            Button {
                model.toggleSelectAll()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: model.allVisibleChecked ? "checkmark.square.fill" : (model.someVisibleChecked ? "minus.square.fill" : "square"))
                        .font(.system(size: 13))
                        .foregroundColor(model.allVisibleChecked || model.someVisibleChecked ? FRTheme.accentText : FRTheme.mute)
                    Text(LocalizedStringKey(model.allVisibleChecked ? "取消全选" : "全选"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(FRTheme.text)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(model.directoryFilter == nil ? "全选或取消全选当前列表文件" : "全选或取消全选当前目录文件")

            Text(verbatim: model.checkedEntries.isEmpty
                ? String(format: NSLocalizedString("共 %d 个改动", comment: ""), model.visibleEntries.count)
                : String(format: NSLocalizedString("已选 %d / %d", comment: ""), model.checkedEntries.count, model.visibleEntries.count))
                .font(.system(size: 11.5))
                .foregroundColor(FRTheme.mute)

            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .disabled(model.isLoading || model.isPerforming)
    }

    private var actionBar: some View {
        let hasChecked = !model.checkedEntries.isEmpty
        let stageTitle = hasChecked
            ? (model.stageableEntries.isEmpty
                ? NSLocalizedString("暂存", comment: "")
                : String(format: NSLocalizedString("暂存 (%d)", comment: ""), model.stageableEntries.count))
            : NSLocalizedString("暂存文件", comment: "")
        let unstageTitle = hasChecked
            ? (model.unstageableEntries.isEmpty
                ? NSLocalizedString("取消暂存", comment: "")
                : String(format: NSLocalizedString("取消暂存 (%d)", comment: ""), model.unstageableEntries.count))
            : NSLocalizedString("取消暂存", comment: "")
        return HStack(spacing: 8) {
            Button(stageTitle) {
                model.perform(.stage(model.paths(for: model.stageableEntries)), success: "已暂存")
            }
            .buttonStyle(.frSecondary)
            .disabled(model.stageableEntries.isEmpty)
            Button(unstageTitle) {
                model.perform(.unstage(model.paths(for: model.unstageableEntries, unstaging: true)), success: "已取消暂存")
            }
            .buttonStyle(.frSecondary)
            .disabled(model.unstageableEntries.isEmpty)
            Spacer(minLength: 4)
            Button("提交…") { model.prepareCommit() }
                .buttonStyle(.frPrimary).disabled(!model.canCommit)
                .help(model.hasConflicts ? Text("尚有未解决的冲突，请解决后暂存") : Text("提交整个仓库的暂存区"))

            GitSyncMenuButton(model: model)
        }
        .font(.system(size: 12)).padding(12)
        .disabled(model.isLoading || model.isPerforming)
    }

    private var newBranchSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("新建并切换分支").font(.system(size: 17, weight: .semibold))
            FRTextFieldContainer(isFocused: branchNameFocused, height: 32) {
                TextField("分支名称", text: $branchName)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($branchNameFocused)
            }
            .disabled(model.isPerforming)
            GitActionFeedback(model: model)
            HStack {
                Spacer()
                Button("取消") { showingNewBranch = false }.buttonStyle(.frSecondary)
                    .keyboardShortcut(.cancelAction).disabled(model.isPerforming)
                Button("创建并切换") {
                    model.perform(.createBranch(branchName), success: "已创建并切换分支") {
                        showingNewBranch = false
                        branchName = ""
                    }
                }
                .buttonStyle(.frPrimary).keyboardShortcut(.defaultAction)
                .disabled(model.isPerforming || model.isLoading || branchName.isEmpty)
            }
        }
        .padding(20).frame(width: 380)
        .foregroundColor(FRTheme.text).frWindowBackground()
        .interactiveDismissDisabled(model.isPerforming)
        .onAppear { DispatchQueue.main.async { branchNameFocused = true } }
    }

    private func entryRow(_ entry: GitStatusEntry) -> some View {
        let isChecked = model.checkedPaths.contains(entry.path)
        return HStack(spacing: 8) {
            Button {
                model.toggleChecked(entry.path)
            } label: {
                Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                    .font(.system(size: 13))
                    .foregroundColor(isChecked ? FRTheme.accentText : FRTheme.mute.opacity(0.75))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: entry.path))
            .accessibilityValue(NSLocalizedString(isChecked ? "已选中" : "未选中", comment: ""))
            Text(verbatim: entry.indexStatus + entry.worktreeStatus)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundColor(entry.isConflict ? FRTheme.danger : FRTheme.accentText)
                .frame(width: 26, alignment: .leading)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: entry.path).font(.system(size: 12.5)).lineLimit(1).truncationMode(.middle)
                if let original = entry.originalPath {
                    Text(verbatim: "← " + original).font(.system(size: 11)).foregroundColor(FRTheme.mute).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Text(verbatim: statusLabel(entry)).font(.system(size: 11))
                .foregroundColor(entry.isConflict ? FRTheme.danger : FRTheme.mute)
        }
        .padding(.vertical, 3)
        .help(Text(verbatim: entry.path))
    }

    private func statusLabel(_ entry: GitStatusEntry) -> String {
        if entry.isConflict { return NSLocalizedString("冲突", comment: "") }
        if entry.isUntracked {
            return NSLocalizedString(entry.hasStaged ? "已暂存 · 未跟踪" : "未跟踪", comment: "")
        }
        if entry.hasStaged && entry.hasUnstaged { return NSLocalizedString("已暂存 · 未暂存", comment: "") }
        return NSLocalizedString(entry.hasStaged ? "已暂存" : "未暂存", comment: "")
    }

    private var comparisonPane: some View {
        VStack(spacing: 0) {
            if let entry = model.selectedEntry {
                HStack(spacing: 8) {
                    if entry.hasStaged && entry.hasUnstaged && !entry.isConflict {
                        FRSegmentedPicker(
                            label: "差异范围",
                            selection: Binding(get: { model.scope }, set: { model.setScope($0) }),
                            options: [
                                (GitDiffScope.unstaged, "未暂存"),
                                (GitDiffScope.staged, "已暂存"),
                            ]
                        )
                        .controlSize(.small)
                    } else {
                        Text(LocalizedStringKey(entry.isConflict ? "冲突：我方与工作区" : (model.scope == .staged ? "已暂存" : (entry.isUntracked ? "未跟踪" : "未暂存"))))
                            .font(.system(size: 11.5, weight: .medium)).foregroundColor(FRTheme.mute)
                    }
                    Spacer()
                    if let diff = model.comparison {
                        Text(verbatim: "+\(diff.result.additions)").foregroundColor(FRTheme.okText)
                        Text(verbatim: "−\(diff.result.deletions)").foregroundColor(FRTheme.danger)
                    }
                }
                .font(.system(size: 11.5)).padding(.horizontal, 12).frame(height: 36)
                FRDivider()
                HStack {
                    Text(LocalizedStringKey(model.scope == .staged ? "HEAD" : (entry.isConflict ? "我方" : "暂存区")))
                        .frame(maxWidth: .infinity)
                    Text(LocalizedStringKey(model.scope == .staged ? "暂存区" : "工作区")).frame(maxWidth: .infinity)
                }
                .font(.system(size: 11)).foregroundColor(FRTheme.mute)
                .padding(.vertical, 5).background(FRTheme.card)
                FRDivider()
            }
            if model.isComparing {
                FRWorkingText(Text("正在加载差异…"))
                    .font(.system(size: 12, weight: .medium))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = model.diffError {
                message(error, icon: "exclamationmark.triangle", color: FRTheme.mute)
            } else if let comparison = model.comparison {
                if comparison.result.additions == 0 && comparison.result.deletions == 0 {
                    message(comparison.result.differentLineEndings ? "文本相同，换行格式不同" : "文本内容相同，请检查文件格式或属性", icon: "equal.circle", color: FRTheme.mute)
                } else {
                    FileComparisonDiffView(left: comparison.left, right: comparison.right, result: comparison.result)
                }
            } else {
                message("选择文件查看差异", icon: "doc.text", color: FRTheme.mute)
            }
        }
    }

    private func message(_ text: String, icon: String, color: Color) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 24, weight: .light))
            Text(verbatim: NSLocalizedString(text, comment: "")).font(.system(size: 12)).multilineTextAlignment(.center).textSelection(.enabled)
        }
        .foregroundColor(color).padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var repositoryListView: some View {
        VStack(spacing: 0) {
            FRTextFieldContainer(symbol: "magnifyingglass", isFocused: repoSearchFocused, height: 30) {
                TextField("搜索仓库名称、分支或路径…", text: $model.repositorySearchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundColor(FRTheme.text)
                    .focused($repoSearchFocused)
                if !model.repositorySearchQuery.isEmpty {
                    Button {
                        model.repositorySearchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundColor(FRTheme.mute)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 8)

            FRDivider()

            if model.repositories.isEmpty && model.isScanning {
                GitRepositorySkeletonArea()
            } else if model.filteredRepositories.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "arrow.triangle.branch").font(.system(size: 32, weight: .light)).foregroundColor(FRTheme.accentText)
                    Text(LocalizedStringKey(model.repositories.isEmpty ? "未在设备上检测到 Git 仓库" : "未找到匹配的仓库"))
                        .font(.system(size: 13))
                    Text("拖入项目文件夹或选择项目").font(.system(size: 11.5)).foregroundColor(FRTheme.mute)
                    Button("选择项目…", action: chooseProject).buttonStyle(.frSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(model.filteredRepositories) { repo in
                            GitRepositoryRow(
                                repo: repo,
                                isHighlighted: model.recentlyDiscoveredRepoPaths.contains(repo.path)
                            ) {
                                model.open(at: repo.url)
                            }
                        }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                }
            }
        }
    }

    private func chooseProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        FRTransientPanel.presentOpenPanel(panel, over: GitStatusController.shared.activeWindow) {
            model.open(at: $0)
        }
    }
}

private struct GitSyncMenuButton: View {
    @ObservedObject var model: GitStatusModel
    @FRState private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var hasRemote: Bool { model.snapshot?.hasRemote == true }
    private var isDisabled: Bool { model.isLoading || model.isPerforming || !hasRemote }

    var body: some View {
        let activeHover = isHovering && !isDisabled
        Menu {
            Button {
                model.perform(.fetch, success: NSLocalizedString("已获取远端引用", comment: ""))
            } label: {
                Label("检查远端", systemImage: "arrow.triangle.2.circlepath")
            }

            Divider()

            Button {
                model.perform(.pull(rebase: false), success: NSLocalizedString("已拉取", comment: ""))
            } label: {
                Label("拉取", systemImage: "arrow.down")
            }
            .disabled(model.snapshot?.upstream == nil)

            Button {
                model.perform(.push(remoteBranch: nil), success: NSLocalizedString("已推送", comment: ""))
            } label: {
                Label("推送", systemImage: "arrow.up")
            }
        } label: {
            HStack(spacing: 5) {
                Text("同步")
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(activeHover ? FRTheme.accentText : FRTheme.mute)
            }
            .font(.system(size: 12.5, weight: .medium))
            .foregroundColor(FRTheme.text)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(activeHover ? FRTheme.dropdownHoverFill : FRTheme.field)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(activeHover ? FRTheme.accentText.opacity(0.35) : FRTheme.fieldBorder, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1)
        .onHover { isHovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: activeHover)
        .help(hasRemote ? Text("拉取、推送或检查远端") : Text("仓库没有配置远端"))
    }
}

private struct GitRepositorySkeletonArea: View {
    @Environment(\.colorScheme) private var colorScheme
    private static let nameWidths: [CGFloat] = [110, 145, 92, 130, 104]
    private static let pathWidths: [CGFloat] = [190, 230, 160, 210, 175]

    var body: some View {
        ZStack {
            VStack(spacing: 6) {
                ForEach(0..<Self.nameWidths.count, id: \.self) { idx in
                    let fill = FRTheme.mute.opacity(colorScheme == .dark ? 0.16 : 0.11)
                    let dim = FRTheme.mute.opacity(colorScheme == .dark ? 0.11 : 0.075)
                    HStack(spacing: 10) {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(fill)
                            .frame(width: 18, height: 15)
                        VStack(alignment: .leading, spacing: 5) {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(fill)
                                .frame(width: Self.nameWidths[idx], height: 10)
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .fill(dim)
                                .frame(width: Self.pathWidths[idx], height: 8)
                        }
                        Spacer(minLength: 8)
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(dim)
                            .frame(width: 56, height: 18)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(FRTheme.card))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(FRTheme.border, lineWidth: 1))
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)

            FRCursorStatusPill(text: NSLocalizedString("正在扫描设备上的 Git 仓库…", comment: ""))
                .offset(x: 18, y: -12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct GitRepositoryRow: View {
    let repo: GitRepositoryItem
    var isHighlighted: Bool = false
    let action: () -> Void
    @FRState private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: "folder")
                    .font(.system(size: 15))
                    .foregroundColor(FRTheme.accentText)
                    .frame(width: 20)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(verbatim: repo.name)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(FRTheme.text)
                            .lineLimit(1)
                        if !repo.branch.isEmpty {
                            Label(repo.branch, systemImage: "arrow.triangle.branch")
                                .font(.system(size: 11.5))
                                .foregroundColor(FRTheme.mute)
                                .lineLimit(1)
                        }
                    }
                    Text(verbatim: repo.displayPath)
                        .font(.system(size: 11.5))
                        .foregroundColor(FRTheme.mute)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                if let isClean = repo.isClean {
                    HStack(spacing: 4) {
                        Image(systemName: isClean ? "checkmark.circle" : "pencil.circle")
                        Text(verbatim: repo.statusDescription ?? (isClean ? NSLocalizedString("工作区干净", comment: "") : NSLocalizedString("有改动", comment: "")))
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(isClean ? FRTheme.okText : FRTheme.warnText)
                    .padding(.horizontal, 7).padding(.vertical, 2.5)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(isClean ? FRTheme.okBackground : FRTheme.warnBackground))
                } else {
                    Text("检测中…")
                        .font(.system(size: 11.5))
                        .foregroundColor(FRTheme.mute.opacity(0.8))
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(isHovering ? FRTheme.accentText : FRTheme.mute.opacity(0.5))
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isHovering ? FRTheme.hover : (isHighlighted ? FRTheme.accent.opacity(colorScheme == .dark ? 0.08 : 0.05) : FRTheme.card))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isHighlighted
                            ? FRTheme.accentFill(for: colorScheme)
                            : AnyShapeStyle(isHovering ? FRTheme.text.opacity(0.18) : FRTheme.border),
                        lineWidth: isHighlighted ? 1.5 : 1
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovering)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: isHighlighted)
    }
}
