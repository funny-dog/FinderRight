import AppKit
import CoreGraphics
import FinderRightKit
import Foundation

// MARK: - 闭环自适应步进驱动与两层通用指针交接

extension ScrollCaptureSession {
    func handleStepPressStart(_ direction: ScrollDirection) {
        let now = ProcessInfo.processInfo.systemUptime
        let outcome: (command: ScrollStepCommand?, shouldEnsureTimer: Bool, shouldHighlight: Bool) = locked {
            guard !isStopped, !isPausedForMenu, !hasReachedMaxHeight else {
                return (nil, false, false)
            }
            if !hasCanvasInitialized {
                // 首帧尚未就绪：同时记住按住与单点意图，初始化后立即补发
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

    func handleStepPressEnd(_ direction: ScrollDirection) {
        let shouldClearDeferredHighlight = locked { () -> Bool in
            stepController.endHold(direction: direction)
            if deferredHoldDirection == direction {
                deferredHoldDirection = .undecided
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

    func cancelStepping() {
        let timer = locked { () -> DispatchSourceTimer? in
            deferredHoldDirection = .undecided
            deferredTapDirection = .undecided
            lastStepUsedPassthrough = false
            stepController.cancelAll()
            let t = stepSettleTimer
            stepSettleTimer = nil
            return t
        }
        timer?.cancel()
        setLeftBarMousePassthrough(false, sync: false)
        DispatchQueue.main.async { [weak self] in
            self?.stepBarView?.setActiveStepDirection(.undecided)
        }
    }

    func startStepSettleTimerIfNeeded() {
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
            case .completed(_, _, let shouldContinue):
                if lastStepUsedPassthrough { hasVerifiedPassthrough = true }
                if shouldContinue { nextCmd = stepController.issueNextHeldStepIfNeeded(at: now) }
            case .retryWithNextAnchor:
                if lastStepUsedPassthrough && !hasVerifiedPassthrough { passthroughUnavailable = true }
                stepAnchorRetryCount += 1
            case .reachedEdge:
                stepEdgeReachedCount += 1
            }
            let idle = !stepController.isStepInFlight
            return (completion, nextCmd, idle ? detachTimerIfIdle() : nil, idle, (latestCanvasWidth, latestCanvasHeight), latestTrackingState)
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
                    self.setLeftBarMousePassthrough(false, sync: false)
                    self.stepBarView?.setActiveStepDirection(.undecided)
                }
            }
        }

        guard let completion = tickOutcome.completion else {
            if tickOutcome.isIdle { clearHighlightIfIdle() }
            return
        }

        switch completion {
        case .retryWithNextAnchor(let retryCmd):
            DispatchQueue.main.async { [weak self] in
                self?.stepBarView?.setActiveStepDirection(retryCmd.direction)
            }
            dispatchStepCommand(retryCmd)

        case .completed:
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
                    self.setLeftBarMousePassthrough(false, sync: false)
                    self.stepBarView?.setActiveStepDirection(.undecided)
                }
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

    private func configureSyntheticEvent(_ event: CGEvent) {
        event.flags = []
        event.timestamp = DispatchTime.now().uptimeNanoseconds
        event.setIntegerValueField(.eventSourceUserData, value: ScrollStepController.syntheticEventUserData)
    }

    func dispatchStepCommand(_ command: ScrollStepCommand) {
        let phasedPulses = command.phasedPulses
        guard !phasedPulses.isEmpty else { return }

        let targetPoint = CGPoint(
            x: selectionInQuartz.minX + selectionInQuartz.width * command.normalizedAnchorPoint.x,
            y: selectionInQuartz.minY + selectionInQuartz.height * command.normalizedAnchorPoint.y
        )
        let intervalUsecs = useconds_t(max(4_000, Int(command.subPulseIntervalSeconds * 1_000_000)))
        let forceAnchorPoint = command.isAnchorRetry || command.anchorIndex != 0

        stepDispatchQueue.async { [weak self] in
            guard let self else { return }
            guard self.locked({ !self.isStopped && !self.isPausedForMenu && !self.hasReachedMaxHeight }) else { return }

            let source: CGEventSource?
            if let existing = self.stepEventSource {
                source = existing
            } else {
                let created = CGEventSource(stateID: .privateState)
                self.stepEventSource = created
                source = created
            }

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

            // 两层通用指针交接：
            // 1. 优先层（零像素移动穿透）：工具条与选区打点同属同一外部窗口时临时穿透 leftBarPanel；
            // 2. 兜底层（可靠光标交接）：跨窗口或未验证穿透的首轮重试时移至 effectivePoint，脉冲结束后无条件归位。
            let cursorOnLeftToolbar = currentCursor.map { self.leftToolbarFrameInQuartz.contains($0) } ?? false
            let cursorOnAnyToolbar = currentCursor.map { pt in
                self.toolbarFramesInQuartz.contains(where: { $0.contains(pt) })
            } ?? false
            let cursorOutsideSelection = currentCursor.map { !self.selectionInQuartz.contains($0) } ?? true
            let needsPointerHandoff = cursorOnAnyToolbar || cursorOutsideSelection || forceAnchorPoint

            var didMoveCursor = false
            let savedCursor = currentCursor
            let moveCountBefore = activeTap?.currentPhysicalMouseMoveCount() ?? 0
            defer {
                if didMoveCursor {
                    let shouldRestore = (activeTap?.isSwallowingButtonPress() ?? false)
                        || (activeTap?.currentPhysicalMouseMoveCount() ?? moveCountBefore) == moveCountBefore
                    if shouldRestore, let saved = savedCursor {
                        CGWarpMouseCursorPosition(saved)
                    }
                    activeTap?.setPointerHandoffOrigin(nil)
                }
            }

            self.locked { self.lastStepUsedPassthrough = false }
            if needsPointerHandoff {
                let (excludedWindowIDs, unavailable, verified) = self.locked {
                    (self.cachedOverlayWindowIDs, self.passthroughUnavailable, self.hasVerifiedPassthrough)
                }
                let canUsePassthrough: Bool = {
                    guard activeTap != nil,
                          !unavailable,
                          !command.isAnchorRetry || verified,
                          cursorOnLeftToolbar,
                          let cur = currentCursor,
                          let curWin = self.topExternalWindowID(at: cur, excluding: excludedWindowIDs),
                          let effWin = self.topExternalWindowID(at: effectivePoint, excluding: excludedWindowIDs) else {
                        return false
                    }
                    return curWin == effWin
                }()

                let tapStillMatches = self.locked { activeTap == nil || self.eventTap === activeTap }
                if tapStillMatches && canUsePassthrough, let cur = currentCursor {
                    self.locked {
                        self.lastStepUsedPassthrough = true
                        self.passthroughStepCount += 1
                    }
                    let alreadyPassthrough = self.locked { self.isLeftBarMousePassthrough }
                    if !alreadyPassthrough {
                        self.setLeftBarMousePassthrough(true, sync: true)
                    }
                    if !alreadyPassthrough || command.isAnchorRetry {
                        let stillAllowed = self.locked { !self.isStopped && !self.isPausedForMenu && !self.hasReachedMaxHeight }
                        if stillAllowed,
                           let moveEvent = CGEvent(mouseEventSource: source, mouseType: .mouseMoved,
                                                   mouseCursorPosition: cur, mouseButton: .left) {
                            self.configureSyntheticEvent(moveEvent)
                            moveEvent.post(tap: .cgSessionEventTap)
                            usleep(10_000)
                        }
                    }
                } else if tapStillMatches {
                    if self.locked({ self.isLeftBarMousePassthrough }) {
                        self.setLeftBarMousePassthrough(false, sync: true)
                    }
                    if let moveEvent = CGEvent(mouseEventSource: source, mouseType: .mouseMoved,
                                               mouseCursorPosition: effectivePoint, mouseButton: .left) {
                        self.configureSyntheticEvent(moveEvent)
                        activeTap?.setPointerHandoffOrigin(savedCursor)
                        didMoveCursor = true
                        moveEvent.post(tap: .cgSessionEventTap)
                        usleep(10_000)
                        self.locked { self.fallbackHandoffStepCount += 1 }
                    }
                }
            }

            func postSyntheticScroll(delta: Int32, phaseRawValue: UInt32) -> Bool {
                guard self.locked({ activeTap == nil || self.eventTap === activeTap }),
                      let scrollEvent = CGEvent(
                          scrollWheelEvent2Source: source,
                          units: .pixel,
                          wheelCount: 1,
                          wheel1: delta,
                          wheel2: 0,
                          wheel3: 0
                      ) else { return false }
                self.configureSyntheticEvent(scrollEvent)
                scrollEvent.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phaseRawValue))
                scrollEvent.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 0)
                if activeTap == nil {
                    scrollEvent.location = effectivePoint
                }
                scrollEvent.post(tap: .cgSessionEventTap)
                return true
            }

            var sentBegan = false
            var sentTerminalPhase = false
            for (idx, pulse) in phasedPulses.enumerated() {
                let isTerminal = (idx + 1 == phasedPulses.count)
                guard self.locked({ !self.isStopped && !self.isPausedForMenu && !self.hasReachedMaxHeight }),
                      postSyntheticScroll(delta: Int32(pulse.delta), phaseRawValue: pulse.phaseRawValue) else {
                    break
                }
                if idx == 0 { sentBegan = true }
                if isTerminal { sentTerminalPhase = true }
                if !isTerminal {
                    let nextIsTerminal = (idx + 2 == phasedPulses.count)
                    usleep(nextIsTerminal ? min(intervalUsecs, 8_000) : intervalUsecs)
                }
            }

            if sentBegan && !sentTerminalPhase {
                _ = postSyntheticScroll(delta: 0, phaseRawValue: CGScrollPhase.cancelled.rawValue)
            }
            if didMoveCursor {
                usleep(4_000)
            }
        }
    }

    func setLeftBarMousePassthrough(_ enabled: Bool, sync: Bool) {
        if !enabled {
            locked { isLeftBarMousePassthrough = false }
        }
        let apply = { [weak self] in
            guard let self else { return }
            let target: Bool
            if enabled {
                let canEnable = !self.isTornDown && self.locked {
                    !self.isStopped && !self.isPausedForMenu && !self.hasReachedMaxHeight
                }
                self.locked { self.isLeftBarMousePassthrough = canEnable }
                target = canEnable
            } else {
                // 延迟到达的异步关闭只读取最新状态，绝不覆盖新一步已经同步开启的穿透
                target = !self.isTornDown && self.locked {
                    self.isLeftBarMousePassthrough && !self.isStopped && !self.isPausedForMenu && !self.hasReachedMaxHeight
                }
            }
            self.leftBarPanel?.ignoresMouseEvents = target
        }
        if Thread.isMainThread {
            apply()
        } else if sync {
            DispatchQueue.main.sync(execute: apply)
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    private func topExternalWindowID(at quartzPoint: CGPoint, excluding excludedWindowIDs: Set<CGWindowID>) -> CGWindowID? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for info in list {
            guard let num = info[kCGWindowNumber as String] as? NSNumber else { continue }
            let windowID = CGWindowID(num.uint32Value)
            if excludedWindowIDs.contains(windowID) { continue }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            if alpha <= 0.01 { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width > 1,
                  bounds.height > 1 else {
                continue
            }
            if bounds.contains(quartzPoint) {
                return windowID
            }
        }
        return nil
    }
}
