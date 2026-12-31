import SwiftUI
import AppKit
import FinderRightKit

private func L(_ key: String) -> String { NSLocalizedString(key, comment: "batch rename") }

final class BatchRenameModel: ObservableObject {
    enum Mode: Int, CaseIterable {
        case replace, affix, sequence, date, letterCase
        var title: String {
            switch self {
            case .replace: return "查找替换"
            case .affix: return "前后缀"
            case .sequence: return "序号"
            case .date: return "日期"
            case .letterCase: return "大小写"
            }
        }
    }

    /// 超过该数量时自动切换为后台防抖计算，避免大批量重命名输入规则时阻塞主线程
    private static let asyncPreviewThreshold = 80
    private static let textDebounceInterval: TimeInterval = 0.06
    /// 后台预览阶段有界预计算差异的条数上限；超出部分由 LazyVStack 按可见行惰性计算并缓存
    private static let eagerDiffLimit = 120

    @Published var items: [URL] = [] {
        didSet {
            guard items != oldValue else { return }
            invalidatePreparedCache()
            schedulePreviewUpdate(immediate: true)
        }
    }
    @Published var mode = Mode.replace { didSet { if mode != oldValue { schedulePreviewUpdate(immediate: true) } } }
    @Published var find = "" { didSet { if find != oldValue { schedulePreviewUpdate(immediate: false) } } }
    @Published var replacement = "" { didSet { if replacement != oldValue { schedulePreviewUpdate(immediate: false) } } }
    @Published var isRegex = false { didSet { if isRegex != oldValue { schedulePreviewUpdate(immediate: true) } } }
    @Published var prefix = "" { didSet { if prefix != oldValue { schedulePreviewUpdate(immediate: false) } } }
    @Published var suffix = "" { didSet { if suffix != oldValue { schedulePreviewUpdate(immediate: false) } } }
    @Published var sequenceText = "" { didSet { if sequenceText != oldValue { schedulePreviewUpdate(immediate: false) } } }
    @Published var start = "1" { didSet { if start != oldValue { schedulePreviewUpdate(immediate: false) } } }
    @Published var digits = "2" { didSet { if digits != oldValue { schedulePreviewUpdate(immediate: false) } } }
    @Published var dateFormat = "yyyy-MM-dd" { didSet { if dateFormat != oldValue { schedulePreviewUpdate(immediate: false) } } }
    @Published var dateAtStart = true { didSet { if dateAtStart != oldValue { schedulePreviewUpdate(immediate: true) } } }
    @Published var letterCase = BatchRenameCase.lower { didSet { if letterCase != oldValue { schedulePreviewUpdate(immediate: true) } } }
    @Published var isApplying = false

    @Published private(set) var entries: [BatchRenameEntry] = []
    @Published private(set) var changedCount: Int = 0
    @Published private(set) var problemCount: Int = 0
    @Published private(set) var isRuleInvalid: Bool = false
    @Published private(set) var isPreviewUpdating: Bool = false
    @Published var expandedSourcePath: String? = nil

    private struct DiffCacheKey: Hashable {
        let oldName: String
        let newName: String
    }

    private let previewQueue = DispatchQueue(label: "com.finderright.app.batchRename.preview", qos: .userInitiated)
    private let stateLock = NSLock()
    private var previewGeneration: UInt64 = 0
    private var pendingPreviewWork: DispatchWorkItem?
    private var preparedItemsKey: [URL] = []
    private var preparedContext: BatchRename.PreparedContext?
    /// 仅在主线程读写，按当前预览批次缓存已算过的差异，避免 SwiftUI 重绘重复计算整批
    private var diffCache: [DiffCacheKey: BatchRenameNameDiff] = [:]

    deinit {
        cancelPendingPreview()
    }

    var rule: BatchRenameRule {
        switch mode {
        case .replace: return .replace(find: find, with: replacement, regex: isRegex)
        case .affix: return .affix(prefix: prefix, suffix: suffix)
        case .sequence: return .sequence(text: sequenceText, start: Int(start) ?? 1, digits: min(max(Int(digits) ?? 1, 1), 8))
        case .date: return .date(format: dateFormat, atStart: dateAtStart)
        case .letterCase: return .letterCase(letterCase)
        }
    }

    /// 返回有变化条目的字符级差异（仅计算并缓存确有变化的行，未变化行返回 nil）。
    func diff(for entry: BatchRenameEntry) -> BatchRenameNameDiff? {
        guard entry.isChanged else { return nil }
        let oldName = entry.source.lastPathComponent
        let key = DiffCacheKey(oldName: oldName, newName: entry.newName)
        if let cached = diffCache[key] {
            return cached
        }
        let computed = BatchRename.diff(oldName: oldName, newName: entry.newName)
        diffCache[key] = computed
        return computed
    }

    func toggleExpanded(for entry: BatchRenameEntry) {
        let path = entry.source.path
        expandedSourcePath = (expandedSourcePath == path) ? nil : path
    }

    func cancelPendingPreview() {
        _ = bumpPreviewGeneration()
    }

    enum RealtimeApplyDecision: Equatable {
        /// 实时计划与当前展示预览一致且无冲突，可直接执行
        case apply([BatchRenameEntry])
        /// 磁盘状态变化导致实际计划与预览不同，或存在新冲突/无可改名项；预览已刷新并停止本次执行
        case previewChangedOrBlocked([BatchRenameEntry])
    }

    /// 执行重命名前在后台做一次实时完整磁盘校验：
    /// - 始终刷新最新预览；
    /// - 若出现新冲突、无可改名项，或实际计划与用户当前看到的预览存在实质差异（如日期规则下文件修改时间已变），
    ///   则停止本次执行并等待用户在刷新后的预览上再次确认，不弹额外确认框。
    func buildRealtimePlanForApply(completion: @escaping (RealtimeApplyDecision) -> Void) {
        let currentItems = items
        let currentRule = rule
        let displayedEntries = entries
        let gen = bumpPreviewGeneration()
        isRuleInvalid = currentRule.isInvalid
        previewQueue.async { [weak self] in
            let freshPrepared = BatchRename.prepare(items: currentItems)
            let freshEntries = BatchRename.plan(prepared: freshPrepared, rule: currentRule) ?? []
            let precomputedDiffs = Self.precomputeDiffs(for: freshEntries, limit: Self.eagerDiffLimit)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard self.isCurrentGeneration(gen) else {
                    completion(.previewChangedOrBlocked(self.entries))
                    return
                }
                self.stateLock.lock()
                if self.items == currentItems {
                    self.preparedItemsKey = currentItems
                    self.preparedContext = freshPrepared
                }
                self.stateLock.unlock()
                self.applyPreviewEntries(freshEntries, isRuleInvalid: currentRule.isInvalid, precomputedDiffs: precomputedDiffs)
                if self.problemCount == 0 && self.changedCount > 0 && freshEntries == displayedEntries {
                    completion(.apply(freshEntries))
                } else {
                    completion(.previewChangedOrBlocked(freshEntries))
                }
            }
        }
    }

    private func invalidatePreparedCache() {
        stateLock.lock()
        preparedItemsKey = []
        preparedContext = nil
        stateLock.unlock()
    }

    private func bumpPreviewGeneration() -> UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        previewGeneration &+= 1
        pendingPreviewWork?.cancel()
        pendingPreviewWork = nil
        return previewGeneration
    }

    private func isCurrentGeneration(_ generation: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return previewGeneration == generation
    }

    private func schedulePreviewUpdate(immediate: Bool) {
        let currentItems = items
        let currentRule = rule
        let invalid = currentRule.isInvalid
        if isRuleInvalid != invalid {
            isRuleInvalid = invalid
        }

        let gen = bumpPreviewGeneration()
        guard !currentItems.isEmpty else {
            applyPreviewEntries([], isRuleInvalid: invalid, precomputedDiffs: [:])
            return
        }

        // 小批量同步计算且仅在 items/rule 实际变化时执行，避免无关 SwiftUI 重绘重复计算，同时保持即时响应
        if currentItems.count <= Self.asyncPreviewThreshold {
            let context = cachedOrPrepareContext(for: currentItems)
            let planned = BatchRename.plan(prepared: context, rule: currentRule) ?? []
            let precomputed = Self.precomputeDiffs(for: planned, limit: Self.eagerDiffLimit)
            applyPreviewEntries(planned, isRuleInvalid: invalid, precomputedDiffs: precomputed)
            return
        }

        isPreviewUpdating = true
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isCurrentGeneration(gen) else { return }
            let context = self.cachedOrPrepareContext(for: currentItems)
            guard self.isCurrentGeneration(gen) else { return }
            guard let planned = BatchRename.plan(
                prepared: context,
                rule: currentRule,
                isCancelled: { [weak self] in
                    !(self?.isCurrentGeneration(gen) ?? false)
                }
            ) else {
                return
            }
            let precomputed = Self.precomputeDiffs(for: planned, limit: Self.eagerDiffLimit) { [weak self] in
                !(self?.isCurrentGeneration(gen) ?? false)
            }
            guard self.isCurrentGeneration(gen) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrentGeneration(gen) else { return }
                self.applyPreviewEntries(planned, isRuleInvalid: invalid, precomputedDiffs: precomputed)
            }
        }

        stateLock.lock()
        pendingPreviewWork = work
        stateLock.unlock()

        if immediate {
            previewQueue.async(execute: work)
        } else {
            previewQueue.asyncAfter(deadline: .now() + Self.textDebounceInterval, execute: work)
        }
    }

    private static func precomputeDiffs(
        for entries: [BatchRenameEntry],
        limit: Int,
        isCancelled: () -> Bool = { false }
    ) -> [DiffCacheKey: BatchRenameNameDiff] {
        var result: [DiffCacheKey: BatchRenameNameDiff] = [:]
        result.reserveCapacity(min(entries.count, limit))
        var computed = 0
        for entry in entries where entry.isChanged {
            if isCancelled() || computed >= limit { break }
            let oldName = entry.source.lastPathComponent
            let key = DiffCacheKey(oldName: oldName, newName: entry.newName)
            if result[key] == nil {
                result[key] = BatchRename.diff(oldName: oldName, newName: entry.newName)
                computed += 1
            }
        }
        return result
    }

    private func cachedOrPrepareContext(for targetItems: [URL]) -> BatchRename.PreparedContext {
        stateLock.lock()
        if preparedItemsKey == targetItems, let cached = preparedContext {
            stateLock.unlock()
            return cached
        }
        stateLock.unlock()

        let prepared = BatchRename.prepare(items: targetItems)
        stateLock.lock()
        preparedItemsKey = targetItems
        preparedContext = prepared
        stateLock.unlock()
        return prepared
    }

    private func applyPreviewEntries(
        _ newEntries: [BatchRenameEntry],
        isRuleInvalid: Bool,
        precomputedDiffs: [DiffCacheKey: BatchRenameNameDiff]
    ) {
        var changed = 0
        var problems = 0
        for entry in newEntries where entry.isChanged {
            changed += 1
            if entry.problem != nil {
                problems += 1
            }
        }
        self.diffCache = precomputedDiffs
        self.entries = newEntries
        self.changedCount = changed
        self.problemCount = problems
        if let expanded = expandedSourcePath,
           !newEntries.contains(where: { $0.source.path == expanded }) {
            expandedSourcePath = nil
        }
        if self.isRuleInvalid != isRuleInvalid {
            self.isRuleInvalid = isRuleInvalid
        }
        if self.isPreviewUpdating {
            self.isPreviewUpdating = false
        }
    }
}

struct BatchRenameView: View {
    @ObservedObject var model: BatchRenameModel
    let onApply: () -> Void
    let onCancel: () -> Void
    @AppStorage(FRThemeID.storageKey) private var themeRaw = FRThemeID.midnight.rawValue
    @FocusState private var focusedField: String?

    var body: some View {
        let entries = model.entries
        let changedCount = model.changedCount
        let problems = model.problemCount
        VStack(alignment: .leading, spacing: 0) {
            header

            FRSegmentedPicker(label: "改名规则", selection: $model.mode,
                              options: BatchRenameModel.Mode.allCases.map { ($0, $0.title) })
                .padding(.top, 14)
                .accessibilityIdentifier("batchRename.mode")

            ruleFields.padding(.top, 10)

            if model.isRuleInvalid {
                Label(L("正则表达式不合法"), systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12)).foregroundColor(FRTheme.warnText).padding(.top, 8)
                    .accessibilityIdentifier("batchRename.invalidRule")
            }

            HStack {
                FRCaption("预览")
                if model.isPreviewUpdating {
                    FRWorkingText(Text("正在更新预览…"))
                        .font(.system(size: 11.5, weight: .medium))
                }
                Spacer()
                FRChip(text: Text(verbatim: String(format: L("%d 项将改名"), changedCount)),
                       kind: changedCount == 0 ? .neutral : .accent)
                    .accessibilityIdentifier("batchRename.previewCount")
            }
            .padding(.top, 16).padding(.bottom, 6)

            let entryPaths = entries.map(\.source.path)
            let changedValidPaths = Set(entries.filter { $0.isChanged && $0.problem == nil }.map(\.source.path))

            FRCard {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(entries.indices, id: \.self) { index in
                            let entry = entries[index]
                            let framePosition = FRStreamRowFramePosition.resolve(
                                at: index,
                                ids: entryPaths,
                                highlighted: changedValidPaths
                            )
                            BatchRenamePreviewRow(
                                entry: entry,
                                diff: model.diff(for: entry),
                                isExpanded: model.expandedSourcePath == entry.source.path,
                                problemText: entry.problem.map(Self.text(for:)),
                                framePosition: framePosition,
                                isApplying: model.isApplying,
                                onToggleExpand: { model.toggleExpanded(for: entry) }
                            )
                            if index + 1 < entries.count && framePosition != .top && framePosition != .middle {
                                FRDivider()
                            }
                        }
                    }
                }
                .accessibilityIdentifier("batchRename.list")
            }
            .frame(minHeight: 150)

            HStack(spacing: 8) {
                if problems > 0 {
                    Label(String(format: L("%d 项有问题，请调整规则"), problems), systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 12)).foregroundColor(FRTheme.warnText)
                        .accessibilityIdentifier("batchRename.problemBanner")
                } else if model.isApplying {
                    FRWorkingText(Text("正在重命名…"))
                        .font(.system(size: 12, weight: .medium))
                }
                Spacer(minLength: 0)
                Button(L("取消"), action: onCancel)
                    .buttonStyle(.frSecondary).keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("batchRename.cancel")
                Button(L("重命名"), action: onApply)
                    .buttonStyle(.frPrimary).keyboardShortcut(.defaultAction)
                    .disabled(problems > 0 || changedCount == 0 || model.isApplying || model.isPreviewUpdating)
                    .accessibilityIdentifier("batchRename.apply")
            }
            .padding(.top, 14)
        }
        .padding(18)
        .frame(minWidth: 520, minHeight: 440)
        .foregroundColor(FRTheme.text)
        .frWindowBackground()
        .id(themeRaw)
    }

    private var header: some View {
        HStack(spacing: 10) {
            FRIconChip(systemName: "pencil.line", size: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(L("批量重命名")).font(.system(size: 14, weight: .semibold))
                Text(verbatim: String(format: L("已选 %d 项"), model.items.count))
                    .font(.system(size: 12)).foregroundColor(FRTheme.mute)
            }
            Spacer()
        }
    }

    @ViewBuilder private var ruleFields: some View {
        switch model.mode {
        case .replace:
            HStack(spacing: 8) {
                field("magnifyingglass", L("查找"), $model.find)
                field("arrow.right", L("替换为"), $model.replacement)
                BatchRenameTogglePill(isOn: $model.isRegex)
            }
        case .affix:
            HStack(spacing: 8) {
                field("text.insert", L("前缀"), $model.prefix)
                field("text.append", L("后缀（扩展名之前）"), $model.suffix)
            }
        case .sequence:
            HStack(spacing: 8) {
                field("textformat", L("名称文本，可留空"), $model.sequenceText)
                field("number", L("起始"), $model.start).frame(width: 90)
                field("squareshape.split.3x3", L("位数"), $model.digits).frame(width: 90)
            }
        case .date:
            HStack(spacing: 8) {
                field("calendar", L("日期格式"), $model.dateFormat)
                FRSegmentedPicker(label: "日期位置", selection: $model.dateAtStart,
                                  options: [(true, "加在开头"), (false, "加在结尾")])
                    .frame(width: 170)
            }
        case .letterCase:
            FRSegmentedPicker(label: "大小写", selection: $model.letterCase,
                              options: [(.lower, "小写"), (.upper, "大写"), (.capitalized, "首字母大写")])
        }
    }

    private func field(_ symbol: String, _ placeholder: String, _ text: Binding<String>) -> some View {
        FRTextFieldContainer(symbol: symbol, isFocused: focusedField == placeholder, height: 32) {
            TextField("", text: text, prompt: Text(placeholder))
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($focusedField, equals: placeholder)
        }
    }

    private static func text(for problem: BatchRenameEntry.Problem) -> String {
        switch problem {
        case .invalidName: return L("名称不合法")
        case .duplicate: return L("名称重复")
        case .exists: return L("已存在同名项目")
        }
    }
}

// MARK: - 预览行与字符级 Diff 渲染

private struct BatchRenamePreviewRow: View {
    let entry: BatchRenameEntry
    let diff: BatchRenameNameDiff?
    let isExpanded: Bool
    let problemText: String?
    var framePosition: FRStreamRowFramePosition = .none
    var isApplying: Bool = false
    let onToggleExpand: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var oldName: String { entry.source.lastPathComponent }
    private var rowStableHash: String { QuickSearchActionCatalog.stableHash(entry.source.path) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: onToggleExpand) {
                HStack(spacing: 10) {
                    if entry.isChanged, let diff {
                        Text(Self.attributedOldName(diff.oldSegments))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        Image(systemName: "arrow.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(FRTheme.mute)
                            .accessibilityHidden(true)

                        Text(Self.attributedNewName(diff.newSegments, hasProblem: entry.problem != nil))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if let problemText {
                            FRChip(text: Text(verbatim: problemText), kind: .warn)
                                .fixedSize()
                        }
                    } else {
                        Text(verbatim: oldName)
                            .foregroundColor(FRTheme.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(tooltipText)
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("batchRename.row.\(rowStableHash)")
            .accessibilityLabel(Text(verbatim: accessibilityLabelText))
            .accessibilityValue(Text(verbatim: accessibilityValueText))
            .accessibilityHint(Text(entry.isChanged ? "按空格或点击展开完整前后名称" : "未变化，按空格或点击查看完整名称"))

            if isExpanded {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(L("原名"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(FRTheme.mute)
                            .frame(width: 32, alignment: .leading)
                        if let diff {
                            Text(Self.attributedOldName(diff.oldSegments))
                                .font(.system(size: 12))
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        } else {
                            Text(verbatim: oldName)
                                .font(.system(size: 12))
                                .foregroundColor(FRTheme.text)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }

                    if entry.isChanged, let diff {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(L("新名"))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(FRTheme.mute)
                                .frame(width: 32, alignment: .leading)
                            Text(Self.attributedNewName(diff.newSegments, hasProblem: entry.problem != nil))
                                .font(.system(size: 12))
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(FRTheme.field))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(FRTheme.fieldBorder, lineWidth: 1)
                )
                .accessibilityIdentifier("batchRename.detail.\(rowStableHash)")
            }
        }
        .font(.system(size: 12.5))
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frStreamRowFrame(
            position: framePosition,
            dashed: isApplying,
            horizontalInset: 3,
            dividerLeading: 12,
            colorScheme: colorScheme,
            reduceMotion: reduceMotion
        )
    }

    private var tooltipText: String {
        if entry.isChanged {
            if let problemText {
                return "\(oldName) → \(entry.newName) (\(problemText))"
            }
            return "\(oldName) → \(entry.newName)"
        }
        return oldName
    }

    private var accessibilityLabelText: String {
        if entry.isChanged {
            return String(format: L("原名 %@，改为 %@"), oldName, entry.newName)
        }
        return String(format: L("原名 %@，未变化"), oldName)
    }

    private var accessibilityValueText: String {
        if let problemText {
            return String(format: L("冲突：%@"), problemText)
        }
        return entry.isChanged ? L("将改名") : L("未变化")
    }

    private static func attributedOldName(_ segments: [BatchRenameDiffSegment]) -> AttributedString {
        var result = AttributedString()
        for segment in segments {
            var part = AttributedString(segment.text)
            switch segment.kind {
            case .unchanged, .added:
                part.foregroundColor = FRTheme.mute
            case .removed:
                part.foregroundColor = FRTheme.danger
                part.backgroundColor = FRTheme.danger.opacity(0.14)
                part.strikethroughStyle = .single
                part.font = .system(size: 12.5, weight: .medium)
            }
            result.append(part)
        }
        return result
    }

    private static func attributedNewName(_ segments: [BatchRenameDiffSegment], hasProblem: Bool) -> AttributedString {
        var result = AttributedString()
        for segment in segments {
            var part = AttributedString(segment.text)
            switch segment.kind {
            case .unchanged, .removed:
                part.foregroundColor = hasProblem ? FRTheme.warnText.opacity(0.8) : FRTheme.text
            case .added:
                part.foregroundColor = hasProblem ? FRTheme.warnText : FRTheme.okText
                part.backgroundColor = hasProblem ? FRTheme.warnBackground : FRTheme.okBackground
                part.underlineStyle = .single
                part.font = .system(size: 12.5, weight: .semibold)
            }
            result.append(part)
        }
        return result
    }
}

final class BatchRenameController: NSObject, NSWindowDelegate {
    static let shared = BatchRenameController()
    private var window: NSWindow?
    private var activeModel: BatchRenameModel?

    func show(files: [URL], service: FinderRightService) {
        window?.close()
        let model = BatchRenameModel()
        model.items = files
        activeModel = model
        let window = FRTransientPanel(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 480),
            minSize: CGSize(width: 520, height: 440), autosaveKey: "batchRename")
        window.title = L("批量重命名")
        window.setAccessibilityIdentifier("batchRename.panel")
        window.delegate = self
        window.contentView = NSHostingView(rootView: BatchRenameView(
            model: model,
            onApply: { [weak self, weak model] in
                guard let model, !model.isApplying else { return }
                model.isApplying = true
                model.buildRealtimePlanForApply { [weak self, weak model] decision in
                    guard let model else { return }
                    guard case .apply(let freshEntries) = decision else {
                        model.isApplying = false
                        return
                    }
                    service.applyBatchRename(freshEntries) { result in
                        guard result != nil else {
                            model.isApplying = false
                            return
                        }
                        self?.window?.close()
                    }
                }
            },
            onCancel: { [weak self] in self?.window?.close() }))
        self.window = window
        TransientWindowManager.shared.present(window, openedFromExternalApplication: true)
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window else { return }
        activeModel?.cancelPendingPreview()
        activeModel = nil
        window = nil
    }
}

private struct BatchRenameTogglePill: View {
    @Binding var isOn: Bool
    @FRState private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            HStack(spacing: 4) {
                Text(verbatim: ".*")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                Text(L("正则"))
                    .font(.system(size: 12, weight: isOn ? .semibold : .medium))
            }
            .foregroundColor(isOn ? FRTheme.accentText : (isHovering ? FRTheme.text : FRTheme.mute))
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isOn ? FRTheme.selection : (isHovering ? FRTheme.dropdownHoverFill : FRTheme.field))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isOn ? FRTheme.accent.opacity(0.5) : (isHovering ? FRTheme.accentText.opacity(0.35) : FRTheme.fieldBorder),
                        lineWidth: 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isOn)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovering)
        .accessibilityIdentifier("batchRename.regex")
        .accessibilityLabel(Text(L("正则")))
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
