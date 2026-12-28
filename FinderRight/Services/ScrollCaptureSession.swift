import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import FinderRightKit
import os
import ScreenCaptureKit

/// 闭环步进滚动长截图采集会话（四层解耦管线 + 自适应步进控制）。
/// 步进派发与两层指针交接位于 `ScrollCaptureSession+Stepping.swift`，输入拦截位于 `ScrollInputEventTap.swift`。
final class ScrollCaptureSession: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.finderright.app", category: "ScrollCapture")

    let screen: NSScreen
    private let selectionInScreen: CGRect
    let selectionInQuartz: CGRect
    private let fallbackInitialImage: CGImage?
    private let previousApplication: NSRunningApplication?
    private let displayColorSpace: CGColorSpace?
    private let targetFPS: Int
    let targetPixelWidth: Int
    let targetPixelHeight: Int
    private let onToggleOff: () -> Void
    private let onSessionEnded: () -> Void

    private let captureQueue = DispatchQueue(label: "com.finderright.scrollcapture.capture", qos: .userInteractive)
    private let trackingQueue = DispatchQueue(label: "com.finderright.scrollcapture.tracking", qos: .userInitiated)
    let stitchQueue = DispatchQueue(label: "com.finderright.scrollcapture.stitch", qos: .userInitiated)
    let stepDispatchQueue = DispatchQueue(label: "com.finderright.scrollcapture.step", qos: .userInteractive)
    let stepTimerQueue = DispatchQueue(label: "com.finderright.scrollcapture.steptimer", qos: .userInteractive)

    private let stateLock = NSLock()
    private let pixelPool = ScrollPixelPool(maxCachedBytes: 36 * 1024 * 1024)
    private let frameBuffer: ScrollFrameBuffer
    private let tracker = ScrollMotionTracker()
    private let canvas = ScrollCanvasStitcher()
    let stepController: ScrollStepController

    private var stream: SCStream?
    var stepSettleTimer: DispatchSourceTimer?
    var isStopped = false
    var isPausedForMenu = false
    private var isAppInitiatedStop = false
    var isTornDown = false
    var hasReachedMaxHeight = false

    private var nextFrameID: UInt64 = 1
    private var lastFramePTS: Double?

    private var isTrackingScheduled = false
    private var isStitchScheduled = false
    private var pendingStitchJobs: [ScrollStitchJob] = []
    private let maxPendingStitchJobs = 24

    private var latestConfirmedRange: Range<Int> = 0..<0
    var latestCanvasWidth: Int = 0
    var latestCanvasHeight: Int = 0
    private var latestCapacityProgress: Double = 0
    private var latestExtendedDirection: ScrollDirection = .undecided
    private var latestViewportY: Int = 0
    var latestTrackingState: ScrollTrackingState = .idle
    var hasCanvasInitialized = false
    private var canvasEdgeRevision: UInt64 = 0
    var deferredHoldDirection: ScrollDirection = .undecided
    var deferredTapDirection: ScrollDirection = .undecided

    private var blockedPhysicalWheelCount: Int = 0
    var stepEdgeReachedCount: Int = 0
    var stepAnchorRetryCount: Int = 0
    private var tapButtonClickCount: Int = 0
    private var appButtonClickCount: Int = 0
    var passthroughStepCount: Int = 0
    var fallbackHandoffStepCount: Int = 0
    var isLeftBarMousePassthrough: Bool = false
    var lastStepUsedPassthrough: Bool = false
    var hasVerifiedPassthrough: Bool = false
    var passthroughUnavailable: Bool = false
    var cachedOverlayWindowIDs: Set<CGWindowID> = []

    var stepEventSource: CGEventSource?

    private var lastPreviewRenderUptime: TimeInterval = 0
    private var lastRenderedViewportY: Int = Int.min
    private var lastRenderedCanvasHeight: Int = 0
    private var lastRenderedGapEdge: ScrollPreviewGapEdge?
    private var trailingPreviewWorkItem: DispatchWorkItem?

    private var diagnostics = ScrollCaptureDiagnostics()
    private var hasLoggedSummary = false

    private var dimMaskWindows: [ScrollDimMaskWindow] = []
    private var borderWindow: ScrollFrameBorderWindow?
    var badgeWindow: ScrollSizeBadgeWindow?
    var leftBarPanel: ScrollFloatingBarPanel?
    private var rightBarPanel: ScrollFloatingBarPanel?
    var stepBarView: ScrollStepBarView?
    private var toolbarView: SnapshotToolbarView?
    private var previewPanel: ScrollPreviewPanel?
    private var favoriteMenuDelegate: AnyObject?
    var eventTap: ScrollInputEventTap?
    var toolbarFramesInQuartz: [CGRect] = []
    var leftToolbarFrameInQuartz: CGRect = .zero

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
        let primaryScreenHeight = Self.primaryScreenHeight(fallback: screen.frame.height)
        self.selectionInQuartz = ScrollCaptureGeometry.quartzRect(
            fromAppKitRect: selectionInScreen,
            primaryScreenHeight: primaryScreenHeight
        )
        self.fallbackInitialImage = fallbackInitialImage
        self.previousApplication = previousApplication
        self.displayColorSpace = screen.colorSpace?.cgColorSpace
        let fps = max(60, min(120, screen.maximumFramesPerSecond))
        self.targetFPS = fps
        let scale = max(1, screen.backingScaleFactor)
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
        let stepButtonRects = setupOverlayWindows()
        let tap = ScrollInputEventTap(
            selectionInQuartz: selectionInQuartz,
            upButtonInQuartz: stepButtonRects.up,
            downButtonInQuartz: stepButtonRects.down,
            onCancel: { [weak self] in self?.cancel() },
            onConfirmCopy: { [weak self] in self?.finishWithCopy() },
            onStepPressStart: { [weak self] dir in self?.handleStepPressStart(dir) },
            onStepPressEnd: { [weak self] dir in self?.handleStepPressEnd(dir) },
            onStepButtonPressHighlightChange: { [weak self] dir in
                self?.stepBarView?.setPressedStepDirection(dir)
            },
            onStepButtonPressStart: { [weak self] dir in
                self?.locked { self?.tapButtonClickCount += 1 }
                self?.handleStepPressStart(dir)
            },
            onStepButtonPressEnd: { [weak self] dir in
                self?.handleStepPressEnd(dir)
            },
            onPhysicalMouseMoved: { [weak self] isInsideStepButtons in
                if !isInsideStepButtons {
                    self?.setLeftBarMousePassthrough(false, sync: false)
                }
            },
            onPhysicalWheelBlocked: { [weak self] in
                self?.locked { self?.blockedPhysicalWheelCount += 1 }
            }
        )
        if tap.start() {
            locked { eventTap = tap }
        } else {
            leftBarPanel?.allowsBecomingKey = true
            rightBarPanel?.allowsBecomingKey = true
            Self.logger.warning("ScrollInputEventTap 创建失败，退回直接定位投递")
        }
        afterShowingOverlays()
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
        guard !isTornDown else { return }
        stopStreamAndTearDown(restoreApp: true)
    }

    var overlayWindowIDs: Set<CGWindowID> {
        var windows: [NSWindow?] = [borderWindow, badgeWindow, leftBarPanel, rightBarPanel, previewPanel]
        windows.append(contentsOf: dimMaskWindows.map { $0 as NSWindow })
        return Set(windows.compactMap { $0 }.filter { $0.windowNumber > 0 }.map { CGWindowID($0.windowNumber) })
    }

    func prepareForReturnToStatic() {
        cancelStepping()
        setLeftBarMousePassthrough(false, sync: false)
        stopCaptureStreamOnly()
        stopEventTap()
        stepBarView?.setControlsEnabled(false)
        toolbarView?.setActionsEnabled(false)
    }

    func stopAndReturnToStatic() {
        cancelStepping()
        let activeStream = detachActiveStream()
        tearDownWindows(restoreApp: false)
        releaseCaptureResourcesAsync()
        stopStreamAsync(activeStream)
    }

    // MARK: - 悬浮窗构建与原地对齐布局

    private func setupOverlayWindows() -> (up: CGRect, down: CGRect) {
        let masks = ScrollCaptureGeometry.dimMaskFrames(
            selectionInScreen: selectionInScreen,
            screenFrame: screen.frame
        ).map { ScrollDimMaskWindow(frame: $0) }
        dimMaskWindows = masks
        masks.forEach { $0.orderFrontRegardless() }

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
            onStepPressStart: { [weak self] dir in
                self?.locked { self?.appButtonClickCount += 1 }
                self?.handleStepPressStart(dir)
            },
            onStepPressEnd: { [weak self] dir in
                self?.handleStepPressEnd(dir)
            },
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
        let leftPanel = ScrollFloatingBarPanel(frame: barFrames.left, contentView: leftBar, onCancel: { [weak self] in self?.cancel() })
        let rightPanel = ScrollFloatingBarPanel(frame: barFrames.right, contentView: rightBar, onCancel: { [weak self] in self?.cancel() })
        leftBarPanel = leftPanel
        rightBarPanel = rightPanel
        leftPanel.orderFrontRegardless()
        rightPanel.orderFrontRegardless()
        leftPanel.layoutIfNeeded()

        let primaryScreenHeight = Self.primaryScreenHeight(fallback: screen.frame.height)
        let leftFrameInQuartz = ScrollCaptureGeometry.quartzRect(fromAppKitRect: leftPanel.frame, primaryScreenHeight: primaryScreenHeight)
        leftToolbarFrameInQuartz = leftFrameInQuartz
        toolbarFramesInQuartz = [
            leftFrameInQuartz,
            ScrollCaptureGeometry.quartzRect(fromAppKitRect: rightPanel.frame, primaryScreenHeight: primaryScreenHeight),
        ]
        let buttonScreenRects = leftBar.stepButtonScreenRects(in: leftPanel)
        let stepButtonQuartzRects = (
            up: ScrollCaptureGeometry.quartzRect(fromAppKitRect: buttonScreenRects.up, primaryScreenHeight: primaryScreenHeight),
            down: ScrollCaptureGeometry.quartzRect(fromAppKitRect: buttonScreenRects.down, primaryScreenHeight: primaryScreenHeight)
        )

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
            preview.update(image: fallbackInitialImage, frame: previewFrame, anchorTop: false,
                           capacityProgress: initialProgress, isContentTruncated: false)
            previewPanel = preview
            preview.orderFrontRegardless()
        }
        let windowIDs = overlayWindowIDs
        locked { cachedOverlayWindowIDs = windowIDs }
        return stepButtonQuartzRects
    }

    private static func primaryScreenHeight(fallback: CGFloat) -> CGFloat {
        NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.screens.first?.frame.height
            ?? fallback
    }

    // MARK: - 采集层（ScreenCaptureKit -> captureQueue）

    private func startCaptureStream(activationDelay: TimeInterval = 0) {
        guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
            handleStartFailure()
            return
        }
        let ownWindowIDs = overlayWindowIDs
        let excludeEntireOwnApp = (previousApplication != nil)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let sourceRect = ScrollCaptureGeometry.displaySourceRect(selectionInScreen: selectionInScreen, screenFrame: screen.frame)
        let startUptime = ProcessInfo.processInfo.systemUptime

        Task { [weak self] in
            guard let self else { return }
            do {
                var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard !self.isSessionStopped else { return }

                func resolveFilterInputs(_ c: SCShareableContent) -> (SCDisplay?, [SCRunningApplication], [SCWindow]) {
                    let display = c.displays.first(where: { $0.displayID == displayID })
                    let apps = excludeEntireOwnApp ? c.applications.filter { $0.processID == ownPID } : []
                    let wins = excludeEntireOwnApp ? [] : c.windows.filter { ownWindowIDs.contains($0.windowID) }
                    return (display, apps, wins)
                }

                var (display, ownApps, excludedWindows) = resolveFilterInputs(content)
                let missingOwnTarget = excludeEntireOwnApp ? ownApps.isEmpty : (!ownWindowIDs.isEmpty && excludedWindows.isEmpty)
                if display == nil || missingOwnTarget {
                    content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                    guard !self.isSessionStopped else { return }
                    (display, ownApps, excludedWindows) = resolveFilterInputs(content)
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

                let filter = excludeEntireOwnApp
                    ? SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
                    : SCContentFilter(display: display, excludingWindows: excludedWindows)

                let config = SCStreamConfiguration()
                config.sourceRect = sourceRect
                config.width = self.targetPixelWidth
                config.height = self.targetPixelHeight
                config.pixelFormat = kCVPixelFormatType_32BGRA
                config.showsCursor = false
                config.scalesToFit = true
                if #available(macOS 14.0, *) { config.captureResolution = .best }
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
                await MainActor.run { self.handleStartFailure() }
            }
        }
    }

    private func handleStartFailure() {
        guard !isTornDown else { return }
        stopStreamAndTearDown(restoreApp: true)
        NSSound.beep()
        ClipboardToast.showCopied(message: NSLocalizedString("无法启动滚动截图", comment: "notification"), isWarning: true)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !locked({ isStopped || isPausedForMenu }) else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: statusRaw) == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        let ptsTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let frameTimestamp = (ptsTime.isValid && ptsTime.isNumeric)
            ? CMTimeGetSeconds(ptsTime)
            : ProcessInfo.processInfo.systemUptime
        if let prevPTS = lastFramePTS, frameTimestamp - prevPTS <= 0.0005 { return }
        lastFramePTS = frameTimestamp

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
        guard let pixels = copiedPixels else { return }

        let preferredDir: ScrollDirection = locked {
            stepController.isStepInFlight ? stepController.activeDirection : .undecided
        }
        let frameID = nextFrameID
        nextFrameID += 1
        frameBuffer.push(ScrollCapturedFrame(id: frameID, timestamp: frameTimestamp, pixels: pixels, preferredDirection: preferredDir))

        let shouldScheduleTracking = locked { () -> Bool in
            diagnostics.validFrames += 1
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
                self.clearWarningBorder()
                self.locked({ self.eventTap })?.setStepButtonsEnabled(false)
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
                ClipboardToast.showCopied(message: NSLocalizedString("滚动截图已中断", comment: "notification"), isWarning: true)
            }
        }
    }

    // MARK: - 实时运动追踪层（trackingQueue）

    private func drainTrackingQueue(allowStoppedFlush: Bool) {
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
                    if frameBuffer.count > 0 && (allowStoppedFlush || !isStopped) { return true }
                    isTrackingScheduled = false
                    return false
                }
                if !shouldContinue { return }
                continue
            }
            processTrackedFrame(captured)
            processed += 1
        }
        let reschedule = locked { () -> Bool in
            if !isStopped && frameBuffer.count > 0 { return true }
            isTrackingScheduled = false
            return false
        }
        if reschedule {
            trackingQueue.async { [weak self] in self?.drainTrackingQueue(allowStoppedFlush: false) }
        }
    }

    private func processTrackedFrame(_ captured: ScrollCapturedFrame) {
        guard let features = ScrollFrameFeatures.extract(from: captured.pixels) else {
            pixelPool.recycle(captured.pixels.data)
            return
        }

        let trackResult = tracker.process(
            frameID: captured.id,
            timestamp: captured.timestamp,
            features: features,
            makePixels: { captured.pixels },
            preferredDirection: captured.preferredDirection
        )
        let nowUptime = ProcessInfo.processInfo.systemUptime
        var shouldRecycleCurrentPixels = true
        var jobsToEnqueue: [ScrollStitchJob] = []

        if trackResult.isInitializedFrame, let first = trackResult.resolvedFrames.first {
            shouldRecycleCurrentPixels = false
            jobsToEnqueue.append(ScrollStitchJob(frameID: first.frameID, timestamp: first.timestamp,
                                                 estimatedY: first.estimatedY, features: first.features, pixels: first.pixels))
        } else if trackResult.isUnchanged {
            if trackResult.hasLocalVisualChange {
                locked {
                    stepController.observeVisualActivity(at: nowUptime, isTrackerGapConfirmed: false, gapRecoveryDirection: .undecided)
                }
            }
        } else if let signedDeltaY = trackResult.signedDeltaY {
            if abs(signedDeltaY) >= 2 {
                let isRelocJump = trackResult.usedKeyframeRelocalization || abs(signedDeltaY) > features.height
                let activeBandH = trackResult.activeBandHeight
                locked {
                    if isRelocJump {
                        stepController.observeRelocalizedMotion(at: nowUptime)
                    } else {
                        stepController.observeVisualMotion(signedDeltaY: signedDeltaY, at: nowUptime)
                        if let activeBandH { stepController.observeEffectiveActiveHeight(activeBandH) }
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
                    if resolved.frameID == captured.id { shouldRecycleCurrentPixels = false }
                    jobsToEnqueue.append(ScrollStitchJob(frameID: resolved.frameID, timestamp: resolved.timestamp,
                                                         estimatedY: resolved.estimatedY, features: resolved.features, pixels: resolved.pixels))
                } else if resolved.frameID != captured.id {
                    pixelPool.recycle(resolved.pixels.data)
                }
            }
        } else {
            shouldRecycleCurrentPixels = false
            let gapInfo: (isConfirmed: Bool, recoveryDirection: ScrollDirection) = {
                if case .gapConfirmed(let recoveryDir) = trackResult.state { return (true, recoveryDir) }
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

        if shouldRecycleCurrentPixels { pixelPool.recycle(captured.pixels.data) }

        var scheduleStitch = false
        let prevStateAndViewport: (ScrollTrackingState, Int) = locked {
            let prev = (latestTrackingState, latestViewportY)
            if trackResult.isUnchanged {
                diagnostics.duplicateSkippedFrames += 1
            } else if trackResult.signedDeltaY != nil {
                diagnostics.trackingSuccessCount += 1
            } else {
                diagnostics.transientMismatchCount += 1
            }
            if trackResult.confirmedNewGap { diagnostics.confirmedGapCount += 1 }
            latestViewportY = trackResult.viewportY
            latestTrackingState = trackResult.state
            if !jobsToEnqueue.isEmpty {
                jobsToEnqueue.forEach { enqueueStitchJobLocked($0) }
                if !isStitchScheduled {
                    isStitchScheduled = true
                    scheduleStitch = true
                }
            }
            return prev
        }

        if scheduleStitch {
            stitchQueue.async { [weak self] in self?.drainStitchQueue() }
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
                self?.applyTrackingStateUI(state: stateSnapshot, width: sizeSnap.0, height: sizeSnap.1, reachedMax: sizeSnap.2)
            }
        }
    }

    private func enqueueStitchJobLocked(_ job: ScrollStitchJob) {
        if pendingStitchJobs.count >= maxPendingStitchJobs {
            let removeIdx = pendingStitchJobs.count >= 3 ? pendingStitchJobs.count / 2 : 0
            pixelPool.recycle(pendingStitchJobs.remove(at: removeIdx).pixels.data)
        }
        pendingStitchJobs.append(job)
    }

    // MARK: - 异步高精度拼接与预览层（stitchQueue）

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
        let result = canvas.hasContent
            ? canvas.submit(frame: job.pixels, features: job.features, estimatedY: job.estimatedY)
            : canvas.initialize(with: job.pixels, features: job.features)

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
                diagnostics.outputWidth = w
                diagnostics.outputHeight = totalH
                let holdDir = deferredHoldDirection
                let tapDir = deferredTapDirection
                deferredHoldDirection = .undecided
                deferredTapDirection = .undecided
                guard !isStopped, !isPausedForMenu, !hasReachedMaxHeight else { return (.undecided, nil) }
                if holdDir == .up || holdDir == .down {
                    return (holdDir, stepController.beginHold(direction: holdDir, at: nowUptime))
                }
                if tapDir == .up || tapDir == .down {
                    return (tapDir, stepController.triggerSingleStep(direction: tapDir, at: nowUptime))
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
                self.badgeWindow?.updateStatus(width: w, height: totalH,
                                               text: NSLocalizedString("按 ↑↓ 步进滚动", comment: ""), tone: .active)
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
                diagnostics.committedAppendCount += 1
                diagnostics.committedStripCount = strips
                diagnostics.outputWidth = w
                diagnostics.outputHeight = totalH
            }
            if let feedback {
                trackingQueue.async { [weak self] in self?.tracker.applyEdgeFeedback(feedback) }
            }
            schedulePreviewRefreshIfNeeded(force: false)
            let currentTrackingState = locked { latestTrackingState }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isTornDown, !self.hasReachedMaxHeight else { return }
                self.hasDisplayedAppendedStatus = true
                if case .gapConfirmed = currentTrackingState { return }
                self.clearWarningBorder()
                self.badgeWindow?.updateStatus(width: w, height: totalH,
                                               text: NSLocalizedString("已拼接", comment: ""), tone: .active)
            }

        case .covered:
            pixelPool.recycle(job.pixels.data)
            schedulePreviewRefreshIfNeeded(force: false)

        case .rejected:
            let feedback = canvas.edgeFeedback(for: result, job: job)
            let rejectedRevision = locked { () -> UInt64 in
                diagnostics.rejectedStitchCount += 1
                return canvasEdgeRevision
            }
            if let feedback {
                trackingQueue.async { [weak self] in
                    guard let self else { return }
                    if self.locked({ self.canvasEdgeRevision != rejectedRevision }) {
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
                self.clearWarningBorder()
                self.borderWindow?.setLimitReached(true)
                self.locked({ self.eventTap })?.setStepButtonsEnabled(false)
                self.stepBarView?.setStepButtonsEnabled(false)
                self.badgeWindow?.updateStatus(width: w, height: totalH,
                                               text: NSLocalizedString("已达最大长度", comment: ""), tone: .warning)
                if firstHit { NSSound.beep() }
            }
        }
    }

    func schedulePreviewRefreshIfNeeded(force: Bool) {
        guard canvas.hasContent else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let snap = locked { (latestViewportY, latestTrackingState, latestCapacityProgress, latestExtendedDirection) }
        let gapEdge = Self.gapEdge(for: snap.1)
        let changed = (canvas.totalHeight != lastRenderedCanvasHeight)
            || (abs(snap.0 - lastRenderedViewportY) >= 8)
            || (gapEdge != lastRenderedGapEdge)
        guard force || changed else { return }

        trailingPreviewWorkItem?.cancel()
        if force || (now - lastPreviewRenderUptime >= 0.035) {
            renderAndPushPreview(viewportY: snap.0, trackingState: snap.1,
                                 capacityProgress: snap.2, extendedDirection: snap.3)
        } else {
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.canvas.hasContent else { return }
                let latest = self.locked { (self.latestViewportY, self.latestTrackingState, self.latestCapacityProgress, self.latestExtendedDirection) }
                self.renderAndPushPreview(viewportY: latest.0, trackingState: latest.1,
                                          capacityProgress: latest.2, extendedDirection: latest.3)
            }
            trailingPreviewWorkItem = item
            stitchQueue.asyncAfter(deadline: .now() + 0.09, execute: item)
        }
    }

    private func renderAndPushPreview(viewportY: Int,
                                      trackingState: ScrollTrackingState,
                                      capacityProgress: Double,
                                      extendedDirection: ScrollDirection) {
        guard let snapshot = canvas.makePreviewSnapshot(maxHeightPixels: 1600, focusViewportY: viewportY) else { return }
        lastPreviewRenderUptime = ProcessInfo.processInfo.systemUptime
        lastRenderedViewportY = viewportY
        lastRenderedCanvasHeight = canvas.totalHeight
        let gapEdge = Self.gapEdge(for: trackingState)
        lastRenderedGapEdge = gapEdge

        let docSpan = max(1, snapshot.documentRange.count)
        let vpStart = min(1.0, max(0.0, CGFloat(viewportY - snapshot.documentRange.lowerBound) / CGFloat(docSpan)))
        let vpEnd = min(1.0, max(vpStart, CGFloat(viewportY + canvas.frameHeight - snapshot.documentRange.lowerBound) / CGFloat(docSpan)))
        let viewportNorm: ClosedRange<CGFloat>? = (canvas.totalHeight > canvas.frameHeight + 16) ? (vpStart...vpEnd) : nil
        let width = canvas.currentWidth
        let height = canvas.totalHeight
        let anchorTop = (extendedDirection == .up)

        DispatchQueue.main.async { [weak self] in
            self?.updatePreviewPanel(image: snapshot.image, width: width, height: height, anchorTop: anchorTop,
                                     capacityProgress: capacityProgress, isTruncated: snapshot.isTruncated,
                                     viewportNormalizedRange: viewportNorm, gapEdge: gapEdge)
        }
    }

    private static func gapEdge(for state: ScrollTrackingState) -> ScrollPreviewGapEdge? {
        guard case .gapConfirmed(let recoveryDir) = state else { return nil }
        return recoveryDir == .down ? .top : (recoveryDir == .up ? .bottom : nil)
    }

    // MARK: - 主线程状态与预览刷新

    private func applyTrackingStateUI(state: ScrollTrackingState, width: Int, height: Int, reachedMax: Bool) {
        guard !isTornDown, !isSessionStopped, !reachedMax else { return }
        let displayW = max(width, targetPixelWidth)
        let displayH = max(height, targetPixelHeight)
        switch state {
        case .idle, .temporarilyLost:
            break
        case .tracking, .relocalized:
            clearWarningBorder()
            let key = hasDisplayedAppendedStatus ? "已拼接" : "按 ↑↓ 步进滚动"
            badgeWindow?.updateStatus(width: displayW, height: displayH, text: NSLocalizedString(key, comment: ""), tone: .active)
        case .gapConfirmed(let recoveryDirection):
            if !isWarningBorderActive {
                isWarningBorderActive = true
                borderWindow?.setWarning(true)
            }
            let warnKey: String = recoveryDirection == .down ? "已脱节，请稍向下回滚接上"
                : (recoveryDirection == .up ? "已脱节，请稍向上回滚接上" : "已脱节，请稍回滚接上")
            badgeWindow?.updateStatus(width: displayW, height: displayH, text: NSLocalizedString(warnKey, comment: ""), tone: .warning)
        }
    }

    private func updatePreviewPanel(image: CGImage?, width: Int, height: Int, anchorTop: Bool,
                                    capacityProgress: Double, isTruncated: Bool,
                                    viewportNormalizedRange: ClosedRange<CGFloat>?, gapEdge: ScrollPreviewGapEdge?) {
        guard !isTornDown, let previewPanel, let image, width > 0, height > 0 else { return }
        guard let newFrame = ScrollCaptureGeometry.previewPanelFrame(
            selectionInScreen: selectionInScreen,
            screenVisibleFrame: screen.visibleFrame,
            contentAspectRatio: CGFloat(width) / CGFloat(height)
        ) else {
            previewPanel.orderOut(nil)
            return
        }
        let fullScaledHeight = CGFloat(height) * CGFloat(image.width) / CGFloat(max(1, width))
        let truncated = isTruncated || (CGFloat(image.height) < fullScaledHeight - 2)
        previewPanel.update(image: image, frame: newFrame, anchorTop: anchorTop, capacityProgress: capacityProgress,
                            isContentTruncated: truncated, viewportNormalizedRange: viewportNormalizedRange, gapEdge: gapEdge)
        if !previewPanel.isVisible { previewPanel.orderFrontRegardless() }
    }

    func clearWarningBorder() {
        guard isWarningBorderActive else { return }
        isWarningBorderActive = false
        borderWindow?.setWarning(false)
    }

    // MARK: - 输出与收尾

    private func finishWithCopy() {
        finalizeCapture(restoreAppOnTeardown: true) { image in
            guard let image else { NSSound.beep(); return }
            if SnapshotCaptureController.copyImageToPasteboard(image) {
                ClipboardToast.showCopied(message: NSLocalizedString("已复制截图到剪贴板", comment: "notification"))
            } else {
                NSSound.beep()
                ClipboardToast.showCopied(message: NSLocalizedString("无法写入剪贴板", comment: "notification"), isWarning: true)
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
            SnapshotCaptureController.quickSave(image, to: directoryPath, displayName: displayName, isFavorite: isFavorite)
        }
    }

    private func showFavoriteSaveMenu(anchoredTo button: NSView) {
        cancelStepping()
        locked { isPausedForMenu = true }
        setLeftBarMousePassthrough(false, sync: false)
        eventTap?.setPausedForMenu(true)
        let (menu, delegate) = SnapshotCaptureController.buildFavoriteSaveMenu(
            onQuickSave: { [weak self] path, displayName, isFavorite in
                self?.finishWithQuickSave(to: path, displayName: displayName, isFavorite: isFavorite)
            },
            onSaveOther: { [weak self] in self?.finishWithSavePanel() }
        )
        favoriteMenuDelegate = delegate
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: button)
        favoriteMenuDelegate = nil
        eventTap?.setPausedForMenu(false)
        locked { if !isStopped { isPausedForMenu = false } }
    }

    private func finalizeCapture(restoreAppOnTeardown: Bool, completion: @escaping (CGImage?) -> Void) {
        cancelStepping()
        let activeStream = detachActiveStream()
        stopEventTap()
        stepBarView?.setControlsEnabled(false)
        toolbarView?.setActionsEnabled(false)

        Task { [weak self] in
            if let activeStream { try? await activeStream.stopCapture() }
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
                            guard !self.isTornDown else { return }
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
        Task { try? await activeStream.stopCapture() }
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
        droppedJobs.forEach { pixelPool.recycle($0.pixels.data) }
        frameBuffer.clear()
        trackingQueue.async { [weak self] in self?.tracker.reset() }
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
            if diagnostics.outputWidth == 0 { diagnostics.outputWidth = max(latestCanvasWidth, targetPixelWidth) }
            if diagnostics.outputHeight == 0 { diagnostics.outputHeight = max(latestCanvasHeight, targetPixelHeight) }
            let gainStr = String(format: "%.2f", stepController.estimatedPixelsPerWheelUnit)
            let anchorIdx = stepController.lockedAnchorIndex ?? -1
            return "mode=step steps=\(stepController.completedStepCount) gain=\(gainStr) wheelSign=\(stepController.wheelSignForDown) "
                + "anchor=\(anchorIdx) edges=\(stepEdgeReachedCount) anchorRetry=\(stepAnchorRetryCount) "
                + "tapClicks=\(tapButtonClickCount) appClicks=\(appButtonClickCount) "
                + "passthrough=\(passthroughStepCount) fallback=\(fallbackHandoffStepCount) blockedWheel=\(blockedPhysicalWheelCount) "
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
        setLeftBarMousePassthrough(false, sync: false)
        stopEventTap()

        dimMaskWindows.forEach { $0.tearDown() }
        dimMaskWindows.removeAll()
        borderWindow?.tearDown(); borderWindow = nil
        badgeWindow?.tearDown(); badgeWindow = nil
        leftBarPanel?.tearDown(); leftBarPanel = nil
        rightBarPanel?.tearDown(); rightBarPanel = nil
        stepBarView = nil
        toolbarView = nil
        previewPanel?.tearDown(); previewPanel = nil

        if restoreApp {
            SnapshotCaptureController.restorePreviousApplication(previousApplication)
        }
    }

    private func stopEventTap() {
        let tap = locked { () -> ScrollInputEventTap? in
            let current = eventTap
            eventTap = nil
            return current
        }
        tap?.stop()
    }

    private var isSessionStopped: Bool { locked { isStopped } }

    func locked<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }
}
