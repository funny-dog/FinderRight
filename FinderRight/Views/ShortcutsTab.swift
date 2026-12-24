import SwiftUI
import AppKit
import FinderRightKit

// MARK: - 快捷键 Tab

struct ShortcutsTab: View {
    @Environment(\.frSimple) private var simple

    private var actions: [(id: String, name: String, icon: String)] {
        let regular: [(id: String, name: String, icon: String)] = [
            ("shortcut.undo",         "撤销",           "arrow.uturn.backward"),
            ("shortcut.newFile",      "新建文件",       "doc.badge.plus"),
            ("shortcut.copyPath",     "复制路径",       "link"),
            ("shortcut.copyFileName", "复制文件名",     "character.cursor.ibeam"),
            ("shortcut.copyFileContent", "复制文件内容", "doc.plaintext"),
            ("shortcut.copyAdaptiveLink", "复制适应性链接", "link.circle"),
            ("shortcut.goToDirectory", "快速搜索…",     "magnifyingglass"),
            ("shortcut.openTerminal", "打开终端",       "terminal"),
            ("shortcut.openEditor",   "打开编辑器",     "curlybraces"),
            ("shortcut.cut",          "剪切",           "scissors"),
            ("shortcut.paste",        "粘贴",           "doc.on.clipboard"),
            ("shortcut.print",        "打印",           "printer"),
            ("shortcut.compress",     "压缩为 ZIP",     "doc.zipper"),
            ("shortcut.decompress",   "解压到当前目录", "shippingbox.and.arrow.backward"),
            ("shortcut.toggleHidden", "切换隐藏文件",   "eye"),
        ]
        return regular + (SharedConfig.shared.developerToolsEnabled ? [
            ("shortcut.copyProjectRelativePath", "复制项目相对路径", "point.topleft.down.curvedto.point.bottomright.up"),
            ("shortcut.copyDirectoryTree", "复制目录树", "list.bullet.indent")
        ] : [])
    }

    private let clipboardAction = (id: FinderKeyTakeover.clipboardActionId, name: "剪贴板", icon: "doc.on.clipboard")
    private let screenshotAction = (id: FinderKeyTakeover.screenshotActionId, name: "截图", icon: "camera.viewfinder")

    private var allShortcutActions: [(id: String, name: String, icon: String)] {
        actions + [clipboardAction, screenshotAction]
    }

    @FRState private var recordingConflict: (actionId: String, message: String)?
    /// 服务快捷键已写入系统，但运行中的访达要重启才会读取
    @FRState private var needsFinderRestart = ServiceShortcutSync.finderNeedsRelaunch
    /// 授权后所有快捷键由按键拦截处理；未授权时剪切 / 粘贴不可用，其他行退回服务快捷键
    @FRState private var hasAccessibility = AccessibilityChecker.check()
    @FRState private var adaptiveLinkEnabled = SharedConfig.shared.isActionEnabled(MenuFeatureCatalog.copyAdaptiveLink)
    @FRState private var printEnabled = SharedConfig.shared.isActionEnabled(MenuFeatureCatalog.print)
    @FRState private var shortcuts: [String: ActionShortcut] = SharedConfig.shared.shortcuts
    /// 全局仅允许同时录制一行快捷键，避免多行同时处于录制态
    @FRState private var recordingActionId: String?
    @FRState private var recordingMonitor: Any?
    @ObservedObject private var globalShortcut = GlobalDirectoryShortcut.shared
    @ObservedObject private var clipboardService = ClipboardHistoryService.shared
    @ObservedObject private var clipboardShortcut = GlobalClipboardShortcut.shared
    @ObservedObject private var screenshotService = ScreenshotService.shared

    private var clipboardShortcutSubtitle: String {
        if !clipboardService.isEnabled {
            return NSLocalizedString("需先在「扩展功能 → 剪贴板」中开启", comment: "")
        }
        if let error = clipboardShortcut.errorMessage {
            return error
        }
        return NSLocalizedString("全局可用，任意应用唤起剪贴板", comment: "")
    }

    private var screenshotShortcutSubtitle: String {
        if !screenshotService.isEnabled {
            return NSLocalizedString("需先在「扩展功能 → 截图」中开启", comment: "")
        }
        if let error = screenshotService.errorMessage {
            return error
        }
        if screenshotService.mode == .snapshot {
            if !screenshotService.hasScreenCaptureAccess {
                return NSLocalizedString("需先在「扩展功能 → 截图」中授权屏幕录制", comment: "")
            }
            return NSLocalizedString("全局可用，任意应用定格框选截图", comment: "")
        }
        return NSLocalizedString("全局可用，任意应用唤起系统截图", comment: "")
    }

    var body: some View {
        FRPage(title: "快捷键") {
            FRSection {
                HStack {
                    FRCaption("访达快捷键")
                    Spacer()
                    Button("恢复默认…") { confirmRestoreDefaults() }
                        .buttonStyle(.frLink)
                        .padding(.trailing, 4)
                }
            } content: {
                if !hasAccessibility {
                    HStack(alignment: .center, spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(FRTheme.warnText)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("快捷键需要「辅助功能」权限")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(FRTheme.text)
                            Text("授权后立即生效且支持剪切/粘贴；未授权需重启访达。")
                                .font(.system(size: 12))
                                .foregroundColor(FRTheme.mute)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Spacer(minLength: 8)

                        HStack(spacing: 8) {
                            Button("前往设置") {
                                SettingsNavigation.shared.selectedTab = .permissions
                            }
                            .buttonStyle(.frSecondary)
                            Button("授权辅助功能…") { requestAccessibility() }
                                .buttonStyle(.frPrimary)
                        }
                    }
                    .padding(.horizontal, simple ? 14 : 16)
                    .padding(.vertical, simple ? 8 : 12)
                    .background(
                        RoundedRectangle(cornerRadius: simple ? 10 : 12, style: .continuous)
                            .fill(FRTheme.warnBackground)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: simple ? 10 : 12, style: .continuous)
                            .strokeBorder(FRTheme.warnText.opacity(0.25), lineWidth: 1)
                    )
                }

                // 授权后按键拦截立即生效，不用重启；只有退回服务快捷键时才需要
                if needsFinderRestart && !hasAccessibility {
                    FRCard {
                        FRRow(title: Text("重启访达后新快捷键生效"),
                              subtitle: Text("会关闭访达窗口。"),
                              keepsSubtitle: true) {
                            Button("重启访达") {
                                FinderRelauncher.relaunch()
                                needsFinderRestart = false
                            }
                            .buttonStyle(.frPrimary)
                        }
                    }
                }

                FRCard {
                    ForEach(Array(actions.enumerated()), id: \.element.id) { index, action in
                        if index > 0 { FRDivider() }
                        ShortcutCell(actionId: action.id,
                                     actionName: action.name,
                                     actionIcon: action.icon,
                                     shortcut: shortcuts[action.id],
                                     isRecording: recordingActionId == action.id,
                                     interceptorAvailable: interceptorAvailable(for: action.id),
                                     subtitleOverride: subtitleOverride(for: action.id),
                                     conflictHint: recordingConflict?.actionId == action.id ? recordingConflict?.message : nil,
                                     onToggleRecording: { toggleRecording(for: action.id) },
                                     onClear: { clearShortcut(for: action.id) })
                    }
                }

                FRFootnote(Text("Delete 清除，Esc 取消。"))
            }

            FRSection("全局快捷键") {
                FRCard {
                    ShortcutCell(actionId: clipboardAction.id,
                                 actionName: clipboardAction.name,
                                 actionIcon: clipboardAction.icon,
                                 shortcut: shortcuts[clipboardAction.id],
                                 isRecording: recordingActionId == clipboardAction.id,
                                 interceptorAvailable: true,
                                 subtitleOverride: clipboardShortcutSubtitle,
                                 subtitleIsWarning: clipboardService.isEnabled && clipboardShortcut.errorMessage != nil,
                                 conflictHint: recordingConflict?.actionId == clipboardAction.id ? recordingConflict?.message : nil,
                                 onToggleRecording: { toggleRecording(for: clipboardAction.id) },
                                 onClear: { clearShortcut(for: clipboardAction.id) })

                    FRDivider()

                    ShortcutCell(actionId: screenshotAction.id,
                                 actionName: screenshotAction.name,
                                 actionIcon: screenshotAction.icon,
                                 shortcut: shortcuts[screenshotAction.id],
                                 isRecording: recordingActionId == screenshotAction.id,
                                 interceptorAvailable: true,
                                 subtitleOverride: screenshotShortcutSubtitle,
                                 subtitleIsWarning: screenshotService.isEnabled
                                     && (screenshotService.errorMessage != nil
                                         || (screenshotService.mode == .snapshot && !screenshotService.hasScreenCaptureAccess)),
                                 conflictHint: recordingConflict?.actionId == screenshotAction.id ? recordingConflict?.message : nil,
                                 onToggleRecording: { toggleRecording(for: screenshotAction.id) },
                                 onClear: { clearShortcut(for: screenshotAction.id) })
                }

            }
        }
        .onAppear {
            SharedConfig.shared.reload()
            shortcuts = SharedConfig.shared.shortcuts
            adaptiveLinkEnabled = SharedConfig.shared.isActionEnabled(MenuFeatureCatalog.copyAdaptiveLink)
            printEnabled = SharedConfig.shared.isActionEnabled(MenuFeatureCatalog.print)
            needsFinderRestart = ServiceShortcutSync.finderNeedsRelaunch
            hasAccessibility = AccessibilityChecker.check()
            screenshotService.refreshPermission()
        }
        .onDisappear {
            stopRecording()
        }
        .onChange(of: SettingsPresentation.shared.isCompact) { compact in
            if compact {
                stopRecording()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            stopRecording()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willBeginSheetNotification)) { _ in
            stopRecording()
        }
        // 从系统设置授权后切回本 App 时刷新提示
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            hasAccessibility = AccessibilityChecker.check()
            screenshotService.refreshPermission()
        }
    }

    private func subtitleOverride(for actionId: String) -> String? {
        if actionId == FinderKeyTakeover.copyAdaptiveLinkActionId && !adaptiveLinkEnabled {
            return NSLocalizedString("需先在「右键菜单」中开启", comment: "")
        }
        if actionId == FinderKeyTakeover.printActionId && !printEnabled {
            return NSLocalizedString("需先在「右键菜单」中开启", comment: "")
        }
        return nil
    }

    private func interceptorAvailable(for actionId: String) -> Bool {
        if actionId == clipboardAction.id || actionId == screenshotAction.id {
            return true
        }
        return hasAccessibility || (actionId == FinderKeyTakeover.goToDirectoryActionId && globalShortcut.isEnabled)
    }

    private func toggleRecording(for actionId: String) {
        if recordingActionId == actionId {
            stopRecording()
            return
        }
        startRecording(for: actionId)
    }

    private func startRecording(for actionId: String) {
        stopRecording()
        recordingConflict = nil
        recordingActionId = actionId
        SettingsNavigation.shared.isRecordingShortcut = true
        GlobalDirectoryShortcut.shared.setRecording(true)
        GlobalClipboardShortcut.shared.setRecording(true)
        ScreenshotService.shared.setRecording(true)
        recordingMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let targetId = self.recordingActionId else { return event }
            if event.keyCode == 53 {
                self.stopRecording()
            } else if event.keyCode == 51 || event.keyCode == 117 {
                self.finishRecording(nil, for: targetId)
            } else {
                let cleanMods = event.modifierFlags.intersection([.command, .option, .shift, .control])
                let keyFromCode = FinderKeyTakeover.functionKeyCharacter(forKeyCode: Int(event.keyCode))
                let rawChars = keyFromCode ?? event.charactersIgnoringModifiers?.lowercased()
                guard let chars = rawChars, !chars.isEmpty else { return nil }
                let hasPrimaryModifier = !cleanMods.intersection([.command, .option, .control]).isEmpty
                let allowFunctionKey = self.interceptorAvailable(for: targetId) && FinderKeyTakeover.isFunctionKey(chars)
                guard hasPrimaryModifier || allowFunctionKey else { return nil }
                self.finishRecording(ActionShortcut(key: chars, modifiers: Int(cleanMods.rawValue)), for: targetId)
            }
            return nil
        }
    }

    private func stopRecording() {
        recordingActionId = nil
        recordingConflict = nil
        SettingsNavigation.shared.isRecordingShortcut = false
        if let monitor = recordingMonitor {
            NSEvent.removeMonitor(monitor)
            recordingMonitor = nil
            GlobalDirectoryShortcut.shared.setRecording(false)
            GlobalClipboardShortcut.shared.setRecording(false)
            ScreenshotService.shared.setRecording(false)
        }
    }

    private func clearShortcut(for actionId: String) {
        stopRecording()
        finishRecording(nil, for: actionId)
    }

    private func finishRecording(_ newShortcut: ActionShortcut?, for actionId: String) {
        if let candidate = newShortcut {
            let available = interceptorAvailable(for: actionId)
            // 已授权：按键拦截抢在访达之前处理，只拦系统全局快捷键；未授权：除剪切 / 粘贴外退回服务快捷键，照旧拦截
            if let reserved = FinderKeyTakeover.recordingConflict(for: candidate, actionId: actionId,
                                                                   interceptorAvailable: available) {
                var message: String
                switch reserved.kind {
                case .system:
                    message = String(format: NSLocalizedString("该快捷键已被系统「%@」占用，请换一个组合", comment: ""),
                                     NSLocalizedString(reserved.name, comment: ""))
                case .finderMenu:
                    message = String(format: NSLocalizedString("该快捷键是访达自带的「%@」，访达会优先响应，请换一个组合（例如加上 ⌃）", comment: ""),
                                     NSLocalizedString(reserved.name, comment: ""))
                case .textEditing:
                    message = String(format: NSLocalizedString("该快捷键是系统文本编辑按键（%@），访达会先拿去处理，请换一个组合（例如 ⌃⌘ 组合）", comment: ""),
                                     reserved.name)
                }
                if !reserved.isSystem {
                    message += " " + NSLocalizedString("授权「辅助功能」后可以使用这个组合。", comment: "")
                }
                recordingConflict = (actionId, message)
                return
            }
            for other in allShortcutActions where other.id != actionId {
                if let existing = shortcuts[other.id],
                   existing.key.lowercased() == candidate.key.lowercased(),
                   existing.modifiers == candidate.modifiers {
                    let otherTitle = NSLocalizedString(other.name, comment: "")
                    let msg = String(format: NSLocalizedString("该快捷键已被「%@」占用", comment: ""), otherTitle)
                    recordingConflict = (actionId, msg)
                    return
                }
            }
        }
        recordingConflict = nil
        SharedConfig.shared.setShortcut(newShortcut, forActionId: actionId)
        shortcuts = SharedConfig.shared.shortcuts
        stopRecording()
        shortcutChanged(actionId: actionId)
    }

    /// 系统弹窗会把 FinderRight 加进辅助功能列表；再打开设置页，用户只需打开开关
    private func requestAccessibility() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        NSWorkspace.shared.open(PrivacySettingsURL.accessibility)
    }

    private func confirmRestoreDefaults() {
        stopRecording()
        let dialog = FRDialog(
            title: NSLocalizedString("恢复默认快捷键？", comment: ""),
            message: NSLocalizedString("你设置的快捷键会被替换为默认组合，没有默认组合的会被清空。", comment: ""),
            symbol: "arrow.counterclockwise", tone: .warning,
            buttons: [NSLocalizedString("恢复默认", comment: ""), NSLocalizedString("取消", comment: "")])
        dialog.present { if $0 == 0 { restoreDefaults() } }
    }

    /// 全部换成默认快捷键，并刷新各行、按键拦截与服务快捷键
    private func restoreDefaults() {
        stopRecording()
        FinderShortcutInterceptor.restoreDefaultShortcuts()
        shortcuts = SharedConfig.shared.shortcuts
        FinderShortcutInterceptor.shared.refresh()
        guard ServiceShortcutSync.run() else { return }
        NSUpdateDynamicServices()
        needsFinderRestart = true
    }

    /// 按键拦截立即生效；其余行同时同步为系统服务快捷键（未授权时的回退），有变化时记下需重启访达
    private func shortcutChanged(actionId: String) {
        FinderShortcutInterceptor.shared.refresh()
        guard ServiceShortcutSync.run() else { return }
        NSUpdateDynamicServices()
        if ServiceShortcuts.syncsShortcut(actionId: actionId) { needsFinderRestart = true }
    }
}

// MARK: - 单行快捷键录制组件

struct ShortcutCell: View {
    let actionId: String
    let actionName: String
    let actionIcon: String
    let shortcut: ActionShortcut?
    let isRecording: Bool
    /// 已授权「辅助功能」：所有行由按键拦截处理
    let interceptorAvailable: Bool
    var subtitleOverride: String? = nil
    var subtitleIsWarning: Bool = false
    var conflictHint: String? = nil
    let onToggleRecording: () -> Void
    let onClear: () -> Void

    @FRState private var isHoveringKey = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.frSimple) private var simple

    private var hasSecondLine: Bool {
        if conflictHint != nil { return true }
        if (actionId == FinderKeyTakeover.copyAdaptiveLinkActionId || actionId == FinderKeyTakeover.printActionId),
           subtitleOverride != nil {
            return true
        }
        if shortcut.flatMap({
            FinderKeyTakeover.recordingConflict(for: $0, actionId: actionId, interceptorAvailable: interceptorAvailable)
        }) != nil {
            return true
        }
        if actionId == FinderKeyTakeover.toggleHiddenActionId && !interceptorAvailable {
            return true
        }
        return subtitleOverride != nil
    }

    var body: some View {
        HStack(spacing: 12) {
            if !simple { FRIconChip(systemName: actionIcon, size: 30, style: .subtle) }

            VStack(alignment: .leading, spacing: 2) {
                Text(LocalizedStringKey(actionName))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(FRTheme.text)
                if let conflictHint {
                    Label {
                        Text(verbatim: conflictHint)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle")
                    }
                    .font(.system(size: 12))
                    .foregroundColor(FRTheme.warnText)
                    .fixedSize(horizontal: false, vertical: true)
                } else if (actionId == FinderKeyTakeover.copyAdaptiveLinkActionId || actionId == FinderKeyTakeover.printActionId),
                   let subtitleOverride {
                    Text(verbatim: subtitleOverride)
                        .font(.system(size: 12))
                        .foregroundColor(subtitleIsWarning ? FRTheme.warnText : FRTheme.mute)
                } else if let reserved = shortcut.flatMap({
                    FinderKeyTakeover.recordingConflict(for: $0, actionId: actionId, interceptorAvailable: interceptorAvailable)
                }) {
                    // 系统全局快捷键永远轮不到；访达 / 文本编辑组合在未授权（退回服务快捷键）时由访达或系统响应
                    Group {
                        switch reserved.kind {
                        case .system:
                            Text(String(format: NSLocalizedString("与系统「%@」冲突，不会生效，请重新录制", comment: ""),
                                        NSLocalizedString(reserved.name, comment: "")))
                        case .textEditing:
                            Text(String(format: NSLocalizedString("未授权「辅助功能」时被系统文本编辑按键（%@）占用", comment: ""),
                                        reserved.name))
                        case .finderMenu:
                            Text(String(format: NSLocalizedString("未授权「辅助功能」时由访达自带的「%@」响应", comment: ""),
                                        NSLocalizedString(reserved.name, comment: "")))
                        }
                    }
                    .font(.system(size: 12))
                    .foregroundColor(FRTheme.warnText)
                } else if actionId == FinderKeyTakeover.toggleHiddenActionId && !interceptorAvailable {
                    Text("需辅助功能权限，否则仅右键展开时生效")
                        .font(.system(size: 12))
                        .foregroundColor(FRTheme.mute)
                } else if let subtitleOverride {
                    Text(verbatim: subtitleOverride)
                        .font(.system(size: 12))
                        .foregroundColor(subtitleIsWarning ? FRTheme.warnText : FRTheme.mute)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button(action: onToggleRecording) {
                Group {
                    if isRecording {
                        Text("按下快捷键…")
                            .foregroundColor(FRTheme.accentText)
                    } else if let s = shortcut {
                        Text(displayString(s))
                            .fontWeight(.semibold)
                            .foregroundColor(FRTheme.text)
                    } else {
                        Text("未设置")
                            .foregroundColor(FRTheme.mute)
                    }
                }
                .font(.system(size: 12, design: .monospaced))
                .padding(.horizontal, 10)
                .padding(.vertical, simple ? 3 : 5)
                .frame(minWidth: simple ? 78 : 84, minHeight: simple ? 24 : nil)
                .background(
                    RoundedRectangle(cornerRadius: simple ? 12 : 8, style: .continuous)
                        .fill(isRecording ? FRTheme.selection : (isHoveringKey ? FRTheme.dropdownHoverFill : FRTheme.field))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: simple ? 12 : 8, style: .continuous)
                        .strokeBorder(
                            isRecording ? FRTheme.accentText : (isHoveringKey ? FRTheme.accentText.opacity(0.35) : FRTheme.fieldBorder),
                            lineWidth: 1
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: simple ? 12 : 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { isHoveringKey = $0 }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: isRecording)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHoveringKey)

            let canClear = shortcut != nil && !isRecording
            FRIconButton(systemName: "xmark", help: "清除", isDestructive: true, action: onClear)
                .opacity(canClear ? 1 : 0)
                .allowsHitTesting(canClear)
                .accessibilityHidden(!canClear)
        }
        .padding(.horizontal, simple ? 14 : 16)
        .padding(.vertical, simple ? 5 : 10)
        .frame(minHeight: simple ? (hasSecondLine ? 52 : 38) : nil)
    }

    private func displayString(_ s: ActionShortcut) -> String {
        let flags = NSEvent.ModifierFlags(rawValue: UInt(s.modifiers))
        var r = ""
        if flags.contains(.control) { r += "⌃" }
        if flags.contains(.option)  { r += "⌥" }
        if flags.contains(.shift)   { r += "⇧" }
        if flags.contains(.command) { r += "⌘" }
        r += FinderKeyTakeover.displayKeyName(for: s.key)
        return r
    }
}

// MARK: - 服务快捷键同步

enum ServiceShortcutSync {
    static let showsServicesMenuKey = "showServicesMenu"
    static let defaultShowsServicesMenu = false
    /// 最近一次真正改写 pbs 的时间；访达早于它启动就说明还没读到新快捷键
    private static let syncedAtKey = "serviceShortcutsSyncedAt"

    /// 同步服务快捷键及菜单显示状态（默认在「服务」中隐藏），返回是否有变化。
    @discardableResult
    static func run() -> Bool {
        var shortcuts = SharedConfig.shared.shortcuts
        if SharedConfig.shared.globalOpenPathShortcut {
            // 全局热键独占入口，移除服务回退，避免同一组合触发两次。
            shortcuts.removeValue(forKey: FinderKeyTakeover.goToDirectoryActionId)
        }
        let showsMenu = (UserDefaults.standard.object(forKey: showsServicesMenuKey) as? Bool) ?? defaultShowsServicesMenu
        var gatedVisibility: [String: Bool] = [:]
        for id in MenuFeatureCatalog.shortcutGatedFeatureIds {
            let enabled = SharedConfig.shared.isActionEnabled(id)
            if !enabled { shortcuts.removeValue(forKey: id.replacingOccurrences(of: "feature.", with: "shortcut.")) }
            for service in MenuFeatureCatalog.feature(forId: id)?.serviceDeclarations ?? [] {
                gatedVisibility[service.message] = enabled && showsMenu
            }
        }
        guard let bundleId = Bundle.main.bundleIdentifier,
              ServiceShortcuts.sync(
                shortcuts: shortcuts, bundleId: bundleId,
                services: Bundle.main.object(forInfoDictionaryKey: "NSServices") as? [[String: Any]] ?? [],
                showsInServicesMenu: showsMenu,
                serviceVisibility: gatedVisibility
              ) else { return false }
        UserDefaults.standard.set(Date(), forKey: syncedAtKey)
        return true
    }

    /// 访达是否在最近一次同步之前启动（需要重启才能用上新快捷键）
    static var finderNeedsRelaunch: Bool {
        guard let syncedAt = UserDefaults.standard.object(forKey: syncedAtKey) as? Date,
              let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first,
              let started = processStartDate(pid: finder.processIdentifier) else { return false }
        return started < syncedAt
    }

    /// 访达由 launchd 拉起，NSRunningApplication.launchDate 为 nil，改从内核读进程启动时间
    private static func processStartDate(pid: pid_t) -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let tv = info.kp_proc.p_starttime
        return Date(timeIntervalSince1970: TimeInterval(tv.tv_sec) + TimeInterval(tv.tv_usec) / 1_000_000)
    }
}
