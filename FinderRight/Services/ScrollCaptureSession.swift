import AppKit
import ApplicationServices
import CoreGraphics
import CoreMedia
import CoreVideo
import FinderRightKit
import os
import ScreenCaptureKit

/// 闭环步进滚动长截图采集会话（四层解耦管线 + 自适应步进控制）：
/// 1. `stepController` + `stepDispatchQueue`：屏蔽用户物理滚轮，仅通过工具条 `↑`/`↓`（或键盘 `↑`/`↓`）发送带专属标记的自适应步进脉冲（短按单步、长按连续、松手即停）；
/// 2. `captureQueue`：轻量 60/120 FPS 采集，尽快拷出像素释放 `CVPixelBuffer` 并推入有界缓冲区；
/// 3. `trackingQueue`：独立实时运动追踪、多帧交叉验证与步进位移闭环反馈；
/// 4. `stitchQueue`：异步高精度边缘对齐校正、接缝避让、LZ4 条带拼接与增量预览生成。
final class ScrollCaptureSession: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.finderright.app", category: "ScrollCapture")

    let screen: NSScreen
    private let selectionInScreen: CGRect
    private let selectionInQuartz: CGRect
    private let fallbackInitialImage: CGImage?
    private let previousApplication: NSRunningApplication?
    private let displayColorSpace: CGColorSpace?
    private let targetFPS: Int
    private let expectedFrameInterval: Double
    private let targetPixelWidth: Int
    private let targetPixelHeight: Int
    private let onToggleOff: () -> Void
    private let onSessionEnded: () -> Void

    // 四层独立职责队列 + 步进脉冲派发与独立收敛定时队列（定时队列独立于 trackingQueue，避免被帧处理饥饿）
    private let captureQueue = DispatchQueue(label: "com.finderright.scrollcapture.capture", qos: .userInteractive)
    private let trackingQueue = DispatchQueue(label: "com.finderright.scrollcapture.tracking", qos: .userInitiated)
    private let stitchQueue = DispatchQueue(label: "com.finderright.scrollcapture.stitch", qos: .userInitiated)
    private let stepDispatchQueue = DispatchQueue(label: "com.finderright.scrollcapture.step", qos: .userInteractive)
    private let stepTimerQueue = DispatchQueue(label: "com.finderright.scrollcapture.steptimer", qos: .userInteractive)

    /// 极轻量状态锁：仅保护标志位、步进状态机、有界任务数组与诊断计数器，绝不持锁执行图像计算。
    private let stateLock = NSLock()

    private let pixelPool = ScrollPixelPool(maxCachedBytes: 36 * 1024 * 1024)
    private let frameBuffer: ScrollFrameBuffer
    private let tracker = ScrollMotionTracker()
    private let canvas = ScrollCanvasStitcher()
    private let stepController: ScrollStepController

    private var stream: SCStream?
    private var stepSettleTimer: DispatchSourceTimer?
    private var isStopped = false
    private var isPausedForMenu = false
    private var isAppInitiatedStop = false
    private var isTornDown = false
    private var hasReachedMaxHeight = false

    // 采集层专属状态（仅在 captureQueue 访问）
    private var nextFrameID: UInt64 = 1
    private var lastFramePTS: Double?

    // 跨队列调度防积压标志（stateLock 保护）
    private var isTrackingScheduled = false
    private var isStitchScheduled = false
    private var pendingStitchJobs: [ScrollStitchJob] = []
    private let maxPendingStitchJobs = 24

    // 最新共享位置与画布摘要（stateLock 保护）
    private var latestConfirmedRange: Range<Int> = 0..<0
    private var latestCanvasWidth: Int = 0
    private var latestCanvasHeight: Int = 0
    private var latestCapacityProgress: Double = 0
    private var latestExtendedDirection: ScrollDirection = .undecided
    private var latestViewportY: Int = 0
    private var latestTrackingState: ScrollTrackingState = .idle
    private var hasCanvasInitialized = false
    private var canvasEdgeRevision: UInt64 = 0
    private var deferredHoldDirection: ScrollDirection = .undecided
    /// 首帧尚未就绪期间若用户完成一次短按松手，保留单次步进意图，首帧初始化后自动补发一次，避免前几下点击被吞。
    private var deferredTapDirection: ScrollDirection = .undecided
    private var blockedPhysicalWheelCount: Int = 0
    private var stepEdgeReachedCount: Int = 0
    private var stepAnchorRetryCount: Int = 0

    // 步进事件源复用（仅在 stepDispatchQueue 访问）
    private var stepEventSource: CGEventSource?

    // 预览节流（仅在 stitchQueue 访问）
    private var lastPreviewRenderUptime: TimeInterval = 0
    private var lastRenderedViewportY: Int = Int.min
    private var lastRenderedCanvasHeight: Int = 0
    private var lastRenderedGapEdge: ScrollPreviewGapEdge?
    private var trailingPreviewWorkItem: DispatchWorkItem?

    // 诊断统计（stateLock 保护）
    private var diagnostics = ScrollCaptureDiagnostics()
    private var hasLoggedSummary = false

    // 浮窗 UI（仅主线程访问）
    private var dimMaskWindows: [ScrollDimMaskWindow] = []
    private var borderWindow: ScrollFrameBorderWindow?
    private var badgeWindow: ScrollSizeBadgeWindow?
    private var leftBarPanel: ScrollFloatingBarPanel?
    private var rightBarPanel: ScrollFloatingBarPanel?
    private var stepBarView: ScrollStepBarView?
    private var toolbarView: SnapshotToolbarView?
    private var previewPanel: ScrollPreviewPanel?
    private var favoriteMenuDelegate: AnyObject?
    private var eventTap: ScrollInputEventTap?

    private var isWarningBorderActive = false
    private var hasDisplayedAppendedStatus = false

    init(screen: NSScreen,
         selectionInScreen: CGRect,
         fallbackInitialImage: CGImage?,
         previousApplication: NSRunningApplication?,
         onToggleOff: @escaping () -> Void,
         onSessionEnded: @escaping () -> Void) {
        self.screen = screen
        self.selectionInScreen = selectionInScreen
        let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        self.selectionInQuartz = ScrollCaptureGeometry.quartzRect(
            fromAppKitRect: selectionInScreen,
            primaryScreenHeight: primaryScreenHeight
        )
        self.fallbackInitialImage = fallbackInitialImage
        self.previousApplication = previousApplication
        self.displayColorSpace = screen.colorSpace?.cgColorSpace
        let scale = max(1, screen.backingScaleFactor)
        let fps = max(60, min(120, screen.maximumFramesPerSecond))
        self.targetFPS = fps
        self.expectedFrameInterval = 1.0 / Double(fps)
        self.targetPixelWidth = max(2, Int(round(selectionInScreen.width * scale)))
        self.targetPixelHeight = max(2, Int(round(selectionInScreen.height * scale)))
        self.onToggleOff = onToggleOff
        self.onSessionEnded = onSessionEnded
        self.frameBuffer = ScrollFrameBuffer(
            maxMemoryBytes: 48 * 1024 * 1024,
            minCapacity: 4,
            maxCapacity: fps > 60 ? 24 : 16,
            pixelPool: pixelPool
        )
        self.stepController = ScrollStepController(
            selectionHeightPoints: Double(selectionInScreen.height),
            selectionHeightPixels: targetPixelHeight,
            targetOverlapFraction: 0.56,
            lockedAnchorEdgeConfirmProbes: 2
        )
        super.init()
    }

    func start(afterShowingOverlays: () -> Void) {
        setupOverlayWindows()
        let tap = ScrollInputEventTap(
            selectionInQuartz: selectionInQuartz,
            onCancel: { [weak self] in self?.cancel() },
            onConfirmCopy: { [weak self] in self?.finishWithCopy() },
            onStepPressStart: { [weak self] dir in self?.handleStepPressStart(dir) },
            onStepPressEnd: { [weak self] dir in self?.handleStepPressEnd(dir) },
            onPhysicalWheelBlocked: { [weak self] in
                self?.locked { self?.blockedPhysicalWheelCount += 1 }
            }
        )
        if tap.start() {
            locked { eventTap = tap }
        } else {
            Self.logger.warning("ScrollInputEventTap 创建失败，退回直接定位投递")
        }
        // 先亮出滚动四周遮罩与原位工具条，再隐藏静态定格窗，避免切换瞬间闪烁
        afterShowingOverlays()
        // 若原前台应用仍在前台（正常非激活定格路径），无需切换应用与等待重绘；
        // 仅当本应用此前曾被激活（例如从设置窗触发）时才通过 yieldActivation 交还焦点并留足台前调度切换动画时间。
        let activationDelay: TimeInterval
        if let previousApplication, !previousApplication.isTerminated {
            let alreadyFrontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == previousApplication.processIdentifier
            if alreadyFrontmost {
                activationDelay = 0
            } else {
                SnapshotCaptureController.restorePreviousApplication(previousApplication)
                activationDelay = 0.35
            }
        } else {
            activationDelay = 0
        }
        startCaptureStream(activationDelay: activationDelay)
    }

    func cancel() {
        stopStreamAndTearDown(restoreApp: true)
    }

    /// 当前仍在屏的滚动浮窗 ID 集合，供启动采集流或退回静态前重抓屏幕时精确排除自身覆盖物。
    var overlayWindowIDs: Set<CGWindowID> {
        var windows: [NSWindow?] = [borderWindow, badgeWindow, leftBarPanel, rightBarPanel, previewPanel]
        windows.append(contentsOf: dimMaskWindows.map { $0 as NSWindow })
        return Set(
            windows
                .compactMap { $0 }
                .filter { $0.windowNumber > 0 }
                .map { CGWindowID($0.windowNumber) }
        )
    }

    /// 退出滚动并准备重抓实时屏：先停步进、停采集流并禁用按钮防止重复点击，但暂保留浮窗以避免切换闪烁。
    func prepareForReturnToStatic() {
        cancelStepping()
        eventTap?.stop()
        stepBarView?.setControlsEnabled(false)
        toolbarView?.setActionsEnabled(false)
        stopCaptureStreamOnly()
    }

    /// 关闭滚动长截图开关，销毁滚动浮窗后交还控制权给静态选区界面。
    func stopAndReturnToStatic() {
        cancelStepping()
        let activeStream = detachActiveStream()
        tearDownWindows(restoreApp: false)
        releaseCaptureResourcesAsync()
        stopStreamAsync(activeStream)
    }

    // MARK: - 悬浮窗构建与原地对齐布局

    private func setupOverlayWindows() {
        let masks = ScrollCaptureGeometry.dimMaskFrames(
            selectionInScreen: selectionInScreen,
            screenFrame: screen.frame
        ).map { ScrollDimMaskWindow(frame: $0) }
        dimMaskWindows = masks
        for mask in masks {
            mask.orderFrontRegardless()
        }

        let border = ScrollFrameBorderWindow(selectionInScreen: selectionInScreen)
        borderWindow = border
        border.orderFrontRegardless()

        let badge = ScrollSizeBadgeWindow(
            selectionInScreen: selectionInScreen,
            screenFrame: screen.frame,
            initialWidth: targetPixelWidth,
            initialHeight: targetPixelHeight
        )
        badgeWindow = badge
        badge.orderFrontRegardless()

        let leftBar = ScrollStepBarView(
            onStepPressStart: { [weak self] dir in self?.handleStepPressStart(dir) },
            onStepPressEnd: { [weak self] dir in self?.handleStepPressEnd(dir) },
            onExitScrollCapture: { [weak self] in self?.onToggleOff() }
        )
        stepBarView = leftBar

        let rightBar = SnapshotToolbarView(
            onCopy: { [weak self] in self?.finishWithCopy() },
            onSave: { [weak self] in self?.finishWithSavePanel() },
            onSaveDropdown: { [weak self] anchor in self?.showFavoriteSaveMenu(anchoredTo: anchor) },
            onCancel: { [weak self] in self?.cancel() }
        )
        toolbarView = rightBar

        let barFrames = ScrollCaptureGeometry.toolbarFrames(
            selection: selectionInScreen,
            containerBounds: screen.frame,
            leftSize: leftBar.fittingSize,
            rightSize: rightBar.fittingSize
        )
        let leftPanel = ScrollFloatingBarPanel(
            frame: barFrames.left,
            contentView: leftBar,
            onCancel: { [weak self] in self?.cancel() }
        )
        let rightPanel = ScrollFloatingBarPanel(
            frame: barFrames.right,
            contentView: rightBar,
            onCancel: { [weak self] in self?.cancel() }
        )
        leftBarPanel = leftPanel
        rightBarPanel = rightPanel
        leftPanel.orderFrontRegardless()
        rightPanel.orderFrontRegardless()

        let initialAspect = CGFloat(targetPixelWidth) / CGFloat(max(1, targetPixelHeight))
        if let previewFrame = ScrollCaptureGeometry.previewPanelFrame(
            selectionInScreen: selectionInScreen,
            screenVisibleFrame: screen.visibleFrame,
            contentAspectRatio: initialAspect
        ) {
            let initialProgress = min(
                1.0,
                max(
                    Double(targetPixelHeight) / Double(canvas.maxOutputHeight),
                    Double(Int64(targetPixelHeight) * Int64(targetPixelWidth) * 4) / Double(canvas.maxRawBytes)
                )
            )
            let preview = ScrollPreviewPanel(frame: previewFrame)
            preview.update(
                image: fallbackInitialImage,
                frame: previewFrame,
                anchorTop: false,
                capacityProgress: initialProgress,
                isContentTruncated: false
            )
            previewPanel = preview
            preview.orderFrontRegardless()
        }
    }

    // MARK: - 0. 闭环自适应步进驱动（短按单步、长按连发、松手即停）

    private func handleStepPressStart(_ direction: ScrollDirection) {
        let now = ProcessInfo.processInfo.systemUptime
        let outcome: (command: ScrollStepCommand?, shouldEnsureTimer: Bool, shouldHighlight: Bool) = locked {
            guard !isStopped, !isPausedForMenu, !hasReachedMaxHeight else {
                return (nil, false, false)
            }
            if !hasCanvasInitialized {
                // 首帧尚未就绪（启动后前 ~120ms）：同时记住按住与单点意图，即使短按很快松手也会在首帧就绪后立即补发一次
                deferredHoldDirection = direction
                deferredTapDirection = direction
                return (nil, false, true)
            }
            deferredHoldDirection = .undecided
            deferredTapDirection = .undecided
            let cmd = stepController.beginHold(direction: direction, at: now)
            return (cmd, cmd != nil || stepController.isStepInFlight, true)
        }
        if outcome.shouldHighlight {
            DispatchQueue.main.async { [weak self] in
                self?.stepBarView?.setActiveStepDirection(direction)
            }
        }
        if outcome.shouldEnsureTimer {
            startStepSettleTimerIfNeeded()
        }
        if let command = outcome.command {
            dispatchStepCommand(command)
        }
    }

    private func handleStepPressEnd(_ direction: ScrollDirection) {
        let shouldClearDeferredHighlight = locked { () -> Bool in
            stepController.endHold(direction: direction)
            if deferredHoldDirection == direction {
                deferredHoldDirection = .undecided
                // 保留 deferredTapDirection，让首帧前的短按在初始化完成后仍执行 1 步
                return !stepController.isStepInFlight
            }
            return false
        }
        if shouldClearDeferredHighlight {
            DispatchQueue.main.async { [weak self] in
                self?.stepBarView?.setActiveStepDirection(.undecided)
            }
        }
    }

    private func cancelStepping() {
        let timer = locked { () -> DispatchSourceTimer? in
            deferredHoldDirection = .undecided
            deferredTapDirection = .undecided
            stepController.cancelAll()
            let t = stepSettleTimer
            stepSettleTimer = nil
            return t
        }
        timer?.cancel()
        DispatchQueue.main.async { [weak self] in
            self?.stepBarView?.setActiveStepDirection(.undecided)
        }
    }

    private func startStepSettleTimerIfNeeded() {
        let timerToResume: DispatchSourceTimer? = locked {
            guard stepSettleTimer == nil, !isStopped else { return nil }
            let timer = DispatchSource.makeTimerSource(queue: stepTimerQueue)
            timer.schedule(deadline: .now() + 0.03, repeating: 0.03, leeway: .milliseconds(5))
            timer.setEventHandler { [weak self] in
                self?.evaluateStepSettleTick()
            }
            stepSettleTimer = timer
            return timer
        }
        timerToResume?.resume()
    }

    private func evaluateStepSettleTick() {
        let now = ProcessInfo.processInfo.systemUptime
        let tickOutcome: (
            completion: ScrollStepCompletion?,
            nextCmd: ScrollStepCommand?,
            timerToCancel: DispatchSourceTimer?,
            isIdle: Bool,
            size: (Int, Int),
            trackingState: ScrollTrackingState
        ) = locked {
            func detachTimerIfIdle() -> DispatchSourceTimer? {
                guard !stepController.isStepInFlight else { return nil }
                let t = stepSettleTimer
                stepSettleTimer = nil
                return t
            }
            guard !isStopped, !hasReachedMaxHeight else {
                stepController.cancelAll()
                return (nil, nil, detachTimerIfIdle(), true, (latestCanvasWidth, latestCanvasHeight), latestTrackingState)
            }
            guard let completion = stepController.evaluateTick(at: now) else {
                let idle = !stepController.isStepInFlight
                return (nil, nil, idle ? detachTimerIfIdle() : nil, idle, (latestCanvasWidth, latestCanvasHeight), latestTrackingState)
            }
            var nextCmd: ScrollStepCommand?
            switch completion {
            case .completed(_, _, let shouldContinue) where shouldContinue:
                nextCmd = stepController.issueNextHeldStepIfNeeded(at: now)
            case .retryWithNextAnchor:
                stepAnchorRetryCount += 1
            case .reachedEdge:
                stepEdgeReachedCount += 1
            default:
                break
            }
            let idle = !stepController.isStepInFlight
            // 仅在持锁确认确实无新步进在途时摘除定时器，彻底消除与 handleStepPressStart 的跨线程竞态误杀
            let timerToCancel = idle ? detachTimerIfIdle() : nil
            return (completion, nextCmd, timerToCancel, idle, (latestCanvasWidth, latestCanvasHeight), latestTrackingState)
        }

        tickOutcome.timerToCancel?.cancel()

        let clearHighlightIfIdle: () -> Void = { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let stillIdle = self.locked {
                    !self.stepController.isStepInFlight
                        && self.deferredHoldDirection == .undecided
                        && self.deferredTapDirection == .undecided
                }
                if stillIdle {
                    self.stepBarView?.setActiveStepDirection(.undecided)
                }
            }
        }

        guard let completion = tickOutcome.completion else {
            if tickOutcome.isIdle {
                clearHighlightIfIdle()
            }
            return
        }

        switch completion {
        case .retryWithNextAnchor(let retryCmd):
            DispatchQueue.main.async { [weak self] in
                self?.stepBarView?.setActiveStepDirection(retryCmd.direction)
            }
            dispatchStepCommand(retryCmd)

        case .completed(_, _, _):
            // 每步停稳后立刻同步预览，确保侧边预览与刚完成的一步完全一致
            stitchQueue.async { [weak self] in
                self?.schedulePreviewRefreshIfNeeded(force: true)
            }
            if let nextCmd = tickOutcome.nextCmd {
                DispatchQueue.main.async { [weak self] in
                    self?.stepBarView?.setActiveStepDirection(nextCmd.direction)
                }
                dispatchStepCommand(nextCmd)
            } else {
                clearHighlightIfIdle()
            }

        case .reachedEdge(let edgeDir):
            let w = max(tickOutcome.size.0, targetPixelWidth)
            let h = max(tickOutcome.size.1, targetPixelHeight)
            let isGapConfirmed: Bool = {
                if case .gapConfirmed = tickOutcome.trackingState { return true }
                return false
            }()
            let textKey = (edgeDir == .up) ? "已到顶部" : "已到底部"
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isTornDown, !self.hasReachedMaxHeight else { return }
                let stillIdle = self.locked {
                    !self.stepController.isStepInFlight
                        && self.deferredHoldDirection == .undecided
                        && self.deferredTapDirection == .undecided
                }
                if stillIdle {
                    self.stepBarView?.setActiveStepDirection(.undecided)
                }
                // 若追踪层正处于确凿脱节状态，绝不清除橙色警告框或用“已到底部”覆盖回滚指引
                guard !isGapConfirmed else { return }
                self.clearWarningBorder()
                self.badgeWindow?.updateStatus(
                    width: w,
                    height: h,
                    text: NSLocalizedString(textKey, comment: ""),
                    tone: .active
                )
            }
        }
    }

    /// 在独立串行队列上将步进命令拆分为短像素滚轮子脉冲，并通过会话事件监听重写目标坐标，
    /// 彻底避免 `CGWarpMouseCursorPosition` 带来的鼠标指针乱跳、悬停干扰与拖拽误触。
    private func dispatchStepCommand(_ command: ScrollStepCommand) {
        let pulses = command.subPulseDeltas
        guard !pulses.isEmpty else { return }

        let targetPoint = CGPoint(
            x: selectionInQuartz.minX + selectionInQuartz.width * command.normalizedAnchorPoint.x,
            y: selectionInQuartz.minY + selectionInQuartz.height * command.normalizedAnchorPoint.y
        )
        let intervalUsecs = useconds_t(max(4_000, Int(command.subPulseIntervalSeconds * 1_000_000)))
        let forceAnchorPoint = command.isAnchorRetry || command.anchorIndex != 0

        stepDispatchQueue.async { [weak self] in
            guard let self else { return }
            let stillActive = self.locked { !self.isStopped && !self.isPausedForMenu && !self.hasReachedMaxHeight }
            guard stillActive else { return }

            let source: CGEventSource?
            if let existing = self.stepEventSource {
                source = existing
            } else {
                // 使用独立 privateState 事件源并清空修饰键，完全隔绝物理按键/按钮按住状态对合成滚轮的污染
                let created = CGEventSource(stateID: .privateState)
                self.stepEventSource = created
                source = created
            }

            // 键盘步进且鼠标已在选区安全内框内、未触发备用打点探测时，沿用当前鼠标点精准定位目标窗格；
            // 其余场景（如点击底部工具条 ↑↓ 按钮或切换备用锚点）一律瞄准 targetPoint。
            let currentCursor = CGEvent(source: nil)?.location
            let safeInsetX = min(96.0, self.selectionInQuartz.width * 0.22)
            let safeInsetY = min(96.0, self.selectionInQuartz.height * 0.22)
            let safeInnerRect = self.selectionInQuartz.insetBy(dx: safeInsetX, dy: safeInsetY)
            let effectivePoint: CGPoint
            if !forceAnchorPoint, let pos = currentCursor, safeInnerRect.contains(pos) {
                effectivePoint = pos
            } else {
                effectivePoint = targetPoint
            }

            let activeTap = self.locked { self.eventTap }
            activeTap?.setSyntheticScrollTarget(effectivePoint)

            for (idx, delta) in pulses.enumerated() {
                let ok = self.locked { !self.isStopped && !self.isPausedForMenu && !self.hasReachedMaxHeight }
                guard ok else { break }

                if let scrollEvent = CGEvent(
                    scrollWheelEvent2Source: source,
                    units: .pixel,
                    wheelCount: 1,
                    wheel1: Int32(delta),
                    wheel2: 0,
                    wheel3: 0
                ) {
                    scrollEvent.flags = []
                    scrollEvent.setIntegerValueField(
                        .eventSourceUserData,
                        value: ScrollStepController.syntheticEventUserData
                    )
                    // 当 ScrollInputEventTap 在线时，不预先修改 scrollEvent.location（避免 post 直接牵动系统光标），
                    // 由会话层 Tap 在路由前原地重写为 effectivePoint，实现零光标跳动的精准跨进程命中。
                    if activeTap == nil {
                        scrollEvent.location = effectivePoint
                    }
                    scrollEvent.post(tap: .cgSessionEventTap)
                }

                if idx + 1 < pulses.count {
                    usleep(intervalUsecs)
                }
            }
        }
    }

    // MARK: - 1. 独立高频画面采集层（ScreenCaptureKit -> captureQueue）

    private func startCaptureStream(activationDelay: TimeInterval = 0) {
        guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
            handleStartFailure()
            return
        }

        let ownWindowIDs = overlayWindowIDs
        let excludeEntireOwnApp = (previousApplication != nil)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let sourceRect = ScrollCaptureGeometry.displaySourceRect(
            selectionInScreen: selectionInScreen,
            screenFrame: screen.frame
        )
        let startUptime = ProcessInfo.processInfo.systemUptime

        Task { [weak self] in
            guard let self else { return }
            do {
                // 仅查询在屏窗口（~20-40ms），避免枚举数千个离屏窗口导致进入长截图后前 2 秒点击无响应；
                // 若极端情况下未找到自身应用或浮窗，再兜底回退全量清单。
                var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard !self.isSessionStopped else { return }

                var display = content.displays.first(where: { $0.displayID == displayID })
                var ownApps = excludeEntireOwnApp ? content.applications.filter { $0.processID == ownPID } : []
                var excludedWindows = excludeEntireOwnApp ? [] : content.windows.filter { ownWindowIDs.contains($0.windowID) }
                let missingOwnTarget = excludeEntireOwnApp ? ownApps.isEmpty : (!ownWindowIDs.isEmpty && excludedWindows.isEmpty)
                if display == nil || missingOwnTarget {
                    content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                    guard !self.isSessionStopped else { return }
                    display = content.displays.first(where: { $0.displayID == displayID })
                    ownApps = excludeEntireOwnApp ? content.applications.filter { $0.processID == ownPID } : []
                    excludedWindows = excludeEntireOwnApp ? [] : content.windows.filter { ownWindowIDs.contains($0.windowID) }
                }

                guard let display else {
                    await MainActor.run { self.handleStartFailure() }
                    return
                }

                let remainingDelay = activationDelay - (ProcessInfo.processInfo.systemUptime - startUptime)
                if remainingDelay > 0.005 {
                    try? await Task.sleep(nanoseconds: UInt64(remainingDelay * 1_000_000_000))
                    guard !self.isSessionStopped else { return }
                }

                let filter: SCContentFilter
                if excludeEntireOwnApp {
                    filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
                } else {
                    filter = SCContentFilter(display: display, excludingWindows: excludedWindows)
                }

                let config = SCStreamConfiguration()
                config.sourceRect = sourceRect
                config.width = self.targetPixelWidth
                config.height = self.targetPixelHeight
                config.pixelFormat = kCVPixelFormatType_32BGRA
                config.showsCursor = false
                config.scalesToFit = true
                if #available(macOS 14.0, *) {
                    config.captureResolution = .best
                }
                config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(self.targetFPS))
                config.queueDepth = self.targetFPS > 60 ? 8 : 6

                let newStream = SCStream(filter: filter, configuration: config, delegate: self)
                try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.captureQueue)
                try await newStream.startCapture()

                let cancelledDuringStart = self.locked { () -> Bool in
                    if self.isStopped { return true }
                    self.stream = newStream
                    return false
                }
                if cancelledDuringStart {
                    try? await newStream.stopCapture()
                }
            } catch {
                NSLog("[ScrollCaptureSession] 启动 ScreenCaptureKit 流失败: \(error.localizedDescription)")
                await MainActor.run {
                    self.handleStartFailure()
                }
            }
        }
    }

    private func handleStartFailure() {
        guard !isTornDown else { return }
        stopStreamAndTearDown(restoreApp: true)
        NSSound.beep()
        ClipboardToast.showCopied(
            message: NSLocalizedString("无法启动滚动截图", comment: "notification"),
            isWarning: true
        )
    }

    /// 采集回调仅做轻量时间戳校验、像素池拷贝与有界入队，立刻归还 `CVPixelBuffer`，绝不做匹配或压缩。
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }

        let gateStopped = locked { () -> Bool in
            diagnostics.callbackFrames += 1
            if isStopped || isPausedForMenu {
                diagnostics.recordDrop(.sessionPausedOrStopped)
                return true
            }
            return false
        }
        guard !gateStopped else { return }

        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw),
              status == .complete else {
            locked { diagnostics.recordDrop(.incompleteStatus) }
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            locked { diagnostics.recordDrop(.pixelCopyFailed) }
            return
        }

        let uptime = ProcessInfo.processInfo.systemUptime
        let ptsTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let frameTimestamp: Double = (ptsTime.isValid && ptsTime.isNumeric) ? CMTimeGetSeconds(ptsTime) : uptime

        if let prevPTS = lastFramePTS {
            let delta = frameTimestamp - prevPTS
            if delta <= 0.0005 {
                locked { diagnostics.recordDrop(.duplicateTimestamp) }
                return
            }
            locked {
                diagnostics.recordFrameInterval(deltaSeconds: delta, expectedIntervalSeconds: expectedFrameInterval)
            }
        }
        lastFramePTS = frameTimestamp

        let copyStart = ProcessInfo.processInfo.systemUptime
        let copiedPixels: ScrollFramePixels? = {
            CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
            guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
            return ScrollFramePixels(
                baseAddress: baseAddress,
                width: CVPixelBufferGetWidth(pixelBuffer),
                height: CVPixelBufferGetHeight(pixelBuffer),
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                colorSpace: displayColorSpace,
                pool: pixelPool
            )
        }()
        let copyMs = (ProcessInfo.processInfo.systemUptime - copyStart) * 1000.0

        guard let pixels = copiedPixels else {
            locked { diagnostics.recordDrop(.pixelCopyFailed) }
            return
        }

        // 将当前步进方向作为弱先验提供给追踪层（真实位移仍完全由画面验证；不把整步目标幅值当逐帧先验）
        let hint: ScrollMotionHint = locked {
            if stepController.isStepInFlight {
                return ScrollMotionHint(
                    approximateMagnitudePixels: nil,
                    rawWheelSign: 0,
                    predictedDirection: stepController.activeDirection,
                    ageSeconds: 0
                )
            }
            return ScrollMotionHint()
        }

        let frameID = nextFrameID
        nextFrameID += 1
        let captured = ScrollCapturedFrame(
            id: frameID,
            timestamp: frameTimestamp,
            pixels: pixels,
            motionHint: hint
        )

        let pushRes = frameBuffer.push(captured)
        let shouldScheduleTracking = locked { () -> Bool in
            diagnostics.validFrames += 1
            if copyMs > diagnostics.maxCaptureCopyMs {
                diagnostics.maxCaptureCopyMs = copyMs
            }
            if pushRes.currentCount > diagnostics.bufferPeakCount {
                diagnostics.bufferPeakCount = pushRes.currentCount
            }
            if pushRes.currentBytes > diagnostics.bufferPeakBytes {
                diagnostics.bufferPeakBytes = pushRes.currentBytes
            }
            if pushRes.evictedMiddleFrame {
                diagnostics.recordDrop(.bufferEvictedMiddle)
            }
            if !pushRes.enqueued {
                diagnostics.recordDrop(.bufferFullRejected)
                return false
            }
            guard !isTrackingScheduled else { return false }
            isTrackingScheduled = true
            return true
        }

        if shouldScheduleTracking {
            trackingQueue.async { [weak self] in
                self?.drainTrackingQueue(allowStoppedFlush: false)
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        cancelStepping()
        let wasExpected = locked { () -> Bool in
            if isAppInitiatedStop || isStopped { return true }
            isStopped = true
            self.stream = nil
            return false
        }
        guard !wasExpected else { return }

        NSLog("[ScrollCaptureSession] 屏幕流意外中断: \(error.localizedDescription)")
        let snapshot = locked { (hasCanvasInitialized, latestCanvasWidth, latestCanvasHeight) }

        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isTornDown else { return }
            if snapshot.0 || self.fallbackInitialImage != nil {
                self.isWarningBorderActive = false
                self.borderWindow?.setWarning(false)
                self.stepBarView?.setStepButtonsEnabled(false)
                self.badgeWindow?.updateStatus(
                    width: max(snapshot.1, self.targetPixelWidth),
                    height: max(snapshot.2, self.targetPixelHeight),
                    text: NSLocalizedString("捕获已中断，可保存或复制", comment: ""),
                    tone: .interrupted
                )
            } else {
                self.stopStreamAndTearDown(restoreApp: true)
                NSSound.beep()
                ClipboardToast.showCopied(
                    message: NSLocalizedString("滚动截图已中断", comment: "notification"),
                    isWarning: true
                )
            }
        }
    }

    // MARK: - 2. 独立实时运动追踪层（trackingQueue）

    private func drainTrackingQueue(allowStoppedFlush: Bool) {
        // 非收尾阶段每次最多连续处理 4 帧后主动让出串行队列，保证边缘反馈等任务不被 60/120Hz 来帧饿死
        let maxBatch = allowStoppedFlush ? Int.max : 4
        var processed = 0
        while processed < maxBatch {
            if !allowStoppedFlush && isSessionStopped {
                frameBuffer.clear()
                locked { isTrackingScheduled = false }
                return
            }

            guard let captured = frameBuffer.popNext() else {
                let shouldContinue = locked { () -> Bool in
                    if frameBuffer.count > 0 && (allowStoppedFlush || !isStopped) {
                        return true
                    }
                    isTrackingScheduled = false
                    return false
                }
                if !shouldContinue { return }
                continue
            }

            processTrackedFrame(captured)
            processed += 1
        }

        // 达到单批上限后若仍有待处理帧，重新异步排程让出队列
        let reschedule = locked { () -> Bool in
            if !isStopped && frameBuffer.count > 0 {
                return true
            }
            isTrackingScheduled = false
            return false
        }
        if reschedule {
            trackingQueue.async { [weak self] in
                self?.drainTrackingQueue(allowStoppedFlush: false)
            }
        }
    }

    private func processTrackedFrame(_ captured: ScrollCapturedFrame) {
        let start = ProcessInfo.processInfo.systemUptime
        guard let features = ScrollFrameFeatures.extract(from: captured.pixels) else {
            pixelPool.recycle(captured.pixels.data)
            return
        }

        let trackResult = tracker.process(
            frameID: captured.id,
            timestamp: captured.timestamp,
            features: features,
            makePixels: { captured.pixels },
            motionHint: captured.motionHint
        )
        let trackMs = (ProcessInfo.processInfo.systemUptime - start) * 1000.0
        let nowUptime = ProcessInfo.processInfo.systemUptime

        var shouldRecycleCurrentPixels = true
        var jobsToEnqueue: [ScrollStitchJob] = []

        if trackResult.isInitializedFrame, let first = trackResult.resolvedFrames.first {
            shouldRecycleCurrentPixels = false
            jobsToEnqueue.append(ScrollStitchJob(
                frameID: first.frameID,
                timestamp: first.timestamp,
                estimatedY: first.estimatedY,
                features: first.features,
                pixels: first.pixels
            ))
        } else if trackResult.isUnchanged {
            if trackResult.hasLocalVisualChange {
                locked {
                    stepController.observeVisualActivity(at: nowUptime, isTrackerGapConfirmed: false, gapRecoveryDirection: .undecided)
                }
            }
        } else if let signedDeltaY = trackResult.signedDeltaY {
            // 将真实画面位移反馈给闭环步进控制器，完成方向校准与自适应增益调节；
            // 关键帧重定位或超大跨屏跳变记为成功重定位移动（不污染增益/符号，也不误增局部失配连击）。
            if abs(signedDeltaY) >= 2 {
                let isRelocJump = trackResult.usedKeyframeRelocalization || abs(signedDeltaY) > features.height
                let activeBandH = trackResult.activeBandHeight
                locked {
                    if isRelocJump {
                        stepController.observeRelocalizedMotion(at: nowUptime)
                    } else {
                        stepController.observeVisualMotion(signedDeltaY: signedDeltaY, at: nowUptime)
                        if let activeBandH {
                            stepController.observeEffectiveActiveHeight(activeBandH)
                        }
                    }
                }
            }

            let knownRange = locked { latestConfirmedRange }
            let frameH = features.height
            let margin = max(16, frameH / 10)
            let knownBottomEdgeY = knownRange.upperBound - frameH
            let knownTopEdgeY = knownRange.lowerBound

            for resolved in trackResult.resolvedFrames {
                let needsStitch = !knownRange.isEmpty
                    && (resolved.estimatedY >= knownBottomEdgeY - margin || resolved.estimatedY <= knownTopEdgeY + margin)
                if knownRange.isEmpty || needsStitch || resolved.wasRecovered {
                    if resolved.frameID == captured.id {
                        shouldRecycleCurrentPixels = false
                    }
                    jobsToEnqueue.append(ScrollStitchJob(
                        frameID: resolved.frameID,
                        timestamp: resolved.timestamp,
                        estimatedY: resolved.estimatedY,
                        features: resolved.features,
                        pixels: resolved.pixels
                    ))
                } else if resolved.frameID != captured.id {
                    pixelPool.recycle(resolved.pixels.data)
                }
            }
        } else if trackResult.signedDeltaY == nil {
            shouldRecycleCurrentPixels = false
            let gapInfo: (isConfirmed: Bool, recoveryDirection: ScrollDirection) = {
                if case .gapConfirmed(let recoveryDir, _) = trackResult.state {
                    return (true, recoveryDir)
                }
                return (false, .undecided)
            }()
            locked {
                stepController.observeVisualActivity(
                    at: nowUptime,
                    isTrackerGapConfirmed: gapInfo.isConfirmed,
                    gapRecoveryDirection: gapInfo.recoveryDirection
                )
            }
        }

        if shouldRecycleCurrentPixels {
            pixelPool.recycle(captured.pixels.data)
        }

        var scheduleStitch = false
        let prevStateAndViewport: (ScrollTrackingState, Int) = locked {
            let prev = (latestTrackingState, latestViewportY)
            diagnostics.recordTrackingDuration(ms: trackMs)
            if trackResult.isUnchanged {
                diagnostics.duplicateSkippedFrames += 1
            } else if trackResult.signedDeltaY != nil {
                diagnostics.trackingSuccessCount += 1
            } else {
                diagnostics.transientMismatchCount += 1
            }
            if trackResult.usedMultiFrameRecovery {
                diagnostics.multiFrameRecoveryCount += 1
            }
            if trackResult.usedKeyframeRelocalization {
                diagnostics.keyframeRelocalizationCount += 1
            }
            if trackResult.confirmedNewGap {
                diagnostics.confirmedGapCount += 1
            }
            if trackResult.consecutiveMismatchDurationMs > diagnostics.maxConsecutiveMismatchMs {
                diagnostics.maxConsecutiveMismatchMs = trackResult.consecutiveMismatchDurationMs
            }

            latestViewportY = trackResult.viewportY
            latestTrackingState = trackResult.state

            if !jobsToEnqueue.isEmpty {
                for job in jobsToEnqueue {
                    enqueueStitchJobLocked(job)
                }
                if !isStitchScheduled {
                    isStitchScheduled = true
                    scheduleStitch = true
                }
            }
            return prev
        }

        if scheduleStitch {
            stitchQueue.async { [weak self] in
                self?.drainStitchQueue()
            }
        } else if prevStateAndViewport.0 != trackResult.state
            || abs(prevStateAndViewport.1 - trackResult.viewportY) >= 12 {
            stitchQueue.async { [weak self] in
                self?.schedulePreviewRefreshIfNeeded(force: prevStateAndViewport.0 != trackResult.state)
            }
        }

        if prevStateAndViewport.0 != trackResult.state {
            let stateSnapshot = trackResult.state
            let sizeSnap = locked { (latestCanvasWidth, latestCanvasHeight, hasReachedMaxHeight) }
            DispatchQueue.main.async { [weak self] in
                self?.applyTrackingStateUI(
                    state: stateSnapshot,
                    width: sizeSnap.0,
                    height: sizeSnap.1,
                    reachedMax: sizeSnap.2
                )
            }
        }
    }

    private func enqueueStitchJobLocked(_ job: ScrollStitchJob) {
        if pendingStitchJobs.count >= maxPendingStitchJobs {
            if pendingStitchJobs.count >= 3 {
                let mid = pendingStitchJobs.count / 2
                let removed = pendingStitchJobs.remove(at: mid)
                pixelPool.recycle(removed.pixels.data)
            } else if !pendingStitchJobs.isEmpty {
                let removed = pendingStitchJobs.removeFirst()
                pixelPool.recycle(removed.pixels.data)
            }
            diagnostics.recordDrop(.stitchQueueOverflow)
        }
        pendingStitchJobs.append(job)
    }

    // MARK: - 3. 异步高精度拼接与预览层（stitchQueue）

    private func drainStitchQueue() {
        while true {
            let nextJob: ScrollStitchJob? = locked {
                guard !pendingStitchJobs.isEmpty else {
                    isStitchScheduled = false
                    return nil
                }
                return pendingStitchJobs.removeFirst()
            }
            guard let job = nextJob else { return }
            executeStitchJob(job)
        }
    }

    private func executeStitchJob(_ job: ScrollStitchJob) {
        let stitchStart = ProcessInfo.processInfo.systemUptime
        let result: ScrollCanvasCommitResult
        if !canvas.hasContent {
            result = canvas.initialize(with: job.pixels, features: job.features)
        } else {
            result = canvas.submit(frame: job.pixels, features: job.features, estimatedY: job.estimatedY)
        }
        let stitchMs = (ProcessInfo.processInfo.systemUptime - stitchStart) * 1000.0

        switch result {
        case .initialized(let totalH):
            let w = canvas.currentWidth
            let range = canvas.confirmedRange
            let progress = canvas.capacityProgress
            let nowUptime = ProcessInfo.processInfo.systemUptime
            let deferredStart: (direction: ScrollDirection, command: ScrollStepCommand?) = locked {
                hasCanvasInitialized = true
                canvasEdgeRevision += 1
                latestCanvasWidth = w
                latestCanvasHeight = totalH
                latestConfirmedRange = range
                latestCapacityProgress = progress
                diagnostics.recordStitchDuration(ms: stitchMs)
                diagnostics.outputWidth = w
                diagnostics.outputHeight = totalH
                let holdDir = deferredHoldDirection
                let tapDir = deferredTapDirection
                deferredHoldDirection = .undecided
                deferredTapDirection = .undecided
                guard !isStopped, !isPausedForMenu, !hasReachedMaxHeight else {
                    return (.undecided, nil)
                }
                if holdDir == .up || holdDir == .down {
                    // 在同一锁内原子启动延后长按步进，杜绝释放锁到主线程调度之间丢失 pressEnd 造成无限连发
                    let cmd = stepController.beginHold(direction: holdDir, at: nowUptime)
                    return (holdDir, cmd)
                }
                if tapDir == .up || tapDir == .down {
                    // 启动期间用户已点击并松手：首帧就绪后立即补发单步，不吞掉前几下点击
                    let cmd = stepController.triggerSingleStep(direction: tapDir, at: nowUptime)
                    return (tapDir, cmd)
                }
                return (.undecided, nil)
            }
            if let cmd = deferredStart.command {
                startStepSettleTimerIfNeeded()
                dispatchStepCommand(cmd)
            }
            schedulePreviewRefreshIfNeeded(force: true)
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isTornDown else { return }
                self.badgeWindow?.updateStatus(
                    width: w,
                    height: totalH,
                    text: NSLocalizedString("按 ↑↓ 步进滚动", comment: ""),
                    tone: .active
                )
                if deferredStart.command != nil {
                    self.stepBarView?.setActiveStepDirection(deferredStart.direction)
                }
            }

        case .extended(_, _, _, let totalH):
            let w = canvas.currentWidth
            let range = canvas.confirmedRange
            let progress = canvas.capacityProgress
            let lastDir = canvas.lastExtendedDirection
            let strips = canvas.committedStripCount
            let feedback = canvas.edgeFeedback(for: result, job: job)
            locked {
                canvasEdgeRevision += 1
                latestCanvasWidth = w
                latestCanvasHeight = totalH
                latestConfirmedRange = range
                latestCapacityProgress = progress
                latestExtendedDirection = lastDir
                diagnostics.recordStitchDuration(ms: stitchMs)
                diagnostics.committedAppendCount += 1
                diagnostics.committedStripCount = strips
                diagnostics.outputWidth = w
                diagnostics.outputHeight = totalH
            }
            if let feedback {
                trackingQueue.async { [weak self] in
                    self?.tracker.applyEdgeFeedback(feedback)
                }
            }
            schedulePreviewRefreshIfNeeded(force: false)
            let currentTrackingState = locked { latestTrackingState }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isTornDown, !self.hasReachedMaxHeight else { return }
                self.hasDisplayedAppendedStatus = true
                if case .gapConfirmed = currentTrackingState {
                    return
                }
                self.clearWarningBorder()
                self.badgeWindow?.updateStatus(
                    width: w,
                    height: totalH,
                    text: NSLocalizedString("已拼接", comment: ""),
                    tone: .active
                )
            }

        case .covered:
            pixelPool.recycle(job.pixels.data)
            locked { diagnostics.recordStitchDuration(ms: stitchMs) }
            schedulePreviewRefreshIfNeeded(force: false)

        case .rejected:
            let feedback = canvas.edgeFeedback(for: result, job: job)
            let rejectedRevision = locked { () -> UInt64 in
                diagnostics.rejectedStitchCount += 1
                diagnostics.recordStitchDuration(ms: stitchMs)
                return canvasEdgeRevision
            }
            if let feedback {
                trackingQueue.async { [weak self] in
                    guard let self else { return }
                    // 若画布边缘在此期间已由后续帧成功推进，绝不用过期拒绝反馈把追踪器倒带回旧边缘
                    let isStale = self.locked { self.canvasEdgeRevision != rejectedRevision }
                    if isStale {
                        self.pixelPool.recycle(job.pixels.data)
                        return
                    }
                    self.tracker.applyEdgeFeedback(feedback)
                }
            } else {
                pixelPool.recycle(job.pixels.data)
            }

        case .reachedMaxHeight(let totalH):
            pixelPool.recycle(job.pixels.data)
            cancelStepping()
            let w = canvas.currentWidth
            let firstHit = locked { () -> Bool in
                diagnostics.recordStitchDuration(ms: stitchMs)
                let wasReached = hasReachedMaxHeight
                hasReachedMaxHeight = true
                latestCanvasHeight = totalH
                latestCapacityProgress = 1.0
                return !wasReached
            }
            schedulePreviewRefreshIfNeeded(force: true)
            stopCaptureStreamOnly()
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isTornDown else { return }
                self.isWarningBorderActive = false
                self.borderWindow?.setWarning(false)
                self.borderWindow?.setLimitReached(true)
                self.stepBarView?.setStepButtonsEnabled(false)
                self.badgeWindow?.updateStatus(
                    width: w,
                    height: totalH,
                    text: NSLocalizedString("已达最大长度", comment: ""),
                    tone: .warning
                )
                if firstHit {
                    NSSound.beep()
                }
            }
        }
    }

    private func schedulePreviewRefreshIfNeeded(force: Bool) {
        guard canvas.hasContent else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let minInterval: TimeInterval = 0.035

        let snap = locked { (latestViewportY, latestTrackingState, latestCapacityProgress, latestExtendedDirection) }
        let gapEdge = Self.gapEdge(for: snap.1)
        let changed = (canvas.totalHeight != lastRenderedCanvasHeight)
            || (abs(snap.0 - lastRenderedViewportY) >= 8)
            || (gapEdge != lastRenderedGapEdge)
        guard force || changed else { return }

        trailingPreviewWorkItem?.cancel()
        if force || (now - lastPreviewRenderUptime >= minInterval) {
            renderAndPushPreview(
                viewportY: snap.0,
                trackingState: snap.1,
                capacityProgress: snap.2,
                extendedDirection: snap.3
            )
        } else {
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.canvas.hasContent else { return }
                let latest = self.locked { (self.latestViewportY, self.latestTrackingState, self.latestCapacityProgress, self.latestExtendedDirection) }
                self.renderAndPushPreview(
                    viewportY: latest.0,
                    trackingState: latest.1,
                    capacityProgress: latest.2,
                    extendedDirection: latest.3
                )
            }
            trailingPreviewWorkItem = item
            stitchQueue.asyncAfter(deadline: .now() + 0.09, execute: item)
        }
    }

    private func renderAndPushPreview(viewportY: Int,
                                      trackingState: ScrollTrackingState,
                                      capacityProgress: Double,
                                      extendedDirection: ScrollDirection) {
        let start = ProcessInfo.processInfo.systemUptime
        guard let snapshot = canvas.makePreviewSnapshot(
            maxHeightPixels: 1600,
            focusViewportY: viewportY
        ) else { return }
        let renderMs = (ProcessInfo.processInfo.systemUptime - start) * 1000.0

        lastPreviewRenderUptime = ProcessInfo.processInfo.systemUptime
        lastRenderedViewportY = viewportY
        lastRenderedCanvasHeight = canvas.totalHeight
        let gapEdge = Self.gapEdge(for: trackingState)
        lastRenderedGapEdge = gapEdge

        locked {
            diagnostics.recordPreviewDuration(ms: renderMs)
        }

        let docSpan = max(1, snapshot.documentRange.count)
        let vpStart = CGFloat(viewportY - snapshot.documentRange.lowerBound) / CGFloat(docSpan)
        let vpEnd = CGFloat(viewportY + canvas.frameHeight - snapshot.documentRange.lowerBound) / CGFloat(docSpan)
        let clampedStart = min(1.0, max(0.0, vpStart))
        let clampedEnd = min(1.0, max(clampedStart, vpEnd))
        let viewportNorm: ClosedRange<CGFloat>? = (canvas.totalHeight > canvas.frameHeight + 16)
            ? (clampedStart...clampedEnd)
            : nil

        let width = canvas.currentWidth
        let height = canvas.totalHeight
        let anchorTop = (extendedDirection == .up)

        DispatchQueue.main.async { [weak self] in
            self?.updatePreviewPanel(
                image: snapshot.image,
                width: width,
                height: height,
                anchorTop: anchorTop,
                capacityProgress: capacityProgress,
                isTruncated: snapshot.isTruncated,
                viewportNormalizedRange: viewportNorm,
                gapEdge: gapEdge
            )
        }
    }

    private static func gapEdge(for state: ScrollTrackingState) -> ScrollPreviewGapEdge? {
        guard case .gapConfirmed(let recoveryDir, _) = state else { return nil }
        switch recoveryDir {
        case .down:
            return .top
        case .up:
            return .bottom
        case .undecided:
            return nil
        }
    }

    // MARK: - 4. 主线程克制状态与预览刷新

    private func applyTrackingStateUI(state: ScrollTrackingState,
                                      width: Int,
                                      height: Int,
                                      reachedMax: Bool) {
        guard !isTornDown, !isSessionStopped, !reachedMax else { return }
        let displayW = max(width, targetPixelWidth)
        let displayH = max(height, targetPixelHeight)

        switch state {
        case .idle:
            break
        case .tracking, .relocalized:
            clearWarningBorder()
            let key = hasDisplayedAppendedStatus ? "已拼接" : "按 ↑↓ 步进滚动"
            badgeWindow?.updateStatus(
                width: displayW,
                height: displayH,
                text: NSLocalizedString(key, comment: ""),
                tone: .active
            )

        case .temporarilyLost, .awaitingConfirmation:
            break

        case .gapConfirmed(let recoveryDirection, _):
            if !isWarningBorderActive {
                isWarningBorderActive = true
                borderWindow?.setWarning(true)
            }
            let warnKey: String
            switch recoveryDirection {
            case .down:
                warnKey = "已脱节，请稍向下回滚接上"
            case .up:
                warnKey = "已脱节，请稍向上回滚接上"
            case .undecided:
                warnKey = "已脱节，请稍回滚接上"
            }
            badgeWindow?.updateStatus(
                width: displayW,
                height: displayH,
                text: NSLocalizedString(warnKey, comment: ""),
                tone: .warning
            )
        }
    }

    private func updatePreviewPanel(image: CGImage?,
                                    width: Int,
                                    height: Int,
                                    anchorTop: Bool,
                                    capacityProgress: Double,
                                    isTruncated: Bool,
                                    viewportNormalizedRange: ClosedRange<CGFloat>?,
                                    gapEdge: ScrollPreviewGapEdge?) {
        guard !isTornDown, let previewPanel, let image, width > 0, height > 0 else { return }
        let aspect = CGFloat(width) / CGFloat(height)
        guard let newFrame = ScrollCaptureGeometry.previewPanelFrame(
            selectionInScreen: selectionInScreen,
            screenVisibleFrame: screen.visibleFrame,
            contentAspectRatio: aspect
        ) else {
            previewPanel.orderOut(nil)
            return
        }
        let fullScaledHeight = CGFloat(height) * CGFloat(image.width) / CGFloat(max(1, width))
        let truncated = isTruncated || (CGFloat(image.height) < fullScaledHeight - 2)
        previewPanel.update(
            image: image,
            frame: newFrame,
            anchorTop: anchorTop,
            capacityProgress: capacityProgress,
            isContentTruncated: truncated,
            viewportNormalizedRange: viewportNormalizedRange,
            gapEdge: gapEdge
        )
        if !previewPanel.isVisible {
            previewPanel.orderFrontRegardless()
        }
    }

    private func clearWarningBorder() {
        guard isWarningBorderActive else { return }
        isWarningBorderActive = false
        borderWindow?.setWarning(false)
    }

    // MARK: - 输出与收尾（先停步进与采集，再排空追踪与待拼接队列，不丢失最后几帧）

    private func finishWithCopy() {
        finalizeCapture(restoreAppOnTeardown: true) { image in
            guard let image else {
                NSSound.beep()
                return
            }
            let ok = SnapshotCaptureController.copyImageToPasteboard(image)
            if ok {
                ClipboardToast.showCopied(message: NSLocalizedString("已复制截图到剪贴板", comment: "notification"))
            } else {
                NSSound.beep()
                ClipboardToast.showCopied(
                    message: NSLocalizedString("无法写入剪贴板", comment: "notification"),
                    isWarning: true
                )
            }
        }
    }

    private func finishWithSavePanel() {
        let previousApp = previousApplication
        finalizeCapture(restoreAppOnTeardown: false) { image in
            guard let image else {
                SnapshotCaptureController.restorePreviousApplication(previousApp)
                NSSound.beep()
                return
            }
            SnapshotCaptureController.presentSavePanel(for: image, restoring: previousApp)
        }
    }

    private func finishWithQuickSave(to directoryPath: String, displayName: String, isFavorite: Bool) {
        finalizeCapture(restoreAppOnTeardown: true) { image in
            guard let image else {
                NSSound.beep()
                ClipboardToast.showCopied(message: NSLocalizedString("保存截图失败", comment: "notification"), isWarning: true)
                return
            }
            SnapshotCaptureController.quickSave(
                image,
                to: directoryPath,
                displayName: displayName,
                isFavorite: isFavorite
            )
        }
    }

    private func showFavoriteSaveMenu(anchoredTo button: NSView) {
        cancelStepping()
        locked { isPausedForMenu = true }
        eventTap?.setPausedForMenu(true)
        let (menu, delegate) = SnapshotCaptureController.buildFavoriteSaveMenu(
            onQuickSave: { [weak self] path, displayName, isFavorite in
                self?.finishWithQuickSave(to: path, displayName: displayName, isFavorite: isFavorite)
            },
            onSaveOther: { [weak self] in
                self?.finishWithSavePanel()
            }
        )
        favoriteMenuDelegate = delegate
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: button)
        favoriteMenuDelegate = nil
        eventTap?.setPausedForMenu(false)
        locked {
            if !isStopped {
                isPausedForMenu = false
            }
        }
    }

    private func finalizeCapture(restoreAppOnTeardown: Bool, completion: @escaping (CGImage?) -> Void) {
        cancelStepping()
        eventTap?.stop()
        stepBarView?.setControlsEnabled(false)
        toolbarView?.setActionsEnabled(false)

        let activeStream = detachActiveStream()

        Task { [weak self] in
            if let activeStream {
                try? await activeStream.stopCapture()
            }
            guard let self else { return }
            self.captureQueue.async { [weak self] in
                guard let self else { return }
                self.trackingQueue.async { [weak self] in
                    guard let self else { return }
                    self.drainTrackingQueue(allowStoppedFlush: true)
                    self.stitchQueue.async { [weak self] in
                        guard let self else { return }
                        self.trailingPreviewWorkItem?.cancel()
                        self.trailingPreviewWorkItem = nil
                        self.drainStitchQueue()
                        let finalImage = self.canvas.makeFinalImage() ?? self.fallbackInitialImage
                        let outW = self.canvas.hasContent ? self.canvas.currentWidth : self.targetPixelWidth
                        let outH = self.canvas.hasContent ? self.canvas.totalHeight : self.targetPixelHeight
                        self.locked {
                            self.diagnostics.outputWidth = outW
                            self.diagnostics.outputHeight = outH
                        }
                        self.logSessionDiagnosticsOnce()
                        self.canvas.reset()
                        self.trackingQueue.async { [weak self] in
                            self?.tracker.reset()
                            self?.frameBuffer.clear()
                            self?.pixelPool.clear()
                        }
                        DispatchQueue.main.async {
                            self.tearDownWindows(restoreApp: restoreAppOnTeardown)
                            self.onSessionEnded()
                            completion(finalImage)
                        }
                    }
                }
            }
        }
    }

    private func detachActiveStream(skipIfAlreadyStopped: Bool = false) -> SCStream? {
        locked {
            if skipIfAlreadyStopped && isStopped { return nil }
            isAppInitiatedStop = true
            isStopped = true
            let current = stream
            stream = nil
            return current
        }
    }

    private func stopStreamAsync(_ activeStream: SCStream?) {
        guard let activeStream else { return }
        Task {
            try? await activeStream.stopCapture()
        }
    }

    private func stopCaptureStreamOnly() {
        stopStreamAsync(detachActiveStream(skipIfAlreadyStopped: true))
    }

    private func stopStreamAndTearDown(restoreApp: Bool) {
        cancelStepping()
        let activeStream = detachActiveStream()
        tearDownWindows(restoreApp: restoreApp)
        onSessionEnded()
        releaseCaptureResourcesAsync()
        stopStreamAsync(activeStream)
    }

    private func releaseCaptureResourcesAsync() {
        let droppedJobs = locked { () -> [ScrollStitchJob] in
            let jobs = pendingStitchJobs
            pendingStitchJobs.removeAll(keepingCapacity: false)
            return jobs
        }
        for job in droppedJobs {
            pixelPool.recycle(job.pixels.data)
        }
        frameBuffer.clear()
        trackingQueue.async { [weak self] in
            self?.tracker.reset()
        }
        stitchQueue.async { [weak self] in
            guard let self else { return }
            self.trailingPreviewWorkItem?.cancel()
            self.trailingPreviewWorkItem = nil
            self.canvas.reset()
            self.pixelPool.clear()
        }
    }

    private func logSessionDiagnosticsOnce() {
        let summary: String? = locked {
            guard !hasLoggedSummary else { return nil }
            hasLoggedSummary = true
            let bufMetrics = frameBuffer.metricsSnapshot
            if bufMetrics.peakCount > diagnostics.bufferPeakCount {
                diagnostics.bufferPeakCount = bufMetrics.peakCount
            }
            if bufMetrics.peakBytes > diagnostics.bufferPeakBytes {
                diagnostics.bufferPeakBytes = bufMetrics.peakBytes
            }
            if diagnostics.outputWidth == 0 {
                diagnostics.outputWidth = max(latestCanvasWidth, targetPixelWidth)
            }
            if diagnostics.outputHeight == 0 {
                diagnostics.outputHeight = max(latestCanvasHeight, targetPixelHeight)
            }
            let gainStr = String(format: "%.2f", stepController.estimatedPixelsPerWheelUnit)
            let steps = stepController.completedStepCount
            let blocked = blockedPhysicalWheelCount
            let edges = stepEdgeReachedCount
            let retries = stepAnchorRetryCount
            let anchorIdx = stepController.lockedAnchorIndex ?? -1
            return "mode=step steps=\(steps) gain=\(gainStr) wheelSign=\(stepController.wheelSignForDown) anchor=\(anchorIdx) edges=\(edges) anchorRetry=\(retries) blockedWheel=\(blocked) "
                + diagnostics.formattedSummary(targetFPS: targetFPS)
        }
        if let summary {
            Self.logger.notice("会话结束: \(summary, privacy: .public)")
        }
    }

    private func tearDownWindows(restoreApp: Bool) {
        guard !isTornDown else { return }
        isTornDown = true
        logSessionDiagnosticsOnce()

        favoriteMenuDelegate = nil
        let tap = locked { () -> ScrollInputEventTap? in
            let current = eventTap
            eventTap = nil
            return current
        }
        tap?.stop()

        for mask in dimMaskWindows {
            mask.tearDown()
        }
        dimMaskWindows.removeAll()
        borderWindow?.tearDown()
        borderWindow = nil
        badgeWindow?.tearDown()
        badgeWindow = nil
        leftBarPanel?.tearDown()
        leftBarPanel = nil
        rightBarPanel?.tearDown()
        rightBarPanel = nil
        stepBarView = nil
        toolbarView = nil
        previewPanel?.tearDown()
        previewPanel = nil

        if restoreApp {
            SnapshotCaptureController.restorePreviousApplication(previousApplication)
        }
    }

    private var isSessionStopped: Bool {
        locked { isStopped }
    }

    private func locked<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }
}

/// 步进长截图会话期输入事件管理：
/// - 拦截选区内的用户物理滚轮，仅放行本软件带 `syntheticEventUserData` 标记的步进滚轮脉冲；
/// - 接管 `↑` / `↓` 方向键（短按单步、长按连续、松手即停）、`ESC` 取消与回车确认复制。
private final class ScrollInputEventTap: @unchecked Sendable {
    private let selectionInQuartz: CGRect
    private let onCancel: () -> Void
    private let onConfirmCopy: () -> Void
    private let onStepPressStart: (ScrollDirection) -> Void
    private let onStepPressEnd: (ScrollDirection) -> Void
    private let onPhysicalWheelBlocked: () -> Void

    private let lock = NSLock()
    private var machPort: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapRunLoop: CFRunLoop?
    private var isStopped = false
    private var isPausedForMenu = false
    private var heldKeyDirection: ScrollDirection = .undecided
    private var syntheticScrollTarget: CGPoint?

    init(selectionInQuartz: CGRect,
         onCancel: @escaping () -> Void,
         onConfirmCopy: @escaping () -> Void,
         onStepPressStart: @escaping (ScrollDirection) -> Void,
         onStepPressEnd: @escaping (ScrollDirection) -> Void,
         onPhysicalWheelBlocked: @escaping () -> Void) {
        self.selectionInQuartz = selectionInQuartz
        self.onCancel = onCancel
        self.onConfirmCopy = onConfirmCopy
        self.onStepPressStart = onStepPressStart
        self.onStepPressEnd = onStepPressEnd
        self.onPhysicalWheelBlocked = onPhysicalWheelBlocked
    }

    func start() -> Bool {
        let mask = CGEventMask(
            (1 << CGEventType.scrollWheel.rawValue)
                | (1 << CGEventType.keyDown.rawValue)
                | (1 << CGEventType.keyUp.rawValue)
        )
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let instance = Unmanaged<ScrollInputEventTap>.fromOpaque(refcon).takeUnretainedValue()
                return instance.handleEvent(type: type, event: event)
            },
            userInfo: refcon
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        locked {
            machPort = port
            runLoopSource = source
        }

        let readySemaphore = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            let rl = CFRunLoopGetCurrent()
            let shouldRun = self.locked { () -> Bool in
                guard !self.isStopped, let src = self.runLoopSource else { return false }
                self.tapRunLoop = rl
                CFRunLoopAddSource(rl, src, .commonModes)
                return true
            }
            if shouldRun {
                CGEvent.tapEnable(tap: port, enable: true)
            }
            readySemaphore.signal()
            if shouldRun {
                CFRunLoopRun()
            }
        }
        thread.name = "com.finderright.scrollcapture.tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        _ = readySemaphore.wait(timeout: .now() + 0.1)
        return true
    }

    func stop() {
        let state = locked { () -> (CFMachPort?, CFRunLoopSource?, CFRunLoop?) in
            guard !isStopped else { return (nil, nil, nil) }
            isStopped = true
            heldKeyDirection = .undecided
            syntheticScrollTarget = nil
            let port = machPort
            let source = runLoopSource
            let rl = tapRunLoop
            machPort = nil
            runLoopSource = nil
            tapRunLoop = nil
            return (port, source, rl)
        }
        if let port = state.0 {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        if let rl = state.2 {
            if let source = state.1 {
                CFRunLoopRemoveSource(rl, source, .commonModes)
            }
            CFRunLoopStop(rl)
        }
    }

    func setPausedForMenu(_ paused: Bool) {
        locked {
            isPausedForMenu = paused
            if paused { heldKeyDirection = .undecided }
        }
    }

    func setSyntheticScrollTarget(_ point: CGPoint?) {
        locked {
            syntheticScrollTarget = point
        }
    }

    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let prevHeld = locked { () -> ScrollDirection in
                let d = heldKeyDirection
                heldKeyDirection = .undecided
                return d
            }
            if prevHeld != .undecided {
                DispatchQueue.main.async { [onStepPressEnd] in onStepPressEnd(prevHeld) }
            }
            let port = locked { !isStopped ? machPort : nil }
            if let port {
                CGEvent.tapEnable(tap: port, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        let stopped = locked { isStopped }
        guard !stopped else { return Unmanaged.passUnretained(event) }

        switch type {
        case .scrollWheel:
            // 只放行本软件发出的带专属标记的步进滚轮脉冲，并在路由前原地重写目标坐标（不移动系统光标）；
            // 吞掉选区内的用户物理滚轮。
            if event.getIntegerValueField(.eventSourceUserData) == ScrollStepController.syntheticEventUserData {
                if let target = locked({ syntheticScrollTarget }) {
                    event.location = target
                }
                return Unmanaged.passUnretained(event)
            }
            if selectionInQuartz.contains(event.location) {
                onPhysicalWheelBlocked()
                return nil
            }
            return Unmanaged.passUnretained(event)

        case .keyDown:
            if locked({ isPausedForMenu }) {
                return Unmanaged.passUnretained(event)
            }
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let modFlags = event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
            if modFlags.isEmpty {
                if keyCode == 53 { // ESC
                    DispatchQueue.main.async { [onCancel] in onCancel() }
                    return nil
                }
                if keyCode == 36 || keyCode == 76 { // Return / Enter
                    DispatchQueue.main.async { [onConfirmCopy] in onConfirmCopy() }
                    return nil
                }
                if keyCode == 126 || keyCode == 125 { // Up / Down Arrow
                    let dir: ScrollDirection = (keyCode == 126) ? .up : .down
                    let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                    if !isRepeat {
                        locked { heldKeyDirection = dir }
                        DispatchQueue.main.async { [onStepPressStart] in onStepPressStart(dir) }
                    }
                    return nil
                }
            }
            return Unmanaged.passUnretained(event)

        case .keyUp:
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            if keyCode == 126 || keyCode == 125 {
                let dir: ScrollDirection = (keyCode == 126) ? .up : .down
                let shouldEnd = locked { () -> Bool in
                    guard heldKeyDirection == dir else { return false }
                    heldKeyDirection = .undecided
                    return true
                }
                if shouldEnd {
                    DispatchQueue.main.async { [onStepPressEnd] in onStepPressEnd(dir) }
                }
                return nil
            }
            return Unmanaged.passUnretained(event)

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
