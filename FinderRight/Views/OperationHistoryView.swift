import SwiftUI
import AppKit
import FinderRightKit

struct OperationHistoryView: View {
    @Environment(\.frSimple) private var simple
    let store: RecentOperations
    @AppStorage(RecentOperations.capacityKey) private var savedLimit = 100
    @FRState private var records: [OperationRecord]
    @FRState private var persistenceError: String?
    @FRState private var filter: OperationHistoryFilter
    @FRState private var expanded: Set<UUID>
    @FRState private var confirmingClear = false
    @FRState private var clearConfirmWorkItem: DispatchWorkItem?
    @FocusState private var searchFocused: Bool

    init(store: RecentOperations = .shared, filter: OperationHistoryFilter = OperationHistoryFilter(),
         expanded: Set<UUID> = []) {
        self.store = store
        _records = FRState(initialValue: store.records)
        _persistenceError = FRState(initialValue: store.persistenceError)
        _filter = FRState(initialValue: filter)
        _expanded = FRState(initialValue: expanded)
    }

    var body: some View {
        FRPage(title: "操作历史") {
            if simple {
                FRSection("记录设置") {
                    preferences
                    FRFootnote(retentionHelp)
                }
            } else {
                preferences
            }

            if persistenceError != nil {
                persistenceWarning
            }

            if records.isEmpty {
                emptyState
            } else {
                let counts = filter.statusCounts(in: records)
                let visible = filter.apply(to: records)
                toolbar(counts: counts, visibleCount: visible.count)
                if visible.isEmpty {
                    noMatches
                } else {
                    LazyVStack(alignment: .leading, spacing: simple ? 12 : 18) {
                        ForEach(OperationHistoryPresentation.dayGroups(visible)) { group in
                            daySection(group)
                        }
                    }
                }
            }
            // 历史记录用于回看操作，不代表每条都能撤销。当前仍通过访达右键或 ⌘Z 撤销上一次操作。
        }
        .onDisappear {
            cancelClearConfirmation()
        }
        .onReceive(NotificationCenter.default.publisher(for: RecentOperations.didChangeNotification)) { notification in
            guard notification.object as? RecentOperations === store else { return }
            records = store.records
            persistenceError = store.persistenceError
            if records.isEmpty {
                cancelClearConfirmation()
            }
            // 已被清理掉的记录不再占着展开状态
            expanded.formIntersection(records.map(\.id))
        }
    }

    // MARK: - 记录偏好

    private var preferences: some View {
        FRCard {
            // 记录新建、剪切、粘贴、移动、复制、压缩解压和撤销的结果
            FRRow(title: Text("保留历史记录")) {
                HStack(spacing: 10) {
                    FRPicker(label: "保留历史记录", title: savedLimitTitle, selection: Binding(
                        get: { savedLimit },
                        set: { setLimit($0) }
                    )) {
                        Text("不保留").tag(0)
                        Text("最近 50 条").tag(50)
                        Text("最近 100 条").tag(100)
                        Text("最近 500 条").tag(500)
                    }
                    if confirmingClear {
                        Button("取消") { cancelClearConfirmation() }
                            .buttonStyle(.frSecondary)
                        Button("确认清空") { performClearHistory() }
                            .buttonStyle(.frDestructiveCapsule)
                    } else {
                        Button("清空历史") { beginClearConfirmation() }
                            .buttonStyle(.frDestructiveCapsule)
                            .disabled(records.isEmpty)
                    }
                }
            }
        }
        .help(retentionHelp)
    }

    private var retentionHelp: Text {
        Text("仅保存在这台 Mac，重启后仍保留。超出条数时移除最早的记录，不会删除你的文件。")
    }

    private var persistenceWarning: some View {
        Label("历史记录暂时无法保存到本机，当前记录仍可查看。请检查磁盘空间与文件夹权限。", systemImage: "exclamationmark.triangle.fill")
            .font(.system(size: 12))
            .foregroundColor(FRTheme.warnText)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(FRTheme.warnBackground))
    }

    // MARK: - 搜索与筛选

    @ViewBuilder private func toolbar(counts: [OperationHistoryFilter.Status: Int], visibleCount: Int) -> some View {
        if simple {
            VStack(alignment: .leading, spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        searchField.frame(minWidth: 165)
                        kindFilter
                        statusPicker(counts)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        searchField
                        HStack {
                            kindFilter
                            statusPicker(counts)
                        }
                    }
                }
                resultSummary(visibleCount)
            }
        } else {
            classicToolbar(counts: counts, visibleCount: visibleCount)
        }
    }

    private func statusPicker(_ counts: [OperationHistoryFilter.Status: Int]) -> some View {
        FRPicker(label: "操作状态", titleKey: filter.status.titleKey, selection: $filter.status) {
            ForEach(OperationHistoryFilter.Status.allCases, id: \.self) { status in
                let title = Text(LocalizedStringKey(status.titleKey))
                (simple ? title + Text(verbatim: "  \(counts[status, default: 0])") : title).tag(status)
            }
        }
        .controlSize(.small)
    }

    private func classicToolbar(counts: [OperationHistoryFilter.Status: Int], visibleCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                searchField
                kindFilter
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    statusChips(counts)
                    Spacer(minLength: 8)
                    resultSummary(visibleCount)
                }
                VStack(alignment: .leading, spacing: 8) {
                    statusChips(counts)
                    resultSummary(visibleCount)
                }
                VStack(alignment: .leading, spacing: 8) {
                    statusPicker(counts)
                    resultSummary(visibleCount)
                }
            }
        }
    }

    private var searchField: some View {
        FRTextFieldContainer(symbol: "magnifyingglass", isFocused: searchFocused, height: 28) {
            TextField("搜索操作、文件名或位置", text: $filter.searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .foregroundColor(FRTheme.text)
                .focused($searchFocused)
                .accessibilityLabel(Text("搜索操作历史"))
            if !filter.searchText.isEmpty {
                Button { filter.searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundColor(FRTheme.mute)
                .help(Text("清除搜索"))
                .accessibilityLabel(Text("清除搜索"))
            }
        }
        .help(Text("可匹配操作名称、文件名、路径和失败说明；多个关键词用空格分隔。"))
    }

    /// 只列出历史里出现过的操作类型，外加当前选中的那个
    private var kindFilter: some View {
        let present = Set(records.map(\.kind))
        let kinds = OperationHistoryFilter.kinds.filter { present.contains($0) || $0 == filter.kind }
        let title = filter.kind.map { Text(verbatim: OperationHistoryPresentation.actionTitle($0)) } ?? Text("全部操作")
        return FRPicker(label: "操作类型", title: title, selection: $filter.kind) {
            Text("全部操作").tag(Optional<OperationRecord.Kind>.none)
            ForEach(kinds, id: \.self) { kind in
                Text(verbatim: OperationHistoryPresentation.actionTitle(kind)).tag(Optional(kind))
            }
        }
    }

    private var savedLimitTitle: Text {
        switch savedLimit {
        case 0: return Text("不保留")
        case 50: return Text("最近 50 条")
        case 100: return Text("最近 100 条")
        case 500: return Text("最近 500 条")
        default: return Text("最近 \(savedLimit) 条")
        }
    }

    /// 状态标签：数量为 0 的状态不显示（「全部」与当前选中项除外）
    private func statusChips(_ counts: [OperationHistoryFilter.Status: Int]) -> some View {
        HStack(spacing: 6) {
            ForEach(OperationHistoryFilter.Status.allCases, id: \.self) { status in
                let count = counts[status, default: 0]
                if status == .all || count > 0 || status == filter.status {
                    StatusFilterChip(status: status, count: count, isSelected: filter.status == status) {
                        filter.status = status
                    }
                }
            }
        }
        .fixedSize()
    }

    private func resultSummary(_ visibleCount: Int) -> some View {
        HStack(spacing: 10) {
            Group {
                if filter.isActive {
                    Text("\(visibleCount) / \(records.count) 条")
                } else {
                    Text("\(records.count) 条")
                }
            }
            .font(.system(size: 12))
            .monospacedDigit()
            .foregroundColor(FRTheme.mute)
            if filter.isActive {
                Button("重置筛选") { filter = OperationHistoryFilter() }
                    .buttonStyle(.frLink)
            }
        }
        .fixedSize()
    }

    // MARK: - 列表

    private func daySection(_ group: OperationHistoryPresentation.DayGroup) -> some View {
        FRSection {
            HStack(spacing: 6) {
                Text(verbatim: OperationHistoryPresentation.dayTitle(group.day))
                Text("\(group.records.count) 条")
                    .fontWeight(.regular)
                    .monospacedDigit()
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundColor(FRTheme.mute)
            .padding(.leading, 4)
        } content: {
            FRCard {
                ForEach(Array(group.records.enumerated()), id: \.element.id) { index, record in
                    if index > 0 { FRDivider().padding(.leading, simple ? 48 : 52) }
                    OperationHistoryRow(record: record, isExpanded: Binding(
                        get: { expanded.contains(record.id) },
                        set: { isOn in
                            if isOn { expanded.insert(record.id) } else { expanded.remove(record.id) }
                        }
                    ))
                }
            }
        }
    }

    private var noMatches: some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 26, weight: .light))
                .accessibilityHidden(true)
            Text("没有找到匹配的记录")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(FRTheme.text)
            Text("试试其他关键词，或重置操作类型和状态筛选。")
                .font(.system(size: 12.5))
                .multilineTextAlignment(.center)
            Button("重置筛选") { filter = OperationHistoryFilter() }
                .buttonStyle(.frSecondary)
                .padding(.top, 4)
        }
        .foregroundColor(FRTheme.mute)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: savedLimit == 0 ? "clock.badge.xmark" : "clock.arrow.circlepath")
                .font(.system(size: 30, weight: .light))
                .foregroundColor(FRTheme.mute)
                .accessibilityHidden(true)
            Text(LocalizedStringKey(savedLimit == 0 ? "操作历史已关闭" : "还没有操作记录"))
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(FRTheme.text)
            Text(LocalizedStringKey(savedLimit == 0
                 ? "选择保留条数后即可记录操作；关闭时失败仍会提示。"
                 : "执行文件操作后会显示在这里。"))
                .font(.system(size: 12.5))
                .foregroundColor(FRTheme.mute)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 330)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
    }

    // MARK: - 操作

    private func setLimit(_ limit: Int) {
        let previousCount = store.records.count
        applyLimit(limit)
        if limit < previousCount {
            let message = limit == 0
                ? NSLocalizedString("已停止保留操作历史，不影响文件与撤销", comment: "history")
                : String(format: NSLocalizedString("已改为保留最近 %d 条，不影响文件与撤销", comment: "history"), limit)
            ClipboardToast.show(message: message, style: .success)
        }
    }

    private func applyLimit(_ limit: Int) {
        savedLimit = limit
        store.setCapacity(limit)
        records = store.records
        persistenceError = store.persistenceError
        if records.isEmpty {
            cancelClearConfirmation()
        }
    }

    private func beginClearConfirmation() {
        guard !records.isEmpty else { return }
        clearConfirmWorkItem?.cancel()
        confirmingClear = true
        let work = DispatchWorkItem {
            confirmingClear = false
            clearConfirmWorkItem = nil
        }
        clearConfirmWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
    }

    private func cancelClearConfirmation() {
        clearConfirmWorkItem?.cancel()
        clearConfirmWorkItem = nil
        confirmingClear = false
    }

    private func performClearHistory() {
        cancelClearConfirmation()
        store.clear()
    }
}

/// 状态筛选标签：文字 + 数量，选中时用强调色底
