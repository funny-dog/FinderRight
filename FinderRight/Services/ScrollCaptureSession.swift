import AppKit
import ApplicationServices
import CoreGraphics
import CoreMedia
import CoreVideo
import FinderRightKit
import os
import ScreenCaptureKit

/// 手动滚动长截图采集会话：管理四周穿透遮罩、边框、实时尺寸徽标、原地工具条、侧边预览以及 60 FPS `SCStream` 双向拼接。
final class ScrollCaptureSession: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.finderright.app", category: "ScrollCapture")
    let screen: NSScreen
    private let selectionInScreen: CGRect
    private let fallbackInitialImage: CGImage?
    private let previousApplication: NSRunningApplication?
    private let displayColorSpace: CGColorSpace?
    private let backingScale: Double
    private let targetFPS: Int
    private let targetPixelWidth: Int
    private let targetPixelHeight: Int
    private let onToggleOff: () -> Void
    private let onSessionEnded: () -> Void

    private let processQueue = DispatchQueue(label: "com.finderright.scrollcapture.process", qos: .userInitiated)
    private let stateLock = NSLock()
    private let stitcher = ScrollScreenshotStitcher()

    private var stream: SCStream?
    private var isStopped = false
    private var isPausedForMenu = false
    private var isProcessingFrame = false
    private var isAppInitiatedStop = false
    private var isTornDown = false
    private var lastPreviewUpdateUptime: TimeInterval = 0

    private var dimMaskWindows: [ScrollDimMaskWindow] = []
    private var borderWindow: ScrollFrameBorderWindow?
    private var badgeWindow: ScrollSizeBadgeWindow?
    private var leftBarPanel: ScrollFloatingBarPanel?
    private var rightBarPanel: ScrollFloatingBarPanel?
    private var annotationBarView: SnapshotAnnotationBarView?
    private var toolbarView: SnapshotToolbarView?
    private var previewPanel: ScrollPreviewPanel?

    private var favoriteMenuDelegate: AnyObject?
    private var eventTap: ScrollInputEventTap?
    private var warningResetWorkItem: DispatchWorkItem?
    private var lastWarningFlashUptime: TimeInterval = 0
    private var isWarningBorderActive = false
    private var hasStitchInitialized = false
    private var hasReachedMaxHeight = false
    private var consecutiveUnmatchedCount = 0
    private var firstUnmatchedUptime: TimeInterval = 0
    private var consecutiveOppositeCount = 0

    private var receivedFrames = 0
    private var appendedFrames = 0
    private var unmatchedFrames = 0
    private var oppositeFrames = 0
    private var droppedFrames = 0
    private var maxIngestMs: Double = 0

    init(screen: NSScreen,
         selectionInScreen: CGRect,
         fallbackInitialImage: CGImage?,
         previousApplication: NSRunningApplication?,
         onToggleOff: @escaping () -> Void,
         onSessionEnded: @escaping () -> Void) {
        self.screen = screen
        self.selectionInScreen = selectionInScreen
        self.fallbackInitialImage = fallbackInitialImage
        self.previousApplication = previousApplication
        self.displayColorSpace = screen.colorSpace?.cgColorSpace
        let scale = max(1, screen.backingScaleFactor)
        self.backingScale = Double(scale)
        self.targetFPS = max(60, min(120, screen.maximumFramesPerSecond))
        self.targetPixelWidth = max(2, Int(round(selectionInScreen.width * scale)))
        self.targetPixelHeight = max(2, Int(round(selectionInScreen.height * scale)))
        self.onToggleOff = onToggleOff
        self.onSessionEnded = onSessionEnded
        super.init()
    }

    func start(afterShowingOverlays: () -> Void) {
        setupOverlayWindows()
        let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let selectionInQuartz = ScrollCaptureGeometry.quartzRect(
            fromAppKitRect: selectionInScreen,
            primaryScreenHeight: primaryScreenHeight
        )
        let tap = ScrollInputEventTap(
            selectionInQuartz: selectionInQuartz,
            selectionHeightPoints: Double(selectionInScreen.height),
            onCancel: { [weak self] in self?.cancel() },
            onConfirmCopy: { [weak self] in self?.finishWithCopy() }
        )
        if tap.start() {
            eventTap = tap
        }
        // 先亮出滚动四周遮罩与原位工具条，再隐藏静态定格窗，避免切换瞬间闪烁
        afterShowingOverlays()
        // 交还焦点给原应用，待其完成非激活→激活态重绘后再抓首帧
        if let previousApplication, !previousApplication.isTerminated {
            previousApplication.activate(options: [.activateIgnoringOtherApps])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                guard let self, !self.isSessionStopped, !self.isTornDown else { return }
                self.startCaptureStream()
            }
        } else {
            startCaptureStream()
        }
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

    /// 退出滚动并准备重抓实时屏：先停采集流并禁用按钮防止重复点击，但暂保留浮窗以避免切换闪烁。
    func prepareForReturnToStatic() {
        eventTap?.stop()
        annotationBarView?.setScrollEnabled(false)
        toolbarView?.setActionsEnabled(false)
        stopCaptureStreamOnly()
    }

    /// 关闭滚动长截图开关，销毁滚动浮窗后交还控制权给静态选区界面。
    func stopAndReturnToStatic() {
        let activeStream = locked { () -> SCStream? in
            isAppInitiatedStop = true
            isStopped = true
            let current = stream
            stream = nil
            return current
        }
        tearDownWindows(restoreApp: false)
        if let activeStream {
            Task {
                try? await activeStream.stopCapture()
            }
        }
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

        let leftBar = SnapshotAnnotationBarView(
            onBrushToggle: {},
            onUndo: {},
            onScrollCapture: { [weak self] in self?.onToggleOff() }
        )
        leftBar.setScrollActive(true)
        annotationBarView = leftBar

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
                    Double(targetPixelHeight) / Double(stitcher.maxOutputHeight),
                    Double(Int64(targetPixelHeight) * Int64(targetPixelWidth) * 4) / Double(stitcher.maxRawBytes)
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

    // MARK: - ScreenCaptureKit 流管理（60 FPS）

    private func startCaptureStream() {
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

        Task { [weak self] in
            guard let self else { return }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard !self.isSessionStopped else { return }

                guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                    await MainActor.run { self.handleStartFailure() }
                    return
                }

                let filter: SCContentFilter
                if excludeEntireOwnApp {
                    let ownApps = content.applications.filter { $0.processID == ownPID }
                    filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
                } else {
                    let excludedWindows = content.windows.filter { ownWindowIDs.contains($0.windowID) }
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
                config.queueDepth = self.targetFPS > 60 ? 6 : 5

                let newStream = SCStream(filter: filter, configuration: config, delegate: self)
                try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.processQueue)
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

    // MARK: - SCStreamOutput / SCStreamDelegate

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw),
              status == .complete else {
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        enum FrameGate { case proceed, busy, stopped }
        var hasInitializedBefore = false
        let frameGate = locked { () -> FrameGate in
            if isStopped || isPausedForMenu { return .stopped }
            if isProcessingFrame {
                droppedFrames += 1
                return .busy
            }
            hasInitializedBefore = hasStitchInitialized
            isProcessingFrame = true
            return .proceed
        }
        guard frameGate == .proceed else { return }

        if hasInitializedBefore,
           let tap = locked({ eventTap }),
           tap.isActive,
           !tap.isWithinActivityWindow(at: ProcessInfo.processInfo.systemUptime) {
            locked { isProcessingFrame = false }
            return
        }

        let stitchResult: (outcome: ScrollStitchOutcome, width: Int, height: Int, preview: CGImage?, direction: ScrollDirection, progress: Double)? = {
            CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
            guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }

            let frameTimestamp = ProcessInfo.processInfo.systemUptime
            let activeTap = locked { eventTap }
            let motionHint: ScrollInputMotionHint = {
                guard hasInitializedBefore, let activeTap, activeTap.isActive else { return .normal }
                return activeTap.currentMotionHint(at: frameTimestamp)
            }()
            let expectedDeltaY: Int? = {
                guard hasInitializedBefore,
                      motionHint == .normal,
                      let pendingPts = activeTap?.expectedPendingDeltaPoints,
                      pendingPts >= 2.0 else {
                    return nil
                }
                return Int(round(pendingPts * backingScale))
            }()

            let ingestStart = ProcessInfo.processInfo.systemUptime
            let outcome = stitcher.ingest(
                baseAddress: baseAddress,
                width: CVPixelBufferGetWidth(pixelBuffer),
                height: CVPixelBufferGetHeight(pixelBuffer),
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                colorSpace: displayColorSpace,
                expectedDeltaY: expectedDeltaY,
                inputMotionHint: motionHint
            )
            let nowUptime = ProcessInfo.processInfo.systemUptime
            let ingestMs = (nowUptime - ingestStart) * 1000.0
            let width = stitcher.currentWidth
            let height = stitcher.totalHeight
            let direction = stitcher.direction
            let progress = stitcher.capacityProgress

            locked {
                receivedFrames += 1
                if ingestMs > maxIngestMs {
                    maxIngestMs = ingestMs
                }
                switch outcome {
                case .initialized:
                    hasStitchInitialized = true
                case .appended:
                    hasStitchInitialized = true
                    appendedFrames += 1
                case .unmatched:
                    unmatchedFrames += 1
                case .scrolledUp, .scrolledDown:
                    oppositeFrames += 1
                case .unchanged, .reachedMaxHeight:
                    break
                }
            }
            if case .appended(let deltaY, _) = outcome {
                locked { eventTap }?.noteStitchCommitted(
                    deltaPoints: Double(deltaY) / backingScale,
                    at: nowUptime
                )
            } else if case .unmatched = outcome {
                locked { eventTap }?.noteStitchUnmatched(at: nowUptime)
            } else if case .reachedMaxHeight = outcome {
                locked { eventTap }?.setLimitReached(true)
            }

            let shouldMakePreview: Bool = {
                switch outcome {
                case .initialized, .reachedMaxHeight:
                    return true
                case .appended:
                    let now = ProcessInfo.processInfo.systemUptime
                    if now - lastPreviewUpdateUptime >= 0.08 {
                        lastPreviewUpdateUptime = now
                        return true
                    }
                    return false
                case .unchanged, .scrolledUp, .scrolledDown, .unmatched:
                    return false
                }
            }()

            let preview = shouldMakePreview ? stitcher.makePreviewImage(maxHeightPixels: 1600) : nil
            return (outcome, width, height, preview, direction, progress)
        }()

        locked { isProcessingFrame = false }
        guard let stitchResult, stitchResult.outcome != .unchanged else { return }

        DispatchQueue.main.async { [weak self] in
            self?.applyStitchOutcome(
                stitchResult.outcome,
                width: stitchResult.width,
                height: stitchResult.height,
                previewImage: stitchResult.preview,
                direction: stitchResult.direction,
                capacityProgress: stitchResult.progress
            )
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let wasExpected = locked { () -> Bool in
            if isAppInitiatedStop || isStopped { return true }
            isStopped = true
            self.stream = nil
            return false
        }
        guard !wasExpected else { return }

        NSLog("[ScrollCaptureSession] 屏幕流意外中断: \(error.localizedDescription)")
        let hasStitchedContent = locked { stitcher.hasContent }
        let width = locked { stitcher.currentWidth }
        let height = locked { stitcher.totalHeight }

        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isTornDown else { return }
            if hasStitchedContent || self.fallbackInitialImage != nil {
                self.warningResetWorkItem?.cancel()
                self.borderWindow?.setWarning(false)
                self.badgeWindow?.updateStatus(
                    width: max(width, self.targetPixelWidth),
                    height: max(height, self.targetPixelHeight),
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

    // MARK: - 界面状态刷新

    private func applyStitchOutcome(_ outcome: ScrollStitchOutcome,
                                    width: Int,
                                    height: Int,
                                    previewImage: CGImage?,
                                    direction: ScrollDirection,
                                    capacityProgress: Double) {
        guard !isTornDown, !isSessionStopped else { return }
        let anchorTop = (direction == .up)

        switch outcome {
        case .initialized(let totalHeight):
            resetTransientWarningCounters()
            updatePreviewPanel(
                image: previewImage,
                width: width,
                height: totalHeight,
                anchorTop: anchorTop,
                capacityProgress: capacityProgress
            )
            badgeWindow?.updateStatus(
                width: width,
                height: totalHeight,
                text: NSLocalizedString("上下滚动页面", comment: ""),
                tone: .active
            )

        case .appended(_, let totalHeight):
            hasReachedMaxHeight = false
            resetTransientWarningCounters()
            clearWarningBorder()
            if let previewImage {
                updatePreviewPanel(
                    image: previewImage,
                    width: width,
                    height: totalHeight,
                    anchorTop: anchorTop,
                    capacityProgress: capacityProgress
                )
            }
            badgeWindow?.updateStatus(
                width: width,
                height: totalHeight,
                text: NSLocalizedString("已拼接", comment: ""),
                tone: .active
            )

        case .unchanged:
            break

        case .scrolledUp:
            showOppositeDirectionWarning(width: width, height: height, messageKey: "请向下滚动")

        case .scrolledDown:
            showOppositeDirectionWarning(width: width, height: height, messageKey: "请向上滚动")

        case .unmatched:
            guard !hasReachedMaxHeight else { return }
            consecutiveOppositeCount = 0
            let now = ProcessInfo.processInfo.systemUptime
            if consecutiveUnmatchedCount == 0 {
                firstUnmatchedUptime = now
            }
            consecutiveUnmatchedCount += 1
            let elapsed = now - firstUnmatchedUptime
            let recoverFrames = max(48, (targetFPS * 4) / 5)
            let warnFrames = max(12, targetFPS / 4)
            let shouldRecoverPrompt = (elapsed >= 1.3 || consecutiveUnmatchedCount >= recoverFrames) && direction != .undecided
            let shouldWarn = shouldRecoverPrompt
                || (consecutiveUnmatchedCount >= 4 && elapsed >= 0.45)
                || consecutiveUnmatchedCount >= warnFrames
            guard shouldWarn else { return }
            flashWarningBorder()
            let warnKey: String
            if shouldRecoverPrompt {
                warnKey = (direction == .up) ? "已脱节，请稍向下回滚接上" : "已脱节，请稍向上回滚接上"
            } else {
                warnKey = "请放慢滚动"
            }
            badgeWindow?.updateStatus(
                width: max(width, targetPixelWidth),
                height: max(height, targetPixelHeight),
                text: NSLocalizedString(warnKey, comment: ""),
                tone: .warning
            )

        case .reachedMaxHeight(let totalHeight):
            let firstLimitHit = !hasReachedMaxHeight
            hasReachedMaxHeight = true
            resetTransientWarningCounters()
            warningResetWorkItem?.cancel()
            warningResetWorkItem = nil
            borderWindow?.setWarning(false)
            borderWindow?.setLimitReached(true)
            if let previewImage {
                updatePreviewPanel(
                    image: previewImage,
                    width: width,
                    height: totalHeight,
                    anchorTop: anchorTop,
                    capacityProgress: 1.0
                )
            }
            badgeWindow?.updateStatus(
                width: width,
                height: totalHeight,
                text: NSLocalizedString("已达最大长度", comment: ""),
                tone: .warning
            )
            stopCaptureStreamOnly()
            if firstLimitHit {
                NSSound.beep()
            }
        }
    }

    private func showOppositeDirectionWarning(width: Int, height: Int, messageKey: String) {
        guard !hasReachedMaxHeight else { return }
        consecutiveOppositeCount += 1
        guard consecutiveOppositeCount >= 3 else { return }
        consecutiveUnmatchedCount = 0
        firstUnmatchedUptime = 0
        flashWarningBorder()
        badgeWindow?.updateStatus(
            width: max(width, targetPixelWidth),
            height: max(height, targetPixelHeight),
            text: NSLocalizedString(messageKey, comment: ""),
            tone: .warning
        )
    }

    private func resetTransientWarningCounters() {
        consecutiveUnmatchedCount = 0
        firstUnmatchedUptime = 0
        consecutiveOppositeCount = 0
    }

    private func updatePreviewPanel(image: CGImage?,
                                    width: Int,
                                    height: Int,
                                    anchorTop: Bool,
                                    capacityProgress: Double) {
        guard let previewPanel, let image, width > 0, height > 0 else { return }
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
        let isTruncated = CGFloat(image.height) < fullScaledHeight - 2
        previewPanel.update(
            image: image,
            frame: newFrame,
            anchorTop: anchorTop,
            capacityProgress: capacityProgress,
            isContentTruncated: isTruncated
        )
        if !previewPanel.isVisible {
            previewPanel.orderFrontRegardless()
        }
    }

    private func flashWarningBorder() {
        let now = ProcessInfo.processInfo.systemUptime
        if isWarningBorderActive && (now - lastWarningFlashUptime) < 0.3 {
            return
        }
        lastWarningFlashUptime = now
        isWarningBorderActive = true
        warningResetWorkItem?.cancel()
        borderWindow?.setWarning(true)
        let item = DispatchWorkItem { [weak self] in
            self?.isWarningBorderActive = false
            self?.borderWindow?.setWarning(false)
        }
        warningResetWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: item)
    }

    private func clearWarningBorder() {
        isWarningBorderActive = false
        warningResetWorkItem?.cancel()
        warningResetWorkItem = nil
        borderWindow?.setWarning(false)
    }

    // MARK: - 输出与结束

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
        eventTap?.stop()
        annotationBarView?.setScrollEnabled(false)
        toolbarView?.setActionsEnabled(false)

        let activeStream = locked { () -> SCStream? in
            if isStopped && stream == nil { return nil }
            isAppInitiatedStop = true
            isStopped = true
            let current = stream
            stream = nil
            return current
        }

        Task { [weak self] in
            if let activeStream {
                try? await activeStream.stopCapture()
            }
            guard let self else { return }
            self.processQueue.async { [weak self] in
                guard let self else { return }
                let image = self.stitcher.makeFinalImage() ?? self.fallbackInitialImage
                DispatchQueue.main.async {
                    self.tearDownWindows(restoreApp: restoreAppOnTeardown)
                    self.onSessionEnded()
                    completion(image)
                }
            }
        }
    }

    private func stopCaptureStreamOnly() {
        let activeStream = locked { () -> SCStream? in
            guard !isStopped else { return nil }
            isAppInitiatedStop = true
            isStopped = true
            let current = stream
            stream = nil
            return current
        }
        if let activeStream {
            Task {
                try? await activeStream.stopCapture()
            }
        }
    }

    private func stopStreamAndTearDown(restoreApp: Bool) {
        let activeStream = locked { () -> SCStream? in
            isAppInitiatedStop = true
            isStopped = true
            let current = stream
            stream = nil
            return current
        }
        tearDownWindows(restoreApp: restoreApp)
        onSessionEnded()
        if let activeStream {
            Task {
                try? await activeStream.stopCapture()
            }
        }
    }

    private func tearDownWindows(restoreApp: Bool) {
        guard !isTornDown else { return }
        isTornDown = true
        let tapStats = locked { eventTap?.diagnosticSummary } ?? (blocked: 0, scaled: 0, gain: "1.10")
        let stats = locked {
            let dirLabel: String
            switch stitcher.direction {
            case .undecided: dirLabel = "undecided"
            case .down: dirLabel = "down"
            case .up: dirLabel = "up"
            }
            return (
                dir: dirLabel,
                received: receivedFrames,
                appended: appendedFrames,
                unmatched: unmatchedFrames,
                opposite: oppositeFrames,
                dropped: droppedFrames,
                maxMs: String(format: "%.1f", maxIngestMs),
                width: max(stitcher.currentWidth, targetPixelWidth),
                height: max(stitcher.totalHeight, targetPixelHeight),
                lastUnmatched: stitcher.lastUnmatchedSummary
            )
        }
        Self.logger.notice(
            "会话结束: dir=\(stats.dir, privacy: .public) fps=\(self.targetFPS, privacy: .public) frames=\(stats.received, privacy: .public) dropped=\(stats.dropped, privacy: .public) maxMs=\(stats.maxMs, privacy: .public) appended=\(stats.appended, privacy: .public) unmatched=\(stats.unmatched, privacy: .public) opposite=\(stats.opposite, privacy: .public) tapBlocked=\(tapStats.blocked, privacy: .public) tapScaled=\(tapStats.scaled, privacy: .public) tapGain=\(tapStats.gain, privacy: .public) size=\(stats.width, privacy: .public)x\(stats.height, privacy: .public) lastUnmatched=\(stats.lastUnmatched, privacy: .public)"
        )
        warningResetWorkItem?.cancel()
        warningResetWorkItem = nil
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
        annotationBarView = nil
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

/// 滚动长截图会话期系统事件监听与控制：提供全局 ESC/回车快捷键、静止期判别、快甩柔和限速及触顶单向锁滚。
private final class ScrollInputEventTap: @unchecked Sendable {
    private let selectionInQuartz: CGRect
    private let onCancel: () -> Void
    private let onConfirmCopy: () -> Void
    private let lock = NSLock()
    private var controller: ScrollInputController
    private var machPort: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapRunLoop: CFRunLoop?
    private var isStopped = false
    private var isPausedForMenu = false
    private var blockedEventCount = 0
    private var scaledEventCount = 0

    init(selectionInQuartz: CGRect,
         selectionHeightPoints: Double,
         onCancel: @escaping () -> Void,
         onConfirmCopy: @escaping () -> Void) {
        self.selectionInQuartz = selectionInQuartz
        self.controller = ScrollInputController(selectionHeightPoints: selectionHeightPoints)
        self.onCancel = onCancel
        self.onConfirmCopy = onConfirmCopy
    }

    var isActive: Bool {
        locked { !isStopped && machPort != nil }
    }

    func start() -> Bool {
        let mask = CGEventMask(
            (1 << CGEventType.scrollWheel.rawValue)
                | (1 << CGEventType.keyDown.rawValue)
                | (1 << CGEventType.leftMouseDragged.rawValue)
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
                CFRunLoopRun()
            }
        }
        thread.name = "com.finderright.scrollcapture.tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        return true
    }

    func stop() {
        let state = locked { () -> (CFMachPort?, CFRunLoopSource?, CFRunLoop?) in
            guard !isStopped else { return (nil, nil, nil) }
            isStopped = true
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
        locked { isPausedForMenu = paused }
    }

    func noteStitchCommitted(deltaPoints: Double, at timestamp: Double) {
        locked { controller.noteStitchCommitted(deltaPoints: deltaPoints, at: timestamp) }
    }

    func noteStitchUnmatched(at timestamp: Double) {
        locked { controller.noteStitchUnmatched(at: timestamp) }
    }

    var expectedPendingDeltaPoints: Double {
        locked { controller.expectedPendingDeltaPoints }
    }

    func currentMotionHint(at timestamp: Double) -> ScrollInputMotionHint {
        locked { controller.currentMotionHint(at: timestamp) }
    }

    var diagnosticSummary: (blocked: Int, scaled: Int, gain: String) {
        locked { (blockedEventCount, scaledEventCount, String(format: "%.2f", controller.activeGain)) }
    }

    func setLimitReached(_ reached: Bool) {
        locked { controller.setLimitReached(reached) }
    }

    func isWithinActivityWindow(at timestamp: Double) -> Bool {
        locked { controller.isWithinActivityWindow(at: timestamp) }
    }

    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let port = locked { !isStopped ? machPort : nil }
            if let port {
                CGEvent.tapEnable(tap: port, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        let stopped = locked { isStopped }
        guard !stopped else { return Unmanaged.passUnretained(event) }

        let now = ProcessInfo.processInfo.systemUptime

        switch type {
        case .keyDown:
            if locked({ isPausedForMenu }) {
                return Unmanaged.passUnretained(event)
            }
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let modFlags = event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
            if modFlags.isEmpty {
                if keyCode == 53 {
                    DispatchQueue.main.async { [onCancel] in onCancel() }
                    return nil
                }
                if keyCode == 36 || keyCode == 76 {
                    DispatchQueue.main.async { [onConfirmCopy] in onConfirmCopy() }
                    return nil
                }
            }
            locked { controller.recordManualActivity(at: now) }
            return Unmanaged.passUnretained(event)

        case .leftMouseDragged:
            if selectionInQuartz.contains(event.location) {
                locked { controller.recordManualActivity(at: now) }
            }
            return Unmanaged.passUnretained(event)

        case .scrollWheel:
            guard selectionInQuartz.contains(event.location) else {
                return Unmanaged.passUnretained(event)
            }
            let scrollPhase = event.getIntegerValueField(.scrollWheelEventScrollPhase)
            let momentumPhase = event.getIntegerValueField(.scrollWheelEventMomentumPhase)
            // 手势或惯性结束/取消事件绝不能拦截，避免破坏系统及目标应用的状态机配对
            if (scrollPhase & (8 | 16)) != 0 || (momentumPhase & (8 | 16)) != 0 {
                locked { controller.recordManualActivity(at: now) }
                return Unmanaged.passUnretained(event)
            }

            let isContinuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
            let isMomentum = momentumPhase != 0
            let fixedPt = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
            let pointDelta = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
            let lineDelta = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
            let accelDelta = event.getDoubleValueField(.scrollWheelEventAcceleratedDeltaAxis1)

            // 实测 Quartz 连续事件以 pointDelta 为精确点位移（fixedPt 仅为 1/10 行增量）；阶梯事件优先 lineDelta * 10
            let deltaPoints: Double
            if isContinuous {
                if pointDelta != 0 {
                    deltaPoints = Double(pointDelta)
                } else if abs(fixedPt) > 0.001 {
                    deltaPoints = fixedPt * 10.0
                } else {
                    deltaPoints = Double(lineDelta) * 10.0
                }
            } else {
                if abs(fixedPt) > 0.001 {
                    deltaPoints = fixedPt * 10.0
                } else if lineDelta != 0 {
                    deltaPoints = Double(lineDelta) * 10.0
                } else {
                    deltaPoints = Double(pointDelta)
                }
            }

            let action = locked {
                controller.handleScrollWheel(
                    deltaPoints: deltaPoints,
                    isContinuous: isContinuous,
                    isMomentum: isMomentum,
                    discreteLineCount: isContinuous ? 0 : Int(abs(lineDelta)),
                    at: now
                )
            }
            switch action {
            case .passThrough:
                return Unmanaged.passUnretained(event)
            case .block:
                locked { blockedEventCount += 1 }
                return nil
            case .scale(let factor):
                locked { scaledEventCount += 1 }
                if isContinuous {
                    // 写入顺序不可调整：DeltaAxis1 会覆写 FixedPt 与 PointDelta
                    let scaledLine = lineDelta != 0 ? Int64(round(Double(lineDelta) * factor)) : 0
                    if lineDelta != 0 {
                        event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: scaledLine)
                    }
                    if abs(fixedPt) > 0.001 {
                        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: fixedPt * factor)
                    }
                    if pointDelta != 0 {
                        let scaledPt = Int64(round(Double(pointDelta) * factor))
                        let clampedPt = scaledPt == 0 ? (pointDelta > 0 ? 1 : -1) : scaledPt
                        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: clampedPt)
                    }
                    if abs(accelDelta) > 0.001 {
                        event.setDoubleValueField(.scrollWheelEventAcceleratedDeltaAxis1, value: accelDelta * factor)
                    }
                } else {
                    let sign: Int64 = (lineDelta != 0 ? lineDelta : (pointDelta != 0 ? pointDelta : (fixedPt >= 0 ? 1 : -1))) > 0 ? 1 : -1
                    let origAbsLines = max(1, Int(abs(lineDelta)))
                    let scaledLines = max(1, Int(round(Double(origAbsLines) * factor)))
                    let actualRatio = Double(scaledLines) / Double(origAbsLines)
                    let clampedLine = Int64(scaledLines) * sign
                    // 同样严格遵守 DeltaAxis1 最先写入的顺序
                    event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: clampedLine)
                    if abs(fixedPt) > 0.001 {
                        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: fixedPt * actualRatio)
                    }
                    if pointDelta != 0 {
                        let scaledPt = Int64(round(Double(pointDelta) * actualRatio))
                        let clampedPt = scaledPt == 0 ? sign : scaledPt
                        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: clampedPt)
                    }
                    if abs(accelDelta) > 0.001 {
                        event.setDoubleValueField(.scrollWheelEventAcceleratedDeltaAxis1, value: accelDelta * actualRatio)
                    }
                }
                return Unmanaged.passUnretained(event)
            }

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
