import AppKit
import SwiftUI
import FinderRightKit

// MARK: - 搜索结果行原生拖放与交互桥接

/// 覆盖在单个搜索结果行上的 AppKit 桥接层：
/// - 正确区分单击选中、双击打开与按住拖拽；
/// - 拖动对象锁定为鼠标按下位置的实际结果项，不受键盘高亮或列表刷新干扰；
/// - 使用 `NSURL` 原生 `NSPasteboardWriting` 协议提供真实文件/目录引用，不生成临时副本、不加载文件内容；
/// - `mouseDownCanMoveWindow = false` 防止浮动搜索面板背景拖动劫持行拖拽；
/// - 保留完整原生右键菜单与悬停反馈，滚轮事件自然透传给外层 ScrollView。
struct QuickSearchResultDragOverlay: NSViewRepresentable {
    let item: QuickSearchResultItem
    let dialogKind: FileDialogNavigation.Kind?
    let onSingleClick: (QuickSearchResultItem) -> Void
    let onQuickLook: (QuickSearchResultItem) -> Void
    let onOpenActions: (QuickSearchResultItem) -> Void
    let onRevealInFinder: (QuickSearchResultItem) -> Void
    let onOpen: (QuickSearchResultItem) -> Void
    let onCopyPath: (QuickSearchResultItem) -> Void
    let onTogglePinItem: (QuickSearchResultItem) -> Void
    let onRemoveRecent: (QuickSearchResultItem) -> Void
    let onHoverChanged: (Bool) -> Void
    let onDragBegan: (QuickSearchResultItem) -> Void
    let onDragEnded: (NSDragOperation, Bool) -> Void

    func makeNSView(context: Context) -> QuickSearchResultDragNSView {
        let view = QuickSearchResultDragNSView()
        apply(to: view)
        return view
    }

    func updateNSView(_ nsView: QuickSearchResultDragNSView, context: Context) {
        apply(to: nsView)
    }

    private func apply(to view: QuickSearchResultDragNSView) {
        view.item = item
        view.dialogKind = dialogKind
        view.onSingleClick = onSingleClick
        view.onQuickLook = onQuickLook
        view.onOpenActions = onOpenActions
        view.onRevealInFinder = onRevealInFinder
        view.onOpen = onOpen
        view.onCopyPath = onCopyPath
        view.onTogglePinItem = onTogglePinItem
        view.onRemoveRecent = onRemoveRecent
        view.onHoverChanged = onHoverChanged
        view.onDragBegan = onDragBegan
        view.onDragEnded = onDragEnded
        view.toolTip = item.path
    }
}

final class QuickSearchResultDragNSView: NSView, NSDraggingSource {
    var item: QuickSearchResultItem?
    var dialogKind: FileDialogNavigation.Kind?
    var onSingleClick: ((QuickSearchResultItem) -> Void)?
    var onQuickLook: ((QuickSearchResultItem) -> Void)?
    var onOpenActions: ((QuickSearchResultItem) -> Void)?
    var onRevealInFinder: ((QuickSearchResultItem) -> Void)?
    var onOpen: ((QuickSearchResultItem) -> Void)?
    var onCopyPath: ((QuickSearchResultItem) -> Void)?
    var onTogglePinItem: ((QuickSearchResultItem) -> Void)?
    var onRemoveRecent: ((QuickSearchResultItem) -> Void)?
    var onHoverChanged: ((Bool) -> Void)?
    var onDragBegan: ((QuickSearchResultItem) -> Void)?
    var onDragEnded: ((NSDragOperation, Bool) -> Void)?

    private var mouseDownEvent: NSEvent?
    private var mouseDownItem: QuickSearchResultItem?
    private var isDraggingSessionActive = false
    private var trackingArea: NSTrackingArea?

    override var isOpaque: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownEvent = event
        mouseDownItem = item
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isDraggingSessionActive,
              let downEvent = mouseDownEvent,
              let targetItem = mouseDownItem else { return }

        let dx = event.locationInWindow.x - downEvent.locationInWindow.x
        let dy = event.locationInWindow.y - downEvent.locationInWindow.y
        guard hypot(dx, dy) >= 4 else { return }

        // 一旦越过拖拽阈值即消费本次按下态，避免拖拽失败或取消后误触发单击/打开
        mouseDownEvent = nil
        mouseDownItem = nil

        let localPoint = convert(downEvent.locationInWindow, from: nil)
        guard let draggingItem = Self.makeDraggingItem(for: targetItem, anchorPoint: localPoint) else {
            return
        }

        isDraggingSessionActive = true
        onDragBegan?(targetItem)
        beginDraggingSession(with: [draggingItem], event: downEvent, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        let targetItem = mouseDownItem
        mouseDownEvent = nil
        mouseDownItem = nil

        guard !isDraggingSessionActive, let targetItem else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else { return }

        if event.clickCount >= 2 {
            if dialogKind != nil {
                onRevealInFinder?(targetItem)
            } else {
                onOpen?(targetItem)
            }
        } else {
            onSingleClick?(targetItem)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let currentItem = item else { return nil }
        let menu = NSMenu()
        if let dialogKind {
            let isFolder = currentItem.isDirectory && !currentItem.isPackage
            if dialogKind == .open && !isFolder {
                addMenuItem(to: menu, titleKey: "在对话框中选中", action: #selector(handleContextReveal(_:)), item: currentItem)
                addMenuItem(to: menu, titleKey: "跳转到所在目录", action: #selector(handleContextOpen(_:)), item: currentItem)
            } else {
                addMenuItem(to: menu, titleKey: "跳转到此目录", action: #selector(handleContextReveal(_:)), item: currentItem)
            }
            menu.addItem(.separator())
            addMenuItem(to: menu, titleKey: "快速查看（空格）", action: #selector(handleContextQuickLook(_:)), item: currentItem)
            addMenuItem(to: menu, titleKey: "复制路径", action: #selector(handleContextCopyPath(_:)), item: currentItem)
            addMenuItem(
                to: menu,
                titleKey: currentItem.isPinned ? "取消置顶（⌘D）" : "置顶（⌘D）",
                action: #selector(handleContextTogglePinItem(_:)),
                item: currentItem
            )
            if currentItem.kind == .recent {
                addMenuItem(to: menu, titleKey: "从最近使用中移除", action: #selector(handleRemoveRecent(_:)), item: currentItem)
            }
            return menu
        }

        addMenuItem(to: menu, titleKey: "快速查看（空格）", action: #selector(handleContextQuickLook(_:)), item: currentItem)
        addMenuItem(to: menu, titleKey: "更多动作…", action: #selector(handleContextActions(_:)), item: currentItem)
        addMenuItem(
            to: menu,
            titleKey: currentItem.isPinned ? "取消置顶（⌘D）" : "置顶（⌘D）",
            action: #selector(handleContextTogglePinItem(_:)),
            item: currentItem
        )
        if currentItem.kind == .recent {
            addMenuItem(to: menu, titleKey: "从最近使用中移除", action: #selector(handleRemoveRecent(_:)), item: currentItem)
        }
        menu.addItem(.separator())
        if currentItem.isApplication {
            addMenuItem(to: menu, titleKey: "打开", action: #selector(handleContextOpen(_:)), item: currentItem)
            addMenuItem(to: menu, titleKey: "在访达中显示", action: #selector(handleContextReveal(_:)), item: currentItem)
        } else {
            addMenuItem(to: menu, titleKey: "在访达中显示", action: #selector(handleContextReveal(_:)), item: currentItem)
            addMenuItem(to: menu, titleKey: "打开", action: #selector(handleContextOpen(_:)), item: currentItem)
        }
        addMenuItem(to: menu, titleKey: "复制路径", action: #selector(handleContextCopyPath(_:)), item: currentItem)
        return menu
    }

    private func addMenuItem(to menu: NSMenu, titleKey: String, action: Selector, item: QuickSearchResultItem) {
        let entry = NSMenuItem(
            title: NSLocalizedString(titleKey, comment: ""),
            action: action,
            keyEquivalent: ""
        )
        entry.target = self
        entry.representedObject = item
        menu.addItem(entry)
    }

    @objc private func handleContextQuickLook(_ sender: NSMenuItem) {
        if let targetItem = sender.representedObject as? QuickSearchResultItem { onQuickLook?(targetItem) }
    }

    @objc private func handleContextActions(_ sender: NSMenuItem) {
        if let targetItem = sender.representedObject as? QuickSearchResultItem { onOpenActions?(targetItem) }
    }

    @objc private func handleContextReveal(_ sender: NSMenuItem) {
        if let targetItem = sender.representedObject as? QuickSearchResultItem { onRevealInFinder?(targetItem) }
    }

    @objc private func handleContextOpen(_ sender: NSMenuItem) {
        if let targetItem = sender.representedObject as? QuickSearchResultItem { onOpen?(targetItem) }
    }

    @objc private func handleContextCopyPath(_ sender: NSMenuItem) {
        if let targetItem = sender.representedObject as? QuickSearchResultItem { onCopyPath?(targetItem) }
    }

    @objc private func handleContextTogglePinItem(_ sender: NSMenuItem) {
        if let targetItem = sender.representedObject as? QuickSearchResultItem { onTogglePinItem?(targetItem) }
    }

    @objc private func handleRemoveRecent(_ sender: NSMenuItem) {
        if let item = sender.representedObject as? QuickSearchResultItem { onRemoveRecent?(item) }
    }

    // MARK: - NSDraggingSource

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        // 仅向外置接收方提供非破坏性复制、替身与通用文件拖放语义；不接受面板内自放，也不主动移动或删除源文件。
        context == .outsideApplication ? [.copy, .link, .generic] : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        let droppedOutside = !(window?.frame.contains(screenPoint) ?? false)
        mouseDownEvent = nil
        mouseDownItem = nil
        isDraggingSessionActive = false
        onDragEnded?(operation, droppedOutside)
    }

    // MARK: - 原生拖拽项构造（供产品代码与集成测试共用）

    static func makeDraggingItem(
        for item: QuickSearchResultItem,
        anchorPoint: NSPoint = NSPoint(x: 24, y: 20),
        fileExists: (String) -> Bool = { UniqueName.itemExists(atPath: $0) }
    ) -> NSDraggingItem? {
        guard let url = QuickSearchFileTarget.draggableURL(for: item, fileExists: fileExists) else {
            return nil
        }
        let dragItem = NSDraggingItem(pasteboardWriter: url as NSURL)

        let iconSize: CGFloat = 20
        let spacing: CGFloat = 6
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: iconSize, height: iconSize)

        let labelImage = makeDragLabelImage(for: item.name)
        let labelSize = labelImage?.size ?? .zero
        let totalWidth = iconSize + (labelSize.width > 0 ? spacing + labelSize.width : 0)
        let totalHeight = max(iconSize, labelSize.height)
        let origin = NSPoint(x: anchorPoint.x - iconSize / 2, y: anchorPoint.y - totalHeight / 2)
        dragItem.draggingFrame = NSRect(origin: origin, size: NSSize(width: totalWidth, height: totalHeight))

        dragItem.imageComponentsProvider = {
            let iconComponent = NSDraggingImageComponent(key: .icon)
            iconComponent.contents = icon
            iconComponent.frame = NSRect(
                x: 0,
                y: (totalHeight - iconSize) / 2,
                width: iconSize,
                height: iconSize
            )
            guard let labelImage else { return [iconComponent] }
            let labelComponent = NSDraggingImageComponent(key: .label)
            labelComponent.contents = labelImage
            labelComponent.frame = NSRect(
                x: iconSize + spacing,
                y: (totalHeight - labelSize.height) / 2,
                width: labelSize.width,
                height: labelSize.height
            )
            return [iconComponent, labelComponent]
        }
        return dragItem
    }

    private static func makeDragLabelImage(for name: String) -> NSImage? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let label = NSTextField(labelWithString: trimmed)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingMiddle
        label.maximumNumberOfLines = 1
        label.sizeToFit()
        let width = min(ceil(label.frame.width), 220)
        let height = ceil(label.frame.height)
        guard width > 0, height > 0 else { return nil }
        label.frame = NSRect(x: 0, y: 0, width: width, height: height)
        guard let rep = label.bitmapImageRepForCachingDisplay(in: label.bounds) else { return nil }
        label.cacheDisplay(in: label.bounds, to: rep)
        let image = NSImage(size: label.bounds.size)
        image.addRepresentation(rep)
        return image
    }
}
