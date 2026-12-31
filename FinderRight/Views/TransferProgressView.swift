import SwiftUI
import AppKit
import FinderRightKit

private func L(_ key: String) -> String { NSLocalizedString(key, comment: "transfer") }

// MARK: - 明细筛选

private enum TransferDetailFilter: String, CaseIterable, Identifiable {
    case all
    case completed
    case failed
    case skipped
    case cancelled
    case notStarted

    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .all: return "全部"
        case .completed: return "已完成"
        case .failed: return "失败"
        case .skipped: return "已跳过"
        case .cancelled: return "已取消"
        case .notStarted: return "未开始"
        }
    }

    var accessibilityIdentifier: String {
        "transfer.filter.\(rawValue)"
    }

    func matches(_ outcome: FileTransferItemOutcome) -> Bool {
        switch (self, outcome) {
        case (.all, _): return true
        case (.completed, .completed): return true
        case (.failed, .failed): return true
        case (.skipped, .skippedAlreadyInDestination): return true
        case (.cancelled, .cancelled): return true
        case (.notStarted, .notStarted): return true
        default: return false
        }
    }
}

// MARK: - 局部 Esc 支持的非激活面板

/// 传输与解压进度与结果面板：
/// - 继承 `FRTransientPanel`（`.nonactivatingPanel`），不抢占常规应用前台；
/// - 仅在本面板获得键盘焦点时响应 `Esc`：若选中任务可取消则请求取消，否则仅隐藏窗口（不取消后台任务）。
final class TransferProgressPanel: FRTransientPanel {
    var onEscapePressed: (() -> Void)?

    override func cancelOperation(_ sender: Any?) {
        if let onEscapePressed {
            onEscapePressed()
        } else {
            close()
        }
    }
}

// MARK: - 主视图

struct TransferProgressView: View {
    @ObservedObject var manager: TransferBatchManager
    let onHide: () -> Void
    @FRState private var detailFilter: TransferDetailFilter = .all
    @AppStorage(FRThemeID.storageKey) private var themeRaw = FRThemeID.midnight.rawValue

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB, .useTB]
        formatter.includesUnit = true
        return formatter
    }()

    private var selectedTask: TransferBatchTask? {
        manager.selectedTask
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            FRDivider()
            if manager.tasks.isEmpty {
                emptyState
            } else {
                if manager.tasks.count > 1 || selectedTask == nil {
                    taskSwitcherBar
                    FRDivider()
                }
                if let task = selectedTask {
                    taskDetailBody(task)
                } else {
                    noSelectionState
                }
            }
            FRDivider()
            footerBar
        }
        .frame(minWidth: 500, minHeight: 340)
        .frWindowBackground()
        .id(themeRaw)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transfer.panel")
        .onChange(of: manager.selectedTaskId) { _ in
            detailFilter = .all
        }
    }

    // MARK: - 顶栏

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 12) {
            FRIconChip(systemName: headerSymbol, size: 32)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(L("传输与解压"))
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(FRTheme.text)
                Text(verbatim: headerSubtitle)
                    .font(.system(size: 12))
                    .foregroundColor(FRTheme.mute)
            }

            Spacer(minLength: 12)

            if manager.tasks.contains(where: { !$0.phase.isActive }) {
                Button(L("清理已结束")) {
                    manager.clearFinishedTasks()
                }
                .buttonStyle(.frSecondary)
                .accessibilityIdentifier("transfer.clearFinished")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var headerSymbol: String {
        if let task = selectedTask {
            switch task.operation {
            case .move: return "folder.badge.gearshape"
            case .copy: return "doc.on.doc"
            case .decompress: return "shippingbox.and.arrow.backward"
            }
        }
        return "arrow.left.arrow.right.square"
    }

    private var headerSubtitle: String {
        let active = manager.activeTaskCount
        if active > 0 {
            return String(format: L("%d 个任务进行中，共 %d 个任务"), active, manager.tasks.count)
        }
        if manager.tasks.isEmpty {
            return L("当前没有进行中或最近的传输与解压任务")
        }
        return String(format: L("本会话共 %d 个任务"), manager.tasks.count)
    }

    // MARK: - 多任务切换条

    private var taskSwitcherBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(manager.tasks) { task in
                    let isSelected = task.id == selectedTask?.id
                    Button {
                        manager.selectedTaskId = task.id
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(phaseAccentColor(task.phase))
                                .frame(width: 7, height: 7)
                                .accessibilityHidden(true)
                            Text(verbatim: taskShortTitle(task))
                                .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                                .foregroundColor(isSelected ? FRTheme.accentText : FRTheme.text)
                                .lineLimit(1)
                            Text(verbatim: switcherBadgeText(task))
                                .font(.system(size: 11))
                                .monospacedDigit()
                                .foregroundColor(isSelected ? FRTheme.accentText.opacity(0.8) : FRTheme.mute)
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(isSelected ? FRTheme.selection : FRTheme.field)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(isSelected ? FRTheme.accentText.opacity(0.35) : FRTheme.fieldBorder, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("transfer.task.\(String(task.id.uuidString.prefix(8)).lowercased())")
                    .accessibilityLabel(Text(verbatim: "\(taskShortTitle(task))，\(phaseTitle(task.phase))"))
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transfer.task.list")
    }

    // MARK: - 任务详情主体

    private func taskDetailBody(_ task: TransferBatchTask) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            taskSummaryCard(task)
            if !task.itemResults.isEmpty {
                detailFilterBar(task)
                detailList(task)
            } else {
                activePlaceholder(task)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func taskSummaryCard(_ task: TransferBatchTask) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Text(verbatim: actionHeading(task))
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(FRTheme.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(OperationHistoryPresentation.displayPath(task.destination))

                Spacer(minLength: 8)

                FRChip(text: Text(verbatim: phaseTitle(task.phase)), kind: chipKind(for: task.phase))
                    .accessibilityIdentifier("transfer.status")
            }

            // 进度条（单大文件与多项目实时字节进度；不确定总字节的解压使用不确定进度条）
            VStack(alignment: .leading, spacing: 5) {
                progressBar(for: task)

                HStack(spacing: 8) {
                    FRWorkingText(
                        Text(verbatim: progressDescription(task)),
                        active: task.phase.isActive && !task.waitingForPassword,
                        color: FRTheme.text
                    )
                    .font(.system(size: 12))
                    .monospacedDigit()
                    Spacer(minLength: 8)
                    if let currentDetail = activeCurrentDetail(task) {
                        Text(verbatim: currentDetail)
                            .font(.system(size: 11.5))
                            .monospacedDigit()
                            .foregroundColor(FRTheme.mute)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else if !task.phase.isActive {
                        Text(verbatim: terminalCountsSummary(task))
                            .font(.system(size: 11.5))
                            .monospacedDigit()
                            .foregroundColor(FRTheme.mute)
                            .lineLimit(1)
                    }
                }
            }

            if let banner = statusBanner(task) {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: banner.symbol)
                        .font(.system(size: 12))
                        .foregroundColor(banner.color)
                        .accessibilityHidden(true)
                    Text(verbatim: banner.text)
                        .font(.system(size: 12))
                        .foregroundColor(FRTheme.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(banner.background)
                )
            }

            // 任务操作按钮栏
            HStack(spacing: 8) {
                if task.phase.isActive {
                    Button(cancelButtonTitle(task)) {
                        manager.requestCancel(batchId: task.id)
                    }
                    .buttonStyle(.frDestructive)
                    .disabled(!task.canRequestCancel)
                    .accessibilityIdentifier("transfer.cancel")
                    .accessibilityLabel(Text(verbatim: cancelButtonTitle(task)))
                    .accessibilityHint(Text(cancelAccessibilityHint(task)))
                } else {
                    undoControl(for: task)
                }

                Button(L("打开目标文件夹")) {
                    openDestination(task.destination)
                }
                .buttonStyle(.frSecondary)
                .accessibilityIdentifier("transfer.openDestination")

                Spacer(minLength: 0)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(FRTheme.field)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(FRTheme.fieldBorder, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func progressBar(for task: TransferBatchTask) -> some View {
        let isIndeterminate = ((task.phase == .running && !task.waitingForPassword) || task.phase == .cancelling)
            && task.currentItemBytes?.fractionCompleted == nil
            && (task.isDecompress || task.totalCount == 1)
        if isIndeterminate {
            ProgressView()
                .progressViewStyle(.linear)
                .tint(phaseAccentColor(task.phase))
                .accessibilityIdentifier("transfer.progress")
                .accessibilityLabel(Text(task.isDecompress ? L("解压进度") : L("传输进度")))
                .accessibilityValue(Text(verbatim: progressDescription(task)))
        } else {
            let progressValue = overallProgressValue(task)
            let progressTotal = Double(max(1, task.totalCount))
            ProgressView(
                value: min(progressValue, progressTotal),
                total: progressTotal
            )
            .progressViewStyle(.linear)
            .tint(phaseAccentColor(task.phase))
            .accessibilityIdentifier("transfer.progress")
            .accessibilityLabel(Text(task.isDecompress ? L("解压进度") : L("传输进度")))
            .accessibilityValue(Text(verbatim: progressDescription(task)))
        }
    }

    @ViewBuilder
    private func undoControl(for task: TransferBatchTask) -> some View {
        switch task.undoState {
        case .available(let count):
            let buttonTitle = task.isDecompress
                ? L("撤销解压")
                : String(format: L("撤销本批 %d 项"), count)
            Button(buttonTitle) {
                manager.undoBatch(batchId: task.id)
            }
            .buttonStyle(.frPrimary)
            .accessibilityIdentifier("transfer.undo")
            .accessibilityHint(Text(L("仅撤销当前任务中可安全恢复的项目")))

        case .undoing:
            FRWorkingText(Text(verbatim: L("正在撤销…")))
                .font(.system(size: 12, weight: .medium))
                .accessibilityIdentifier("transfer.undo")

        case .undone(let summary):
            FRChip(text: Text(verbatim: summary), kind: .ok)
                .accessibilityIdentifier("transfer.undo")

        case .partiallyUndone(let summary):
            FRChip(text: Text(verbatim: summary), kind: .warn)
                .accessibilityIdentifier("transfer.undo")

        case .undoFailed(let summary):
            FRChip(text: Text(verbatim: summary), kind: .warn)
                .accessibilityIdentifier("transfer.undo")

        case .replacedOrUnavailable:
            Button(L("撤销已失效")) {}
                .buttonStyle(.frSecondary)
                .disabled(true)
                .help(L("已有后续操作覆盖了单级撤销记录，或文件位置已变更"))
                .accessibilityIdentifier("transfer.undo")

        case .none:
            EmptyView()
        }
    }

    private func detailFilterBar(_ task: TransferBatchTask) -> some View {
        HStack(spacing: 6) {
            ForEach(TransferDetailFilter.allCases) { filter in
                let count = filterCount(filter, in: task)
                if filter == .all || count > 0 {
                    let isSelected = detailFilter == filter
                    Button {
                        detailFilter = filter
                    } label: {
                        HStack(spacing: 4) {
                            Text(L(filter.titleKey))
                            Text(verbatim: "\(count)")
                                .monospacedDigit()
                                .foregroundColor(isSelected ? FRTheme.accentText.opacity(0.8) : FRTheme.mute)
                        }
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(isSelected ? FRTheme.accentText : FRTheme.text)
                        .padding(.horizontal, 9)
                        .frame(height: 24)
                        .background(Capsule().fill(isSelected ? FRTheme.selection : FRTheme.field))
                        .overlay(Capsule().strokeBorder(isSelected ? Color.clear : FRTheme.fieldBorder, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(filter.accessibilityIdentifier)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func detailList(_ task: TransferBatchTask) -> some View {
        let filtered = task.itemResults.filter { detailFilter.matches($0.outcome) }
        let rowIDs = filtered.indices.map(String.init)
        let activeHighlightIDs: Set<String> = {
            guard task.phase.isActive else { return [] }
            // 任务进行中时框住最新刚完成的推进末尾项，清晰呈现处理进度
            guard let lastCompletedIdx = filtered.lastIndex(where: {
                if case .completed = $0.outcome { return true }
                return false
            }) else { return [] }
            return [String(lastCompletedIdx)]
        }()

        return ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(Array(filtered.enumerated()), id: \.offset) { idx, item in
                    let framePosition = FRStreamRowFramePosition.resolve(
                        at: idx,
                        ids: rowIDs,
                        highlighted: activeHighlightIDs
                    )
                    TransferItemDetailRow(
                        item: item,
                        operation: task.operation,
                        decompressCancellationReason: task.decompressCancellationReason,
                        framePosition: framePosition
                    )
                    if idx + 1 < filtered.count && framePosition != .top && framePosition != .middle {
                        FRDivider()
                    }
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(FRTheme.field.opacity(0.6))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(FRTheme.fieldBorder, lineWidth: 1)
            )
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transfer.details")
    }

    private func activePlaceholder(_ task: TransferBatchTask) -> some View {
        VStack(spacing: 6) {
            Spacer(minLength: 8)
            Text(activePlaceholderText(task))
                .font(.system(size: 12))
                .foregroundColor(FRTheme.mute)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
            Spacer(minLength: 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var noSelectionState: some View {
        VStack(spacing: 8) {
            Image(systemName: "checklist")
                .font(.system(size: 26))
                .foregroundColor(FRTheme.mute)
                .accessibilityHidden(true)
            Text(L("请选择上方任务查看详情"))
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(FRTheme.text)
            Text(L("当前没有选中的任务；按 Esc 仅隐藏窗口，不会取消后台任务"))
                .font(.system(size: 12))
                .foregroundColor(FRTheme.mute)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "arrow.left.arrow.right.square")
                .font(.system(size: 30))
                .foregroundColor(FRTheme.mute)
                .accessibilityHidden(true)
            Text(L("暂无传输或解压任务"))
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(FRTheme.text)
            Text(L("使用「移动到」「复制到」常用目录或解压压缩包时，耗时任务会在这里显示进度与详情"))
                .font(.system(size: 12))
                .foregroundColor(FRTheme.mute)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 底栏

    private var footerBar: some View {
        HStack(spacing: 8) {
            Text(manager.hasActiveTasks
                 ? L("隐藏窗口不会取消后台任务，可从菜单栏重新打开")
                 : L("按 Esc 隐藏窗口；任务进行中时按 Esc 取消当前选中任务"))
                .font(.system(size: 11.5))
                .foregroundColor(FRTheme.mute)
                .lineLimit(1)
            Spacer(minLength: 8)
            Button(L("隐藏窗口")) {
                onHide()
            }
            .buttonStyle(.frSecondary)
            .accessibilityIdentifier("transfer.hide")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - 文案与颜色派生

    private func taskShortTitle(_ task: TransferBatchTask) -> String {
        switch task.operation {
        case .move:
            return "\(L("移动到")) \(OperationRecord.truncatedSubject(task.destinationName, maxWidth: 18))"
        case .copy:
            return "\(L("复制到")) \(OperationRecord.truncatedSubject(task.destinationName, maxWidth: 18))"
        case .decompress:
            return "\(L("解压")) \(OperationRecord.truncatedSubject(task.subject, maxWidth: 18))"
        }
    }

    private func switcherBadgeText(_ task: TransferBatchTask) -> String {
        if task.phase.isActive,
           task.totalCount == 1,
           let fraction = task.currentItemBytes?.fractionCompleted {
            return "\(Int((fraction * 100).rounded()))%"
        }
        return "\(task.processedCount)/\(task.totalCount)"
    }

    private func actionHeading(_ task: TransferBatchTask) -> String {
        switch task.operation {
        case .move:
            return String(format: L("移动到“%@” · %@"), task.destinationName, task.subject)
        case .copy:
            return String(format: L("复制到“%@” · %@"), task.destinationName, task.subject)
        case .decompress:
            return String(format: L("解压“%@”到“%@”"), task.subject, task.destinationName)
        }
    }

    private func phaseTitle(_ phase: TransferBatchTask.Phase) -> String {
        switch phase {
        case .queued: return L("排队中")
        case .running: return L("进行中")
        case .cancelling: return L("正在停止")
        case .completed: return L("已完成")
        case .partialFailure: return L("部分完成")
        case .failed: return L("未完成")
        case .cancelled: return L("已取消")
        }
    }

    private func chipKind(for phase: TransferBatchTask.Phase) -> FRChip.Kind {
        switch phase {
        case .queued, .cancelled: return .neutral
        case .running: return .accent
        case .cancelling, .partialFailure, .failed: return .warn
        case .completed: return .ok
        }
    }

    private func phaseAccentColor(_ phase: TransferBatchTask.Phase) -> Color {
        switch phase {
        case .queued, .cancelled: return FRTheme.mute
        case .running: return FRTheme.accentText
        case .cancelling, .partialFailure, .failed: return FRTheme.warnText
        case .completed: return FRTheme.okText
        }
    }

    private func overallProgressValue(_ task: TransferBatchTask) -> Double {
        if task.phase.isActive, let fraction = task.currentItemBytes?.fractionCompleted {
            return Double(task.processedCount) + fraction
        }
        return Double(min(task.processedCount, max(1, task.totalCount)))
    }

    private func formatByteProgress(_ progress: FileTransferByteProgress) -> String {
        let doneText = Self.byteFormatter.string(fromByteCount: progress.completedBytes)
        if let totalBytes = progress.totalBytes, totalBytes > 0 {
            let effectiveTotal = max(totalBytes, progress.completedBytes)
            let totalText = Self.byteFormatter.string(fromByteCount: effectiveTotal)
            let percent = Int(((progress.fractionCompleted ?? 0) * 100).rounded())
            return "\(doneText) / \(totalText) (\(percent)%)"
        }
        return String(format: L("已传输 %@"), doneText)
    }

    private func progressDescription(_ task: TransferBatchTask) -> String {
        if task.isDecompress {
            if task.phase == .queued {
                return L("等待前一项归档任务完成…")
            }
            if task.waitingForPassword {
                return L("等待输入解压密码…")
            }
            if task.phase == .cancelling {
                return L("正在停止解压并清理临时文件…")
            }
            if task.phase.isActive {
                if let bytes = task.currentItemBytes, bytes.totalBytes != nil || bytes.completedBytes > 0 {
                    return formatByteProgress(bytes)
                }
                return L("正在解压压缩包…")
            }
            return task.completedCount > 0 ? L("已完成解压") : phaseTitle(task.phase)
        }

        let itemText = String(format: L("已处理 %d / %d 项"), task.processedCount, task.totalCount)
        if task.phase.isActive, let bytes = task.currentItemBytes,
           bytes.totalBytes != nil || bytes.completedBytes > 0 {
            return "\(itemText) · \(formatByteProgress(bytes))"
        }
        return itemText
    }

    private func activeCurrentDetail(_ task: TransferBatchTask) -> String? {
        guard task.phase.isActive else { return nil }
        guard let currentName = task.currentItemName else { return nil }
        return String(format: L("当前：%@"), currentName)
    }

    private func activePlaceholderText(_ task: TransferBatchTask) -> String {
        if task.isDecompress {
            if task.phase == .queued {
                return L("等待前一项归档任务完成后自动开始；现在取消不会改动任何文件。")
            }
            if task.waitingForPassword {
                return L("请在密码输入窗口中填写解压密码，或点击密码窗口中的取消。")
            }
            return L("正在解压到同卷临时目录，完成后原子放回当前文件夹；中途取消会自动清理临时文件。")
        }
        if task.phase == .queued {
            return L("等待前一批传输完成后自动开始；现在取消不会改动任何文件。")
        }
        return L("支持中途取消：已完成的项会保留并可撤销，正在写入的半成品目标会自动清理且源文件完好。")
    }

    private func terminalCountsSummary(_ task: TransferBatchTask) -> String {
        var parts: [String] = []
        if task.completedCount > 0 {
            switch task.operation {
            case .move:
                parts.append(String(format: L("已移动 %d"), task.completedCount))
            case .copy:
                parts.append(String(format: L("已复制 %d"), task.completedCount))
            case .decompress:
                parts.append(String(format: L("已解压 %d"), task.completedCount))
            }
        }
        if task.failedCount > 0 {
            parts.append(String(format: L("失败 %d"), task.failedCount))
        }
        if task.skippedCount > 0 {
            parts.append(String(format: L("已跳过 %d"), task.skippedCount))
        }
        if task.cancelledCount > 0 {
            parts.append(String(format: L("已取消 %d"), task.cancelledCount))
        }
        if task.notStartedCount > 0 {
            parts.append(String(format: L("未开始 %d"), task.notStartedCount))
        }
        return parts.joined(separator: " · ")
    }

    private func cancelButtonTitle(_ task: TransferBatchTask) -> String {
        switch task.phase {
        case .queued:
            return L("取消排队")
        case .cancelling:
            return L("正在停止…")
        case .running:
            if task.waitingForPassword {
                return L("等待输入密码")
            }
            return task.isDecompress ? L("取消解压") : L("取消传输")
        default:
            return L("取消")
        }
    }

    private func cancelAccessibilityHint(_ task: TransferBatchTask) -> String {
        if task.isDecompress {
            return L("立即终止解压进程并清理临时目录")
        }
        return L("立即停止当前传输，清理未完成的目标文件并保留已完成项目")
    }

    private struct BannerInfo {
        let symbol: String
        let text: String
        let color: Color
        let background: Color
    }

    private func statusBanner(_ task: TransferBatchTask) -> BannerInfo? {
        if let hint = task.cancelHint {
            return BannerInfo(
                symbol: "hand.raised.fill",
                text: hint,
                color: FRTheme.warnText,
                background: FRTheme.warnBackground
            )
        }
        if task.phase == .running && task.waitingForPassword {
            return BannerInfo(
                symbol: "lock.fill",
                text: L("请在弹出的密码窗口中输入解压密码或取消"),
                color: FRTheme.mute,
                background: FRTheme.hover
            )
        }
        if let err = task.errorMessage, !err.isEmpty {
            return BannerInfo(
                symbol: "exclamationmark.triangle.fill",
                text: err,
                color: FRTheme.warnText,
                background: FRTheme.warnBackground
            )
        }
        if task.phase == .cancelled {
            if task.isDecompress {
                let text: String
                if task.decompressCancellationReason == .passwordPrompt {
                    text = L("已取消输入解压密码，未改动磁盘")
                } else if task.notStartedCount > 0 && task.cancelledCount == 0 {
                    text = L("排队中已取消，未开始解压")
                } else {
                    text = L("已取消解压，未完成的临时目录已清理")
                }
                return BannerInfo(
                    symbol: "info.circle.fill",
                    text: text,
                    color: FRTheme.mute,
                    background: FRTheme.hover
                )
            }
            let unfinished = task.cancelledCount + task.notStartedCount
            if task.completedCount > 0 {
                let text: String
                if task.undoableCount > 0 {
                    text = String(
                        format: L("已取消：已完成 %d 项（可撤销），未完成 %d 项且源文件保持完好"),
                        task.completedCount,
                        unfinished
                    )
                } else {
                    text = String(
                        format: L("已取消：已完成 %d 项，未完成 %d 项且源文件保持完好"),
                        task.completedCount,
                        unfinished
                    )
                }
                return BannerInfo(
                    symbol: "info.circle.fill",
                    text: text,
                    color: FRTheme.mute,
                    background: FRTheme.hover
                )
            } else if task.cancelledCount > 0 {
                return BannerInfo(
                    symbol: "info.circle.fill",
                    text: L("已中途取消，未完成的目标文件已清理，源文件保持完好"),
                    color: FRTheme.mute,
                    background: FRTheme.hover
                )
            }
        }
        if !task.phase.isActive && task.fingerprintFailedCount > 0 {
            let text: String
            if task.undoableCount == 0 {
                text = L("已完成项目未能读取安全指纹，本批无可撤销项；此前可撤销记录已保留")
            } else {
                text = String(
                    format: L("其中 %d 项未能读取安全指纹，本批最多可安全撤销 %d 项"),
                    task.fingerprintFailedCount,
                    task.undoableCount
                )
            }
            return BannerInfo(
                symbol: "info.circle.fill",
                text: text,
                color: FRTheme.mute,
                background: FRTheme.hover
            )
        }
        if case .replacedOrUnavailable = task.undoState, !task.phase.isActive, task.undoableCount > 0 {
            return BannerInfo(
                symbol: "clock.arrow.circlepath",
                text: L("单级撤销记录已被后续操作替换或已失效，本批无法再通过此处撤销"),
                color: FRTheme.mute,
                background: FRTheme.hover
            )
        }
        return nil
    }

    private func filterCount(_ filter: TransferDetailFilter, in task: TransferBatchTask) -> Int {
        switch filter {
        case .all: return task.itemResults.count
        case .completed: return task.completedCount
        case .failed: return task.failedCount
        case .skipped: return task.skippedCount
        case .cancelled: return task.cancelledCount
        case .notStarted: return task.notStartedCount
        }
    }

    private func openDestination(_ url: URL) {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            ClipboardToast.showCopied(message: L("目标文件夹已不存在"), isWarning: true)
            return
        }
        NSWorkspace.shared.open(url)
    }
}

// MARK: - 逐项明细行

private struct TransferItemDetailRow: View {
    let item: FileTransferItemResult
    let operation: TransferBatchTask.Operation
    let decompressCancellationReason: ArchiveExtractor.CancellationReason?
    var framePosition: FRStreamRowFramePosition = .none
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: symbolName)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(symbolColor)
                .frame(width: 18)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: primaryTitle)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(FRTheme.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let detail = secondaryDetail {
                    Text(verbatim: detail)
                        .font(.system(size: 11))
                        .foregroundColor(FRTheme.mute)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 8)

            FRChip(text: Text(verbatim: statusText), kind: statusChipKind)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frStreamRowFrame(
            position: framePosition,
            dashed: false,
            horizontalInset: 3,
            dividerLeading: 38,
            colorScheme: colorScheme,
            reduceMotion: reduceMotion
        )
    }

    private var primaryTitle: String {
        if case .completed(let destination, _, _) = item.outcome {
            return destination.lastPathComponent
        }
        return item.sourceName
    }

    private var secondaryDetail: String? {
        switch item.outcome {
        case .completed(let destination, let original, let fingerprint):
            var parts: [String] = []
            if destination.lastPathComponent != item.sourceName {
                parts.append(String(format: L("原名：%@"), item.sourceName))
            }
            if let original {
                parts.append(String(format: L("原位置：%@"), OperationHistoryPresentation.displayPath(original.deletingLastPathComponent())))
            }
            if fingerprint == nil {
                parts.append(L("未记录指纹（不参与撤销）"))
            }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")

        case .failed(let reason, _):
            return reason

        case .skippedAlreadyInDestination:
            return L("项目已在目标文件夹中，未改动")

        case .cancelled:
            if operation == .decompress {
                return decompressCancellationReason == .passwordPrompt
                    ? L("已取消输入解压密码，未改动磁盘")
                    : L("已中途取消解压，临时目录已清理")
            }
            return L("已中途取消，未完成目标已清理，源文件完好")

        case .notStarted:
            return L("取消前尚未开始，未改动磁盘")
        }
    }

    private var symbolName: String {
        switch item.outcome {
        case .completed: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .skippedAlreadyInDestination: return "arrow.uturn.right.circle"
        case .cancelled: return "xmark.circle"
        case .notStarted: return "minus.circle"
        }
    }

    private var symbolColor: Color {
        switch item.outcome {
        case .completed: return FRTheme.okText
        case .failed: return FRTheme.warnText
        case .skippedAlreadyInDestination, .cancelled, .notStarted: return FRTheme.mute
        }
    }

    private var statusText: String {
        switch item.outcome {
        case .completed:
            switch operation {
            case .move: return L("已移动")
            case .copy: return L("已复制")
            case .decompress: return L("已解压")
            }
        case .failed: return L("失败")
        case .skippedAlreadyInDestination: return L("已跳过")
        case .cancelled: return L("已取消")
        case .notStarted: return L("未开始")
        }
    }

    private var statusChipKind: FRChip.Kind {
        switch item.outcome {
        case .completed: return .ok
        case .failed: return .warn
        case .skippedAlreadyInDestination, .cancelled, .notStarted: return .neutral
        }
    }
}

// MARK: - 控制器

final class TransferProgressController: NSObject, NSWindowDelegate {
    static let shared = TransferProgressController()

    private var panel: TransferProgressPanel?
    private var manager: TransferBatchManager = .shared
    private static let defaultSize = CGSize(width: 560, height: 420)
    private static let minimumSize = CGSize(width: 500, height: 340)

    var isVisible: Bool {
        panel?.isVisible == true
    }

    /// 在应用启动时挂接 `TransferBatchManager`，使延迟弹出与防重复 Toast 协调生效。
    func install(manager: TransferBatchManager = .shared) {
        self.manager = manager
        manager.onAutoReveal = { [weak self] batchId in
            self?.show(selecting: batchId, focusPanel: false)
        }
    }

    /// 显示传输与解压进度面板。
    /// - focusPanel:
    ///   - `false`（自动延迟弹出）：若面板已可见且用户已有有效选择，严格保留原选择、筛选与键盘焦点；
    ///   - `true`（用户主动点击菜单栏或「查看详情」）：按显式目标定位并聚焦面板。
    func show(selecting batchId: UUID? = nil, focusPanel: Bool = true) {
        let manager = self.manager
        if focusPanel {
            manager.applySelectionForUserOpen(selecting: batchId)
        } else if let batchId {
            manager.applySelectionForAutoReveal(batchId)
        } else if !isVisible && manager.selectedTask == nil {
            manager.applySelectionForUserOpen(selecting: nil)
        }

        if panel == nil {
            let panel = TransferProgressPanel(
                contentRect: NSRect(origin: .zero, size: Self.defaultSize),
                minSize: Self.minimumSize,
                autosaveKey: "transferProgress"
            )
            panel.title = L("传输与解压")
            panel.delegate = self
            panel.onEscapePressed = { [weak self] in
                self?.handleEscape()
            }
            panel.contentView = NSHostingView(
                rootView: TransferProgressView(
                    manager: manager,
                    onHide: { [weak self] in self?.hide() }
                )
            )
            self.panel = panel
        }

        guard let panel else { return }
        let alreadyVisible = panel.isVisible
        manager.setPanelVisible(true)
        if focusPanel {
            TransientWindowManager.shared.present(panel)
        } else if !alreadyVisible {
            // 自动浮现时仅在未显示时前置展示，不抢夺用户当前键盘焦点
            panel.orderFrontRegardless()
        }
    }

    /// 仅隐藏/关闭窗口，绝不取消任何正在进行的后台任务。
    func hide() {
        manager.setPanelVisible(false)
        panel?.close()
    }

    private func handleEscape() {
        if manager.cancelSelectedTaskOnEscape() {
            return
        }
        hide()
    }

    func windowWillClose(_ notification: Notification) {
        if let closing = notification.object as? NSWindow, !closing.frameAutosaveName.isEmpty {
            closing.saveFrame(usingName: closing.frameAutosaveName)
            closing.setFrameAutosaveName("")
        }
        manager.setPanelVisible(false)
        panel = nil
    }
}
