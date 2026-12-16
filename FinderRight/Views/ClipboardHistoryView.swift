import SwiftUI
import AppKit
import UniformTypeIdentifiers
import FinderRightKit

// MARK: - 主视图

final class ClipboardViewState: ObservableObject {
    @Published var isTargeted = false
    @Published var selectedId: UUID? = nil
    @Published var searchQuery: String = ""
    @Published var focusSearchTrigger: UInt64 = 0

    func visibleItems(from items: [ClipboardItem], showDetails: Bool) -> [ClipboardItem] {
        guard showDetails else { return items }
        return ClipboardHistoryStore.filteredItems(items, query: searchQuery)
    }

    func resetSearch() {
        if !searchQuery.isEmpty {
            searchQuery = ""
        }
    }
}

struct ClipboardHistoryView: View {
    @ObservedObject private var service = ClipboardHistoryService.shared
    @ObservedObject var viewState: ClipboardViewState
    @AppStorage(FRThemeID.storageKey) private var themeRaw = FRThemeID.midnight.rawValue
    @FocusState private var searchFocused: Bool
    @FRState private var lastTopItemId: UUID? = nil

    private var visibleItems: [ClipboardItem] {
        viewState.visibleItems(from: service.items, showDetails: service.showDetails)
    }

    private var activeItem: ClipboardItem? {
        let items = visibleItems
        if let selectedId = viewState.selectedId,
           let matched = items.first(where: { $0.id == selectedId }) {
            return matched
        }
        return items.first
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            FRDivider()
            contentArea
        }
        .frame(minWidth: service.showDetails ? 560 : 268, minHeight: service.showDetails ? 340 : 240)
        .frWindowBackground()
        .overlay {
            if viewState.isTargeted {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(FRTheme.selection.opacity(0.85))
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(FRTheme.accent, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                    VStack(spacing: 8) {
                        Image(systemName: "tray.and.arrow.down")
                            .font(.system(size: 24, weight: .medium))
                            .foregroundColor(FRTheme.accentText)
                        Text("松开以加入剪贴板")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(FRTheme.text)
                    }
                }
                .padding(8)
                .allowsHitTesting(false)
            }
        }
        .ignoresSafeArea()
        .id(themeRaw)
        .onAppear {
            lastTopItemId = service.items.first?.id
            syncSelection(preferFirst: viewState.selectedId == nil)
        }
        .onChange(of: service.items.map(\.id)) { ids in
            let newTopId = ids.first
            let topChanged = newTopId != lastTopItemId
            lastTopItemId = newTopId
            if ids.isEmpty {
                viewState.resetSearch()
                viewState.selectedId = nil
                return
            }
            // 新复制的记录出现在顶部时同步更新详情预览，删除后面项时保留 nextSelectedId
            syncSelection(preferFirst: topChanged)
        }
        .onChange(of: viewState.searchQuery) { _ in
            syncSelection(preferFirst: false)
        }
        .onChange(of: service.showDetails) { showDetails in
            if !showDetails {
                searchFocused = false
                viewState.resetSearch()
            }
            syncSelection(preferFirst: false)
        }
        .onChange(of: viewState.focusSearchTrigger) { _ in
            if service.showDetails && !service.items.isEmpty {
                searchFocused = true
            }
        }
    }

    private func syncSelection(preferFirst: Bool) {
        let items = visibleItems
        guard let firstId = items.first?.id else {
            viewState.selectedId = nil
            return
        }
        if preferFirst {
            viewState.selectedId = firstId
            return
        }
        if let selectedId = viewState.selectedId, items.contains(where: { $0.id == selectedId }) {
            return
        }
        viewState.selectedId = firstId
    }

    // MARK: - 顶栏

    private var headerBar: some View {
        HStack(spacing: 8) {
            Text("剪贴板")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(FRTheme.text)
                .lineLimit(1)

            Spacer(minLength: 6)

            let limitPreset = ClipboardHistoryLimitPreset(rawValue: service.limit) ?? .five
            FRPicker(label: "记录条数", titleKey: limitPreset.titleKey, selection: Binding(
                get: { ClipboardHistoryLimitPreset(rawValue: service.limit) ?? .five },
                set: { service.setLimit($0.rawValue) }
            )) {
                ForEach(ClipboardHistoryLimitPreset.allCases) { preset in
                    Text(LocalizedStringKey(preset.titleKey)).tag(preset)
                }
            }
            .controlSize(.small)
            .help("记录条数")

            FRIconButton(systemName: "trash", help: "清空剪贴板", isDestructive: true) {
                viewState.resetSearch()
                viewState.selectedId = nil
                service.clear()
            }
            .disabled(service.items.isEmpty)

            FRHeaderIconButton(
                systemName: "sidebar.right",
                isOn: service.showDetails,
                helpKey: service.showDetails ? "隐藏详情" : "显示详情",
                accessibilityLabelKey: "详情"
            ) {
                let next = !service.showDetails
                if !next {
                    searchFocused = false
                    viewState.resetSearch()
                }
                service.setShowDetails(next)
                ClipboardHistoryController.shared.updateLayout(showDetails: next, animated: true)
            }

            FRHeaderIconButton(
                systemName: service.isPinned ? "pin.fill" : "pin",
                isOn: service.isPinned,
                helpKey: service.isPinned ? "已固定：复制或拖动后保持打开" : "未固定：复制或拖动后自动关闭",
                accessibilityLabelKey: "固定剪贴板窗口"
            ) {
                let next = !service.isPinned
                service.setPinned(next)
                ClipboardHistoryController.shared.updateWindowLevel(pinned: next)
            }
        }
        .padding(.leading, 38)
        .padding(.trailing, 12)
        .padding(.vertical, 8)
        .frame(height: 40)
    }

    // MARK: - 主体区域

    private var contentArea: some View {
        Group {
            if service.items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "doc.on.clipboard")
                        .font(.system(size: 26))
                        .foregroundColor(FRTheme.mute.opacity(0.8))
                    Text("剪贴板记录为空")
                        .font(.system(size: 12.5))
                        .foregroundColor(FRTheme.mute)
                    Text("也可将文件拖入此处")
                        .font(.system(size: 11.5))
                        .foregroundColor(FRTheme.mute.opacity(0.85))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if service.showDetails {
                let items = visibleItems
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        searchField
                            .padding(.horizontal, 8)
                            .padding(.top, 8)
                            .padding(.bottom, 6)
                        FRDivider()
                        if items.isEmpty {
                            noSearchMatchesView
                        } else {
                            listColumn(items: items)
                        }
                    }
                    .frame(width: 240)
                    .frame(maxHeight: .infinity)

                    Rectangle()
                        .fill(FRTheme.border)
                        .frame(width: 1)

                    ClipboardDetailPane(item: activeItem)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                listColumn(items: service.items)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var searchField: some View {
        FRTextFieldContainer(symbol: "magnifyingglass", isFocused: searchFocused, height: 28) {
            TextField("搜索剪贴板", text: $viewState.searchQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .foregroundColor(FRTheme.text)
                .focused($searchFocused)
                .accessibilityLabel(Text("搜索剪贴板"))
            if !viewState.searchQuery.isEmpty {
                Button {
                    viewState.resetSearch()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundColor(FRTheme.mute)
                .help(Text("清除搜索"))
                .accessibilityLabel(Text("清除搜索"))
            }
        }
    }

    private var noSearchMatchesView: some View {
        VStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 20, weight: .light))
                .foregroundColor(FRTheme.mute.opacity(0.8))
                .accessibilityHidden(true)
            Text("没有匹配的剪贴板记录")
                .font(.system(size: 12))
                .foregroundColor(FRTheme.mute)
                .multilineTextAlignment(.center)
            Button("清除搜索") {
                viewState.resetSearch()
            }
            .buttonStyle(.frSecondary)
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func listColumn(items: [ClipboardItem]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(items) { item in
                        ClipboardHistoryRow(
                            item: item,
                            isSelected: activeItem?.id == item.id,
                            onHoverSelect: {
                                viewState.selectedId = item.id
                            },
                            onCopy: {
                                if service.copyItem(item), !service.isPinned {
                                    ClipboardHistoryController.shared.close()
                                }
                            },
                            onDelete: {
                                let nextId = ClipboardHistoryStore.nextSelectedIdAfterRemoval(in: items, removingId: item.id)
                                service.removeItem(id: item.id)
                                viewState.selectedId = nextId
                            },
                            onClearAll: {
                                viewState.resetSearch()
                                viewState.selectedId = nil
                                service.clear()
                            },
                            onDragEnded: {
                                if !service.isPinned {
                                    ClipboardHistoryController.shared.close()
                                }
                            }
                        )
                        .id(item.id)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
            .onChange(of: viewState.selectedId) { id in
                guard let id else { return }
                proxy.scrollTo(id)
            }
        }
    }
}


enum ClipboardHistoryHelpers {
    static func fileIcon(for url: URL) -> NSImage {
        if FileManager.default.fileExists(atPath: url.path) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        if let utType = UTType(filenameExtension: url.pathExtension) {
            return NSWorkspace.shared.icon(for: utType)
        }
        return NSWorkspace.shared.icon(for: .item)
    }
}
