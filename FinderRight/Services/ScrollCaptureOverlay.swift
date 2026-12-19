import AppKit
import CoreGraphics
import FinderRightKit

enum ScrollStatusTone {
    case active
    case warning
    case interrupted
}

enum ScrollPreviewGapEdge {
    case top
    case bottom
}

// MARK: - 选区四周穿透暗色遮罩窗（保持静态截图同等视觉氛围，内部 100% 镂空穿透）

final class ScrollDimMaskWindow: NSPanel {
    init(frame: CGRect) {
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        setFrame(frame, display: true)
        isFloatingPanel = true
        level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue - 2)
        isOpaque = false
        backgroundColor = NSColor.black.withAlphaComponent(0.42)
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func tearDown() {
        orderOut(nil)
    }
}

// MARK: - 滚动区域穿透边框窗

final class ScrollFrameBorderWindow: NSPanel {
    private var borderView: ScrollFrameBorderView?

    init(selectionInScreen: CGRect) {
        let frame = selectionInScreen.insetBy(dx: -4, dy: -4)
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        setFrame(frame, display: true)
        isFloatingPanel = true
        level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue - 2)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]

        let view = ScrollFrameBorderView(frame: NSRect(origin: .zero, size: frame.size))
        contentView = view
        borderView = view
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func setWarning(_ isWarning: Bool) {
        borderView?.setWarning(isWarning)
    }

    func setLimitReached(_ reached: Bool) {
        borderView?.setLimitReached(reached)
    }

    func tearDown() {
        borderView = nil
        contentView = nil
        orderOut(nil)
    }
}

private final class ScrollFrameBorderView: NSView {
    private var isWarning = false
    private var isLimitReached = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func setWarning(_ warning: Bool) {
        guard isWarning != warning else { return }
        isWarning = warning
        needsDisplay = true
    }

    func setLimitReached(_ reached: Bool) {
        guard isLimitReached != reached else { return }
        isLimitReached = reached
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)

        if isLimitReached {
            let innerRect = bounds.insetBy(dx: 4, dy: 4)
            if innerRect.width >= 80 && innerRect.height >= 40 {
                drawLimitReachedPill(in: innerRect, context: ctx)
            }
        }

        let strokeColor: NSColor
        if isLimitReached || isWarning {
            strokeColor = .systemOrange
        } else {
            SharedConfig.shared.reload()
            strokeColor = FRThemeID.current.palette.accent.resolved(for: effectiveAppearance)
        }

        // 外圈 1pt 白色对比边 + 内侧 2pt 主题色主边框，全部落在选区外 4pt 区域内，不侵入采集画面
        ctx.saveGState()
        ctx.setLineWidth(1)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.88).cgColor)
        ctx.stroke(bounds.insetBy(dx: 1.0, dy: 1.0))

        ctx.setLineWidth(2)
        ctx.setStrokeColor(strokeColor.cgColor)
        ctx.stroke(bounds.insetBy(dx: 2.5, dy: 2.5))
        ctx.restoreGState()
    }

    private func drawLimitReachedPill(in innerRect: CGRect, context ctx: CGContext) {
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        paragraph.alignment = .left
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph,
        ]

        let maxPillWidth = max(48, innerRect.width - 16)
        let fullText = NSLocalizedString("已达最大长度，可直接复制或保存", comment: "")
        let shortText = NSLocalizedString("已达最大长度", comment: "")
        let fullSize = (fullText as NSString).size(withAttributes: attributes)
        let chosenText: String
        let textSize: NSSize
        if fullSize.width + 36 <= maxPillWidth {
            chosenText = fullText
            textSize = fullSize
        } else {
            chosenText = shortText
            textSize = (shortText as NSString).size(withAttributes: attributes)
        }

        let pillWidth = min(maxPillWidth, ceil(textSize.width) + 36)
        let pillHeight: CGFloat = 30
        let pillRect = CGRect(
            x: round(innerRect.midX - pillWidth / 2),
            y: round(innerRect.midY - pillHeight / 2),
            width: pillWidth,
            height: pillHeight
        )

        ctx.saveGState()
        let path = CGPath(
            roundedRect: pillRect,
            cornerWidth: pillHeight / 2,
            cornerHeight: pillHeight / 2,
            transform: nil
        )
        ctx.addPath(path)
        ctx.setFillColor(NSColor(calibratedWhite: 0.1, alpha: 0.88).cgColor)
        ctx.fillPath()

        ctx.addPath(path)
        ctx.setLineWidth(1)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
        ctx.strokePath()

        let dotDiameter: CGFloat = 7
        let dotRect = CGRect(
            x: pillRect.minX + 12,
            y: pillRect.midY - dotDiameter / 2,
            width: dotDiameter,
            height: dotDiameter
        )
        ctx.setFillColor(NSColor.systemOrange.cgColor)
        ctx.fillEllipse(in: dotRect)
        ctx.restoreGState()

        let textX = dotRect.maxX + 7
        let textWidth = max(0, pillRect.maxX - 10 - textX)
        let textHeight = ceil(textSize.height)
        let textRect = CGRect(
            x: textX,
            y: round(pillRect.midY - textHeight / 2),
            width: textWidth,
            height: textHeight
        )
        (chosenText as NSString).draw(with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes)
    }
}

// MARK: - 选区左上角实时尺寸与状态徽标窗

final class ScrollSizeBadgeWindow: NSPanel {
    private let selectionInScreen: CGRect
    private let screenFrame: CGRect
    private let badgeView = ScrollSizeBadgeView(frame: NSRect(x: 0, y: 0, width: 160, height: 22))
    private var lastStatus: (width: Int, height: Int, text: String, tone: ScrollStatusTone)?

    init(selectionInScreen: CGRect,
         screenFrame: CGRect,
         initialWidth: Int,
         initialHeight: Int) {
        self.selectionInScreen = selectionInScreen
        self.screenFrame = screenFrame
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 160, height: 22),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue - 1)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]

        contentView = badgeView
        updateStatus(
            width: initialWidth,
            height: initialHeight,
            text: NSLocalizedString("按 ↑↓ 步进滚动", comment: ""),
            tone: .active
        )
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func updateStatus(width: Int, height: Int, text: String, tone: ScrollStatusTone) {
        if let prev = lastStatus,
           prev.width == width,
           prev.height == height,
           prev.text == text,
           prev.tone == tone {
            return
        }
        lastStatus = (width, height, text, tone)
        badgeView.update(width: width, height: height, text: text, tone: tone)
        let size = NSSize(width: badgeView.fittingSize.width, height: 22)
        let targetFrame = ScrollCaptureGeometry.sizeBadgeFrame(
            selection: selectionInScreen,
            containerBounds: screenFrame,
            badgeSize: size
        )
        if targetFrame != self.frame {
            setFrame(targetFrame, display: true)
        }
    }

    func tearDown() {
        contentView = nil
        orderOut(nil)
    }
}

private final class ScrollSizeBadgeView: NSView {
    private let stack = NSStackView()
    private let statusDot = NSView()
    private let sizeLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.1, alpha: 0.86).cgColor
        layer?.cornerRadius = 5
        layer?.masksToBounds = true

        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 3.5
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 7),
            statusDot.heightAnchor.constraint(equalToConstant: 7),
        ])

        sizeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        sizeLabel.textColor = .white
        sizeLabel.lineBreakMode = .byClipping

        statusLabel.font = .systemFont(ofSize: 11, weight: .regular)
        statusLabel.textColor = NSColor.white.withAlphaComponent(0.78)
        statusLabel.lineBreakMode = .byTruncatingTail

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 7, bottom: 0, right: 7)
        stack.addArrangedSubview(statusDot)
        stack.addArrangedSubview(sizeLabel)
        stack.addArrangedSubview(statusLabel)
        stack.frame = bounds
        addSubview(stack)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        stack.frame = bounds
    }

    override var fittingSize: NSSize {
        NSSize(width: max(64, stack.fittingSize.width), height: 22)
    }

    func update(width: Int, height: Int, text: String, tone: ScrollStatusTone) {
        sizeLabel.stringValue = "\(width) × \(height)"
        statusLabel.stringValue = text
        switch tone {
        case .active:
            statusDot.layer?.backgroundColor = NSColor.systemGreen.cgColor
            statusLabel.textColor = NSColor.white.withAlphaComponent(0.80)
        case .warning:
            statusDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
            statusLabel.textColor = NSColor.systemOrange.withAlphaComponent(0.95)
        case .interrupted:
            statusDot.layer?.backgroundColor = NSColor.systemGray.cgColor
            statusLabel.textColor = NSColor.white.withAlphaComponent(0.80)
        }
        needsLayout = true
    }
}

// MARK: - 悬浮工具条承载窗（复用静态截图胶囊视图，保持原地位置像素级一致）

final class ScrollFloatingBarPanel: NSPanel {
    private let onCancel: () -> Void
    var allowsBecomingKey = false

    init(frame: CGRect, contentView: NSView, onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        setFrame(frame, display: true)
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
        level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue - 1)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]

        // 改由窗口级阴影绘制，避免圆角胶囊内部阴影被窗口边界裁切
        contentView.shadow = nil
        self.contentView = contentView
    }

    override var canBecomeKey: Bool { allowsBecomingKey }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onCancel()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // ESC
            onCancel()
            return
        }
        super.keyDown(with: event)
    }

    func tearDown() {
        contentView = nil
        orderOut(nil)
    }
}

// MARK: - 侧边实时缩略预览窗

final class ScrollPreviewPanel: NSPanel {
    private var previewView: ScrollPreviewContentView?

    init(frame: CGRect) {
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        setFrame(frame, display: true)
        isFloatingPanel = true
        level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue - 1)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]

        let view = ScrollPreviewContentView(frame: NSRect(origin: .zero, size: frame.size))
        contentView = view
        previewView = view
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func update(image: CGImage?,
                frame: CGRect,
                anchorTop: Bool = false,
                capacityProgress: Double = 0,
                isContentTruncated: Bool = false,
                viewportNormalizedRange: ClosedRange<CGFloat>? = nil,
                gapEdge: ScrollPreviewGapEdge? = nil) {
        if frame != self.frame {
            setFrame(frame, display: true)
            previewView?.frame = NSRect(origin: .zero, size: frame.size)
        }
        previewView?.updateImage(
            image,
            anchorTop: anchorTop,
            capacityProgress: capacityProgress,
            isContentTruncated: isContentTruncated,
            viewportNormalizedRange: viewportNormalizedRange,
            gapEdge: gapEdge
        )
    }

    func tearDown() {
        previewView?.updateImage(
            nil,
            anchorTop: false,
            capacityProgress: 0,
            isContentTruncated: false,
            viewportNormalizedRange: nil,
            gapEdge: nil
        )
        previewView = nil
        contentView = nil
        orderOut(nil)
    }
}

private final class ScrollPreviewContentView: NSView {
    private var image: CGImage?
    private var anchorTop = false
    private var capacityProgress: Double = 0
    private var isContentTruncated = false
    private var viewportNormalizedRange: ClosedRange<CGFloat>?
    private var gapEdge: ScrollPreviewGapEdge?

    override init(frame: NSRect) {
        super.init(frame: frame)
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.13, alpha: 0.94).cgColor
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        layer?.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func updateImage(_ newImage: CGImage?,
                     anchorTop: Bool,
                     capacityProgress: Double,
                     isContentTruncated: Bool,
                     viewportNormalizedRange: ClosedRange<CGFloat>?,
                     gapEdge: ScrollPreviewGapEdge?) {
        image = newImage
        self.anchorTop = anchorTop
        self.capacityProgress = min(1.0, max(0.0, capacityProgress))
        self.isContentTruncated = isContentTruncated
        self.viewportNormalizedRange = viewportNormalizedRange
        self.gapEdge = gapEdge
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, let image,
              image.width > 0, image.height > 0 else { return }

        let barHeight: CGFloat = 3
        let barGap: CGFloat = 5
        let barRect = CGRect(x: 6, y: 6, width: max(0, bounds.width - 12), height: barHeight)
        let contentBottom = barRect.maxY + barGap
        let contentRect = CGRect(
            x: 6,
            y: contentBottom,
            width: max(0, bounds.width - 12),
            height: max(0, bounds.height - contentBottom - 6)
        )
        guard contentRect.width > 0, contentRect.height > 0 else { return }

        let drawHeight = contentRect.width * CGFloat(image.height) / CGFloat(image.width)
        let drawY: CGFloat
        if anchorTop || drawHeight < contentRect.height {
            drawY = contentRect.maxY - drawHeight
        } else {
            drawY = contentRect.minY
        }
        let drawRect = CGRect(x: contentRect.minX, y: drawY, width: contentRect.width, height: drawHeight)

        ctx.saveGState()
        let clipPath = CGPath(roundedRect: contentRect, cornerWidth: 4, cornerHeight: 4, transform: nil)
        ctx.addPath(clipPath)
        ctx.clip()
        ctx.interpolationQuality = .high
        ctx.draw(image, in: drawRect)

        // 当已采集长图超过单屏时，在缩略图上轻描当前视口所在区间（回滚浏览时清晰可见）
        if let vpRange = viewportNormalizedRange,
           (vpRange.upperBound - vpRange.lowerBound) < 0.92 {
            // Core Graphics / AppKit Y 轴向上：norm=0 对应 drawRect.maxY，norm=1 对应 drawRect.minY
            let topY = drawRect.maxY - drawRect.height * vpRange.lowerBound
            let bottomY = drawRect.maxY - drawRect.height * vpRange.upperBound
            let vpRect = CGRect(
                x: contentRect.minX + 0.5,
                y: bottomY,
                width: max(0, contentRect.width - 1),
                height: max(3, topY - bottomY)
            ).intersection(contentRect)
            if !vpRect.isNull && vpRect.height >= 2 {
                ctx.setFillColor(NSColor.white.withAlphaComponent(0.10).cgColor)
                ctx.fill(vpRect)
                ctx.setLineWidth(1.2)
                ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.75).cgColor)
                ctx.stroke(vpRect.insetBy(dx: 0.5, dy: 0.5))
            }
        }

        // 仅在确凿出现内容缺口时，在缺口方向边缘绘制简洁橙色提示条
        if let gapEdge {
            let edgeH: CGFloat = 2.5
            let edgeY = (gapEdge == .top) ? (contentRect.maxY - edgeH) : contentRect.minY
            ctx.setFillColor(NSColor.systemOrange.withAlphaComponent(0.95).cgColor)
            ctx.fill(CGRect(x: contentRect.minX, y: edgeY, width: contentRect.width, height: edgeH))
        }

        // 当缩略预览已高于展示区域时，在历史滑出的一侧绘制边缘渐隐遮罩提示仍有更多内容
        if drawHeight > contentRect.height + 1 || isContentTruncated {
            let fadeHeight = min(20, contentRect.height * 0.35)
            let edgeColor = NSColor(calibratedWhite: 0.13, alpha: 0.88).cgColor
            let clearColor = NSColor(calibratedWhite: 0.13, alpha: 0.0).cgColor
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: [edgeColor, clearColor] as CFArray,
                locations: [0, 1]
            ) {
                let startPoint: CGPoint
                let endPoint: CGPoint
                if anchorTop {
                    startPoint = CGPoint(x: contentRect.midX, y: contentRect.minY)
                    endPoint = CGPoint(x: contentRect.midX, y: contentRect.minY + fadeHeight)
                } else {
                    startPoint = CGPoint(x: contentRect.midX, y: contentRect.maxY)
                    endPoint = CGPoint(x: contentRect.midX, y: contentRect.maxY - fadeHeight)
                }
                ctx.drawLinearGradient(gradient, start: startPoint, end: endPoint, options: [])
            }
        }
        ctx.restoreGState()

        // 底部真实容量进度条（区别于侧边预览窗展示高度）
        guard barRect.width > 4 else { return }
        ctx.saveGState()
        let trackPath = CGPath(roundedRect: barRect, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil)
        ctx.addPath(trackPath)
        ctx.setFillColor(NSColor.white.withAlphaComponent(0.14).cgColor)
        ctx.fillPath()

        if capacityProgress > 0 {
            let fillWidth = min(barRect.width, max(4, barRect.width * CGFloat(capacityProgress)))
            let fillRect = CGRect(x: barRect.minX, y: barRect.minY, width: fillWidth, height: barRect.height)
            let fillPath = CGPath(roundedRect: fillRect, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil)
            let fillColor = (capacityProgress >= 0.85)
                ? NSColor.systemOrange.cgColor
                : NSColor.systemGreen.withAlphaComponent(0.85).cgColor
            ctx.addPath(fillPath)
            ctx.setFillColor(fillColor)
            ctx.fillPath()
        }
        ctx.restoreGState()
    }
}
