import AppKit
import SwiftUI
import QuickLookThumbnailing
import FinderRightKit

final class FileDialogFolderPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    var picked: ((FileDialogNavigation.Target) -> Void)?
    var authorize: (() -> Void)?
    var useSystem: (() -> Void)?

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        hasShadow = true
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53, (firstResponder as? NSTextView)?.hasMarkedText() != true {
            if !event.isARepeat { useSystem?() }
            return
        }
        super.sendEvent(event)
    }

    func display(bounds: CGRect, browser: FileDialogBrowser?) {
        guard let first = NSScreen.screens.first else { return }
        let rect = QuickLookBarLayout.appKitWindowFrame(fromAXFrame: bounds, primaryScreenHeight: first.frame.height)
        let screen = NSScreen.screens.max {
            $0.frame.intersection(rect).area < $1.frame.intersection(rect).area
        } ?? first
        let box = FileDialogNavigation.frame(dialog: rect, visible: screen.visibleFrame)
        if frame != box { setFrame(box, display: true) }
        guard let browser else { return }
        let host = NSHostingView(rootView: FileDialogBrowserView(
            model: browser, accept: { [weak self] in self?.picked?($0) },
            authorize: { [weak self] in self?.authorize?() },
            useSystem: { [weak self] in self?.useSystem?() }))
        host.sizingOptions = []
        host.frame = CGRect(origin: .zero, size: box.size)
        host.wantsLayer = true
        host.layer?.cornerRadius = 16
        host.layer?.masksToBounds = true
        contentView = host
        makeKeyAndOrderFront(nil)
    }

    func dismissBrowser() {
        orderOut(nil)
        contentView = nil
    }
}

private extension CGRect {
    var area: CGFloat { isNull ? 0 : width * height }
}

final class FileDialogBrowser: ObservableObject {
    typealias Item = FileDialogNavigation.Item
    let snapshot: FinderWindowReader.Snapshot
    let kind: FileDialogNavigation.Kind
    let originalName: String?
    let favorites = SharedConfig.shared.orderedFavoriteDirectories.map { URL(fileURLWithPath: $0, isDirectory: true) }
    @Published var name: String
    @Published private(set) var directory: URL
    @Published private(set) var rows: [Item] = []
    @Published private(set) var loading = false
    @Published private(set) var inaccessible = false
    @Published var selection = Set<String>()
    @Published var query = "" { didSet { if query != oldValue { reload() } } }
    @Published var hidden = false { didSet { reload() } }
    private var back: [URL] = []
    private var forward: [URL] = []
    private var load: Task<Void, Never>?

    init(snapshot: FinderWindowReader.Snapshot, kind: FileDialogNavigation.Kind, initial: URL?, name: String?) {
        self.snapshot = snapshot
        self.kind = kind
        self.originalName = name
        self.name = name ?? ""
        directory = initial ?? snapshot.folders.first ?? FileManager.default.homeDirectoryForCurrentUser
        reload()
    }

    deinit { load?.cancel() }

    var canBack: Bool { !back.isEmpty }
    var canForward: Bool { !forward.isEmpty }
    var selected: [Item] { selection.isEmpty ? [] : rows.filter { selection.contains($0.id) } }
    var target: FileDialogNavigation.Target? {
        let selected = self.selected
        guard !loading, !inaccessible, selection.count == selected.count else { return nil }
        return FileDialogNavigation.Target(kind: kind, directory: directory, items: selected,
                                           name: kind == .save && name != originalName ? name : nil)
    }

    func navigate(_ url: URL, history: Bool = true) {
        if history && url.path != directory.path {
            back.append(directory)
            forward.removeAll()
        }
        directory = url
        if query.isEmpty { reload() } else { query = "" }
    }

    func moveBack() {
        guard let url = back.popLast() else { return }
        forward.append(directory)
        navigate(url, history: false)
    }

    func moveForward() {
        guard let url = forward.popLast() else { return }
        back.append(directory)
        navigate(url, history: false)
    }

    func reload() {
        load?.cancel()
        loading = true
        inaccessible = false
        selection = []
        rows = []
        let dir = directory, text = query, showHidden = hidden
        let index = FileSearchIndexService.shared
        load = Task.detached(priority: .userInitiated) { [weak self] in
            if !text.isEmpty { try? await Task.sleep(nanoseconds: 150_000_000) }
            guard !Task.isCancelled else { return }
            let items = try? FileDialogNavigation.contents(of: dir, query: text, includeHidden: showHidden) {
                index.search(query: $0, limit: 100, isCancelled: { Task.isCancelled })
            }
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard !Task.isCancelled, let self else { return }
                self.rows = items ?? []
                self.inaccessible = items == nil
                self.loading = false
            }
        }
    }
}

private struct FileDialogBrowserView: View {
    @ObservedObject var model: FileDialogBrowser
    let accept: (FileDialogNavigation.Target) -> Void
    let authorize: () -> Void
    let useSystem: () -> Void
    private var saving: Bool { model.kind == .save }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 24, height: 24)
                Text(saving ? "保存" : "打开").font(.headline)
                Text("FinderRight").foregroundStyle(.secondary)
                Spacer()
                Button("使用系统窗口", action: useSystem).help("返回系统窗口（Esc）")
            }.padding(.horizontal, 16).frame(height: 48)
            Divider()
            HStack(spacing: 0) {
                sidebar.frame(width: 178)
                Divider()
                VStack(spacing: 0) {
                    toolbar
                    Divider()
                    HStack(spacing: 0) {
                        fileList
                        if model.selected.count == 1, let item = model.selected.first, !item.folder {
                            Divider()
                            FileDialogPreview(url: item.url).id(item.id).frame(width: 180)
                        }
                    }
                }
            }
            Divider()
            footer
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.primary.opacity(0.13), lineWidth: 1))
        .environment(\.controlActiveState, .key)
    }

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 3) {
                sectionTitle("访达窗口")
                places(model.snapshot.folders, icon: "macwindow")
                if model.snapshot.access == .request || model.snapshot.access == .settings {
                    Button(action: authorize) {
                        Text(model.snapshot.access == .request ? "允许读取访达标签页…" : "在系统设置中允许访问访达…")
                            .font(.caption).foregroundStyle(Color.accentColor)
                    }.buttonStyle(.plain).padding(.leading, 8)
                } else if model.snapshot.folders.isEmpty {
                    Text("未读取到可用的访达目录").font(.caption).foregroundStyle(.secondary).padding(.leading, 8)
                }
                if !model.favorites.isEmpty {
                    sectionTitle("常用目录")
                    places(model.favorites, icon: "star")
                }
                sectionTitle("位置")
                let home = FileManager.default.homeDirectoryForCurrentUser
                place(home, "house", NSLocalizedString("个人", comment: ""))
                place(home.appendingPathComponent("Desktop", isDirectory: true), "menubar.dock.rectangle", NSLocalizedString("桌面", comment: ""))
                place(home.appendingPathComponent("Downloads", isDirectory: true), "arrow.down.circle", NSLocalizedString("下载", comment: ""))
                place(home.appendingPathComponent("Documents", isDirectory: true), "doc", NSLocalizedString("文稿", comment: ""))
                place(URL(fileURLWithPath: "/Volumes", isDirectory: true), "externaldrive", NSLocalizedString("磁盘", comment: ""))
            }.padding(.horizontal, 9).padding(.bottom, 12)
        }.background(Color.primary.opacity(0.035))
    }

    private func sectionTitle(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            .padding(.leading, 8).padding(.top, 14).padding(.bottom, 3)
    }

    private func places(_ urls: [URL], icon: String) -> some View {
        let names = FavoriteDirectories.displayNames(for: urls.map(\.path), home: NSHomeDirectory())
        return ForEach(urls.indices, id: \.self) { i in place(urls[i], icon, names[i]) }
    }

    private func place(_ url: URL, _ icon: String, _ label: String) -> some View {
        Button { model.navigate(url) } label: {
            HStack(spacing: 7) {
                Image(systemName: icon).foregroundStyle(Color.accentColor).frame(width: 17)
                Text(verbatim: label).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }.padding(.horizontal, 8).frame(height: 29)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(model.directory.path == url.path ? 0.15 : 0)))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).help(url.path)
    }

    private var toolbar: some View {
        HStack(spacing: 9) {
            Button(action: model.moveBack) { Image(systemName: "chevron.left") }.disabled(!model.canBack).help("返回")
            Button(action: model.moveForward) { Image(systemName: "chevron.right") }.disabled(!model.canForward).help("前进")
            Button { model.navigate(model.directory.deletingLastPathComponent()) } label: {
                Image(systemName: "arrow.up")
            }.disabled(model.directory.path == "/").help("上一级目录")
            Text(verbatim: (model.directory.path as NSString).abbreviatingWithTildeInPath)
                .lineLimit(1).truncationMode(.middle).help(model.directory.path)
            Spacer(minLength: 0)
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索文件或文件夹", text: $model.query).textFieldStyle(.plain)
                    .onSubmit { if let first = model.rows.first { model.selection = [first.id] } }
                if !model.query.isEmpty {
                    Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                }
            }.padding(.horizontal, 8).frame(width: 190, height: 27)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.065)))
        }.buttonStyle(.plain).padding(.horizontal, 14).frame(height: 46)
    }

    private var fileList: some View {
        List(model.rows, selection: $model.selection) { item in
            HStack(spacing: 9) {
                Image(systemName: item.folder ? "folder.fill" : "doc")
                    .foregroundStyle(item.folder ? Color.accentColor : Color.secondary).frame(width: 19)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: item.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    if !model.query.isEmpty {
                        Text(verbatim: (item.url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer(minLength: 0)
                if item.folder { Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary) }
            }.frame(minHeight: 24).contentShape(Rectangle()).tag(item.id)
        }
        .listStyle(.inset)
        .contextMenu(forSelectionType: String.self) { _ in } primaryAction: { ids in
            guard let item = model.rows.first(where: { ids.contains($0.id) }) else { return }
            if item.folder { model.navigate(item.url) }
            else if saving { model.navigate(item.url.deletingLastPathComponent()); model.name = item.url.lastPathComponent }
            else if ids == model.selection, let target = model.target, !target.files.isEmpty { accept(target) }
        }
        .onChange(of: model.selection) { _ in
            if saving, model.selection.count == 1, let item = model.selected.first, !item.folder {
                model.name = item.url.lastPathComponent
            }
        }
        .overlay {
            if model.loading { ProgressView().controlSize(.small) }
            else if model.inaccessible { Text("无法读取此目录").foregroundStyle(.secondary) }
            else if model.rows.isEmpty { Text("没有可显示的项目").foregroundStyle(.secondary) }
        }
    }

    private var footer: some View {
        let target = model.target
        let opensFiles = target?.files.isEmpty == false
        return VStack(alignment: .leading, spacing: 9) {
            if saving {
                HStack {
                    Text("文件名")
                    TextField("保留系统文件名", text: $model.name).textFieldStyle(.roundedBorder)
                }
            }
            HStack(spacing: 12) {
                Toggle("显示隐藏文件", isOn: $model.hidden).toggleStyle(.checkbox)
                Spacer(minLength: 0)
                if target == nil && !model.loading && !model.inaccessible {
                    Text(saving ? "请选择一个位置并检查文件名" : "请在同一目录内选择文件")
                        .font(.caption).foregroundStyle(.secondary)
                } else if !opensFiles {
                    Text("回到系统窗口确认").font(.caption).foregroundStyle(.secondary)
                }
                Button {
                    if let target { accept(target) }
                } label: {
                    Text(saving ? "继续保存" : (opensFiles ? "打开" : "使用此文件夹"))
                }.buttonStyle(.borderedProminent).disabled(target == nil)
            }
        }.padding(.horizontal, 16).padding(.vertical, 12)
    }
}

private struct FileDialogPreview: View {
    let url: URL
    @FRState private var image: NSImage?

    var body: some View {
        VStack(spacing: 12) {
            if let image {
                Image(nsImage: image).resizable().scaledToFit().frame(maxHeight: 200)
            } else {
                Image(systemName: "doc").font(.system(size: 44)).foregroundStyle(.secondary)
            }
            Text(verbatim: url.lastPathComponent).font(.callout).lineLimit(3).truncationMode(.middle)
                .multilineTextAlignment(.center)
        }.padding(14).frame(maxHeight: .infinity)
            .task {
                let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 300, height: 400),
                                                         scale: 2, representationTypes: .all)
                if let result = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request),
                   !Task.isCancelled { image = result.nsImage }
            }
    }
}
