import SwiftUI
import AppKit
import FinderRightKit

// MARK: - 控制器

final class ClipboardHistoryController: NSObject, NSWindowDelegate {
    static let shared = ClipboardHistoryController()
    private var window: NSWindow?
    private var frameBeforeExpand: NSRect?
    private let defaults: UserDefaults
    private let viewState = ClipboardViewState()

    private static let frameBeforeExpandKey = "FRTransientPanel.clipboardHistoryCompact.frameBeforeExpand"
    private static let compactSize = CGSize(width: 300, height: 360)
    private static let expandedSize = CGSize(width: 740, height: 480)
    private static let compactMinSize = CGSize(width: 268, height: 240)
    private static let expandedMinSize = CGSize(width: 560, height: 380)

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.frameBeforeExpand = ClipboardWindowLayout.decodeFrame(
            defaults.array(forKey: Self.frameBeforeExpandKey)
        )
        super.init()
    }

    func show() {
        guard ClipboardHistoryService.shared.isEnabled else { return }
        viewState.resetSearch()
        viewState.selectedId = ClipboardHistoryService.shared.items.first?.id
        let showDetails = ClipboardHistoryService.shared.showDetails
        if window == nil {
            let initialSize = showDetails ? Self.expandedSize : Self.compactSize
            let minSize = showDetails ? Self.expandedMinSize : Self.compactMinSize
            let panel = ClipboardPanel(
                contentRect: NSRect(origin: .zero, size: initialSize),
                minSize: minSize,
                autosaveKey: "clipboardHistoryCompact")
            panel.styleMask.insert(.fullSizeContentView)
            panel.title = NSLocalizedString("剪贴板", comment: "")
            panel.titleVisibility = .hidden
            panel.titlebarAppearsTransparent = true
            panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
            panel.standardWindowButton(.zoomButton)?.isHidden = true
            panel.delegate = self
            panel.onKeyDown = { [weak self] event in
                self?.handleKeyDown(event) ?? false
            }

            let container = ClipboardDropContainerView(dropState: viewState)
            container.onDropFiles = { urls in
                ClipboardHistoryService.shared.recordDroppedFiles(urls)
            }
            let hostingView = NSHostingView(rootView: ClipboardHistoryView(viewState: viewState))
            hostingView.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(hostingView)
            NSLayoutConstraint.activate([
                hostingView.topAnchor.constraint(equalTo: container.topAnchor),
                hostingView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                hostingView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                hostingView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            ])
            panel.contentView = container
            installHeaderDragBar(in: panel)
            self.window = panel
        }
        if let panel = window {
            let needsLayoutSync = showDetails
                ? (panel.frame.width < Self.expandedMinSize.width || panel.frame.height < Self.expandedMinSize.height)
                : panel.frame.width > Self.compactSize.width + 60
            if needsLayoutSync {
                updateLayout(showDetails: showDetails, animated: false)
            } else if !showDetails && frameBeforeExpand != nil {
                setFrameBeforeExpand(nil)
            }
        }
        updateWindowLevel(pinned: ClipboardHistoryService.shared.isPinned)
        if let window {
            let openedFromExternal = NSWorkspace.shared.frontmostApplication?.processIdentifier
                != NSRunningApplication.current.processIdentifier
            TransientWindowManager.shared.present(window, openedFromExternalApplication: openedFromExternal)
        }
    }

    func toggleFromShortcut() {
        guard ClipboardHistoryService.shared.isEnabled else { return }
        if let window, window.isVisible {
            close()
        } else {
            show()
        }
    }

    func updateWindowLevel(pinned: Bool) {
        window?.level = pinned ? .floating : .normal
    }

    func updateLayout(showDetails: Bool, animated: Bool) {
        guard let panel = window else { return }
        if !showDetails {
            viewState.resetSearch()
            panel.makeFirstResponder(nil)
        }
        let targetMinContent = showDetails ? Self.expandedMinSize : Self.compactMinSize
        let minFrameSize = NSWindow.frameRect(
            forContentRect: NSRect(origin: .zero, size: targetMinContent),
            styleMask: panel.styleMask).size
        panel.minSize = minFrameSize

        let targetContent = showDetails ? Self.expandedSize : Self.compactSize
        let targetFrameSize = NSWindow.frameRect(
            forContentRect: NSRect(origin: .zero, size: targetContent),
            styleMask: panel.styleMask).size
        let screens = NSScreen.screens.map {
            ClipboardWindowLayout.ScreenBounds(frame: $0.frame, visibleFrame: $0.visibleFrame)
        }
        let fallbackVisibleFrame = (panel.screen ?? NSScreen.main)?.visibleFrame
        let result = ClipboardWindowLayout.transitionFrame(
            currentFrame: panel.frame,
            showDetails: showDetails,
            savedCompactFrame: frameBeforeExpand,
            minFrameSize: minFrameSize,
            targetFrameSize: targetFrameSize,
            screens: screens,
            fallbackVisibleFrame: fallbackVisibleFrame)
        setFrameBeforeExpand(result.savedCompactFrame)
        panel.setFrame(result.frame, display: true, animate: animated)
    }

    private func setFrameBeforeExpand(_ frame: NSRect?) {
        frameBeforeExpand = frame
        if let frame {
            defaults.set(ClipboardWindowLayout.encodeFrame(frame), forKey: Self.frameBeforeExpandKey)
        } else {
            defaults.removeObject(forKey: Self.frameBeforeExpandKey)
        }
    }

    func close() {
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        viewState.resetSearch()
        window = nil
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let service = ClipboardHistoryService.shared
        let visibleItems = viewState.visibleItems(from: service.items, showDetails: service.showDetails)
        let responder = window?.firstResponder
        let isEditingSearchField = responder is NSTextView || responder is NSTextField
        let isComposingText = (responder as? NSTextInputClient)?.hasMarkedText() ?? false

        guard let action = ClipboardKeyboardNavigation.action(
            keyCode: event.keyCode,
            charactersIgnoringModifiers: event.charactersIgnoringModifiers,
            hasCommand: flags.contains(.command),
            hasOption: flags.contains(.option),
            hasControl: flags.contains(.control),
            hasShift: flags.contains(.shift),
            showDetails: service.showDetails,
            hasAnyItems: !service.items.isEmpty,
            hasVisibleItems: !visibleItems.isEmpty,
            hasSearchQuery: !viewState.searchQuery.isEmpty,
            isEditingSearchField: isEditingSearchField,
            isComposingText: isComposingText
        ) else {
            return false
        }

        switch action {
        case .focusSearch:
            viewState.focusSearchTrigger &+= 1
            if let editor = responder as? NSTextView {
                editor.selectAll(nil)
            }
            return true
        case .clearSearch:
            viewState.resetSearch()
            if viewState.selectedId == nil {
                viewState.selectedId = service.items.first?.id
            }
            return true
        case .closePanel:
            close()
            return true
        case .moveSelection(let down):
            let active = viewState.selectedId.flatMap { id in visibleItems.first { $0.id == id } } ?? visibleItems[0]
            viewState.selectedId = ClipboardHistoryStore.adjacentItemId(in: visibleItems, currentId: active.id, movingDown: down)
            return true
        case .copyActive:
            let active = viewState.selectedId.flatMap { id in visibleItems.first { $0.id == id } } ?? visibleItems[0]
            if service.copyItem(active), !service.isPinned {
                close()
            }
            return true
        case .deleteActive:
            let active = viewState.selectedId.flatMap { id in visibleItems.first { $0.id == id } } ?? visibleItems[0]
            let nextId = ClipboardHistoryStore.nextSelectedIdAfterRemoval(in: visibleItems, removingId: active.id)
            service.removeItem(id: active.id)
            viewState.selectedId = nextId
            return true
        }
    }

    private func installHeaderDragBar(in window: NSWindow) {
        guard let content = window.contentView else { return }
        let bar = ClipboardWindowDragBar()
        bar.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: content.topAnchor),
            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 38),
            bar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -196),
            bar.heightAnchor.constraint(equalToConstant: 40),
        ])
    }
}
