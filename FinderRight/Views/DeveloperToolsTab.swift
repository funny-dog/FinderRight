import SwiftUI
import AppKit
import FinderRightKit

struct DeveloperToolsTab: View {
    @Environment(\.frSimple) private var simple
    @FRState private var isEnabled = SharedConfig.shared.developerToolsEnabled
    @FRState private var commands = SharedConfig.shared.developerCommands
    @FRState private var order = SharedConfig.shared.developerMenuOrder
    @FRState private var dropTargetId: String?
    @FRState private var editingCommand: DeveloperCommand?

    private var menuOrder: [String] {
        MenuFeatureCatalog.normalizedOrder(order, defaults: MenuFeatureCatalog.developerFeatureIds + commands.map(\.menuId))
    }

    var body: some View {
        FRPage(title: "开发者工具") {
            FRSection("通用") {
                FRCard {
                    FRRow(title: Text("启用开发者工具")) {
                        FRSwitch(label: "启用开发者工具", isOn: Binding(
                            get: { isEnabled },
                            set: {
                                isEnabled = $0
                                SharedConfig.shared.developerToolsEnabled = $0
                                if ServiceShortcutSync.run() { NSUpdateDynamicServices() }
                                FinderShortcutInterceptor.shared.refresh()
                            }))
                    }
                }
            }

            if isEnabled {
                FRSection {
                    FRSectionToolbar {
                        FRCaption("右键菜单功能")
                    } actions: {
                        Button("恢复默认顺序") {
                            order = []
                            SharedConfig.shared.developerMenuOrder = []
                        }
                        .buttonStyle(.frLink)
                        .disabled(menuOrder == MenuFeatureCatalog.developerFeatureIds + commands.map(\.menuId))
                        Button {
                            editingCommand = DeveloperCommand(name: "", script: "")
                        } label: {
                            Label("添加命令…", systemImage: "plus")
                        }
                        .buttonStyle(.frPrimary)
                    }
                } content: {
                    FRCard {
                        ForEach(Array(menuOrder.enumerated()), id: \.element) { index, id in
                            let isCommand = MenuFeatureCatalog.feature(forId: id) == nil
                            if index > 0 { FRDivider() }
                            HStack(spacing: 10) {
                                FRGrip().draggable(id)
                                    .help("拖动调整在右键菜单中的顺序")
                                if let feature = MenuFeatureCatalog.feature(forId: id) {
                                    FeatureToggleRow(feature: feature) {
                                        if id == MenuFeatureCatalog.compareFiles {
                                            FRIconButton(systemName: "arrow.up.right.square", help: "打开文件比较") {
                                                FileComparisonController.shared.show(openedFromExternalApplication: false)
                                            }
                                        } else if id == MenuFeatureCatalog.gitStatus {
                                            FRIconButton(systemName: "arrow.up.right.square", help: "打开 Git 状态") {
                                                GitStatusController.shared.show(openedFromExternalApplication: false)
                                            }
                                        } else if id == MenuFeatureCatalog.lineCount {
                                            FRIconButton(systemName: "arrow.up.right.square", help: "打开代码行数统计") {
                                                LineCountController.shared.show(openedFromExternalApplication: false)
                                            }
                                        }
                                    }
                                } else if let command = commands.first(where: { $0.menuId == id }) {
                                    commandRow(command)
                                }
                            }
                            .padding(.horizontal, simple ? 14 : 16)
                            .padding(.vertical, simple ? 5 : 10)
                            .frame(minHeight: simple ? (isCommand ? 46 : 38) : nil)
                            .frDropTarget(dropTargetId == id)
                            .dropDestination(for: String.self) { ids, _ in
                                guard let source = ids.first else { return false }
                                return move(source, to: id)
                            } isTargeted: { targeted in
                                dropTargetId = targeted ? id : nil
                            }
                        }
                    }
                }
            }
        }
        .sheet(item: $editingCommand) { command in
            EditDeveloperCommandSheet(command: command) { updated in
                if let index = commands.firstIndex(where: { $0.id == updated.id }) { commands[index] = updated }
                else { commands.append(updated) }
                SharedConfig.shared.developerCommands = commands
            }
        }
    }

    private func commandRow(_ command: DeveloperCommand) -> some View {
        HStack(spacing: 12) {
            FRIconChip(systemName: command.resolvedSymbol, size: simple ? 24 : 30, theme: command.resolvedTheme)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: command.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(FRTheme.text)
                    if command.isSilent {
                        FRChip(text: Text("静默"), kind: .neutral)
                    }
                }
                Text(verbatim: command.script)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(FRTheme.mute)
                    .lineLimit(1)
            }
            Spacer(minLength: 12)
            HStack(spacing: 2) {
                FRIconButton(systemName: "pencil", help: "编辑命令") {
                    editingCommand = command
                }
                FRIconButton(systemName: "trash", help: "删除命令", isDestructive: true) {
                    commands.removeAll { $0.id == command.id }
                    SharedConfig.shared.developerCommands = commands
                    if !order.isEmpty {
                        order.removeAll { $0 == command.menuId }
                        SharedConfig.shared.developerMenuOrder = order
                    }
                }
            }
            FRSwitch(label: "启用命令", isOn: Binding(
                get: { command.isEnabled },
                set: { enabled in
                    guard let index = commands.firstIndex(where: { $0.id == command.id }) else { return }
                    commands[index].isEnabled = enabled
                    SharedConfig.shared.developerCommands = commands
                }))
        }
    }

    private func move(_ id: String, to target: String) -> Bool {
        dropTargetId = nil
        var updated = menuOrder
        guard id != target, let from = updated.firstIndex(of: id), let to = updated.firstIndex(of: target) else { return false }
        updated.insert(updated.remove(at: from), at: to)
        order = updated
        SharedConfig.shared.developerMenuOrder = updated
        return true
    }
}

private struct EditDeveloperCommandSheet: View {
    @Environment(\.frSimple) private var simple
    private enum Field: Hashable {
        case name
        case script
    }

    @Environment(\.dismiss) private var dismiss
    let command: DeveloperCommand
    let onSave: (DeveloperCommand) -> Void
    @FRState private var name: String
    @FRState private var symbol: String?
    @FRState private var color: String?
    @FRState private var isSilent: Bool
    @FRState private var script: String
    @FRState private var showingIconPicker = false
    @FocusState private var focusedField: Field?

    init(command: DeveloperCommand, onSave: @escaping (DeveloperCommand) -> Void) {
        self.command = command
        self.onSave = onSave
        let initialSymbol = DeveloperCommand.normalizedSymbol(command.symbol).flatMap {
            $0 == DeveloperCommand.defaultSymbol ? nil : $0
        }
        _name = FRState(wrappedValue: command.name)
        _symbol = FRState(wrappedValue: initialSymbol)
        _color = FRState(wrappedValue: DeveloperCommand.normalizedColor(command.color))
        _isSilent = FRState(wrappedValue: command.isSilent)
        _script = FRState(wrappedValue: command.script)
    }

    private var previewSymbol: String {
        symbol ?? DeveloperCommand.defaultSymbol
    }

    private var selectedTheme: FRThemeID {
        color.flatMap(FRThemeID.init(rawValue:)) ?? FRThemeID.current
    }

    private var updated: DeveloperCommand {
        DeveloperCommand(id: command.id, name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                         script: script, isEnabled: command.isEnabled,
                         symbol: symbol, color: color, isSilent: isSilent)
    }

    private func applyPreset(_ preset: DeveloperCommandPreset) {
        name = NSLocalizedString(preset.nameKey, comment: "")
        script = preset.script
        symbol = preset.symbol == DeveloperCommand.defaultSymbol ? nil : preset.symbol
        isSilent = preset.isSilent
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("自定义命令").font(.system(size: simple ? 17 : 19, weight: .bold))
                Spacer()
                Menu {
                    ForEach(DeveloperCommand.presets) { preset in
                        Button {
                            applyPreset(preset)
                        } label: {
                            Label(LocalizedStringKey(preset.nameKey), systemImage: preset.symbol)
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(FRTheme.accentText)
                        Text("预设模板")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(FRTheme.text)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(FRTheme.mute)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(Capsule().fill(FRTheme.dropdownFill))
                    .overlay(Capsule().strokeBorder(FRTheme.fieldBorder, lineWidth: 1))
                }
                .menuIndicator(.hidden)
                .buttonStyle(.plain)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("名称").font(.system(size: 12, weight: .medium))
                HStack(spacing: 8) {
                    Button {
                        showingIconPicker.toggle()
                    } label: {
                        HStack(spacing: 5) {
                            FRIconChip(systemName: previewSymbol, size: 22, theme: selectedTheme)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundColor(FRTheme.mute)
                        }
                        .padding(.horizontal, 6)
                        .frame(height: 32)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(FRTheme.field))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(FRTheme.fieldBorder, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help("更换图标与颜色")
                    .popover(isPresented: $showingIconPicker, arrowEdge: .bottom) {
                        CommandIconPickerPopover(symbol: $symbol, color: $color)
                    }

                    FRTextFieldContainer(isFocused: focusedField == .name, height: 32) {
                        TextField("菜单名称", text: $name)
                            .textFieldStyle(.plain)
                            .font(.system(size: 13))
                            .focused($focusedField, equals: .name)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("命令（zsh）").font(.system(size: 12, weight: .medium))
                FRTextFieldContainer(isFocused: focusedField == .script, height: nil) {
                    TextEditor(text: $script)
                        .font(.system(size: 12.5, design: .monospaced))
                        .scrollContentBackground(.hidden)
                        .focused($focusedField, equals: .script)
                        .frame(height: 112)
                }
                Text("选中项经 \"$@\" 传入，后台运行且不支持交互。")
                    .font(.system(size: 12)).foregroundColor(FRTheme.mute)
            }
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("静默运行").font(.system(size: 13, weight: .medium))
                    Text("不显示结果窗口。")
                        .font(.system(size: 11.5)).foregroundColor(FRTheme.mute)
                }
                Spacer(minLength: 12)
                FRSwitch(label: "静默运行", isOn: $isSilent)
            }
            HStack(spacing: 8) {
                Text("命令可修改文件，不支持撤销。")
                    .font(.system(size: 12)).foregroundColor(FRTheme.mute)
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(.frSecondary).keyboardShortcut(.cancelAction)
                Button("保存") { onSave(updated); dismiss() }
                    .buttonStyle(.frPrimary).keyboardShortcut(.defaultAction)
                    .disabled(!updated.isValid)
            }
            .padding(.top, 2)
        }
        .padding(20)
        .frame(width: 480)
        .foregroundColor(FRTheme.text)
        .frWindowBackground()
    }
}

private struct CommandIconPickerPopover: View {
    @Binding var symbol: String?
    @Binding var color: String?
    @Environment(\.colorScheme) private var colorScheme

    private var previewSymbol: String {
        symbol ?? DeveloperCommand.defaultSymbol
    }

    private var selectedTheme: FRThemeID {
        color.flatMap(FRThemeID.init(rawValue:)) ?? FRThemeID.current
    }

    private var symbolRows: [[String]] {
        let items = DeveloperCommand.presetSymbols
        return stride(from: 0, to: items.count, by: 10).map {
            Array(items[$0..<min($0 + 10, items.count)])
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text("图标").font(.system(size: 12, weight: .medium))
                VStack(spacing: 6) {
                    ForEach(0..<symbolRows.count, id: \.self) { rowIndex in
                        HStack(spacing: 6) {
                            ForEach(symbolRows[rowIndex], id: \.self) { item in
                                let selected = previewSymbol == item
                                Button {
                                    symbol = item == DeveloperCommand.defaultSymbol ? nil : item
                                } label: {
                                    Image(systemName: item)
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(selected ? symbolForegroundStyle : AnyShapeStyle(FRTheme.text.opacity(0.8)))
                                        .frame(width: 28, height: 28)
                                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .fill(selected ? symbolFillStyle : AnyShapeStyle(FRTheme.field)))
                                        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .strokeBorder(selected ? symbolBorderStyle : AnyShapeStyle(FRTheme.border),
                                                          lineWidth: selected ? 1.2 : 0.5))
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(Text(verbatim: item))
                            }
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("颜色").font(.system(size: 12, weight: .medium))
                    Spacer()
                    if color == nil {
                        Text("跟随主题")
                            .font(.system(size: 11.5))
                            .foregroundColor(FRTheme.mute)
                    } else {
                        HStack(spacing: 6) {
                            Text(LocalizedStringKey(selectedTheme.titleKey))
                                .font(.system(size: 11.5))
                                .foregroundColor(FRTheme.mute)
                            Button("跟随主题") { color = nil }
                                .buttonStyle(.frLink)
                                .font(.system(size: 11.5))
                        }
                    }
                }
                FRThemeSwatches(optionalSelection: Binding(
                    get: { color.flatMap(FRThemeID.init(rawValue:)) },
                    set: { color = $0?.rawValue }
                ))
            }
        }
        .padding(14)
        .foregroundColor(FRTheme.text)
        .frWindowBackground()
    }

    private var symbolForegroundStyle: AnyShapeStyle {
        FRTheme.accentTextFill(of: selectedTheme, for: colorScheme)
    }

    private var symbolFillStyle: AnyShapeStyle {
        FRTheme.selectionFill(of: selectedTheme, for: colorScheme)
    }

    private var symbolBorderStyle: AnyShapeStyle {
        FRTheme.accentFill(of: selectedTheme, for: colorScheme, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}
