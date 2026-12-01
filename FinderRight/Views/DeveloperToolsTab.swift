import SwiftUI
import AppKit
import FinderRightKit

struct DeveloperToolsTab: View {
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
                    HStack {
                        FRCaption("右键菜单功能")
                        Spacer()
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
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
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
            CommandIconPreview(symbol: command.resolvedSymbol, theme: command.resolvedTheme)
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

private enum CommandThemeStyle {
    static func foreground(palette: FRPalette, isDark: Bool) -> AnyShapeStyle {
        if let gradient = palette.accentGradient {
            let start = Color(nsColor: isDark ? gradient.start.dark : gradient.start.light)
            let end = Color(nsColor: isDark ? gradient.end.dark : gradient.end.light)
            return AnyShapeStyle(LinearGradient(colors: [start, end], startPoint: .leading, endPoint: .trailing))
        }
        return AnyShapeStyle(Color(nsColor: isDark ? palette.accentText.dark : palette.accentText.light))
    }

    static func background(palette: FRPalette, isDark: Bool) -> AnyShapeStyle {
        if let gradient = palette.accentGradient {
            let alpha = isDark ? 0.19 : 0.13
            let start = Color(nsColor: isDark ? gradient.start.dark : gradient.start.light).opacity(alpha)
            let end = Color(nsColor: isDark ? gradient.end.dark : gradient.end.light).opacity(alpha)
            return AnyShapeStyle(LinearGradient(colors: [start, end], startPoint: .leading, endPoint: .trailing))
        }
        return AnyShapeStyle(Color(nsColor: isDark ? palette.selection.dark : palette.selection.light))
    }

    static func accent(palette: FRPalette, isDark: Bool) -> AnyShapeStyle {
        if let gradient = palette.accentGradient {
            let start = Color(nsColor: isDark ? gradient.start.dark : gradient.start.light)
            let end = Color(nsColor: isDark ? gradient.end.dark : gradient.end.light)
            return AnyShapeStyle(LinearGradient(colors: [start, end], startPoint: .topLeading, endPoint: .bottomTrailing))
        }
        return AnyShapeStyle(Color(nsColor: isDark ? palette.accent.dark : palette.accent.light))
    }
}

private struct CommandIconPreview: View {
    let symbol: String
    let theme: FRThemeID
    var size: CGFloat = 30
    @Environment(\.colorScheme) private var colorScheme

    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        let palette = theme.palette
        let shape = RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
        Image(systemName: symbol)
            .font(.system(size: size * 0.48, weight: .medium))
            .foregroundStyle(CommandThemeStyle.foreground(palette: palette, isDark: isDark))
            .frame(width: size, height: size)
            .background(shape.fill(CommandThemeStyle.background(palette: palette, isDark: isDark)))
    }
}

private struct EditDeveloperCommandSheet: View {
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
                Text("自定义命令").font(.system(size: 19, weight: .bold))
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
                            CommandIconPreview(symbol: previewSymbol, theme: selectedTheme, size: 22)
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
                    Text("不弹出结果窗口，后台执行；完成时轻提示，失败可点开查看输出。")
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

    private var isDark: Bool { colorScheme == .dark }

    private var previewSymbol: String {
        symbol ?? DeveloperCommand.defaultSymbol
    }

    private var selectedTheme: FRThemeID {
        color.flatMap(FRThemeID.init(rawValue:)) ?? FRThemeID.current
    }

    private var solidThemes: [FRThemeID] {
        FRThemeID.allCases.filter { !$0.isGradient }
    }

    private var gradientThemes: [FRThemeID] {
        FRThemeID.allCases.filter { $0.isGradient }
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
                HStack(spacing: 6) {
                    ForEach(solidThemes) { theme in
                        colorSwatch(theme: theme)
                    }
                    if !gradientThemes.isEmpty {
                        Rectangle()
                            .fill(FRTheme.border)
                            .frame(width: 1, height: 14)
                            .padding(.horizontal, 2)
                        ForEach(gradientThemes) { theme in
                            colorSwatch(theme: theme)
                        }
                    }
                }
            }
        }
        .padding(14)
        .foregroundColor(FRTheme.text)
        .frWindowBackground()
    }

    private var symbolForegroundStyle: AnyShapeStyle {
        CommandThemeStyle.foreground(palette: selectedTheme.palette, isDark: isDark)
    }

    private var symbolFillStyle: AnyShapeStyle {
        CommandThemeStyle.background(palette: selectedTheme.palette, isDark: isDark)
    }

    private var symbolBorderStyle: AnyShapeStyle {
        CommandThemeStyle.accent(palette: selectedTheme.palette, isDark: isDark)
    }

    @ViewBuilder
    private func colorSwatch(theme: FRThemeID) -> some View {
        let isSelected = color == theme.rawValue
        let checkmarkColor = Color(nsColor: isDark ? theme.palette.onAccent.dark : theme.palette.onAccent.light)
        Button {
            color = (color == theme.rawValue) ? nil : theme.rawValue
        } label: {
            ZStack {
                Circle()
                    .fill(CommandThemeStyle.accent(palette: theme.palette, isDark: isDark))
                    .overlay(Circle().strokeBorder(FRTheme.border, lineWidth: 1))
                    .frame(width: 18, height: 18)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(checkmarkColor)
                }
            }
            .padding(3)
            .overlay(Circle().strokeBorder(isSelected ? FRTheme.text.opacity(0.6) : Color.clear, lineWidth: 1.5))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(LocalizedStringKey(theme.titleKey)))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
