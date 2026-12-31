import AppKit
import FinderRightKit

private final class DialogFolderButton: NSButton {
    var pick: (() -> Void)?
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    @objc func selectFolder() { pick?() }
}

final class FileDialogFolderPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    private var snapshot: FinderWindowReader.Snapshot?
    private var kind: FileDialogNavigation.Kind?
    var picked: ((URL) -> Void)?
    var authorize: (() -> Void)?

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }

    private func render(_ snapshot: FinderWindowReader.Snapshot, kind: FileDialogNavigation.Kind, size: CGSize, footer: CGFloat) {
        self.snapshot = snapshot
        let urls = snapshot.folders
        self.kind = kind
        let box = NSVisualEffectView(frame: CGRect(origin: .zero, size: size))
        box.material = .popover
        box.state = .active
        box.wantsLayer = true
        box.layer?.cornerRadius = 13
        box.layer?.masksToBounds = true
        box.layer?.borderWidth = 0.6
        box.layer?.borderColor = NSColor.separatorColor.cgColor
        let title = NSTextField(labelWithString: kind == .open
            ? NSLocalizedString("访达窗口 · 打开", comment: "")
            : NSLocalizedString("访达窗口 · 保存", comment: ""))
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.textColor = .secondaryLabelColor
        title.frame = NSRect(x: 14, y: size.height - 29, width: 190, height: 18)
        box.addSubview(title)
        if footer > 0 {
            let button = DialogFolderButton(frame: NSRect(x: 8, y: 7, width: size.width - 16, height: 30))
            button.title = snapshot.access == .request
                ? NSLocalizedString("允许读取访达标签页…", comment: "")
                : NSLocalizedString("在系统设置中允许访问访达…", comment: "")
            button.bezelStyle = .rounded
            button.target = button
            button.action = #selector(DialogFolderButton.selectFolder)
            button.pick = authorize
            box.addSubview(button)
        }
        if urls.isEmpty && footer == 0 {
            let hint = NSTextField(labelWithString: NSLocalizedString("未读取到可用的访达目录", comment: ""))
            hint.font = .systemFont(ofSize: 12)
            hint.frame = NSRect(x: 14, y: 17, width: 190, height: 18)
            box.addSubview(hint)
        } else if !urls.isEmpty {
            let scroll = NSScrollView(frame: NSRect(x: 6, y: 7 + footer, width: size.width - 12, height: size.height - 43 - footer))
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.scrollerStyle = .overlay
            let list = NSView(frame: NSRect(x: 0, y: 0, width: scroll.contentSize.width, height: CGFloat(urls.count * 34)))
            for (index, url) in urls.enumerated() {
                let button = DialogFolderButton(frame: NSRect(x: 0, y: list.frame.height - CGFloat((index + 1) * 34),
                                                        width: list.frame.width, height: 33))
                let name = url.lastPathComponent
                let duplicate = urls.contains { $0 != url && $0.lastPathComponent == name }
                button.title = "  " + (duplicate ? (url.path as NSString).abbreviatingWithTildeInPath : name)
                button.toolTip = (url.path as NSString).abbreviatingWithTildeInPath
                button.alignment = .left
                button.image = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: nil)
                button.imagePosition = .imageLeading
                button.bezelStyle = .inline
                button.contentTintColor = .labelColor
                button.isBordered = true
                button.showsBorderOnlyWhileMouseInside = true
                button.font = .systemFont(ofSize: 13, weight: .medium)
                button.cell?.lineBreakMode = .byTruncatingMiddle
                button.target = button
                button.action = #selector(DialogFolderButton.selectFolder)
                button.pick = { [weak self] in self?.picked?(url) }
                list.addSubview(button)
            }
            scroll.documentView = list
            scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, list.frame.height - scroll.contentSize.height)))
            box.addSubview(scroll)
        }
        contentView = box
        invalidateShadow()
    }

    func display(kind: FileDialogNavigation.Kind, bounds: CGRect, snapshot updated: FinderWindowReader.Snapshot?) {
        guard let first = NSScreen.screens.first, let snapshot = updated ?? self.snapshot else { return }
        let footer: CGFloat = snapshot.access == .request || snapshot.access == .settings ? 34 : 0
        let rect = QuickLookBarLayout.appKitWindowFrame(fromAXFrame: bounds, primaryScreenHeight: first.frame.height)
        let screen = NSScreen.screens.first { $0.frame.contains(CGPoint(x: rect.midX, y: rect.midY)) } ?? first
        let size = CGSize(width: 224, height: 43 + max(34, 34 * CGFloat(min(8, snapshot.folders.count)) + footer))
        let frame = FileDialogNavigation.frame(dialog: rect, visible: screen.visibleFrame, size: size)
        if self.frame != frame { setFrame(frame, display: true) }
        if self.kind != kind || self.snapshot != snapshot {
            render(snapshot, kind: kind, size: size, footer: footer)
        }
        if !isVisible { orderFrontRegardless() }
    }
}
