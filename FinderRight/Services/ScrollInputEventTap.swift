import CoreGraphics
import FinderRightKit
import Foundation

/// 步进长截图会话期输入事件管理：
/// - 拦截选区内的用户物理滚轮，仅放行本软件带 `syntheticEventUserData` 标记的步进滚轮脉冲；
/// - 拦截落在悬浮工具条 `↑`/`↓` 按钮内的鼠标点击（短按单步、长按连续、松手即停）；
/// - 接管 `↑` / `↓` 方向键、`ESC` 取消与回车确认复制。
final class ScrollInputEventTap: @unchecked Sendable {
    private let selectionInQuartz: CGRect
    private let onCancel: () -> Void
    private let onConfirmCopy: () -> Void
    private let onStepPressStart: (ScrollDirection) -> Void
    private let onStepPressEnd: (ScrollDirection) -> Void
    private let onStepButtonPressHighlightChange: (ScrollDirection) -> Void
    private let onStepButtonPressStart: (ScrollDirection) -> Void
    private let onStepButtonPressEnd: (ScrollDirection) -> Void
    private let onPhysicalMouseMoved: (Bool) -> Void
    private let onPhysicalWheelBlocked: () -> Void

    private let lock = NSLock()
    private var machPort: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapRunLoop: CFRunLoop?
    private var isStopped = false
    private var isPausedForMenu = false
    private var heldKeyDirection: ScrollDirection = .undecided
    private var syntheticScrollTarget: CGPoint?
    private var pointerHandoffOrigin: CGPoint?
    private var physicalMouseMoveCount: UInt64 = 0
    private var buttonClickTracker: ScrollStepButtonClickTracker

    init(selectionInQuartz: CGRect,
         upButtonInQuartz: CGRect,
         downButtonInQuartz: CGRect,
         onCancel: @escaping () -> Void,
         onConfirmCopy: @escaping () -> Void,
         onStepPressStart: @escaping (ScrollDirection) -> Void,
         onStepPressEnd: @escaping (ScrollDirection) -> Void,
         onStepButtonPressHighlightChange: @escaping (ScrollDirection) -> Void,
         onStepButtonPressStart: @escaping (ScrollDirection) -> Void,
         onStepButtonPressEnd: @escaping (ScrollDirection) -> Void,
         onPhysicalMouseMoved: @escaping (Bool) -> Void,
         onPhysicalWheelBlocked: @escaping () -> Void) {
        self.selectionInQuartz = selectionInQuartz
        self.buttonClickTracker = ScrollStepButtonClickTracker(
            upButtonRect: upButtonInQuartz,
            downButtonRect: downButtonInQuartz
        )
        self.onCancel = onCancel
        self.onConfirmCopy = onConfirmCopy
        self.onStepPressStart = onStepPressStart
        self.onStepPressEnd = onStepPressEnd
        self.onStepButtonPressHighlightChange = onStepButtonPressHighlightChange
        self.onStepButtonPressStart = onStepButtonPressStart
        self.onStepButtonPressEnd = onStepButtonPressEnd
        self.onPhysicalMouseMoved = onPhysicalMouseMoved
        self.onPhysicalWheelBlocked = onPhysicalWheelBlocked
    }

    func start() -> Bool {
        let mask = CGEventMask(
            (1 << CGEventType.scrollWheel.rawValue)
                | (1 << CGEventType.keyDown.rawValue)
                | (1 << CGEventType.keyUp.rawValue)
                | (1 << CGEventType.mouseMoved.rawValue)
                | (1 << CGEventType.leftMouseDown.rawValue)
                | (1 << CGEventType.leftMouseDragged.rawValue)
                | (1 << CGEventType.leftMouseUp.rawValue)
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
        let state = locked { () -> (CFMachPort?, CFRunLoopSource?, CFRunLoop?, ScrollStepButtonClickTracker.CancelResult) in
            guard !isStopped else { return (nil, nil, nil, .init(pressEndDirection: nil, pressedHighlight: nil)) }
            isStopped = true
            heldKeyDirection = .undecided
            syntheticScrollTarget = nil
            pointerHandoffOrigin = nil
            let cancelRes = buttonClickTracker.resetForTapDisabled()
            let port = machPort
            let source = runLoopSource
            let rl = tapRunLoop
            machPort = nil
            runLoopSource = nil
            tapRunLoop = nil
            return (port, source, rl, cancelRes)
        }
        dispatchCancelResult(state.3)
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

    func setPointerHandoffOrigin(_ point: CGPoint?) {
        locked { pointerHandoffOrigin = point }
    }

    func currentPhysicalMouseMoveCount() -> UInt64 {
        locked { physicalMouseMoveCount }
    }

    func isSwallowingButtonPress() -> Bool {
        locked { buttonClickTracker.isSwallowingPress }
    }

    func setPausedForMenu(_ paused: Bool) {
        let cancelRes = locked { () -> ScrollStepButtonClickTracker.CancelResult in
            isPausedForMenu = paused
            if paused { heldKeyDirection = .undecided }
            return buttonClickTracker.setPaused(paused)
        }
        dispatchCancelResult(cancelRes)
    }

    func setStepButtonsEnabled(_ enabled: Bool) {
        let cancelRes = locked { buttonClickTracker.setEnabled(enabled) }
        dispatchCancelResult(cancelRes)
    }

    func setSyntheticScrollTarget(_ point: CGPoint?) {
        locked { syntheticScrollTarget = point }
    }

    private func dispatchCancelResult(_ result: ScrollStepButtonClickTracker.CancelResult) {
        guard result.pressedHighlight != nil || result.pressEndDirection != nil else { return }
        DispatchQueue.main.async { [onStepButtonPressHighlightChange, onStepButtonPressEnd] in
            if let highlight = result.pressedHighlight {
                onStepButtonPressHighlightChange(highlight)
            }
            if let dir = result.pressEndDirection {
                onStepButtonPressEnd(dir)
            }
        }
    }

    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let reset = locked { () -> (ScrollDirection, ScrollStepButtonClickTracker.CancelResult, CFMachPort?) in
                let d = heldKeyDirection
                heldKeyDirection = .undecided
                pointerHandoffOrigin = nil
                let cancelRes = buttonClickTracker.resetForTapDisabled()
                return (d, cancelRes, !isStopped ? machPort : nil)
            }
            if reset.0 != .undecided {
                DispatchQueue.main.async { [onStepPressEnd] in onStepPressEnd(reset.0) }
            }
            dispatchCancelResult(reset.1)
            if let port = reset.2 {
                CGEvent.tapEnable(tap: port, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard !locked({ isStopped }) else { return Unmanaged.passUnretained(event) }

        switch type {
        case .mouseMoved:
            if event.getIntegerValueField(.eventSourceUserData) != ScrollStepController.syntheticEventUserData {
                let isInsideStepButtons = locked { () -> Bool in
                    physicalMouseMoveCount &+= 1
                    return buttonClickTracker.containsStepButton(at: event.location)
                }
                onPhysicalMouseMoved(isInsideStepButtons)
            }
            return Unmanaged.passUnretained(event)

        case .leftMouseDown:
            let effectiveLocation = locked { pointerHandoffOrigin } ?? event.location
            let res = locked { buttonClickTracker.handleMouseDown(at: effectiveLocation) }
            if res.pressedHighlight != nil || res.pressStartDirection != nil {
                DispatchQueue.main.async { [onStepButtonPressHighlightChange, onStepButtonPressStart] in
                    if let highlight = res.pressedHighlight { onStepButtonPressHighlightChange(highlight) }
                    if let dir = res.pressStartDirection { onStepButtonPressStart(dir) }
                }
            }
            return res.shouldSwallow ? nil : Unmanaged.passUnretained(event)

        case .leftMouseDragged:
            let effectiveLocation = locked { pointerHandoffOrigin } ?? event.location
            return locked { buttonClickTracker.handleMouseDragged(at: effectiveLocation) }.shouldSwallow
                ? nil : Unmanaged.passUnretained(event)

        case .leftMouseUp:
            let effectiveLocation = locked { pointerHandoffOrigin } ?? event.location
            let res = locked { buttonClickTracker.handleMouseUp(at: effectiveLocation) }
            dispatchCancelResult(.init(pressEndDirection: res.pressEndDirection, pressedHighlight: res.pressedHighlight))
            return res.shouldSwallow ? nil : Unmanaged.passUnretained(event)

        case .scrollWheel:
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
            guard !locked({ isPausedForMenu }) else { return Unmanaged.passUnretained(event) }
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
                if keyCode == 126 || keyCode == 125 {
                    let dir: ScrollDirection = (keyCode == 126) ? .up : .down
                    if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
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
