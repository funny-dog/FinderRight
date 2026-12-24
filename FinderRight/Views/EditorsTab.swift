import SwiftUI
import AppKit
import CoreServices
import UniformTypeIdentifiers
import FinderRightKit

// MARK: - 编辑器 Tab

/// 管理「打开编辑器」：默认编辑器（服务菜单 / 快捷键）、右键菜单可见性与手动添加；自动推荐通用编辑器，手动添加校验文本编辑能力。
struct EditorsTab: View {
    @Environment(\.frSimple) private var simple
    /// 已安装的编辑器，按用户保存的顺序显示
    @FRState private var editors: [KnownEditor] = []
    @FRState private var icons: [String: NSImage] = [:]
    @FRState private var hidden: Set<String> = []
    @FRState private var customIds: Set<String> = []
    @FRState private var defaultId = ""
    @FRState private var systemDefaultId = EditorCatalog.textEditBundleId
    @FRState private var isSearching = true
    @FRState private var dropTargetEditorId: String?
    @FRState private var addErrorMessage: String?

    var body: some View {
        FRPage(title: "编辑器") {
            FRSection("默认编辑器") {
                FRCard {
                    FRRow(title: Text("默认编辑器")) {
                        FRPicker(label: "默认编辑器", title: selectedEditorTitle, selection: Binding(
                            get: { defaultId },
                            set: { newValue in
                                defaultId = newValue
                                SharedConfig.shared.preferredEditor = newValue
                            }
                        )) {
                            Text("跟随系统").tag("")
                            ForEach(editors) { editor in
                                Text(verbatim: editor.name).tag(editor.id)
                            }
                        }
                        .disabled(isSearching)
                    }
                }
            }

            FRSection {
                HStack {
                    FRCaption("右键菜单中显示")
                    Spacer()
                    Button(action: reload) {
                        Label("重新扫描", systemImage: "arrow.clockwise")
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.frSecondary)
                    .help("重新扫描")
                    .disabled(isSearching)
                    Button(action: chooseApplications) {
                        Label("添加编辑器…", systemImage: "plus")
                    }
                    .buttonStyle(.frPrimary)
                    .disabled(isSearching)
                }
            } content: {
                if let error = addErrorMessage {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12))
                            .foregroundColor(FRTheme.warnText)
                            .padding(.top, 2)
                        Text(verbatim: error)
                            .font(.system(size: 12))
                            .foregroundColor(FRTheme.warnText)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        FRIconButton(systemName: "xmark", help: "关闭") {
                            addErrorMessage = nil
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(FRTheme.warnBackground))
                }
                FRCard {
                    if isSearching {
                        FRWorkingText(Text("正在查找…"))
                            .font(.system(size: 12, weight: .medium))
                            .padding(16)
                    }
                    ForEach(Array(editors.enumerated()), id: \.element.id) { index, editor in
                        if index > 0 { FRDivider() }
                        row(editor)
                    }
                }
            }
        }
        .onAppear(perform: reload)
    }

    private var selectedEditorTitle: Text {
        if let editor = editors.first(where: { $0.id == defaultId }) {
            return Text(verbatim: editor.name)
        }
        return Text("跟随系统")
    }

    private func row(_ editor: KnownEditor) -> some View {
        let isCustom = customIds.contains(editor.id)
        return HStack(spacing: 10) {
            FRGrip()
                .draggable(editor.id)
                .help("拖动调整在右键菜单中的顺序")
            if let icon = icons[editor.id] {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: simple ? 24 : 28, height: simple ? 24 : 28)
            }
            Text(verbatim: editor.name)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(FRTheme.text)
            if editor.id == systemDefaultId {
                FRChip(text: Text("系统默认"))
            }
            if isCustom {
                FRChip(text: Text("手动添加"), kind: .accent)
            }

            Spacer(minLength: 8)

            if isCustom {
                FRIconButton(systemName: "minus.circle", help: "移除", isDestructive: true) {
                    remove(editor)
                }
            }

            FRSwitch(label: "右键菜单中显示", isOn: Binding(
                get: { !hidden.contains(editor.id) },
                set: { visible in
                    if visible { hidden.remove(editor.id) } else { hidden.insert(editor.id) }
                    SharedConfig.shared.hiddenEditors = hidden
                }
            ))
        }
        .padding(.horizontal, simple ? 14 : 16)
        .padding(.vertical, simple ? 5 : 10)
        .frame(minHeight: simple ? 38 : nil)
        .frDropTarget(dropTargetEditorId == editor.id)
        .dropDestination(for: String.self) { ids, _ in
            guard let id = ids.first else { return false }
            return moveEditor(id, to: editor.id)
        } isTargeted: { targeted in
            if targeted {
                dropTargetEditorId = editor.id
            } else if dropTargetEditorId == editor.id {
                dropTargetEditorId = nil
            }
        }
    }

    private func moveEditor(_ id: String, to targetId: String) -> Bool {
        dropTargetEditorId = nil
        guard id != targetId,
              let from = editors.firstIndex(where: { $0.id == id }),
              let to = editors.firstIndex(where: { $0.id == targetId }) else { return false }
        var order = editors
        let moved = order.remove(at: from)
        order.insert(moved, at: to)
        editors = order
        SharedConfig.shared.editorOrder = order.map(\.id)
        return true
    }

    private func reload() {
        isSearching = true
        let config = SharedConfig.shared
        let custom = config.customEditors
        DispatchQueue.global(qos: .userInitiated).async {
            let installed = EditorCatalog.installed(custom: custom, preferred: config.preferredEditor, order: config.editorOrder)
            var freshIcons: [String: NSImage] = [:]
            var manualIds = Set(custom.map(\.id))
            let home = IPCBridge.realUserHomeDirectory.path
            for editor in installed {
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: editor.id) {
                    // 图标与右键菜单取同一来源，避免两处显示不同副本的图标。
                    let iconURL = EditorDiscovery.preferredIconSourceURL(bundleIdentifier: editor.id) ?? url
                    freshIcons[editor.id] = IconThumbnail.make(from: NSWorkspace.shared.icon(forFile: iconURL.path), pointSize: 28)
                    // 旧手动记录不改变当前能自动识别的应用的显示来源。
                    if EditorDiscovery.isStandardInstallLocation(url.path, home: home),
                       EditorCatalog.declaresGeneralEditing(infoDictionary: Bundle(url: url)?.infoDictionary ?? [:]) {
                        manualIds.remove(editor.id)
                    }
                }
            }
            let system = EditorCatalog.defaultEditorBundleIdentifier()
            DispatchQueue.main.async {
                editors = installed
                icons = freshIcons
                customIds = manualIds
                hidden = config.hiddenEditors
                systemDefaultId = system
                defaultId = config.preferredEditor.flatMap { preferred in
                    installed.contains(where: { $0.id == preferred }) ? preferred : nil
                } ?? ""
                isSearching = false
            }
        }
    }

    private func chooseApplications() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = NSLocalizedString("添加", comment: "")
        guard panel.runModal() == .OK else { return }

        let config = SharedConfig.shared
        var custom = config.customEditors
        var updatedHidden = config.hiddenEditors
        var messages: [String] = []
        var didAcceptApplication = false
        for url in panel.urls {
            guard let editor = EditorCatalog.editor(at: url), editor.id != Bundle.main.bundleIdentifier else {
                messages.append(String(format: NSLocalizedString("未识别到文本编辑功能：%@", comment: ""), url.lastPathComponent))
                continue
            }
            guard LSRegisterURL(url as CFURL, true) == noErr else {
                messages.append(String(format: NSLocalizedString("无法添加以下应用：%@", comment: ""), editor.name))
                continue
            }
            if !editors.contains(where: { $0.id == editor.id }), !custom.contains(where: { $0.id == editor.id }) {
                custom.append(editor)
            }
            updatedHidden.remove(editor.id)
            didAcceptApplication = true
        }
        if custom != config.customEditors { config.customEditors = custom }
        if updatedHidden != config.hiddenEditors { config.hiddenEditors = updatedHidden }
        if didAcceptApplication { reload() }
        addErrorMessage = messages.isEmpty ? nil : messages.joined(separator: "\n")
    }

    private func remove(_ editor: KnownEditor) {
        let config = SharedConfig.shared
        config.customEditors = config.customEditors.filter { $0.id != editor.id }
        var updatedHidden = config.hiddenEditors
        if updatedHidden.remove(editor.id) != nil {
            config.hiddenEditors = updatedHidden
        }
        if config.preferredEditor == editor.id {
            config.preferredEditor = nil
        }
        reload()
    }
}
