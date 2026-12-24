import SwiftUI
import AppKit
import FinderRightKit

struct ContextMenuTab: View {
    let layout: SettingsLayout
    @Binding var iconStyle: MenuIconStyle
    @Binding var selection: SettingsView.SettingsTab
    @ObservedObject private var printerService = PrinterService.shared
    @FRState private var copyPathFormat: CopyPathFormat = SharedConfig.shared.copyPathFormat
    @FRState private var copyFileNameFormat: CopyFileNameFormat = SharedConfig.shared.copyFileNameFormat
    @FRState private var contentLimit = CopyFileContentSizePreset(rawValue: SharedConfig.shared.copyFileContentMaxSizeKB) ?? .mb1
    @FRState private var printMode: PrintMode = SharedConfig.shared.printMode

    private enum Mode: String, CaseIterable {
        case all = "全部功能"
        case order = "调整顺序"
        case preview = "场景预览"
    }

    private static let defaults = MenuFeatureCatalog.regular.map(\.id)
    @FRState private var order = MenuFeatureCatalog.normalizedOrder(SharedConfig.shared.menuOrder, defaults: defaults)
    @FRState private var enabled = Set(defaults.filter(SharedConfig.shared.isActionEnabled))
    @FRState private var mode = Mode.all
    @FRState private var scene = MenuPreviewScene.text
    @FRState private var query = ""
    @FocusState private var searchFocused: Bool
    @FRState private var expandedGroup: MenuSettingsGroup? = .copy
    @FRState private var showingSearch = false
    @FRState private var detailID: String?
    @FRState private var dropTargetID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: layout == .classic ? 14 : 24) {
            if layout == .classic {
                classicHeader
            } else {
                modernHeader
            }
            ScrollView {
                VStack(alignment: .leading, spacing: layout == .modern && mode == .all ? 24 : 10) {
                    switch mode {
                    case .all: catalogue
                    case .order: orderList
                    case .preview: preview
                    }
                }
                .padding(.horizontal, 3)
                .padding(.bottom, 24)
                .padding(.top, 2)
            }
            .id(mode.rawValue + query)
            .padding(.horizontal, -3)
        }
        .padding(.horizontal, 32)
        .padding(.top, layout == .classic ? 24 : 0)
        .frame(maxWidth: layout.contentMaxWidth, alignment: .leading)
        .onChange(of: printMode) { SharedConfig.shared.printMode = $0 }
        .onChange(of: copyPathFormat) { SharedConfig.shared.copyPathFormat = $0 }
        .onChange(of: copyFileNameFormat) { SharedConfig.shared.copyFileNameFormat = $0 }
        .onChange(of: contentLimit) { SharedConfig.shared.copyFileContentMaxSizeKB = $0.rawValue }
        .onAppear { printerService.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            printerService.refresh()
        }
    }

    @ViewBuilder private var classicHeader: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("右键菜单")
                .font(.system(size: 24, weight: .bold))
                .foregroundColor(FRTheme.text)
            Text(String(format: NSLocalizedString("常规菜单 · 已开启 %d / %d", comment: ""),
                        enabled.count, order.count))
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundColor(FRTheme.mute)
        }
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                modePicker
                Spacer(minLength: 0)
                if mode == .all { searchField.frame(width: 184) }
            }
            VStack(alignment: .leading, spacing: 10) {
                modePicker
                if mode == .all { searchField }
            }
        }
    }

    private var modePicker: some View {
        FRSegmentedPicker(label: "右键菜单", selection: $mode, Mode.allCases, titleKey: \.rawValue)
    }

    @ViewBuilder private var modernHeader: some View {
        SettingsSectionHeader(selection: $selection) {
            if mode == .all {
                FRIconButton(systemName: "magnifyingglass", help: "搜索菜单项") {
                    showingSearch.toggle()
                    if !showingSearch { query = "" }
                }
            }
            Menu {
                Picker("右键菜单", selection: $mode) {
                    ForEach(Mode.allCases, id: \.self) { item in
                        Text(LocalizedStringKey(item.rawValue)).tag(item)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                if mode == .all {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 16))
                        .frame(width: 26, height: 26)
                } else {
                    Text(LocalizedStringKey(mode.rawValue))
                }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("调整顺序与场景预览")
            .accessibilityLabel("调整顺序与场景预览")
        }
        if mode == .all && showingSearch {
            searchField.onAppear { searchFocused = true }
        }
    }

    private var searchField: some View {
        FRTextFieldContainer(symbol: "magnifyingglass", isFocused: searchFocused) {
            TextField("搜索菜单项", text: $query)
                .textFieldStyle(.plain)
                .focused($searchFocused)
            if !query.isEmpty {
                FRIconButton(systemName: "xmark.circle.fill", help: "清除搜索") {
                    query = ""
                    searchFocused = true
                }
            }
        }
    }

    // MARK: 分组与行内设置

    private var matches: [(group: MenuSettingsGroup, items: [MenuFeature])] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        func contains(_ key: String) -> Bool {
            NSLocalizedString(key, comment: "").localizedStandardContains(term)
        }
        return MenuSettingsGroup.allCases.compactMap { group in
            let items = group.features.filter { item in
                term.isEmpty || contains(group.rawValue) || contains(group.title) || contains(item.nameKey)
                    || contains(item.descriptionKey) || (option(item.id).map { contains($0.name) || contains($0.value) } ?? false)
            }
            return items.isEmpty ? nil : (group, items)
        }
    }

    @ViewBuilder private var catalogue: some View {
        let searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let results = matches
        if results.isEmpty {
            FRFootnote(Text("没有匹配的菜单项"))
        }
        ForEach(results, id: \.group) { result in
            if layout == .classic {
                let group = result.group
                let expanded = searching || expandedGroup == group
                let count = result.items.filter { enabled.contains($0.id) }.count
                FRCard {
                    SettingsGroupHeader(title: group.rawValue, icon: group.icon,
                                        count: "\(count) / \(result.items.count)", expanded: expanded,
                                        toggle: searching ? nil : {
                        expandedGroup = expanded ? nil : group
                        detailID = nil
                    })
                    if expanded {
                        ForEach(result.items) { feature in
                            FRDivider()
                            featureRow(feature)
                        }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text(LocalizedStringKey(result.group.title))
                        .font(.system(size: 11))
                        .foregroundColor(FRTheme.mute)
                    VStack(spacing: 0) {
                        ForEach(result.items) { feature in
                            if feature.id != result.items.first?.id { FRDivider() }
                            featureRow(feature)
                        }
                    }
                    .background(FRTheme.card, in: RoundedRectangle(cornerRadius: 10))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(FRTheme.border))
                }
            }
        }
        if !searching {
            FRCard { MenuIconStyleRow(style: $iconStyle) }
            Button("管理开发者工具…") { SettingsNavigation.shared.selectedTab = .developer }
                .buttonStyle(.frLink)
        }
    }

    private func option(_ id: String) -> (name: String, value: String)? {
        switch id {
        case MenuFeatureCatalog.copyPath: return ("复制路径格式", copyPathFormat.titleKey)
        case MenuFeatureCatalog.copyFileName: return ("复制文件名格式", copyFileNameFormat.titleKey)
        case MenuFeatureCatalog.copyFileContent: return ("复制文件内容上限", contentLimit.titleKey)
        case MenuFeatureCatalog.print: return ("打印方式", printMode.titleKey)
        default: return nil
        }
    }

    @ViewBuilder private func featureRow(_ feature: MenuFeature) -> some View {
        let id = feature.id
        let opt = option(id)
        let expanded = opt != nil && detailID == id
        let rowHeader = HStack(spacing: 10) {
            if layout == .classic { Image(systemName: feature.systemImage).frame(width: 18) }
            Text(LocalizedStringKey(feature.nameKey))
                .foregroundColor(FRTheme.text)
                .layoutPriority(1)
            Spacer(minLength: 0)
            if let opt {
                Text(LocalizedStringKey(opt.value))
                    .font(.system(size: 12))
                    .lineLimit(1)
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .medium))
                    .frame(width: 12)
            } else if let tab = destination(id) {
                Button(LocalizedStringKey(tab.rawValue)) {
                    SettingsNavigation.shared.selectedTab = tab
                }
                .buttonStyle(.frLink)
            }
        }
        .font(.system(size: 13))
        .foregroundColor(FRTheme.mute)
        .frame(minHeight: layout == .classic ? 40 : 44)
        .help(LocalizedStringKey(feature.descriptionKey))

        HStack(spacing: 14) {
            if opt != nil {
                Button {
                    detailID = expanded ? nil : id
                } label: {
                    rowHeader
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded ? Text("已展开") : Text("已收起"))
            } else {
                rowHeader
            }
            FRSwitch(label: LocalizedStringKey(feature.nameKey), isOn: Binding(
                get: { enabled.contains(id) },
                set: { value in
                    if value { enabled.insert(id) } else { enabled.remove(id) }
                    setMenuFeatureEnabled(id, enabled: value)
                }
            ))
        }
        .padding(.leading, layout == .classic ? 32 : 16)
        .padding(.trailing, 16)
        if expanded {
            VStack(alignment: .leading, spacing: 0) { featureOptions(feature) }
                .controlSize(.small)
                .background(FRTheme.hover)
        }
    }

    @ViewBuilder private func featureOptions(_ feature: MenuFeature) -> some View {
        switch feature.id {
        case MenuFeatureCatalog.copyPath:
            FRRow(title: Text("复制路径格式"), subtitle: Text(verbatim: copyPathExample)) {
                FRPicker(label: "复制路径格式", titleKey: copyPathFormat.titleKey, selection: $copyPathFormat) {
                    ForEach(CopyPathFormat.allCases) { format in
                        Text(LocalizedStringKey(format.titleKey)).tag(format)
                    }
                }
            }
            FRFootnote(Text("多选时每行一条路径，终端转义格式用空格分隔。"))
                .padding([.horizontal, .bottom], 12)
        case MenuFeatureCatalog.copyFileName:
            FRRow(title: Text("复制文件名格式"), subtitle: Text(verbatim: copyFileNameExample)) {
                FRSegmentedPicker(
                    label: "复制文件名格式",
                    selection: $copyFileNameFormat,
                    CopyFileNameFormat.allCases,
                    titleKey: \.titleKey
                )
            }
        case MenuFeatureCatalog.copyFileContent:
            FRRow(title: Text("复制文件内容上限"), subtitle: Text("单选且不超过此大小时显示")) {
                FRPicker(label: "复制文件内容上限", titleKey: contentLimit.titleKey, selection: $contentLimit) {
                    ForEach(CopyFileContentSizePreset.allCases) { preset in
                        Text(LocalizedStringKey(preset.titleKey)).tag(preset)
                    }
                }
            }
        case MenuFeatureCatalog.print:
            printOptionsSection
        default:
            EmptyView()
        }
    }

    private func destination(_ id: String) -> SettingsView.SettingsTab? {
        switch id {
        case MenuFeatureCatalog.newFile: return layout == .classic ? .newFile : nil
        case MenuFeatureCatalog.moveTo, MenuFeatureCatalog.copyTo: return layout == .classic ? .favorites : nil
        case MenuFeatureCatalog.openTerminal: return .tools
        case MenuFeatureCatalog.openEditor: return .editors
        case MenuFeatureCatalog.goToDirectory, MenuFeatureCatalog.hideItems: return .extras
        default: return nil
        }
    }

    // MARK: 复制示例

    /// 用真实主目录下的示例文件演示当前格式
    private var copyPathExample: String {
        let home = IPCBridge.realUserHomeDirectory
        let sample = home.appendingPathComponent("Documents").appendingPathComponent("报告 2026.pdf")
        return PathFormatter.string(for: [sample], format: copyPathFormat, home: home.path)
    }

    /// 演示当前复制文件名格式
    private var copyFileNameExample: String {
        switch copyFileNameFormat {
        case .full:
            return "报告 2026.tar.gz"
        case .withoutExtension:
            return "报告 2026.tar"
        }
    }

    // MARK: 打印选项

    private var printModeSubtitle: LocalizedStringKey {
        switch printMode {
        case .system:
            return LocalizedStringKey("交由对应默认应用直接打印（等同 ⌘P）")
        case .dialog:
            return LocalizedStringKey("先弹出预览窗口，支持调整纸张、方向、缩放、位置、色彩、份数与双面")
        }
    }

    private var printerStatusText: String {
        if printerService.printers.isEmpty {
            return NSLocalizedString("当前未检测到可用打印机，右键菜单会自动隐藏「打印」", comment: "")
        }
        if let defaultPrinter = printerService.printers.first(where: \.isDefault) {
            return String(
                format: NSLocalizedString("已检测到 %d 台打印机（默认：%@）", comment: ""),
                printerService.printers.count,
                defaultPrinter.name
            )
        }
        return String(format: NSLocalizedString("已检测到 %d 台打印机", comment: ""), printerService.printers.count)
    }

    private var printOptionsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            FRRow(title: Text("打印方式"), subtitle: Text(printModeSubtitle)) {
                FRSegmentedPicker(
                    label: "打印方式",
                    selection: $printMode,
                    PrintMode.allCases,
                    titleKey: \.titleKey
                )
            }
            FRRow(title: Text("本机打印机"), subtitle: Text(verbatim: printerStatusText)) {
                Button("刷新") { printerService.refresh() }
                    .buttonStyle(.frSecondary)
                    .controlSize(.small)
            }
            FRFootnote(Text("仅支持 PDF、图片和纯文本的打印设置，其他格式交由默认应用。"))
                .padding([.horizontal, .bottom], 12)
        }
    }

    // MARK: 排序

    @ViewBuilder private var orderList: some View {
        let items = order.filter(enabled.contains).compactMap { MenuFeatureCatalog.feature(forId: $0) }
        HStack {
            FRCaption("拖动调整已开启项的顺序")
            Spacer()
            Button("恢复默认顺序") {
                order = Self.defaults
                SharedConfig.shared.menuOrder = []
            }
            .buttonStyle(.frLink)
            .disabled(order == Self.defaults)
        }
        if items.isEmpty {
            FRFootnote(Text("尚未开启常规菜单项"))
        } else {
            FRCard {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    if index > 0 { FRDivider() }
                    HStack(spacing: 10) {
                        FRGrip().draggable(item.id)
                            .help("拖动调整在右键菜单中的顺序")
                        Image(systemName: item.systemImage)
                            .frame(width: 18)
                            .foregroundColor(FRTheme.mute)
                        Text(LocalizedStringKey(item.nameKey))
                            .foregroundColor(FRTheme.text)
                        Spacer()
                        FRIconButton(systemName: "arrow.up", help: "上移") {
                            if index > 0 { move(item.id, to: items[index - 1].id) }
                        }.disabled(index == 0)
                        FRIconButton(systemName: "arrow.down", help: "下移") {
                            if index + 1 < items.count { move(item.id, to: items[index + 1].id) }
                        }.disabled(index + 1 == items.count)
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: layout == .classic ? 40 : 44)
                    .frDropTarget(dropTargetID == item.id)
                    .dropDestination(for: String.self) { ids, _ in
                        dropTargetID = nil
                        guard let source = ids.first else { return false }
                        return move(source, to: item.id)
                    } isTargeted: { targeted in
                        if targeted { dropTargetID = item.id }
                        else if dropTargetID == item.id { dropTargetID = nil }
                    }
                }
            }
        }
    }

    @discardableResult private func move(_ source: String, to target: String) -> Bool {
        guard let updated = MenuFeatureCatalog.movingEnabledItem(source, to: target, in: order, enabled: enabled)
        else { return false }
        order = updated
        SharedConfig.shared.menuOrder = updated
        return true
    }

    // MARK: 场景预览

    @ViewBuilder private var preview: some View {
        let nodes = scene.nodes(enabled: enabled, order: order, hasPrinter: printerService.hasAvailablePrinters)
        FRCard {
            FRRow(title: Text("示例场景")) {
                FRPicker(label: "示例场景", titleKey: scene.rawValue, selection: $scene) {
                    ForEach(MenuPreviewScene.allCases, id: \.self) { option in
                        Text(LocalizedStringKey(option.rawValue)).tag(option)
                    }
                }
            }
            FRDivider()
            MenuIconStyleRow(style: $iconStyle)
        }
        FRCard {
            VStack(alignment: .leading, spacing: 0) {
                if nodes.isEmpty {
                    FRFootnote(Text("此场景没有可用的菜单项"))
                }
                ForEach(nodes, id: \.id) { node in
                    HStack(spacing: 9) {
                        if let feature = MenuFeatureCatalog.feature(forId: node.id) {
                            MenuFeatureIcon(feature: feature, style: iconStyle)
                        }
                        Text(LocalizedStringKey(node.titleKey))
                        Spacer()
                        if case let .submenu(children) = node.kind, children.count > 1 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                        }
                    }
                    .frame(minHeight: 26)
                    .foregroundColor(FRTheme.text)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
        .frame(maxWidth: 300)
        .frame(maxWidth: .infinity)
        FRFootnote(Text("预览使用示例数据。"))
    }
}

private extension MenuSettingsGroup {
    var icon: String {
        switch self {
        case .copy: return "doc.on.doc"
        case .files: return "folder"
        case .open: return "magnifyingglass"
        case .media: return "photo"
        case .archive: return "archivebox"
        case .display: return "eye"
        }
    }

    var title: String {
        switch self {
        case .copy: return "复制"
        case .files: return "文件"
        case .open: return "打开"
        default: return rawValue
        }
    }
}
