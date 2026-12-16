import AppKit
import Foundation
import SwiftUI
import FinderRightKit

// MARK: - 权限引导非激活浮窗面板

final class PermissionGuidePanel: NSPanel {
    var onCancelKey: (() -> Void)?

    override func cancelOperation(_ sender: Any?) {
        onCancelKey?()
    }
}

/// 浮窗顶部显式拖动条：只在空白标题栏区移动浮窗，避免干扰下方真实 App 图标的文件拖拽。
final class PermissionGuideDragBar: NSView {
    override var isOpaque: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}

// MARK: - 权限引导控制器（全 App 唯一短期会话）

/// 统一管理「完全磁盘访问」「辅助功能」与「访达扩展」的短期授权引导、小型非激活拖拽浮窗与串行后台实时检测。
///
/// - 全 App 同一时刻最多只有一份活动引导和一组串行检测任务；
/// - 不接入 `TransientWindowManager`，不调用 `NSApp.activate`，不改变 Dock 图标或主窗口关闭行为；
/// - 拖拽期间绝不销毁拖拽源或面板；授权真正生效后仅同步一次关联子系统状态并按规则推进首次引导（最多一步）。
final class PermissionGuideController: NSObject, ObservableObject, NSWindowDelegate {

    static let shared = PermissionGuideController()
    static let panelSize = CGSize(width: 320, height: 326)
    private static let pollingTimeout: TimeInterval = 90
    private static let advanceDelay: TimeInterval = 0.85

    @Published private(set) var activeSession: PermissionGuideSession?
    @Published private(set) var appDragValidation: AppBundleDragTarget.Validation
    @Published private(set) var grantedStates: [PermissionKind: Bool]
    @Published private(set) var isDraggingApp: Bool = false
    @Published private(set) var onboardingAdvanceRequest: (token: UInt64, fromStep: Int)?

    private var stateMachine = PermissionGuideStateMachine()
    private let checkQueue = DispatchQueue(label: "com.finderright.app.permissionGuide.check", qos: .utility)

    private var panel: PermissionGuidePanel?
    private weak var hostWindow: NSWindow?
    private var currentOnboardingStep: Int?
    private var nextAdvanceToken: UInt64 = 0

    private var scheduledPollWork: DispatchWorkItem?
    private var pendingAdvanceWork: DispatchWorkItem?
    private var pendingCloseAfterDrag = false
    private var pendingAutoCloseWork: DispatchWorkItem?
    private var isCheckingInFlight = false

    private override init() {
        self.appDragValidation = AppBundleDragTarget.validate(bundleURL: Bundle.main.bundleURL)
        self.grantedStates = [
            .finderExtension: FinderExtensionChecker.fastCheck,
            .fullDiskAccess: FullDiskAccessChecker.check(),
            .accessibility: AccessibilityChecker.check(),
        ]
        super.init()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWindowWillClose(_:)),
            name: NSWindow.willCloseNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppWillTerminate),
            name: NSApplication.willTerminateNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - 首次引导步骤注册

    func attachOnboarding(currentStep: Int) {
        self.currentOnboardingStep = currentStep
    }

    func consumeOnboardingAdvanceRequest(token: UInt64) {
        if onboardingAdvanceRequest?.token == token {
            onboardingAdvanceRequest = nil
        }
    }

    func onboardingStepDidChange(to newStep: Int) {
        self.currentOnboardingStep = newStep
        if stateMachine.handleOnboardingStepChanged(to: newStep) {
            stopPollingAndDelayedTasks()
            syncPublishedSession()
            closePanelSafely()
        }
    }

    // MARK: - 状态刷新（进入页面 / 重新激活 / 手动点击「重新检测」）

    func refreshStatus(for kind: PermissionKind, userInitiatedRecheck: Bool = false) {
        if kind == .fullDiskAccess || kind == .accessibility {
            appDragValidation = AppBundleDragTarget.validate(bundleURL: Bundle.main.bundleURL)
        }
        let sessionId = stateMachine.activeSession?.kind == kind ? stateMachine.activeSession?.id : nil
        runSingleCheck(kind: kind) { [weak self] granted in
            guard let self else { return }
            let previous = self.grantedStates[kind] ?? false
            self.grantedStates[kind] = granted
            if granted && !previous {
                self.syncSubsystemOnce(for: kind)
            }
            if let sessionId, let active = self.stateMachine.activeSession, active.id == sessionId {
                self.applyCheckResult(sessionId: sessionId, kind: kind, granted: granted)
                if userInitiatedRecheck && !granted && (active.phase == .timedOut || active.phase == .openSettingsFailed) {
                    if self.stateMachine.retry(sessionId: sessionId, openSucceeded: true) {
                        self.syncPublishedSession()
                        self.scheduleNextPoll(sessionId: sessionId, kind: kind)
                    }
                }
            }
        }
    }

    // MARK: - 开启权限引导

    func startGuide(
        kind: PermissionKind,
        source: PermissionGuideSource,
        hostWindow: NSWindow?
    ) {
        appDragValidation = AppBundleDragTarget.validate(bundleURL: Bundle.main.bundleURL)

        let initiallyGranted: Bool
        switch kind {
        case .fullDiskAccess:
            initiallyGranted = FullDiskAccessChecker.check()
        case .accessibility:
            initiallyGranted = AccessibilityChecker.check()
        case .finderExtension:
            initiallyGranted = FinderExtensionChecker.fastCheck
        }
        grantedStates[kind] = initiallyGranted

        let openSucceeded = openSystemSettings(for: kind)
        let outcome = stateMachine.start(
            kind: kind,
            source: source,
            initiallyGranted: initiallyGranted,
            openSucceeded: openSucceeded
        )

        stopPollingAndDelayedTasks()
        self.hostWindow = hostWindow
        syncPublishedSession()

        if outcome.showsFloatingCard {
            showOrUpdatePanel(relativeTo: hostWindow)
        } else {
            // 访达扩展不展示拖 App 浮窗；若之前开着另一项权限的浮窗则回收
            closePanelSafely()
        }

        if outcome.shouldStartPolling {
            scheduleNextPoll(sessionId: outcome.session.id, kind: kind)
        }
    }

    /// 浮窗内点「重新打开设置」
    func reopenSettingsForActiveSession() {
        guard let session = stateMachine.activeSession else { return }
        let openSucceeded = openSystemSettings(for: session.kind)
        stopPollingAndDelayedTasks()
        let shouldPoll = stateMachine.retry(sessionId: session.id, openSucceeded: openSucceeded)
        syncPublishedSession()
        if shouldPoll {
            scheduleNextPoll(sessionId: session.id, kind: session.kind)
        }
    }

    /// 浮窗或页面点「重新检测」
    func recheckActiveSession() {
        guard let session = stateMachine.activeSession else { return }
        refreshStatus(for: session.kind, userInitiatedRecheck: true)
    }

    /// 在访达中显示当前运行的 FinderRight.app（不便拖拽或系统拒收时的稳定替代路径）。
    func revealRunningAppInFinder() {
        appDragValidation = AppBundleDragTarget.validate(bundleURL: Bundle.main.bundleURL)
        switch appDragValidation {
        case .ready(let url, _):
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case .translocated:
            NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications"))
        case .invalid:
            NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications"))
        }
    }

    // MARK: - 取消与关闭

    var hasVisiblePanel: Bool {
        panel?.isVisible == true
    }

    func dismissGuide() {
        stopPollingAndDelayedTasks()
        _ = stateMachine.cancel()
        syncPublishedSession()
        closePanelSafely()
    }

    func cancelIfSourceIsOnboarding() {
        currentOnboardingStep = nil
        onboardingAdvanceRequest = nil
        if stateMachine.cancel(matchingSource: true) {
            stopPollingAndDelayedTasks()
            syncPublishedSession()
            closePanelSafely()
        }
    }

    func cancelIfSourceIsSettings() {
        if stateMachine.cancel(matchingSource: false) {
            stopPollingAndDelayedTasks()
            syncPublishedSession()
            closePanelSafely()
        }
    }

    func setDraggingApp(_ dragging: Bool) {
        isDraggingApp = dragging
        if !dragging && pendingCloseAfterDrag {
            pendingCloseAfterDrag = false
            closePanelImmediately()
        }
    }

    /// 供三块权限状态视图共用：返回当前来源页应展示的持久状态反馈与语义色调。
    func statusFeedback(
        for kind: PermissionKind,
        source: PermissionGuideSource
    ) -> (message: String, tone: PermissionBlock.StatusTone)? {
        guard let session = activeSession, session.kind == kind, session.source == source else {
            return nil
        }
        switch session.phase {
        case .idle:
            return nil
        case .awaitingAuthorization:
            if kind == .finderExtension {
                return (NSLocalizedString("正在后台检测访达扩展状态，启用后会自动更新", comment: ""), .accent)
            }
            return (NSLocalizedString("引导卡已就绪，可将 FinderRight.app 拖入列表或点「+」添加，授权后自动更新", comment: ""), .accent)
        case .openSettingsFailed:
            return (NSLocalizedString("未能自动打开系统设置，请重试或手动打开「隐私与安全」", comment: ""), .danger)
        case .timedOut:
            switch kind {
            case .fullDiskAccess:
                return (NSLocalizedString("尚未检测到授权；如系统提示重新打开应用，按提示重开后点「重新检测」", comment: ""), .warn)
            case .finderExtension:
                return (NSLocalizedString("尚未检测到访达扩展启用，请在系统设置开启后点「重新检测」", comment: ""), .warn)
            case .accessibility:
                return (NSLocalizedString("尚未检测到授权，完成添加或打开开关后请点击「重新检测」", comment: ""), .warn)
            }
        case .granted:
            switch kind {
            case .finderExtension:
                return (NSLocalizedString("已启用：访达扩展", comment: ""), .ok)
            case .fullDiskAccess:
                return (NSLocalizedString("已授权：完全磁盘访问", comment: ""), .ok)
            case .accessibility:
                return (NSLocalizedString("已授权：辅助功能", comment: ""), .ok)
            }
        }
    }

    // MARK: - 串行后台检测

    private func scheduleNextPoll(sessionId: UInt64, kind: PermissionKind) {
        scheduledPollWork?.cancel()
        let interval: TimeInterval = (kind == .finderExtension) ? 2.0 : 1.0
        let work = DispatchWorkItem { [weak self] in
            self?.performPollTick(sessionId: sessionId, kind: kind)
        }
        scheduledPollWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: work)
    }

    private func performPollTick(sessionId: UInt64, kind: PermissionKind) {
        guard let session = stateMachine.activeSession,
              session.id == sessionId,
              session.phase == .awaitingAuthorization else { return }

        if Date().timeIntervalSince(session.startedAt) >= Self.pollingTimeout {
            if stateMachine.handleTimeout(sessionId: sessionId) {
                syncPublishedSession()
            }
            return
        }

        guard !isCheckingInFlight else {
            scheduleNextPoll(sessionId: sessionId, kind: kind)
            return
        }
        isCheckingInFlight = true
        runSingleCheck(kind: kind) { [weak self] granted in
            guard let self else { return }
            self.isCheckingInFlight = false
            guard let current = self.stateMachine.activeSession, current.id == sessionId else { return }
            let previous = self.grantedStates[kind] ?? false
            self.grantedStates[kind] = granted
            if granted && !previous {
                self.syncSubsystemOnce(for: kind)
            }
            self.applyCheckResult(sessionId: sessionId, kind: kind, granted: granted)
            if self.stateMachine.activeSession?.id == sessionId,
               self.stateMachine.activeSession?.phase == .awaitingAuthorization {
                self.scheduleNextPoll(sessionId: sessionId, kind: kind)
            }
        }
    }

    private func runSingleCheck(kind: PermissionKind, completion: @escaping (Bool) -> Void) {
        switch kind {
        case .fullDiskAccess:
            checkQueue.async {
                let granted = FullDiskAccessChecker.check()
                DispatchQueue.main.async { completion(granted) }
            }
        case .accessibility:
            checkQueue.async {
                let granted = AccessibilityChecker.check()
                DispatchQueue.main.async { completion(granted) }
            }
        case .finderExtension:
            FinderExtensionChecker.checkAsync(completion)
        }
    }

    private func applyCheckResult(sessionId: UInt64, kind: PermissionKind, granted: Bool) {
        let currentStep = currentOnboardingStep
        let outcome = stateMachine.receiveCheckResult(
            sessionId: sessionId,
            granted: granted,
            currentOnboardingStep: currentStep
        )
        switch outcome {
        case .ignored, .stillPending:
            return
        case .granted(let shouldAdvance, let shouldStopPolling):
            if shouldStopPolling {
                scheduledPollWork?.cancel()
                scheduledPollWork = nil
            }
            syncPublishedSession()
            if shouldAdvance, let expectedStep = currentStep {
                scheduleOnboardingAdvance(sessionId: sessionId, fromStep: expectedStep)
            }
            // 短暂展示「已授权」成功反馈后再自动回收浮窗（拖动中则延后至拖动结束）
            scheduleAutoClosePanel(sessionId: sessionId)
        }
    }

    private func scheduleOnboardingAdvance(sessionId: UInt64, fromStep: Int) {
        pendingAdvanceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.stateMachine.activeSession?.id == sessionId,
                  self.currentOnboardingStep == fromStep else { return }
            self.nextAdvanceToken &+= 1
            self.onboardingAdvanceRequest = (self.nextAdvanceToken, fromStep)
        }
        pendingAdvanceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.advanceDelay, execute: work)
    }

    private func scheduleAutoClosePanel(sessionId: UInt64) {
        pendingAutoCloseWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.stateMachine.activeSession?.id == sessionId else { return }
            self.closePanelSafely()
        }
        pendingAutoCloseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: work)
    }

    private func syncSubsystemOnce(for kind: PermissionKind) {
        switch kind {
        case .fullDiskAccess:
            FileSearchIndexService.shared.refreshPermissionStatus()
        case .accessibility:
            FinderShortcutInterceptor.shared.refresh()
        case .finderExtension:
            break
        }
    }

    @discardableResult
    private func openSystemSettings(for kind: PermissionKind) -> Bool {
        switch kind {
        case .fullDiskAccess:
            return NSWorkspace.shared.open(PrivacySettingsURL.fullDiskAccess())
        case .accessibility:
            return NSWorkspace.shared.open(PrivacySettingsURL.accessibility)
        case .finderExtension:
            FinderExtensionChecker.openSettings()
            return true
        }
    }

    // MARK: - 面板生命周期

    private func showOrUpdatePanel(relativeTo host: NSWindow?) {
        pendingCloseAfterDrag = false
        pendingAutoCloseWork?.cancel()
        pendingAutoCloseWork = nil

        let targetScreen = host?.screen
            ?? NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first

        if panel == nil {
            let newPanel = PermissionGuidePanel(
                contentRect: NSRect(origin: .zero, size: Self.panelSize),
                styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            newPanel.title = NSLocalizedString("权限授权引导", comment: "")
            newPanel.titleVisibility = .hidden
            newPanel.titlebarAppearsTransparent = true
            newPanel.standardWindowButton(.miniaturizeButton)?.isHidden = true
            newPanel.standardWindowButton(.zoomButton)?.isHidden = true
            newPanel.isMovableByWindowBackground = false
            newPanel.level = .floating
            newPanel.hidesOnDeactivate = false
            newPanel.becomesKeyOnlyIfNeeded = true
            newPanel.isReleasedWhenClosed = false
            newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            newPanel.setAccessibilityIdentifier("permissionGuide.panel")
            newPanel.setAccessibilityTitle(NSLocalizedString("权限授权引导", comment: ""))
            newPanel.delegate = self
            newPanel.onCancelKey = { [weak self] in
                self?.dismissGuide()
            }

            let container = NSView(frame: NSRect(origin: .zero, size: Self.panelSize))
            let hosting = NSHostingView(rootView: PermissionGuidePanelView(controller: self))
            hosting.sizingOptions = []
            hosting.autoresizingMask = [.width, .height]
            hosting.frame = container.bounds
            container.addSubview(hosting)

            let dragBar = PermissionGuideDragBar()
            dragBar.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(dragBar)
            NSLayoutConstraint.activate([
                dragBar.topAnchor.constraint(equalTo: container.topAnchor),
                dragBar.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 42),
                dragBar.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -42),
                dragBar.heightAnchor.constraint(equalToConstant: 28),
            ])

            newPanel.contentView = container
            self.panel = newPanel

            if let visible = targetScreen?.visibleFrame {
                let frame = PermissionGuidePlacement.initialFrame(
                    panelSize: Self.panelSize,
                    hostWindowFrame: host?.frame,
                    visibleFrame: visible
                )
                newPanel.setFrame(frame, display: false)
            } else {
                newPanel.center()
            }
        } else if let existing = panel, !existing.isVisible, let visible = targetScreen?.visibleFrame {
            let frame = PermissionGuidePlacement.initialFrame(
                panelSize: Self.panelSize,
                hostWindowFrame: host?.frame,
                visibleFrame: visible
            )
            existing.setFrame(frame, display: false)
        }

        // 不调用 makeKeyAndOrderFront 或 NSApp.activate：保持系统设置在前台，不抢焦点
        panel?.orderFrontRegardless()
    }

    private func closePanelSafely() {
        if isDraggingApp {
            pendingCloseAfterDrag = true
            return
        }
        closePanelImmediately()
    }

    private func closePanelImmediately() {
        pendingCloseAfterDrag = false
        panel?.orderOut(nil)
    }

    private func stopPollingAndDelayedTasks() {
        scheduledPollWork?.cancel()
        scheduledPollWork = nil
        pendingAdvanceWork?.cancel()
        pendingAdvanceWork = nil
        pendingAutoCloseWork?.cancel()
        pendingAutoCloseWork = nil
    }

    private func syncPublishedSession() {
        activeSession = stateMachine.activeSession
    }

    // MARK: - NSWindowDelegate & 系统通知

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        dismissGuide()
        return false
    }

    @objc private func handleWindowWillClose(_ note: Notification) {
        guard let closing = note.object as? NSWindow, let host = hostWindow, closing === host else { return }
        dismissGuide()
    }

    @objc private func handleScreenParametersChanged() {
        guard let panel, panel.isVisible else { return }
        let screen = panel.screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }
        let clamped = PermissionGuidePlacement.clamp(frame: panel.frame, to: visible)
        if clamped != panel.frame {
            panel.setFrame(clamped, display: true)
        }
    }

    @objc private func handleAppWillTerminate() {
        stopPollingAndDelayedTasks()
        _ = stateMachine.cancel()
        closePanelImmediately()
    }
}
