import SwiftUI
import AppKit
import FinderRightKit

/// 快速搜索「索引范围与排除规则」管理弹窗（保持设置页紧凑，独立承载目录列表与规则编辑）。
struct FileSearchScopeSheet: View {
    @Environment(\.frSimple) private var simple
    private enum SectionTab: String, CaseIterable, Hashable {
        case roots
        case exclusions

        var titleKey: String {
            switch self {
            case .roots: return "索引范围"
            case .exclusions: return "排除规则"
            }
        }
    }

    @Binding var isPresented: Bool
    @ObservedObject private var indexService = FileSearchIndexService.shared
    @FRState private var selectedTab: SectionTab = .roots
    @FRState private var excludeNameInput: String = ""
    @FRState private var excludeFeedback: String?
    @FRState private var showBuiltInRules: Bool = false
    @FocusState private var excludeNameFocused: Bool

    private var home: String { indexService.homePath }

    private var builtInExcludedNames: [String] {
        FileSearchIndexPolicy.excludedDirectoryNames.sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerBar

            FRSegmentedPicker(
                label: "索引管理分类",
                selection: $selectedTab,
                SectionTab.allCases,
                titleKey: \.titleKey
            )

            Group {
                switch selectedTab {
                case .roots:
                    rootsContent
                case .exclusions:
                    exclusionsContent
                }
            }
            .frame(maxWidth: .infinity, minHeight: 320, maxHeight: 360, alignment: .topLeading)
        }
        .padding(20)
        .frame(width: 540)
        .frWindowBackground()
        .onAppear {
            indexService.refreshRootStatuses()
        }
    }

    // MARK: - 顶栏

    private var headerBar: some View {
        HStack(spacing: 12) {
            if !simple { FRIconChip(systemName: "folder.badge.gearshape", size: 36) }
            VStack(alignment: .leading, spacing: 2) {
                Text("索引范围与排除规则")
                    .font(.system(size: simple ? 17 : 16, weight: .bold))
                    .foregroundColor(FRTheme.text)
                Text("自定义文件名搜索涵盖的目录，或排除无需索引的文件夹")
                    .font(.system(size: 12))
                    .foregroundColor(FRTheme.mute)
            }
            Spacer(minLength: 8)
            Button("完成") {
                isPresented = false
            }
            .keyboardShortcut(.cancelAction)
            .buttonStyle(.frSecondary)
        }
    }

    // MARK: - 索引范围

    private var rootsContent: some View {
        let roots = indexService.configuredRoots
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if indexService.indexConfig.isUsingDefaultRoots {
                    FRChip(text: Text("默认范围"), kind: .neutral)
                } else if roots.isEmpty {
                    FRChip(text: Text("已清空"), kind: .warn)
                } else {
                    FRChip(text: Text("自定义范围"), kind: .accent)
                }

                Spacer(minLength: 8)

                if !indexService.indexConfig.isUsingDefaultRoots {
                    Button("恢复默认范围") {
                        indexService.restoreDefaultIndexRoots()
                    }
                    .buttonStyle(.frSecondary)
                    .controlSize(.small)
                }

                Button {
                    chooseIndexDirectories()
                } label: {
                    Label("添加文件夹…", systemImage: "plus")
                }
                .buttonStyle(.frPrimary)
                .controlSize(.small)
            }

            FRCard {
                if roots.isEmpty {
                    VStack(spacing: 10) {
                        FRIconChip(systemName: "folder.badge.minus", size: 36)
                        Text("已清空索引范围，文件名搜索暂不返回结果")
                            .font(.system(size: 12.5))
                            .foregroundColor(FRTheme.mute)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.vertical, 36)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(roots.enumerated()), id: \.element.id) { idx, root in
                                if idx > 0 { FRDivider() }
                                rootRow(root)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            FRFootnote(Text("支持添加工作区与外置磁盘目录；磁盘断开后保留配置并在重新挂载时自动恢复。变更将在后台自动生效。"))
        }
    }

    private func rootRow(_ root: FileSearchIndexRoot) -> some View {
        let status = indexService.rootStatuses[root.path]
        let displayName = root.path == "/" ? "/" : URL(fileURLWithPath: root.path).lastPathComponent
        let abbreviated = PathFormatter.abbreviatingHome(root.path, home: home)
        let isExternal = root.volumeUUID != nil || FileSearchScopeResolver.isExternalVolumePath(root.path)

        return HStack(spacing: 10) {
            Image(systemName: iconName(for: root, status: status, isExternal: isExternal))
                .font(.system(size: 16))
                .foregroundColor(status?.isAvailable == false ? FRTheme.warnText : FRTheme.accentText)
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: displayName)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(FRTheme.text)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if isExternal {
                        FRChip(text: Text("外置磁盘"), kind: .neutral)
                    }

                    if let status, let badgeKey = statusBadgeKey(for: status) {
                        FRChip(text: Text(LocalizedStringKey(badgeKey)), kind: .warn)
                    }
                }

                Text(verbatim: abbreviated)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundColor(FRTheme.mute)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(root.path)
            }

            Spacer(minLength: 8)

            FRIconButton(systemName: "minus.circle", help: "移除", isDestructive: true) {
                indexService.removeIndexRoot(path: root.path)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private func iconName(for root: FileSearchIndexRoot, status: FileSearchRootAvailability?, isExternal: Bool) -> String {
        if let status, !status.isAvailable {
            switch status {
            case .unmounted: return "externaldrive.badge.xmark"
            case .inaccessible: return "lock.fill"
            case .excluded: return "nosign"
            case .missing: return "folder.badge.questionmark"
            case .available: break
            }
        }
        if isExternal { return "externaldrive" }
        if root.path == home { return "house" }
        if root.path == "/Applications" || root.path == "/System/Applications" { return "square.grid.2x2" }
        return "folder"
    }

    private func statusBadgeKey(for status: FileSearchRootAvailability) -> String? {
        switch status {
        case .available: return nil
        case .unmounted: return "未挂载"
        case .missing: return "不存在"
        case .inaccessible: return "无访问权限"
        case .excluded: return "已被排除"
        }
    }

    // MARK: - 排除规则

    private var exclusionsContent: some View {
        let customRules = indexService.indexConfig.excludeRules
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                FRTextFieldContainer(symbol: "folder.badge.minus", isFocused: excludeNameFocused, height: 30) {
                    TextField("输入要排除的目录名，如 build、dist、vendor", text: $excludeNameInput)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundColor(FRTheme.text)
                        .focused($excludeNameFocused)
                        .onSubmit(addExcludeDirectoryNames)
                }

                Button("添加名称", action: addExcludeDirectoryNames)
                    .buttonStyle(.frSecondary)
                    .controlSize(.small)
                    .disabled(excludeNameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Button {
                    chooseExcludedDirectories()
                } label: {
                    Label("排除目录…", systemImage: "folder.badge.plus")
                }
                .buttonStyle(.frPrimary)
                .controlSize(.small)
            }

            if let excludeFeedback {
                Text(verbatim: excludeFeedback)
                    .font(.system(size: 11.5))
                    .foregroundColor(FRTheme.warnText)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    // 自定义排除规则卡片
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            FRCaption("自定义排除规则")
                            Spacer()
                            if !customRules.isEmpty {
                                Text(verbatim: "\(customRules.count)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(FRTheme.mute)
                            }
                        }
                        FRCard {
                            if customRules.isEmpty {
                                Text("尚未添加自定义排除规则。自定义规则优先于索引包含范围生效。")
                                    .font(.system(size: 12))
                                    .foregroundColor(FRTheme.mute)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 14)
                            } else {
                                ForEach(Array(customRules.enumerated()), id: \.element.id) { idx, rule in
                                    if idx > 0 { FRDivider() }
                                    excludeRuleRow(rule)
                                }
                            }
                        }
                    }

                    // 内置排除规则（只读折叠区，直接复用 FileSearchIndexPolicy.excludedDirectoryNames）
                    FRCard {
                        Button {
                            showBuiltInRules.toggle()
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: showBuiltInRules ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundColor(FRTheme.mute)
                                    .frame(width: 12)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text("内置排除规则")
                                            .font(.system(size: 12.5, weight: .medium))
                                            .foregroundColor(FRTheme.text)
                                        FRChip(text: Text("只读"), kind: .neutral)
                                    }
                                    Text(verbatim: String(format: NSLocalizedString("自动跳过 %d 类常见依赖、构建与缓存目录（如 .git、node_modules、DerivedData）", comment: ""), builtInExcludedNames.count))
                                        .font(.system(size: 11))
                                        .foregroundColor(FRTheme.mute)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                                Spacer(minLength: 4)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if showBuiltInRules {
                            FRDivider()
                            VStack(alignment: .leading, spacing: 8) {
                                Text(verbatim: builtInExcludedNames.joined(separator: "  ·  "))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(FRTheme.mute)
                                    .lineSpacing(4)
                                    .fixedSize(horizontal: false, vertical: true)
                                Text("同时默认跳过 ~/go/pkg、~/Library 中除云盘外的系统缓存，且不深入 .app 等文件包与符号链接内部。")
                                    .font(.system(size: 11))
                                    .foregroundColor(FRTheme.mute)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func excludeRuleRow(_ rule: FileSearchExcludeRule) -> some View {
        let displayValue = rule.kind == .path
            ? PathFormatter.abbreviatingHome(rule.value, home: home)
            : rule.value
        return HStack(spacing: 10) {
            FRChip(
                text: Text(LocalizedStringKey(rule.kind == .path ? "目录路径" : "目录名称")),
                kind: rule.kind == .path ? .accent : .neutral
            )

            Text(verbatim: displayValue)
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(FRTheme.text)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(rule.value)

            Spacer(minLength: 8)

            FRIconButton(systemName: "minus.circle", help: "移除", isDestructive: true) {
                excludeFeedback = nil
                indexService.removeExcludeRule(id: rule.id)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    // MARK: - 操作

    private func presentDirectoryPanel(promptKey: String) -> [URL] {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = false
        panel.showsHiddenFiles = true
        panel.prompt = NSLocalizedString(promptKey, comment: "")
        guard panel.runModal() == .OK else { return [] }
        return panel.urls
    }

    private func chooseIndexDirectories() {
        let urls = presentDirectoryPanel(promptKey: "添加")
        guard !urls.isEmpty else { return }
        indexService.addIndexDirectories(urls)
    }

    private func chooseExcludedDirectories() {
        excludeFeedback = nil
        let urls = presentDirectoryPanel(promptKey: "排除")
        guard !urls.isEmpty else { return }
        indexService.updateIndexConfiguration { cfg in
            for url in urls {
                if let rule = FileSearchExcludeRule(kind: .path, value: url.path) {
                    cfg.addExcludeRule(rule)
                }
            }
        }
    }

    private func addExcludeDirectoryNames() {
        excludeFeedback = nil
        let rawTokens = excludeNameInput
            .components(separatedBy: CharacterSet(charactersIn: ",，\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !rawTokens.isEmpty else { return }

        var invalid: [String] = []
        var addedAny = false
        indexService.updateIndexConfiguration { cfg in
            for token in rawTokens {
                if let rule = FileSearchExcludeRule(kind: .directoryName, value: token) {
                    if cfg.addExcludeRule(rule) {
                        addedAny = true
                    }
                } else {
                    invalid.append(token)
                }
            }
        }

        if invalid.isEmpty {
            excludeNameInput = ""
            if !addedAny {
                excludeFeedback = NSLocalizedString("规则已存在", comment: "")
            }
        } else {
            excludeNameInput = invalid.joined(separator: ", ")
            excludeFeedback = NSLocalizedString("目录名不能包含斜杠或为 . / ..，请使用「排除目录…」添加路径", comment: "")
        }
    }
}
