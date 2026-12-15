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

    private let previewQueue = DispatchQueue(label: "com.finderright.app.batchRename.preview", qos: .userInitiated)
    private let stateLock = NSLock()
    private var previewGeneration: UInt64 = 0
    private var pendingPreviewWork: DispatchWorkItem?
    private var preparedItemsKey: [URL] = []
    private var preparedContext: BatchRename.PreparedContext?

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
                self.applyPreviewEntries(freshEntries, isRuleInvalid: currentRule.isInvalid)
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
            applyPreviewEntries([], isRuleInvalid: invalid)
            return
        }

        // 小批量同步计算且仅在 items/rule 实际变化时执行，避免无关 SwiftUI 重绘重复计算，同时保持即时响应
        if currentItems.count <= Self.asyncPreviewThreshold {
            let context = cachedOrPrepareContext(for: currentItems)
            let planned = BatchRename.plan(prepared: context, rule: currentRule) ?? []
            applyPreviewEntries(planned, isRuleInvalid: invalid)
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
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrentGeneration(gen) else { return }
                self.applyPreviewEntries(planned, isRuleInvalid: invalid)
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

    private func applyPreviewEntries(_ newEntries: [BatchRenameEntry], isRuleInvalid: Bool) {
        var changed = 0
        var problems = 0
        for entry in newEntries where entry.isChanged {
            changed += 1
            if entry.problem != nil {
                problems += 1
            }
        }
        self.entries = newEntries
        self.changedCount = changed
        self.problemCount = problems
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

            ruleFields.padding(.top, 10)

            if model.isRuleInvalid {
                Label(L("正则表达式不合法"), systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12)).foregroundColor(FRTheme.warnText).padding(.top, 8)
            }

            HStack {
                FRCaption("预览")
                if model.isPreviewUpdating {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.7)
                }
                Spacer()
                FRChip(text: Text(verbatim: String(format: L("%d 项将改名"), changedCount)),
                       kind: changedCount == 0 ? .neutral : .accent)
            }
            .padding(.top, 16).padding(.bottom, 6)

            FRCard {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(entries.indices, id: \.self) { index in
                            if index > 0 { FRDivider() }
                            row(entries[index])
                        }
                    }
                }
            }
            .frame(minHeight: 150)

            HStack(spacing: 8) {
                if problems > 0 {
                    Label(String(format: L("%d 项有问题，请调整规则"), problems), systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 12)).foregroundColor(FRTheme.warnText)
                }
                Spacer(minLength: 0)
                Button(L("取消"), action: onCancel)
                    .buttonStyle(.frSecondary).keyboardShortcut(.cancelAction)
                Button(L("重命名"), action: onApply)
                    .buttonStyle(.frPrimary).keyboardShortcut(.defaultAction)
                    .disabled(problems > 0 || changedCount == 0 || model.isApplying || model.isPreviewUpdating)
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

    private func row(_ entry: BatchRenameEntry) -> some View {
        HStack(spacing: 10) {
            Text(verbatim: entry.source.lastPathComponent)
                .foregroundColor(entry.isChanged ? FRTheme.mute : FRTheme.text)
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            if entry.isChanged {
                Image(systemName: "arrow.right").font(.system(size: 10, weight: .semibold))
                    .foregroundColor(FRTheme.mute).accessibilityHidden(true)
                Text(verbatim: entry.newName)
                    .fontWeight(.medium)
                    .foregroundColor(entry.problem == nil ? FRTheme.okText : FRTheme.warnText)
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let problem = entry.problem {
                    FRChip(text: Text(verbatim: Self.text(for: problem)), kind: .warn)
                }
            }
        }
        .font(.system(size: 12.5))
        .padding(.horizontal, 12).padding(.vertical, 7)
    }

    private static func text(for problem: BatchRenameEntry.Problem) -> String {
        switch problem {
        case .invalidName: return L("名称不合法")
        case .duplicate: return L("名称重复")
        case .exists: return L("已存在同名项目")
        }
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
        .accessibilityLabel(Text(L("正则")))
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
