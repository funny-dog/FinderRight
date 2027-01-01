import SwiftUI
import AppKit
import FinderRightKit

// MARK: - 扩展功能

struct FeaturesTab: View {
    @FRState private var badgeOwnershipReclaim: Bool = SharedConfig.shared.badgeOwnershipReclaim
    @FRState private var screenshotScroll: Bool = SharedConfig.shared.screenshotScrollEnabled
    @FRState private var screenshotOCR: Bool = SharedConfig.shared.screenshotOCREnabled
    @FRState private var expanded: String?
    @FRState private var showIndexScopeSheet = false
    @FRState private var showHiddenFilesSheet = false
    @ObservedObject private var globalShortcut = GlobalDirectoryShortcut.shared
    @ObservedObject private var indexService = FileSearchIndexService.shared
    @ObservedObject private var clipboardService = ClipboardHistoryService.shared
    @ObservedObject private var clipboardShortcut = GlobalClipboardShortcut.shared
    @ObservedObject private var screenshotService = ScreenshotService.shared
    @ObservedObject private var fileDialog = FileDialogNavigationService.shared
    @ObservedObject private var quickLookInfoBar = QuickLookInfoBarService.shared

    var body: some View {
        FRPage(title: "扩展功能") {
            VStack(spacing: 10) {
                quickSearchSection
                clipboardSection
                screenshotSection
                enhancementsSection
                quickLookSection
            }
        }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
        .sheet(isPresented: $showIndexScopeSheet) {
            FileSearchScopeSheet(isPresented: $showIndexScopeSheet)
        }
        .sheet(isPresented: $showHiddenFilesSheet) {
            HiddenFilesSheet(isPresented: $showHiddenFilesSheet)
        }
    }

    private func refresh() {
        screenshotService.refreshPermission()
        quickLookInfoBar.refreshPermission()
        indexService.refreshPermissionStatus()
        indexService.refreshRootStatuses()
    }

    private func section<Content: View>(_ key: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        FRCard {
            SettingsGroupHeader(title: key, icon: icon, expanded: expanded == key) {
                expanded = expanded == key ? nil : key
            }
            if expanded == key {
                FRDivider()
                content()
            }
        }
    }

    // MARK: 快速搜索

    private var indexStorageSubtitle: String {
        String(
            format: NSLocalizedString("磁盘快照 %@ · 内存占用 %@", comment: ""),
            DiskUsage.formatted(indexService.snapshotByteCount),
            DiskUsage.formatted(indexService.estimatedMemoryBytes)
        )
    }

    private var indexScopeSummary: String {
        let rootsCount = indexService.configuredRoots.count
        let excludeCount = indexService.indexConfig.excludeRules.count
        let unavailableCount = indexService.unavailableRootCount

        let scopePart: String
        if indexService.indexConfig.isUsingDefaultRoots {
            scopePart = String(format: NSLocalizedString("默认范围（%d 个目录）", comment: ""), rootsCount)
        } else if rootsCount == 0 {
            scopePart = NSLocalizedString("已清空索引范围", comment: "")
        } else {
            scopePart = String(format: NSLocalizedString("已选 %d 个目录", comment: ""), rootsCount)
        }

        var parts = [scopePart]
        if excludeCount > 0 {
            parts.append(String(format: NSLocalizedString("%d 条排除规则", comment: ""), excludeCount))
        }
        if unavailableCount > 0 {
            parts.append(String(format: NSLocalizedString("%d 个暂不可用", comment: ""), unavailableCount))
        }
        return parts.joined(separator: " · ")
    }

    private var quickSearchSection: some View {
        section("快速搜索", icon: "magnifyingglass") {
            FRRow(title: Text("文件名实时索引")) {
                FRSwitch(label: "文件名实时索引", isOn: Binding(
                    get: { indexService.isEnabled },
                    set: { indexService.setEnabled($0) }))
            }

            if indexService.isEnabled || indexService.snapshotByteCount > 0 {
                FRDivider()
                FRRow(title: Text(verbatim: indexService.state.statusText)
                            .foregroundColor(indexService.state.isWatchFailed ? FRTheme.warnText : FRTheme.text),
                      subtitle: Text(verbatim: indexStorageSubtitle)) {
                    HStack(spacing: 8) {
                        if indexService.isEnabled {
                            Button("重新索引") {
                                indexService.rebuildIndex()
                            }
                            .buttonStyle(.frSecondary)
                            .controlSize(.small)
                            .disabled(indexService.state.isBusy)
                        }
                        Button("清除索引") {
                            indexService.clearIndex()
                        }
                        .buttonStyle(.frDestructive)
                        .controlSize(.small)
                    }
                }

                if indexService.state.isWatchFailed {
                    Text("实时监听启动失败，新文件不会自动同步，可点击「重新索引」重试")
                        .font(.system(size: 12))
                        .foregroundColor(FRTheme.warnText)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 10)
                }

                if indexService.isEnabled && !indexService.hasFullDiskAccess {
                    Text("尚未授予「完全磁盘访问」权限，部分目录（如桌面、文稿、下载）可能无法搜到")
                        .font(.system(size: 12))
                        .foregroundColor(FRTheme.warnText)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 10)
                }
            }

            if indexService.isEnabled {
                FRDivider()
                FRRow(
                    title: Text("索引范围与排除规则"),
                    subtitle: Text(verbatim: indexScopeSummary)
                        .foregroundColor(indexService.unavailableRootCount > 0 || indexService.isScopeEmpty ? FRTheme.warnText : FRTheme.mute)
                ) {
                    Button("管理…") {
                        showIndexScopeSheet = true
                    }
                    .buttonStyle(.frSecondary)
                    .controlSize(.small)
                }

                FRDivider()
                FRRow(title: Text("包含隐藏目录内容")) {
                    FRSwitch(label: "包含隐藏目录内容", isOn: Binding(
                        get: { indexService.includeHiddenDirectories },
                        set: { indexService.setIncludeHiddenDirectories($0) }))
                }
            }

            FRDivider()

            FRRow(title: Text("同层常用优先"), subtitle: Text("根据最近打开或定位的次数调整排序，仅保存在本机。")) {
                Button("清空常用排序记录") {
                    SharedConfig.shared.quickSearchUsage.clear()
                    QuickSearchHomeCache.shared.prewarm()
                    ClipboardToast.show(message: NSLocalizedString("已清空常用排序记录", comment: ""), style: .success)
                }
                .buttonStyle(.frDestructive)
                .controlSize(.small)
            }

            FRDivider()

            FRRow(title: Text("快速搜索全局快捷键"),
                  subtitle: Text("可能覆盖其他应用的快捷键。")) {
                FRSwitch(label: "快速搜索快捷键全局生效", isOn: Binding(
                    get: { globalShortcut.isEnabled },
                    set: { setGlobalShortcut($0) }))
            }
            if let message = globalShortcut.errorMessage {
                Text(message)
                    .font(.system(size: 12))
                    .foregroundColor(FRTheme.warnText)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
            }
        }
    }

    // MARK: 访达增强

    private var enhancementsSection: some View {
        section("访达增强", icon: "macwindow") {
            FRRow(title: Text("文件对话框增强"),
                  subtitle: Text("在系统打开和保存窗口旁显示访达窗口与常用目录，并内置快速搜索定位目录或文件。")) {
                FRSwitch(label: "文件对话框增强", isOn: Binding(
                    get: { fileDialog.isEnabled },
                    set: { fileDialog.setEnabled($0) }
                ))
            }
            if fileDialog.isEnabled && !quickLookInfoBar.hasAccessibilityAccess {
                accessibilityPrompt
            }
            FRDivider()

            // 其他访达扩展（如 Keka、Pearcleaner）可能占用角标显示权，导致剪切角标不显示。开启后，仅当所在目录有已剪切的文件时，FinderRight 才会短暂重启这些扩展以取回显示权（每次访达启动至多一次）。
            FRRow(title: Text("自动解决剪切角标冲突"), subtitle: Text("开启后可能隐藏网盘等扩展的同步角标。")) {
                FRSwitch(label: "自动解决角标冲突", isOn: Binding(
                    get: { badgeOwnershipReclaim },
                    set: { newValue in
                        badgeOwnershipReclaim = newValue
                        SharedConfig.shared.badgeOwnershipReclaim = newValue
                    }
                ))
            }

            FRDivider()

            FRRow(title: Text("管理已隐藏文件")) {
                Button("管理…") {
                    showHiddenFilesSheet = true
                }
                .buttonStyle(.frSecondary)
                .controlSize(.small)
            }
        }
    }

    private func setGlobalShortcut(_ enabled: Bool) {
        globalShortcut.setEnabled(enabled)
        if !enabled || SharedConfig.shared.shortcut(forActionId: FinderKeyTakeover.goToDirectoryActionId) != nil {
            refreshGlobalShortcut()
        }
    }

    private func refreshGlobalShortcut() {
        FinderShortcutInterceptor.shared.refresh()
        if ServiceShortcutSync.run() { NSUpdateDynamicServices() }
    }

    // MARK: 剪贴板

    private var clipboardSection: some View {
        section("剪贴板", icon: "clipboard") {
            FRRow(title: Text("启用剪贴板"),
                  subtitle: Text("关闭后清空本机记录。")) {
                FRSwitch(label: "启用剪贴板", isOn: Binding(
                    get: { clipboardService.isEnabled },
                    set: { clipboardService.setEnabled($0) }))
            }

            if clipboardService.isEnabled {
                FRDivider()
                FRRow(title: Text("记录密码等敏感内容")) {
                    FRSwitch(label: "记录密码等敏感内容", isOn: Binding(
                        get: { clipboardService.recordSensitive },
                        set: { clipboardService.setRecordSensitive($0) }))
                }
            }

            if let message = clipboardShortcut.errorMessage {
                FRDivider()
                Text(verbatim: message)
                    .font(.system(size: 12))
                    .foregroundColor(FRTheme.warnText)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
            }
        }
    }

    // MARK: 截图

    private var screenshotSection: some View {
        section("截图", icon: "camera.viewfinder") {
            FRRow(title: Text("启用截图")) {
                FRSwitch(label: "启用截图", isOn: Binding(
                    get: { screenshotService.isEnabled },
                    set: { screenshotService.setEnabled($0) }))
            }

            if screenshotService.isEnabled {
                FRDivider()
                FRRow(title: Text("截图方式")) {
                    FRSegmentedPicker(
                        label: "截图方式",
                        selection: Binding(
                            get: { screenshotService.mode },
                            set: { screenshotService.setMode($0) }
                        ),
                        ScreenshotMode.allCases,
                        titleKey: \.titleKey
                    )
                }

                if screenshotService.mode == .snapshot {
                    FRDivider()
                    FRRow(title: Text("滚动长截图"),
                          subtitle: Text("需辅助功能权限")) {
                        FRSwitch(label: "滚动长截图", isOn: Binding(
                            get: { screenshotScroll },
                            set: { screenshotScroll = $0; SharedConfig.shared.screenshotScrollEnabled = $0 }))
                    }
                    FRDivider()
                    FRRow(title: Text("复制文字"),
                          subtitle: Text("本地识别选区文字并复制")) {
                        FRSwitch(label: "复制文字", isOn: Binding(
                            get: { screenshotOCR },
                            set: { screenshotOCR = $0; SharedConfig.shared.screenshotOCREnabled = $0 }))
                    }
                }

                if screenshotService.mode == .snapshot && !screenshotService.hasScreenCaptureAccess {
                    FRDivider()
                    FRRow(title: Text("需要「屏幕录制」权限")) {
                        HStack(spacing: 8) {
                            Button("重新检测") { screenshotService.refreshPermission() }
                                .buttonStyle(.frSecondary)
                            Button("授权屏幕录制…") { screenshotService.requestScreenCapturePermission() }
                                .buttonStyle(.frPrimary)
                        }
                    }
                }
            }

            if let message = screenshotService.errorMessage {
                FRDivider()
                Text(verbatim: message)
                    .font(.system(size: 12))
                    .foregroundColor(FRTheme.warnText)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
            }
        }
    }

    @ViewBuilder private var accessibilityPrompt: some View {
        FRDivider()
        FRRow(title: Text("需要「辅助功能」权限")) {
            HStack(spacing: 8) {
                Button("重新检测") { quickLookInfoBar.refreshPermission() }
                    .buttonStyle(.frSecondary)
                Button("授权辅助功能…") { quickLookInfoBar.requestAccessibilityPermission() }
                    .buttonStyle(.frPrimary)
            }
        }
    }

    // MARK: 快速查看

    private var quickLookSection: some View {
        section("快速查看", icon: "eye") {
            PreviewExtensionToggle(
                identifier: PreviewExtensionManager.identifier,
                title: Text("预览增强"),
                subtitle: Text("文件夹、压缩包与更多文本格式"),
                switchLabel: "预览增强"
            )
            FRDivider()
            PreviewExtensionToggle(
                identifier: PreviewExtensionManager.markdownIdentifier,
                title: Text("Markdown 渲染"),
                switchLabel: "Markdown 渲染",
                checksMarkdownConflicts: true
            )
            FRDivider()
            FRRow(
                title: Text("预览悬浮信息条"),
                subtitle: Text("在访达空格预览旁显示修改时间、大小与尺寸，需辅助功能权限")
            ) {
                FRSwitch(label: "预览悬浮信息条", isOn: Binding(
                    get: { quickLookInfoBar.isEnabled },
                    set: { quickLookInfoBar.setEnabled($0) }
                ))
            }
            if quickLookInfoBar.isEnabled && !quickLookInfoBar.hasAccessibilityAccess {
                accessibilityPrompt
            }
        }
    }

}

/// 扩展功能页中的 Quick Look 开关，直接读取与修改系统的扩展选举。
/// 文件预览与 Markdown 预览是两个独立扩展，各自一行开关。
private struct PreviewExtensionToggle: View {
    let identifier: String
    let title: Text
    var subtitle: Text? = nil
    let switchLabel: LocalizedStringKey
    var checksMarkdownConflicts = false

    @FRState private var enabled: Bool? = nil
    @FRState private var busy = false
    @FRState private var errorMessage: String? = nil
    @FRState private var hasConflict = false

    var body: some View {
        VStack(spacing: 0) {
            FRRow(title: title, subtitle: subtitle) {
                HStack(spacing: 8) {
                    if busy {
                        FRWorkingText(Text("更新中…"))
                            .font(.system(size: 11.5, weight: .medium))
                            .accessibilityLabel(Text("正在更新预览设置"))
                    }
                    FRSwitch(label: switchLabel, isOn: Binding(
                        get: { enabled ?? false },
                        set: { update(to: $0) }
                    ))
                    .disabled(busy || enabled == nil)
                }
            }
            if let errorMessage {
                FRDivider()
                HStack(spacing: 8) {
                    Text(verbatim: errorMessage)
                        .font(.system(size: 12))
                        .foregroundColor(FRTheme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("重新检测") { update() }
                        .buttonStyle(.frSecondary)
                        .disabled(busy)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            if enabled == true, hasConflict {
                FRDivider()
                Text("检测到其他 Markdown 预览扩展，系统可能优先使用")
                    .font(.system(size: 12))
                    .foregroundColor(FRTheme.mute)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
            }
        }
        .onAppear { update() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in update() }
    }

    private func update(to desired: Bool? = nil) {
        guard !busy else { return }
        busy = true
        errorMessage = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                if let desired { try PreviewExtensionManager.setEnabled(desired, identifier: identifier) }
                return try PreviewExtensionManager.isEnabled(identifier)
            }
            let conflict = checksMarkdownConflicts && !PreviewExtensionManager.markdownConflicts().isEmpty
            DispatchQueue.main.async {
                busy = false
                hasConflict = conflict
                switch result {
                case .success(let value):
                    enabled = value
                    QuickLookInfoBarService.shared.refreshExtensionStates()
                case .failure(let error):
                    enabled = nil
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}
