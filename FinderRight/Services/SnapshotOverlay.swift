import AppKit
import FinderRightKit

// MARK: - 全屏定格窗口

final class SnapshotOverlayWindow: NSPanel {
    private var overlayView: SnapshotOverlayView?

    init(screen: NSScreen,
         image: CGImage,
         onDismiss: @escaping () -> Void,
         onStartScrollCapture: @escaping (NSRect, CGImage?) -> Void) {
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        setFrame(screen.frame, display: true)
        isFloatingPanel = true
        // 高于菜单栏与状态栏（24/25）以全屏定格，同时低于 NSMenu（101）避免遮挡常用目录下拉框；
        // 使用 .nonactivatingPanel 保持原前台应用不变，避免开启台前调度（Stage Manager）时切走目标窗口露出桌面。
        level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue - 1)
        isOpaque = true
        hasShadow = false
        backgroundColor = .black
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        acceptsMouseMovedEvents = true

        let view = SnapshotOverlayView(
            frame: NSRect(origin: .zero, size: screen.frame.size),
            image: image,
            onDismiss: onDismiss,
            onStartScrollCapture: onStartScrollCapture
        )
        contentView = view
        overlayView = view
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func restoreFromScrollCapture(image: CGImage? = nil) {
        overlayView?.restoreFromScrollCapture(image: image)
    }

    func refreshCursor(force: Bool = false) {
        overlayView?.refreshCursor(force: force)
    }

    func tearDown() {
        overlayView?.clearResources()
        overlayView = nil
        contentView = nil
        orderOut(nil)
    }
}

// MARK: - 选区画布与工具条

final class SnapshotOverlayView: NSView {
    private enum ActiveTool {
        case none
        case brush
        case mosaic
    }

    private enum AnnotationUndoEntry {
        case stroke
        case mosaic
    }

    private enum DragMode {
        case none
        case create(origin: NSPoint)
        case move(startMouse: NSPoint,
                  startRect: NSRect,
                  startStrokes: [ScreenshotBrushStroke],
                  startMosaicStrokes: [ScreenshotMosaicStroke])
        case resize(handle: ResizeHandle, oppositeCorner: NSPoint, originalRect: NSRect)
        case draw
        case mosaicDraw
    }

    private enum ResizeHandle: CaseIterable {
        case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left

        var cursor: NSCursor {
            switch self {
            case .left, .right: return .resizeLeftRight
            case .top, .bottom: return .resizeUpDown
            default: return .crosshair
            }
        }
    }

    private var image: CGImage?
    private let onDismiss: () -> Void
    private let onStartScrollCapture: (NSRect, CGImage?) -> Void
    private var selectionRect: NSRect?
    private var dragMode: DragMode = .none
    private var toolbar: SnapshotToolbarView?
    private var annotationBar: SnapshotAnnotationBarView?
    private var colorPalette: SnapshotColorPaletteView?
    private var mosaicWidthPalette: SnapshotMosaicWidthPaletteView?
    private var trackingAreaRef: NSTrackingArea?
    private var favoriteMenuDelegate: AnyObject?
    private var strokes: [ScreenshotBrushStroke] = []
    private var mosaicStrokes: [ScreenshotMosaicStroke] = []
    private var cachedMosaicImage: CGImage?
    private var mosaicCursors: [Int: NSCursor] = [:]
    private var undoEntries: [AnnotationUndoEntry] = []
    private var ocrRequestID: UUID?
    private var statusMessage: String?
    private var statusDismissWorkItem: DispatchWorkItem?
    private var activeTool: ActiveTool = .none
    private var selectedBrushColor: ScreenshotRGBA = SnapshotColorPaletteView.presetColors[0]
    private var selectedMosaicWidth: CGFloat = SnapshotMosaicWidthPaletteView.presetWidths[1]

    private static let brushLineWidth: CGFloat = 3.5
    private static let handleHitRadius: CGFloat = 7
    private static let handleDrawSize: CGFloat = 6

    init(frame: NSRect,
         image: CGImage,
         onDismiss: @escaping () -> Void,
         onStartScrollCapture: @escaping (NSRect, CGImage?) -> Void) {
        self.image = image
        self.onDismiss = onDismiss
        self.onStartScrollCapture = onStartScrollCapture
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func clearResources() {
        cancelPendingOCR()
        clearStatusMessage(redraw: false)
        toolbar?.removeFromSuperview()
        toolbar = nil
        annotationBar?.removeFromSuperview()
        annotationBar = nil
        colorPalette?.removeFromSuperview()
        colorPalette = nil
        mosaicWidthPalette?.removeFromSuperview()
        mosaicWidthPalette = nil
        favoriteMenuDelegate = nil
        strokes.removeAll()
        mosaicStrokes.removeAll()
        cachedMosaicImage = nil
        mosaicCursors.removeAll()
        undoEntries.removeAll()
        image = nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseMoved, .cursorUpdate],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func cursorUpdate(with event: NSEvent) {
        updateCursor(at: convert(event.locationInWindow, from: nil), force: true)
    }

    override func mouseMoved(with event: NSEvent) {
        updateCursor(at: convert(event.locationInWindow, from: nil))
    }

    func refreshCursor(force: Bool = false) {
        guard let window else { return }
        updateCursor(at: convert(window.mouseLocationOutsideOfEventStream, from: nil), force: force)
    }

    private func isPointInVisibleToolbar(_ point: NSPoint) -> Bool {
        let bars: [NSView?] = [toolbar, annotationBar, colorPalette, mosaicWidthPalette]
        return bars.contains { view in
            guard let view, !view.isHidden else { return false }
            return view.frame.contains(point)
        }
    }

    private func targetCursor(at point: NSPoint) -> NSCursor {
        if case .mosaicDraw = dragMode {
            return mosaicCursor(for: selectedMosaicWidth)
        }
        if isPointInVisibleToolbar(point) {
            return .arrow
        }
        if let rect = selectionRect, toolbar?.isHidden == false {
            switch activeTool {
            case .brush:
                if rect.contains(point) { return .crosshair }
                if let handle = hitHandle(at: point, in: rect) { return handle.cursor }
                return .arrow
            case .mosaic:
                if rect.contains(point) { return mosaicCursor(for: selectedMosaicWidth) }
                if let handle = hitHandle(at: point, in: rect) { return handle.cursor }
                return .arrow
            case .none:
                if let handle = hitHandle(at: point, in: rect) { return handle.cursor }
                if rect.contains(point) { return .openHand }
            }
        }
        return .crosshair
    }

    private func mosaicCursor(for diameter: CGFloat) -> NSCursor {
        let key = Int(round(diameter))
        if let cached = mosaicCursors[key] { return cached }
        let d = max(8, CGFloat(key))
        let canvasSize = ceil(d + 4)
        let cursorImage = NSImage(size: NSSize(width: canvasSize, height: canvasSize), flipped: false) { _ in
            let ringRect = NSRect(x: (canvasSize - d) / 2, y: (canvasSize - d) / 2, width: d, height: d)
            let outer = NSBezierPath(ovalIn: ringRect)
            outer.lineWidth = 2.0
            NSColor.black.withAlphaComponent(0.65).setStroke()
            outer.stroke()

            let inner = NSBezierPath(ovalIn: ringRect.insetBy(dx: 0.75, dy: 0.75))
            inner.lineWidth = 1.0
            NSColor.white.withAlphaComponent(0.92).setStroke()
            inner.stroke()
            return true
        }
        let cursor = NSCursor(image: cursorImage, hotSpot: NSPoint(x: canvasSize / 2, y: canvasSize / 2))
        mosaicCursors[key] = cursor
        return cursor
    }

    private func resolvedMosaicImage() -> CGImage? {
        if let cachedMosaicImage { return cachedMosaicImage }
        guard let image else { return nil }
        let generated = ScreenshotSnapshotGeometry.makeMosaicSourceImage(from: image)
        cachedMosaicImage = generated
        return generated
    }

    private func updateCursor(at point: NSPoint, force: Bool = false) {
        SnapshotCaptureController.applyCursor(targetCursor(at: point), force: force)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, let image else { return }
        ctx.draw(image, in: bounds)

        ctx.saveGState()
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.42).cgColor)
        if let rect = selectionRect, rect.width >= 1, rect.height >= 1 {
            // 选区外遮罩（even-odd 挖空选区）
            let path = CGMutablePath()
            path.addRect(bounds)
            path.addRect(rect)
            ctx.addPath(path)
            ctx.fillPath(using: .evenOdd)
        } else {
            ctx.fill(bounds)
        }
        ctx.restoreGState()

        guard let rect = selectionRect, rect.width >= 1, rect.height >= 1 else { return }

        if !mosaicStrokes.isEmpty || !strokes.isEmpty {
            ctx.saveGState()
            ctx.clip(to: rect)
            if !mosaicStrokes.isEmpty, let mosaicImage = resolvedMosaicImage() {
                ScreenshotSnapshotGeometry.drawMosaicStrokes(
                    mosaicStrokes,
                    mosaicImage: mosaicImage,
                    inBounds: bounds,
                    in: ctx
                )
            }
            if !strokes.isEmpty {
                ScreenshotSnapshotGeometry.drawStrokes(strokes, in: ctx)
            }
            ctx.restoreGState()
        }

        // 选区描边
        let accent = FRThemeID.current.palette.accent.resolved(for: effectiveAppearance)
        ctx.saveGState()
        ctx.setLineWidth(1.5)
        ctx.setStrokeColor(accent.cgColor)
        ctx.stroke(rect.insetBy(dx: 0.75, dy: 0.75))
        ctx.setLineWidth(1)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.85).cgColor)
        ctx.stroke(rect.insetBy(dx: 1.5, dy: 1.5))

        // 拖拽完成后绘制 8 个调整手柄
        if case .none = dragMode {
            let s = Self.handleDrawSize
            for handle in ResizeHandle.allCases {
                let pt = handlePoint(for: handle, in: rect)
                let box = NSRect(x: pt.x - s / 2, y: pt.y - s / 2, width: s, height: s)
                ctx.setFillColor(NSColor.white.cgColor)
                ctx.fill(box)
                ctx.setStrokeColor(accent.cgColor)
                ctx.setLineWidth(1)
                ctx.stroke(box)
            }
        }
        ctx.restoreGState()

        let sizeBadgeRect = drawSizeBadge(for: rect, image: image)
        if let statusMessage, !statusMessage.isEmpty {
            drawStatusBadge(statusMessage, nextTo: sizeBadgeRect)
        }
    }

    private func drawBadge(_ text: NSString,
                           attributes: [NSAttributedString.Key: Any],
                           in rect: NSRect,
                           backgroundAlpha: CGFloat) {
        let bgPath = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)
        NSColor(calibratedWhite: 0.1, alpha: backgroundAlpha).setFill()
        bgPath.fill()

        let textSize = text.size(withAttributes: attributes)
        let textPoint = NSPoint(
            x: rect.minX + (rect.width - textSize.width) / 2,
            y: rect.minY + (rect.height - textSize.height) / 2
        )
        text.draw(at: textPoint, withAttributes: attributes)
    }

    @discardableResult
    private func drawSizeBadge(for rect: NSRect, image: CGImage) -> NSRect {
        let pixelRect = ScreenshotSnapshotGeometry.pixelCropRect(
            selectionInView: rect,
            viewSize: bounds.size,
            imageWidth: image.width,
            imageHeight: image.height
        )
        let w = Int(pixelRect?.width ?? round(rect.width * (window?.backingScaleFactor ?? 2)))
        let h = Int(pixelRect?.height ?? round(rect.height * (window?.backingScaleFactor ?? 2)))
        let text = "\(w) × \(h)" as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let textSize = text.size(withAttributes: attrs)
        let badgeSize = NSSize(width: textSize.width + 14, height: 22)
        let badgeRect = ScrollCaptureGeometry.sizeBadgeFrame(
            selection: rect,
            containerBounds: bounds,
            badgeSize: badgeSize
        )
        drawBadge(text, attributes: attrs, in: badgeRect, backgroundAlpha: 0.82)
        return badgeRect
    }

    private func drawStatusBadge(_ message: String, nextTo sizeBadgeRect: NSRect) {
        let text = message as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let textSize = text.size(withAttributes: attrs)
        let badgeSize = NSSize(width: textSize.width + 16, height: 22)
        let margin: CGFloat = 6
        let gap: CGFloat = 6

        let x: CGFloat
        let y: CGFloat
        if sizeBadgeRect.maxX + gap + badgeSize.width <= bounds.maxX - margin {
            x = sizeBadgeRect.maxX + gap
            y = sizeBadgeRect.minY
        } else {
            x = min(max(bounds.minX + margin, sizeBadgeRect.minX), bounds.maxX - badgeSize.width - margin)
            let belowY = sizeBadgeRect.minY - gap - badgeSize.height
            let aboveY = sizeBadgeRect.maxY + gap
            y = (belowY >= bounds.minY + margin) ? belowY : min(bounds.maxY - badgeSize.height - margin, aboveY)
        }
        let badgeRect = NSRect(x: round(x), y: round(y), width: ceil(badgeSize.width), height: badgeSize.height)
        drawBadge(text, attributes: attrs, in: badgeRect, backgroundAlpha: 0.88)
    }

    // MARK: 鼠标事件

    override func mouseDown(with event: NSEvent) {
        let point = clampedToBounds(convert(event.locationInWindow, from: nil))

        if let rect = selectionRect {
            if activeTool != .none {
                if rect.contains(point) {
                    hideToolbar()
                    cancelPendingOCR()
                    switch activeTool {
                    case .brush:
                        dragMode = .draw
                        strokes.append(
                            ScreenshotBrushStroke(
                                points: [point],
                                color: selectedBrushColor,
                                lineWidth: Self.brushLineWidth
                            )
                        )
                        undoEntries.append(.stroke)
                    case .mosaic:
                        dragMode = .mosaicDraw
                        _ = resolvedMosaicImage()
                        mosaicStrokes.append(
                            ScreenshotMosaicStroke(
                                points: [point],
                                lineWidth: selectedMosaicWidth
                            )
                        )
                        undoEntries.append(.mosaic)
                    case .none:
                        break
                    }
                    needsDisplay = true
                    return
                }
                if let handle = hitHandle(at: point, in: rect) {
                    hideToolbar()
                    cancelPendingOCR()
                    let opposite = oppositeAnchor(for: handle, in: rect)
                    dragMode = .resize(handle: handle, oppositeCorner: opposite, originalRect: rect)
                    needsDisplay = true
                    return
                }
                return
            }

            hideToolbar()
            if let handle = hitHandle(at: point, in: rect) {
                cancelPendingOCR()
                let opposite = oppositeAnchor(for: handle, in: rect)
                dragMode = .resize(handle: handle, oppositeCorner: opposite, originalRect: rect)
                needsDisplay = true
                return
            }
            if rect.contains(point) {
                if event.clickCount >= 2 {
                    performCopy()
                    return
                }
                cancelPendingOCR()
                dragMode = .move(startMouse: point, startRect: rect, startStrokes: strokes, startMosaicStrokes: mosaicStrokes)
                SnapshotCaptureController.applyCursor(.closedHand)
                needsDisplay = true
                return
            }
        } else {
            hideToolbar()
        }

        clearAnnotations()
        dragMode = .create(origin: point)
        selectionRect = NSRect(origin: point, size: .zero)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let point = clampedToBounds(convert(event.locationInWindow, from: nil))
        switch dragMode {
        case .create(let origin):
            selectionRect = NSRect(
                x: min(origin.x, point.x),
                y: min(origin.y, point.y),
                width: abs(point.x - origin.x),
                height: abs(point.y - origin.y)
            )
        case .move(let startMouse, let startRect, let startStrokes, let startMosaicStrokes):
            let dx = point.x - startMouse.x
            let dy = point.y - startMouse.y
            let clampedX = min(max(bounds.minX, startRect.minX + dx), bounds.maxX - startRect.width)
            let clampedY = min(max(bounds.minY, startRect.minY + dy), bounds.maxY - startRect.height)
            let deltaX = clampedX - startRect.minX
            let deltaY = clampedY - startRect.minY
            selectionRect = NSRect(x: clampedX, y: clampedY, width: startRect.width, height: startRect.height)
            strokes = ScreenshotSnapshotGeometry.translateStrokes(
                startStrokes,
                dx: deltaX,
                dy: deltaY
            )
            mosaicStrokes = ScreenshotSnapshotGeometry.translateMosaicStrokes(
                startMosaicStrokes,
                dx: deltaX,
                dy: deltaY
            )
        case .resize(let handle, let opposite, let original):
            selectionRect = resizedRect(handle: handle, point: point, opposite: opposite, original: original)
        case .draw:
            if let lastIndex = strokes.indices.last {
                if let prev = strokes[lastIndex].points.last,
                   hypot(point.x - prev.x, point.y - prev.y) < 0.5 {
                    break
                }
                strokes[lastIndex].points.append(point)
            }
        case .mosaicDraw:
            if let rect = selectionRect, let lastIndex = mosaicStrokes.indices.last {
                let clamped = clampedPoint(point, to: rect)
                if let prev = mosaicStrokes[lastIndex].points.last,
                   hypot(clamped.x - prev.x, clamped.y - prev.y) < 0.5 {
                    break
                }
                mosaicStrokes[lastIndex].points.append(clamped)
            }
        case .none:
            break
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let finished = dragMode
        dragMode = .none
        guard case .none = finished else {
            if let rect = selectionRect, rect.width >= 4, rect.height >= 4 {
                showToolbar(below: rect)
            } else {
                selectionRect = nil
                clearAnnotations()
                hideToolbar()
            }
            needsDisplay = true
            updateCursor(at: clampedToBounds(convert(event.locationInWindow, from: nil)))
            return
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        if selectionRect != nil {
            selectionRect = nil
            dragMode = .none
            clearAnnotations()
            activeTool = .none
            annotationBar?.setBrushActive(false)
            annotationBar?.setMosaicActive(false)
            annotationBar?.setUndoEnabled(false)
            hideToolbar()
            needsDisplay = true
            updateCursor(at: clampedToBounds(convert(event.locationInWindow, from: nil)))
        } else {
            onDismiss()
        }
    }

    // MARK: 键盘事件

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // ESC
            onDismiss()
            return
        }
        if event.keyCode == 36 || event.keyCode == 76 { // Return / Enter
            if selectionRect != nil { performCopy() }
            return
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if mods == .command, let key = event.charactersIgnoringModifiers?.lowercased() {
            if key == "c", selectionRect != nil {
                performCopy()
                return true
            }
            if key == "s", selectionRect != nil {
                performSaveWithPanel()
                return true
            }
            if key == "z", !undoEntries.isEmpty {
                performUndo()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: 动作执行

    private func cropBaseCGImage() -> CGImage? {
        guard let image,
              let rect = selectionRect,
              let cropRect = ScreenshotSnapshotGeometry.pixelCropRect(
                selectionInView: rect,
                viewSize: bounds.size,
                imageWidth: image.width,
                imageHeight: image.height
              ) else { return nil }
        return image.cropping(to: cropRect)
    }

    private func cropSelectedCGImage() -> CGImage? {
        guard let image,
              let rect = selectionRect,
              let cropRect = ScreenshotSnapshotGeometry.pixelCropRect(
                selectionInView: rect,
                viewSize: bounds.size,
                imageWidth: image.width,
                imageHeight: image.height
              ),
              let cropped = image.cropping(to: cropRect) else { return nil }
        return ScreenshotSnapshotGeometry.renderCroppedImage(
            cropped,
            strokes: strokes,
            mosaicStrokes: mosaicStrokes,
            mosaicImage: cachedMosaicImage,
            sourceImage: image,
            viewSize: bounds.size,
            imageWidth: image.width,
            imageHeight: image.height,
            cropRect: cropRect
        )
    }

    private func performCopy() {
        guard let cropped = cropSelectedCGImage() else {
            NSSound.beep()
            return
        }
        let ok = SnapshotCaptureController.copyImageToPasteboard(cropped)
        onDismiss()
        if ok {
            ClipboardToast.showCopied(message: NSLocalizedString("已复制截图到剪贴板", comment: "notification"))
        } else {
            NSSound.beep()
            ClipboardToast.showCopied(message: NSLocalizedString("无法写入剪贴板", comment: "notification"), isWarning: true)
        }
    }

    private func performSaveWithPanel() {
        guard let cropped = cropSelectedCGImage() else {
            NSSound.beep()
            return
        }
        SnapshotCaptureController.shared.dismissAndPresentSavePanel(for: cropped)
    }

    private func performQuickSave(to directoryPath: String, displayName: String, isFavorite: Bool) {
        guard let cropped = cropSelectedCGImage() else {
            onDismiss()
            NSSound.beep()
            ClipboardToast.showCopied(message: NSLocalizedString("保存截图失败", comment: "notification"), isWarning: true)
            return
        }
        onDismiss()
        SnapshotCaptureController.quickSave(
            cropped,
            to: directoryPath,
            displayName: displayName,
            isFavorite: isFavorite
        )
    }

    private func performScrollCapture() {
        guard let rect = selectionRect else { return }
        cancelPendingOCR()
        clearStatusMessage(redraw: false)
        if activeTool != .none {
            activeTool = .none
            annotationBar?.setBrushActive(false)
            annotationBar?.setMosaicActive(false)
            colorPalette?.isHidden = true
            mosaicWidthPalette?.isHidden = true
        }
        if let screen = window?.screen,
           let normalizedScreen = ScrollCaptureGeometry.normalizedSelectionInScreen(rect, screenFrame: screen.frame) {
            let alignedInView = normalizedScreen.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
            selectionRect = alignedInView
            needsDisplay = true
            onStartScrollCapture(alignedInView, cropBaseCGImage())
            return
        }
        onStartScrollCapture(rect, cropBaseCGImage())
    }

    func restoreFromScrollCapture(image: CGImage? = nil) {
        if let image {
            self.image = image
            cachedMosaicImage = nil
            clearAnnotations()
            activeTool = .none
        }
        if let rect = selectionRect {
            showToolbar(below: rect)
        } else {
            annotationBar?.setBrushActive(activeTool == .brush)
            annotationBar?.setMosaicActive(activeTool == .mosaic)
            annotationBar?.setUndoEnabled(!undoEntries.isEmpty)
        }
        refreshCursor(force: true)
        needsDisplay = true
    }

    private func clearAnnotations() {
        cancelPendingOCR()
        clearStatusMessage(redraw: false)
        strokes.removeAll()
        mosaicStrokes.removeAll()
        undoEntries.removeAll()
    }

    private func cancelPendingOCR() {
        guard ocrRequestID != nil else { return }
        ocrRequestID = nil
        annotationBar?.setOCRBusy(false)
        clearStatusMessage(redraw: false)
    }

    private func showStatusMessage(_ message: String, autoDismiss: Bool = true) {
        statusDismissWorkItem?.cancel()
        statusDismissWorkItem = nil
        statusMessage = message
        needsDisplay = true
        guard autoDismiss else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.clearStatusMessage(redraw: true)
        }
        statusDismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4, execute: work)
    }

    private func clearStatusMessage(redraw: Bool) {
        statusDismissWorkItem?.cancel()
        statusDismissWorkItem = nil
        guard statusMessage != nil else { return }
        statusMessage = nil
        if redraw { needsDisplay = true }
    }

    private func toggleBrush() {
        activeTool = (activeTool == .brush) ? .none : .brush
        annotationBar?.setBrushActive(activeTool == .brush)
        annotationBar?.setMosaicActive(activeTool == .mosaic)
        if let rect = selectionRect {
            showToolbar(below: rect)
        }
        refreshCursor()
    }

    private func toggleMosaic() {
        activeTool = (activeTool == .mosaic) ? .none : .mosaic
        if activeTool == .mosaic {
            _ = resolvedMosaicImage()
        }
        annotationBar?.setBrushActive(activeTool == .brush)
        annotationBar?.setMosaicActive(activeTool == .mosaic)
        if let rect = selectionRect {
            showToolbar(below: rect)
        }
        refreshCursor(force: true)
    }

    private func selectMosaicWidth(_ width: CGFloat) {
        selectedMosaicWidth = width
        mosaicWidthPalette?.setSelectedWidth(width)
        refreshCursor(force: true)
    }

    private func performOCRCopy() {
        guard ocrRequestID == nil,
              let rect = selectionRect,
              let cropped = cropSelectedCGImage() else {
            NSSound.beep()
            return
        }

        let requestID = UUID()
        ocrRequestID = requestID
        annotationBar?.setOCRBusy(true)
        showStatusMessage(NSLocalizedString("正在识别文字…", comment: ""), autoDismiss: false)

        SnapshotOCRService.recognizeText(in: cropped) { [weak self] result in
            guard let self, self.ocrRequestID == requestID else { return }
            self.ocrRequestID = nil
            self.annotationBar?.setOCRBusy(false)
            guard self.selectionRect == rect else {
                self.clearStatusMessage(redraw: true)
                return
            }

            switch result {
            case .success(let text):
                guard !text.isEmpty else {
                    self.showStatusMessage(NSLocalizedString("未在选区中识别到文字", comment: ""))
                    return
                }
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                let ok = pasteboard.setString(text, forType: .string)
                self.onDismiss()
                if ok {
                    ClipboardToast.showCopied(
                        message: String(format: NSLocalizedString("已复制识别文字（%d 字）", comment: ""), text.count)
                    )
                } else {
                    NSSound.beep()
                    ClipboardToast.showCopied(message: NSLocalizedString("无法写入剪贴板", comment: "notification"), isWarning: true)
                }
            case .failure(let error):
                NSLog("[SnapshotOverlay] OCR 识别失败: \(error.localizedDescription)")
                NSSound.beep()
                self.showStatusMessage(NSLocalizedString("文字识别失败", comment: ""))
            }
        }
    }

    private func performUndo() {
        guard let last = undoEntries.popLast() else { return }
        cancelPendingOCR()
        switch last {
        case .stroke:
            if !strokes.isEmpty { strokes.removeLast() }
        case .mosaic:
            if !mosaicStrokes.isEmpty { mosaicStrokes.removeLast() }
        }
        annotationBar?.setUndoEnabled(!undoEntries.isEmpty)
        needsDisplay = true
    }

    private func selectBrushColor(_ color: ScreenshotRGBA) {
        selectedBrushColor = color
        annotationBar?.setBrushColor(color)
        colorPalette?.setSelectedColor(color)
    }

    // MARK: 悬浮工具条定位与菜单

    private func showToolbar(below rect: NSRect) {
        let bar: SnapshotToolbarView
        if let existing = toolbar {
            bar = existing
        } else {
            let created = SnapshotToolbarView(
                onCopy: { [weak self] in self?.performCopy() },
                onSave: { [weak self] in self?.performSaveWithPanel() },
                onSaveDropdown: { [weak self] anchor in self?.showFavoriteSaveMenu(anchoredTo: anchor) },
                onCancel: { [weak self] in self?.onDismiss() }
            )
            addSubview(created)
            toolbar = created
            bar = created
        }

        let leftBar: SnapshotAnnotationBarView
        if let existing = annotationBar {
            leftBar = existing
        } else {
            SharedConfig.shared.reload()
            let created = SnapshotAnnotationBarView(
                onBrushToggle: { [weak self] in self?.toggleBrush() },
                onMosaicToggle: { [weak self] in self?.toggleMosaic() },
                onUndo: { [weak self] in self?.performUndo() },
                onCopyText: { [weak self] in self?.performOCRCopy() },
                onScrollCapture: { [weak self] in self?.performScrollCapture() },
                showsOCR: SharedConfig.shared.screenshotOCREnabled,
                showsScroll: SharedConfig.shared.screenshotScrollEnabled
            )
            addSubview(created)
            annotationBar = created
            leftBar = created
        }

        leftBar.setBrushActive(activeTool == .brush)
        leftBar.setMosaicActive(activeTool == .mosaic)
        leftBar.setBrushColor(selectedBrushColor)
        leftBar.setUndoEnabled(!undoEntries.isEmpty)
        leftBar.setOCRBusy(ocrRequestID != nil)

        let rightSize = bar.fittingSize
        let leftSize = leftBar.fittingSize
        let margin: CGFloat = 8
        let frames = ScrollCaptureGeometry.toolbarFrames(
            selection: rect,
            containerBounds: bounds,
            leftSize: leftSize,
            rightSize: rightSize
        )

        bar.frame = frames.right
        bar.isHidden = false
        leftBar.frame = frames.left
        leftBar.isHidden = false

        if activeTool == .brush {
            mosaicWidthPalette?.isHidden = true
            let palette: SnapshotColorPaletteView
            if let existing = colorPalette {
                palette = existing
            } else {
                let created = SnapshotColorPaletteView(
                    initialColor: selectedBrushColor,
                    onSelectColor: { [weak self] color in self?.selectBrushColor(color) }
                )
                addSubview(created)
                colorPalette = created
                palette = created
            }
            palette.setSelectedColor(selectedBrushColor)
            positionSubPalette(palette, anchoredTo: leftBar, margin: margin)
        } else if activeTool == .mosaic {
            colorPalette?.isHidden = true
            let palette: SnapshotMosaicWidthPaletteView
            if let existing = mosaicWidthPalette {
                palette = existing
            } else {
                let created = SnapshotMosaicWidthPaletteView(
                    initialWidth: selectedMosaicWidth,
                    onSelectWidth: { [weak self] width in self?.selectMosaicWidth(width) }
                )
                addSubview(created)
                mosaicWidthPalette = created
                palette = created
            }
            palette.setSelectedWidth(selectedMosaicWidth)
            positionSubPalette(palette, anchoredTo: leftBar, margin: margin)
        } else {
            colorPalette?.isHidden = true
            mosaicWidthPalette?.isHidden = true
        }
    }

    private func positionSubPalette(_ palette: NSView, anchoredTo leftBar: NSView, margin: CGFloat) {
        let paletteSize = palette.fittingSize
        let px = min(max(bounds.minX + margin, leftBar.frame.minX), bounds.maxX - paletteSize.width - margin)
        let gap: CGFloat = 6
        let py: CGFloat = (leftBar.frame.minY - gap - paletteSize.height >= bounds.minY + margin)
            ? leftBar.frame.minY - gap - paletteSize.height
            : min(bounds.maxY - paletteSize.height - margin, leftBar.frame.maxY + gap)
        palette.frame = NSRect(origin: NSPoint(x: px, y: py), size: paletteSize)
        palette.isHidden = false
    }

    private func hideToolbar() {
        toolbar?.isHidden = true
        annotationBar?.isHidden = true
        colorPalette?.isHidden = true
        mosaicWidthPalette?.isHidden = true
    }

    private func showFavoriteSaveMenu(anchoredTo button: NSView) {
        let (menu, delegate) = SnapshotCaptureController.buildFavoriteSaveMenu(
            onQuickSave: { [weak self] path, displayName, isFavorite in
                self?.performQuickSave(to: path, displayName: displayName, isFavorite: isFavorite)
            },
            onSaveOther: { [weak self] in
                self?.performSaveWithPanel()
            }
        )
        favoriteMenuDelegate = delegate
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: button)
        favoriteMenuDelegate = nil
        refreshCursor(force: true)
    }

    // MARK: 几何辅助

    private func clampedToBounds(_ point: NSPoint) -> NSPoint {
        clampedPoint(point, to: bounds)
    }

    private func clampedPoint(_ point: NSPoint, to rect: NSRect) -> NSPoint {
        NSPoint(
            x: min(max(rect.minX, point.x), rect.maxX),
            y: min(max(rect.minY, point.y), rect.maxY)
        )
    }

    private func handlePoint(for handle: ResizeHandle, in rect: NSRect) -> NSPoint {
        switch handle {
        case .topLeft:     return NSPoint(x: rect.minX, y: rect.maxY)
        case .top:         return NSPoint(x: rect.midX, y: rect.maxY)
        case .topRight:    return NSPoint(x: rect.maxX, y: rect.maxY)
        case .right:       return NSPoint(x: rect.maxX, y: rect.midY)
        case .bottomRight: return NSPoint(x: rect.maxX, y: rect.minY)
        case .bottom:      return NSPoint(x: rect.midX, y: rect.minY)
        case .bottomLeft:  return NSPoint(x: rect.minX, y: rect.minY)
        case .left:        return NSPoint(x: rect.minX, y: rect.midY)
        }
    }

    private func hitHandle(at point: NSPoint, in rect: NSRect) -> ResizeHandle? {
        ResizeHandle.allCases.first { handle in
            let pt = handlePoint(for: handle, in: rect)
            return hypot(point.x - pt.x, point.y - pt.y) <= Self.handleHitRadius
        }
    }

    private func oppositeAnchor(for handle: ResizeHandle, in rect: NSRect) -> NSPoint {
        switch handle {
        case .topLeft:     return NSPoint(x: rect.maxX, y: rect.minY)
        case .top:         return NSPoint(x: rect.midX, y: rect.minY)
        case .topRight:    return NSPoint(x: rect.minX, y: rect.minY)
        case .right:       return NSPoint(x: rect.minX, y: rect.midY)
        case .bottomRight: return NSPoint(x: rect.minX, y: rect.maxY)
        case .bottom:      return NSPoint(x: rect.midX, y: rect.maxY)
        case .bottomLeft:  return NSPoint(x: rect.maxX, y: rect.maxY)
        case .left:        return NSPoint(x: rect.maxX, y: rect.midY)
        }
    }

    private func resizedRect(handle: ResizeHandle, point: NSPoint, opposite: NSPoint, original: NSRect) -> NSRect {
        switch handle {
        case .topLeft, .topRight, .bottomRight, .bottomLeft:
            return NSRect(
                x: min(opposite.x, point.x),
                y: min(opposite.y, point.y),
                width: abs(point.x - opposite.x),
                height: abs(point.y - opposite.y)
            )
        case .left, .right:
            return NSRect(
                x: min(opposite.x, point.x),
                y: original.minY,
                width: abs(point.x - opposite.x),
                height: original.height
            )
        case .top, .bottom:
            return NSRect(
                x: original.minX,
                y: min(opposite.y, point.y),
                width: original.width,
                height: abs(point.y - opposite.y)
            )
        }
    }
}

final class QuickSaveTarget {
    let path: String
    let displayName: String
    let isFavorite: Bool

    init(path: String, displayName: String, isFavorite: Bool) {
        self.path = path
        self.displayName = displayName
        self.isFavorite = isFavorite
    }
}
