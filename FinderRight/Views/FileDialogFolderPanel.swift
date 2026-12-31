import AppKit
import FinderRightKit

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

private final class FirstMouseButton: NSButton {
    var actionHandler: (() -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    @objc func trigger() { actionHandler?() }
}

/// 支持单击快速切换，也支持直接拖入系统打开/保存面板实现零弹窗静默跳转。
private final class DraggableFolderButton: NSButton, NSDraggingSource {
    var folderURL: URL?
    var actionHandler: (() -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        // 只暴露 link/copy 语义，避免拖到其他应用时触发移动目录。
        context == .outsideApplication ? [.link, .copy] : .generic
    }

    override func mouseDown(with event: NSEvent) {
        guard let folderURL else {
            super.mouseDown(with: event)
            return
        }
        let downPoint = convert(event.locationInWindow, from: nil)
        var dragged = false
        var clicked = false
        isHighlighted = true

        window?.trackEvents(matching: [.leftMouseDragged, .leftMouseUp], timeout: 30, mode: .eventTracking) { next, stop in
            guard let next else { stop.pointee = true; return }
            let point = self.convert(next.locationInWindow, from: nil)
            switch next.type {
            case .leftMouseDragged:
                if hypot(point.x - downPoint.x, point.y - downPoint.y) >= 4 {
                    dragged = true
                    self.isHighlighted = false
                    self.startDrag(url: folderURL, event: event)
                    stop.pointee = true
                } else {
                    self.isHighlighted = self.bounds.contains(point)
                }
            case .leftMouseUp:
                clicked = self.bounds.contains(point)
                self.isHighlighted = false
                stop.pointee = true
            default:
                break
            }
        }
        isHighlighted = false

        if !dragged && clicked {
            actionHandler?()
        }
    }

    private func startDrag(url: URL, event: NSEvent) {
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        item.setDraggingFrame(bounds, contents: dragPreviewImage())
        let session = beginDraggingSession(with: [item], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = false
    }

    private func dragPreviewImage() -> NSImage {
        guard let rep = bitmapImageRepForCachingDisplay(in: bounds) else {
            return NSWorkspace.shared.icon(forFile: folderURL?.path ?? "/")
        }
        cacheDisplay(in: bounds, to: rep)
        let image = NSImage(size: bounds.size)
        image.addRepresentation(rep)
        return image
    }
}

/// 贴在系统打开/保存窗口旁的非激活悬浮目录条，不抢键盘焦点、不遮挡原生控件。
final class FileDialogFolderPanel: NSPanel {
    struct Sections: Equatable {
        let finder: [URL]
        let favorites: [URL]

        var isEmpty: Bool { finder.isEmpty && favorites.isEmpty }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    private var kind: FileDialogNavigation.Kind?
    private var sections = Sections(finder: [], favorites: [])

    var picked: ((URL) -> Void)?
    var dismissed: (() -> Void)?

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        hasShadow = true
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }

    func display(kind: FileDialogNavigation.Kind, bounds: CGRect, sections newSections: Sections?) {
        guard let first = NSScreen.screens.first else { return }
        let activeSections = newSections ?? sections
        guard !activeSections.isEmpty else {
            dismissBar()
            return
        }

        let rect = QuickLookBarLayout.appKitWindowFrame(fromAXFrame: bounds, primaryScreenHeight: first.frame.height)
        let screen = NSScreen.screens.max {
            $0.frame.intersection(rect).area < $1.frame.intersection(rect).area
        } ?? first

        let size = preferredSize(for: activeSections)
        let frame = FileDialogNavigation.frame(dialog: rect, visible: screen.visibleFrame, size: size)
        if self.frame != frame { setFrame(frame, display: true) }
        if self.kind != kind || self.sections != activeSections || contentView == nil {
            render(activeSections, kind: kind, size: frame.size)
        }
        if !isVisible { orderFrontRegardless() }
    }

    func dismissBar() {
        orderOut(nil)
        contentView = nil
        kind = nil
        sections = Sections(finder: [], favorites: [])
    }

    private func preferredSize(for sections: Sections) -> CGSize {
        let headerHeight: CGFloat = 35
        let contentHeight = measureContentHeight(for: sections)
        let totalHeight = min(360, headerHeight + contentHeight + 12)
        return CGSize(width: 232, height: max(84, totalHeight))
    }

    private func measureContentHeight(for sections: Sections) -> CGFloat {
        var height: CGFloat = 0
        let groupCount = (sections.finder.isEmpty ? 0 : 1) + (sections.favorites.isEmpty ? 0 : 1)
        if !sections.finder.isEmpty {
            height += 22 + CGFloat(sections.finder.count) * 30
        }
        if !sections.favorites.isEmpty {
            height += 22 + CGFloat(sections.favorites.count) * 30
        }
        if groupCount == 2 { height += 8 }
        return height
    }

    private func render(_ sections: Sections, kind: FileDialogNavigation.Kind, size: CGSize) {
        self.sections = sections
        self.kind = kind

        let box = NSVisualEffectView(frame: CGRect(origin: .zero, size: size))
        box.material = .popover
        box.state = .active
        box.wantsLayer = true
        box.layer?.cornerRadius = 12
        box.layer?.masksToBounds = true
        box.layer?.borderWidth = 0.6
        box.layer?.borderColor = NSColor.separatorColor.cgColor

        let headerY = size.height - 34
        let title = NSTextField(labelWithString: kind == .open
            ? NSLocalizedString("目录跳转 · 打开", comment: "")
            : NSLocalizedString("目录跳转 · 保存", comment: ""))
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.textColor = .secondaryLabelColor
        title.frame = NSRect(x: 12, y: headerY + 8, width: size.width - 42, height: 18)
        box.addSubview(title)

        let closeButton = FirstMouseButton(frame: NSRect(x: size.width - 28, y: headerY + 6, width: 20, height: 20))
        closeButton.isBordered = false
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: NSLocalizedString("隐藏目录条", comment: ""))?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        closeButton.contentTintColor = .tertiaryLabelColor
        closeButton.toolTip = NSLocalizedString("隐藏此窗口的目录条", comment: "")
        closeButton.target = closeButton
        closeButton.action = #selector(FirstMouseButton.trigger)
        closeButton.actionHandler = { [weak self] in self?.dismissed?() }
        box.addSubview(closeButton)

        let divider = NSBox(frame: NSRect(x: 0, y: headerY, width: size.width, height: 1))
        divider.boxType = .separator
        box.addSubview(divider)

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 6, width: size.width, height: max(30, headerY - 10)))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay

        let contentHeight = measureContentHeight(for: sections)
        let list = FlippedView(frame: NSRect(x: 0, y: 0, width: size.width, height: contentHeight))
        var y: CGFloat = 0

        if !sections.finder.isEmpty {
            y = addSection(
                title: NSLocalizedString("访达窗口", comment: ""),
                urls: sections.finder,
                symbol: "macwindow",
                to: list,
                startY: y
            )
            if !sections.favorites.isEmpty { y += 8 }
        }
        if !sections.favorites.isEmpty {
            _ = addSection(
                title: NSLocalizedString("常用目录", comment: ""),
                urls: sections.favorites,
                symbol: "star.fill",
                to: list,
                startY: y
            )
        }

        scroll.documentView = list
        scroll.contentView.scroll(to: .zero)
        box.addSubview(scroll)

        contentView = box
        invalidateShadow()
    }

    private func addSection(
        title: String,
        urls: [URL],
        symbol: String,
        to container: NSView,
        startY: CGFloat
    ) -> CGFloat {
        var y = startY
        let header = NSTextField(labelWithString: title)
        header.font = .systemFont(ofSize: 10.5, weight: .semibold)
        header.textColor = .tertiaryLabelColor
        header.frame = NSRect(x: 12, y: y + 4, width: container.bounds.width - 24, height: 14)
        container.addSubview(header)
        y += 22

        let labels = FavoriteDirectories.displayNames(for: urls.map(\.path), home: NSHomeDirectory())
        let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))

        for (index, url) in urls.enumerated() {
            let button = DraggableFolderButton(frame: NSRect(x: 6, y: y, width: container.bounds.width - 12, height: 29))
            button.folderURL = url
            button.title = "  " + labels[index]
            let abbreviated = (url.path as NSString).abbreviatingWithTildeInPath
            button.toolTip = String(format: NSLocalizedString("%@（点击切换，或拖入对话框）", comment: ""), abbreviated)
            button.alignment = .left
            button.image = icon
            button.imagePosition = .imageLeading
            button.bezelStyle = .inline
            button.contentTintColor = .labelColor
            button.isBordered = true
            button.showsBorderOnlyWhileMouseInside = true
            button.font = .systemFont(ofSize: 12.5, weight: .regular)
            button.cell?.lineBreakMode = .byTruncatingMiddle
            button.actionHandler = { [weak self] in self?.picked?(url) }
            container.addSubview(button)
            y += 30
        }
        return y
    }
}

private extension CGRect {
    var area: CGFloat { isNull ? 0 : width * height }
}
