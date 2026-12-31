import AppKit
import QuickLookUI
import UniformTypeIdentifiers
import FinderRightKit

private struct SystemFallback: Error {
    let underlying: Error
}

private final class PreviewCancellationToken {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

final class PreviewController: NSViewController, QLPreviewingController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private enum FolderSizeState: Equatable {
        case idle
        case calculating
        case resolved(Int64)
        case unavailable
    }

    private let outline = NSOutlineView()
    private let documentView = DocumentPreviewView()
    private let skeletonView = PreviewSkeletonOverlayView()
    private var showingDocument = false
    private let status = PreviewShimmerLabel()
    private let workingStatus = PreviewShimmerLabel()
    private let formatToggleButton = NSButton(title: "", target: nil, action: nil)
    let queue = DispatchQueue(label: "com.finderright.preview.read", qos: .userInitiated)
    private let sizeQueue = DispatchQueue(label: "com.finderright.preview.size", qos: .utility)
    private var roots: [PreviewNode] = []
    private var folderURL: URL?
    private var documentFileSize: Int64?
    private var sourceModificationDate: Date?
    private var documentSummary: PreviewDocumentSummary?
    private var folderSizeState: FolderSizeState = .idle
    private var folderSizeToken: PreviewCancellationToken?
    private var archiveSummary: PreviewArchiveSummary?
    private var activeJSONDocument: (raw: String, formatted: String, truncated: Bool)?
    private var showingFormattedJSON = true
    private var request: PreviewRequest?
    private var sourceURL: URL?
    private var needsReload = false
    private var expandedPaths: Set<String> = []
    private var savedScroll: NSPoint?
    private var savedSelection: String?
    private var truncated = false
    private var sourceName = ""
    private var pendingFolders = 0

    private let dates = QuickLookInfoFormatter.defaultDateFormatter()

    private func text(_ key: String) -> String { Self.text(key) }

    private static func text(_ key: String) -> String {
        NSLocalizedString(key, bundle: Bundle(for: PreviewController.self), comment: "")
    }

    override func loadView() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 760, height: 500))
        container.autoresizingMask = [.width, .height]
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        // 滚动条保留独立空间，避免覆盖最后一行内容。
        scroll.scrollerStyle = .legacy
        scroll.borderType = .noBorder
        outline.dataSource = self
        outline.delegate = self
        outline.rowHeight = 26
        outline.usesAlternatingRowBackgroundColors = true
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.autoresizingMask = [.width]
        outline.allowsMultipleSelection = false
        outline.setAccessibilityLabel(text("Folder and archive contents"))
        for (id, title, width) in [("name", "Name", 340.0), ("date", "Modified", 160.0),
                                    ("size", "Size", 90.0), ("kind", "Kind", 120.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = text(title)
            column.width = width
            column.minWidth = id == "name" ? 160 : 65
            column.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: true)
            outline.addTableColumn(column)
        }
        outline.outlineTableColumn = outline.tableColumns.first
        outline.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        scroll.documentView = outline

        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        status.textColor = .secondaryLabelColor
        status.maximumNumberOfLines = 1
        status.lineBreakMode = .byTruncatingMiddle
        status.setContentHuggingPriority(.defaultLow, for: .horizontal)
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        status.setAccessibilityLabel(text("Preview status"))
        status.setAccessibilityIdentifier(QuickLookExtensionOwnership.statusBarAccessibilityIdentifier)
        workingStatus.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        workingStatus.textColor = .secondaryLabelColor
        workingStatus.maximumNumberOfLines = 1
        workingStatus.setContentHuggingPriority(.required, for: .horizontal)
        workingStatus.setContentCompressionResistancePriority(.required, for: .horizontal)
        workingStatus.isHidden = true
        formatToggleButton.bezelStyle = .rounded
        formatToggleButton.controlSize = .small
        formatToggleButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        formatToggleButton.target = self
        formatToggleButton.action = #selector(toggleJSONFormat)
        formatToggleButton.setContentHuggingPriority(.required, for: .horizontal)
        formatToggleButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        formatToggleButton.isHidden = true
        let footer = NSStackView(views: [status, workingStatus, formatToggleButton])
        footer.spacing = 6
        footer.alignment = .centerY
        documentView.isHidden = true
        skeletonView.isHidden = true
        for item in [scroll, documentView, skeletonView, footer] {
            item.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(item)
        }
        NSLayoutConstraint.activate([
            documentView.topAnchor.constraint(equalTo: scroll.topAnchor),
            documentView.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            documentView.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            documentView.bottomAnchor.constraint(equalTo: scroll.bottomAnchor),
            skeletonView.topAnchor.constraint(equalTo: scroll.topAnchor),
            skeletonView.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            skeletonView.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            skeletonView.bottomAnchor.constraint(equalTo: scroll.bottomAnchor),
            scroll.topAnchor.constraint(equalTo: container.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            footer.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 8),
            footer.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            footer.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            footer.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8),
            footer.heightAnchor.constraint(greaterThanOrEqualToConstant: 20)
        ])
        view = container
        preferredContentSize = container.frame.size
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        if let scroll = outline.enclosingScrollView {
            scroll.tile()
            outline.setFrameSize(NSSize(width: scroll.contentSize.width, height: outline.frame.height))
            outline.sizeLastColumnToFit()
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    func preparePreviewOfFile(at url: URL, completionHandler handler: @escaping (Error?) -> Void) {
        _ = view
        request?.cancel()
        folderSizeToken?.cancel()
        folderSizeToken = nil
        if !needsReload || sourceURL != url {
            expandedPaths = []
            savedScroll = nil
            savedSelection = nil
        }
        sourceURL = url
        needsReload = false
        let current = PreviewRequest(completion: handler)
        request = current
        roots = []
        showingDocument = false
        documentView.clear()
        documentView.isHidden = true
        outline.enclosingScrollView?.isHidden = false
        folderURL = nil
        documentFileSize = nil
        sourceModificationDate = nil
        documentSummary = nil
        folderSizeState = .idle
        archiveSummary = nil
        activeJSONDocument = nil
        showingFormattedJSON = true
        formatToggleButton.isHidden = true
        truncated = false
        pendingFolders = 0
        sourceName = url.lastPathComponent
        outline.reloadData()
        skeletonView.isHidden = false
        hideWorkingStatus()
        status.stringValue = text("Loading…")
        status.isShimmering = true
        queue.async { [weak self] in
            let result = Result { () -> (PreviewListing?, Bool, NSAttributedString?, (raw: String, formatted: String, truncated: Bool)?, Int64?, Date?, PreviewDocumentSummary?) in
                try autoreleasepool {
                    try current.checkCancellation()
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey])
                    guard values.isSymbolicLink != true, values.isPackage != true else {
                        throw CocoaError(.fileReadUnsupportedScheme)
                    }
                    let directory = values.isDirectory == true
                    let fileSize = directory ? nil : values.fileSize.map(Int64.init)
                    let modDate = values.contentModificationDate
                    if !directory && PreviewDocument.supports(url) {
                        // 与 Markdown 扩展一致，富文本生成也在后台完成，避免复杂文档阻塞主线程。
                        do {
                            let document = try PreviewDocument.read(url, request: current)
                            try current.checkCancellation()
                            let summary = PreviewDocumentSummary.from(document)
                            let content = DocumentPreviewView.content(for: document, language: url.pathExtension,
                                                                     text: Self.text, isCancelled: { current.isCancelled })
                            try current.checkCancellation()
                            let formattedJSON: (raw: String, formatted: String, truncated: Bool)?
                            if case .json(let raw, let formatted?, let truncated) = document {
                                formattedJSON = (raw, formatted, truncated)
                            } else {
                                formattedJSON = nil
                            }
                            return (nil, false, content, formattedJSON, fileSize, modDate, summary)
                        }
                        catch where PreviewDocument.sniffsText(url) { throw SystemFallback(underlying: error) }
                    }
                    let listing: PreviewListing
                    if directory { listing = try PreviewContents.folder(url, isCancelled: { current.isCancelled }) }
                    else if PreviewContents.zipExtensions.contains(url.pathExtension.lowercased()) {
                        listing = try PreviewContents.zip(url, isCancelled: { current.isCancelled })
                    } else { listing = try PreviewArchive.read(url, request: current) }
                    try current.checkCancellation()
                    return (listing, directory, nil, nil, fileSize, modDate, nil)
                }
            }
            DispatchQueue.main.async {
                guard let self, self.request === current, !current.isCancelled else {
                    current.cancel()
                    return
                }
                self.skeletonView.isHidden = true
                if case .failure(let error as SystemFallback) = result {
                    // 按内容嗅探的文件不是文本（如 .DS_Store、可执行文件），交回系统显示默认图标预览。
                    self.status.isShimmering = false
                    self.hideWorkingStatus()
                    self.status.stringValue = ""
                    current.finish(error.underlying)
                    return
                }
                do {
                    let (listing, directory, content, formattedJSON, fileSize, modDate, docSummary) = try result.get()
                    self.sourceModificationDate = modDate
                    if let content {
                        self.showingDocument = true
                        self.outline.enclosingScrollView?.isHidden = true
                        self.documentView.isHidden = false
                        self.documentFileSize = fileSize
                        self.documentSummary = docSummary
                        self.activeJSONDocument = formattedJSON
                        self.showingFormattedJSON = true
                        self.formatToggleButton.isHidden = formattedJSON == nil
                        self.updateFormatToggleButton()
                        self.documentView.show(content)
                        self.restorePosition()
                        self.updateStatus()
                        current.finish()
                        return
                    }
                    guard let listing else { throw PreviewDocumentError.invalid }
                    self.folderURL = directory ? url : nil
                    self.archiveSummary = directory ? nil : listing.archiveSummary
                    self.roots = try directory
                        ? listing.entries.map { PreviewNode(path: $0.path, entry: $0) }
                        : PreviewNode.archiveTree(listing.entries)
                    self.truncated = listing.truncated
                    self.sort(self.roots)
                    self.roots = self.sorted(self.roots)
                    self.outline.reloadData()
                    self.restoreExpandedItems()
                    if directory {
                        self.folderSizeState = .calculating
                        self.startFolderSizeCalculation(for: url, request: current)
                    } else {
                        self.folderSizeState = .idle
                    }
                    self.updateStatus()
                } catch {
                    self.show(error)
                }
                // 错误也在预览中显示，避免系统退回只显示一个文件图标。
                current.finish()
            }
        }
    }

    private func startFolderSizeCalculation(for url: URL, request current: PreviewRequest) {
        folderSizeToken?.cancel()
        let token = PreviewCancellationToken()
        folderSizeToken = token
        sizeQueue.async { [weak self] in
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let bytes = DiskUsage.allocatedBytes(
                at: url,
                deadline: Date().addingTimeInterval(15),
                isCancelled: { token.isCancelled || current.isCancelled }
            )
            DispatchQueue.main.async {
                guard let self,
                      self.request === current,
                      !token.isCancelled,
                      !current.isCancelled,
                      self.folderURL == url else { return }
                self.folderSizeState = bytes.map { .resolved($0) } ?? .unavailable
                self.updateStatus()
            }
        }
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        guard !needsReload else { return }
        request?.cancel()
        request = nil
        folderSizeToken?.cancel()
        folderSizeToken = nil
        needsReload = sourceURL != nil
        savedScroll = showingDocument ? documentView.contentView.bounds.origin : outline.enclosingScrollView?.contentView.bounds.origin
        savedSelection = outline.selectedRow >= 0 ? (outline.item(atRow: outline.selectedRow) as? PreviewNode)?.path : nil
        expandedPaths = []
        func remember(_ nodes: [PreviewNode]) {
            for node in nodes where outline.isItemExpanded(node) {
                expandedPaths.insert(node.path)
                remember(node.children)
            }
        }
        remember(roots)
        roots = []
        folderURL = nil
        documentFileSize = nil
        sourceModificationDate = nil
        documentSummary = nil
        folderSizeState = .idle
        archiveSummary = nil
        activeJSONDocument = nil
        showingFormattedJSON = true
        formatToggleButton.isHidden = true
        pendingFolders = 0
        documentView.clear()
        outline.reloadData()
        status.isShimmering = false
        hideWorkingStatus()
        status.stringValue = ""
        status.toolTip = nil
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        if needsReload, let sourceURL { preparePreviewOfFile(at: sourceURL) { _ in } }
    }

    deinit { request?.cancel() }

    private func restoreExpandedItems() {
        func expand(_ nodes: [PreviewNode]) {
            for node in nodes where expandedPaths.contains(node.path) {
                outline.expandItem(node)
                if node.loaded { expand(node.children) }
            }
        }
        expand(roots)
        if pendingFolders == 0 {
            if let path = savedSelection,
               let row = (0..<outline.numberOfRows).first(where: { (outline.item(atRow: $0) as? PreviewNode)?.path == path }) {
                outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
            expandedPaths = []
            savedSelection = nil
            restorePosition()
        }
    }

    private func restorePosition() {
        guard let point = savedScroll else { return }
        let scroll: NSScrollView? = showingDocument ? documentView : outline.enclosingScrollView
        scroll?.contentView.scroll(to: point)
        if let clip = scroll?.contentView { scroll?.reflectScrolledClipView(clip) }
        savedScroll = nil
    }

    private func updateFormatToggleButton() {
        formatToggleButton.title = text(showingFormattedJSON ? "Show Raw" : "Format JSON")
    }

    @objc private func toggleJSONFormat() {
        guard let active = activeJSONDocument else { return }
        showingFormattedJSON.toggle()
        let document = PreviewDocument.json(raw: active.raw, formatted: active.formatted, truncated: active.truncated)
        let content = DocumentPreviewView.content(
            for: document,
            language: "json",
            text: Self.text,
            preferFormattedJSON: showingFormattedJSON
        )
        documentView.show(content)
        updateFormatToggleButton()
        updateStatus()
    }

    private func hideWorkingStatus() {
        workingStatus.isShimmering = false
        workingStatus.isHidden = true
        workingStatus.stringValue = ""
        workingStatus.toolTip = nil
    }

    private func formattedModifiedDate() -> String? {
        guard let date = sourceModificationDate else { return nil }
        return String(format: text("Modified %@"), dates.string(from: date))
    }

    private func updateStatus() {
        if pendingFolders > 0 {
            hideWorkingStatus()
            status.stringValue = text("Loading…")
            status.isShimmering = true
            return
        }
        status.isShimmering = false
        if showingDocument {
            hideWorkingStatus()
            var parts = [sourceName]
            if let summaryText = documentSummary?.formatted(localize: text) {
                parts.append(summaryText)
            }
            if let fileSize = documentFileSize {
                parts.append(DiskUsage.formatted(fileSize))
            }
            if let modified = formattedModifiedDate() {
                parts.append(modified)
            }
            if activeJSONDocument != nil, showingFormattedJSON {
                parts.append(text("Formatted single-line JSON"))
            }
            status.stringValue = parts.joined(separator: " · ")
            status.toolTip = status.stringValue
            return
        }
        var parts = [sourceName]
        if folderURL != nil {
            let summary = roots.isEmpty ? text("Empty") : String(format: text("%ld top-level items"), roots.count)
            parts.append(summary)
            if let modified = formattedModifiedDate() {
                parts.append(modified)
            }
            switch folderSizeState {
            case .calculating:
                let prefix = parts.joined(separator: " · ") + " ·"
                let suffix = text("Calculating size…")
                let full = parts.joined(separator: " · ") + " · " + suffix
                status.stringValue = prefix
                status.toolTip = full
                workingStatus.stringValue = suffix
                workingStatus.toolTip = full
                workingStatus.isHidden = false
                workingStatus.isShimmering = true
                return
            case .resolved(let bytes):
                parts.append(DiskUsage.formatted(bytes))
            case .idle, .unavailable:
                break
            }
        } else if !roots.isEmpty, let archiveSummary {
            parts.append(String(format: text("%ld files"), archiveSummary.fileCount))
            if archiveSummary.hasKnownSize {
                let sizeText = DiskUsage.formatted(archiveSummary.totalUncompressedBytes)
                parts.append(String(format: text("%@ uncompressed"), sizeText))
            }
            if let modified = formattedModifiedDate() {
                parts.append(modified)
            }
        } else {
            parts.append(text("Empty"))
            if let modified = formattedModifiedDate() {
                parts.append(modified)
            }
        }
        if truncated {
            parts.append(text("Item limit reached; showing partial contents"))
        }
        hideWorkingStatus()
        status.stringValue = parts.joined(separator: " · ")
        status.toolTip = status.stringValue
    }

    private func show(_ error: Error) {
        status.isShimmering = false
        hideWorkingStatus()
        let reason = text((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        status.stringValue = text("Unable to read contents") + ": " + reason
        status.toolTip = status.stringValue
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? PreviewNode)?.children.count ?? roots.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        ((item as? PreviewNode)?.children ?? roots)[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let node = item as? PreviewNode else { return false }
        return node.isDirectory && (!node.loaded || !node.children.isEmpty)
    }

    func outlineView(_ outlineView: NSOutlineView, shouldExpandItem item: Any) -> Bool {
        guard let node = item as? PreviewNode, !node.loaded, let folderURL else { return true }
        guard !node.loading else { return false }
        node.loading = true
        pendingFolders += 1
        hideWorkingStatus()
        status.stringValue = text("Loading…") + " " + node.name
        status.isShimmering = true
        guard let current = request, !current.isCancelled else {
            node.loading = false
            pendingFolders -= 1
            return false
        }
        let url = folderURL.appendingPathComponent(node.path, isDirectory: true)
        queue.async { [weak self, weak node] in
            let result = Result { try autoreleasepool {
                try current.checkCancellation()
                let access = folderURL.startAccessingSecurityScopedResource()
                defer { if access { folderURL.stopAccessingSecurityScopedResource() } }
                return try PreviewContents.folder(url, isCancelled: { current.isCancelled })
            } }
            DispatchQueue.main.async {
                guard let self, let node, self.request === current, !current.isCancelled else { return }
                node.loading = false
                self.pendingFolders -= 1
                do {
                    let listing = try result.get()
                    node.children = self.sorted(listing.entries.map {
                        PreviewNode(path: node.path + "/" + $0.path, entry: $0)
                    })
                    node.loaded = true
                    self.truncated = self.truncated || listing.truncated
                    self.outline.reloadItem(node, reloadChildren: true)
                    self.outline.expandItem(node)
                    self.updateStatus()
                } catch {
                    self.expandedPaths.remove(node.path)
                    self.show(error)
                }
                self.restoreExpandedItems()
            }
        }
        return false
    }

    private func sorted(_ nodes: [PreviewNode]) -> [PreviewNode] {
        let descriptor = outline.sortDescriptors.first
        return nodes.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            let order: ComparisonResult
            switch descriptor?.key {
            case "size":
                order = NSNumber(value: a.entry?.size ?? -1).compare(NSNumber(value: b.entry?.size ?? -1))
            case "date":
                order = (a.entry?.modificationDate ?? .distantPast).compare(b.entry?.modificationDate ?? .distantPast)
            case "kind":
                order = kind(a).localizedStandardCompare(kind(b))
            default:
                order = a.name.localizedStandardCompare(b.name)
            }
            let resolved = order == .orderedSame ? a.name.localizedStandardCompare(b.name) : order
            return descriptor?.ascending == false ? resolved == .orderedDescending : resolved == .orderedAscending
        }
    }

    private func sort(_ nodes: [PreviewNode]) {
        for node in nodes {
            node.children = sorted(node.children)
            sort(node.children)
        }
    }

    func outlineView(_ outlineView: NSOutlineView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        roots = sorted(roots)
        sort(roots)
        outline.reloadData()
    }

    private func kind(_ node: PreviewNode) -> String {
        if node.entry?.isSymbolicLink == true { return text("Symbolic link") }
        if node.isDirectory { return text("Folder") }
        return UTType(filenameExtension: (node.name as NSString).pathExtension)?.localizedDescription ?? text("File")
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? PreviewNode, let id = tableColumn?.identifier else { return nil }
        let cell = (outline.makeView(withIdentifier: id, owner: self) as? NSTableCellView) ?? makeCell(id)
        switch id.rawValue {
        case "date": cell.textField?.stringValue = node.entry?.modificationDate.map(dates.string) ?? "—"
        case "size": cell.textField?.stringValue = node.entry?.size.map { DiskUsage.formatted($0) } ?? "—"
        case "kind": cell.textField?.stringValue = kind(node)
        default:
            cell.textField?.stringValue = node.name
            let type = node.isDirectory ? UTType.folder : UTType(filenameExtension: (node.name as NSString).pathExtension) ?? .item
            cell.imageView?.image = NSWorkspace.shared.icon(for: type)
            cell.imageView?.setAccessibilityElement(false)
        }
        cell.toolTip = node.path
        return cell
    }

    private func makeCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = id
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: NSFont.systemFontSize)
        label.lineBreakMode = .byTruncatingMiddle
        label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label)
        cell.textField = label
        var leading = cell.leadingAnchor
        var inset: CGFloat = 4
        if id.rawValue == "name" {
            let icon = NSImageView()
            icon.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(icon)
            cell.imageView = icon
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 16), icon.heightAnchor.constraint(equalToConstant: 16)
            ])
            leading = icon.trailingAnchor
            inset = 6
        }
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leading, constant: inset),
            label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }
}

/// 异步解析大表格 / 压缩包 / 文档期间显示的轻量静态骨架占位（零定时器开销，结果返回即隐藏）
private final class PreviewSkeletonOverlayView: NSView {
    private static let rowWidths: [CGFloat] = [0.42, 0.58, 0.34, 0.50, 0.46, 0.38, 0.52]

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        dirtyRect.fill()

        let primary = NSColor.tertiaryLabelColor.withAlphaComponent(0.22)
        let secondary = NSColor.tertiaryLabelColor.withAlphaComponent(0.14)
        let divider = NSColor.separatorColor.withAlphaComponent(0.45)

        // 顶部表头骨架条
        let headerRect = NSRect(x: 0, y: 0, width: bounds.width, height: 28)
        NSColor.controlBackgroundColor.withAlphaComponent(0.6).setFill()
        headerRect.fill()
        divider.setFill()
        NSRect(x: 0, y: 27, width: bounds.width, height: 1).fill()

        let rowHeight: CGFloat = 30
        let contentWidth = max(120, bounds.width - 32)
        for (idx, ratio) in Self.rowWidths.enumerated() {
            let y = 36 + CGFloat(idx) * rowHeight
            if y + 14 > bounds.height { break }

            primary.setFill()
            NSBezierPath(roundedRect: NSRect(x: 16, y: y, width: 14, height: 12), xRadius: 3, yRadius: 3).fill()
            NSBezierPath(roundedRect: NSRect(x: 38, y: y + 1, width: contentWidth * ratio, height: 10), xRadius: 4, yRadius: 4).fill()

            secondary.setFill()
            let rightWidth: CGFloat = 52
            NSBezierPath(roundedRect: NSRect(x: bounds.width - 16 - rightWidth, y: y + 1, width: rightWidth, height: 10), xRadius: 4, yRadius: 4).fill()

            divider.setFill()
            NSRect(x: 38, y: y + rowHeight - 8, width: max(0, bounds.width - 54), height: 0.5).fill()
        }
    }
}
