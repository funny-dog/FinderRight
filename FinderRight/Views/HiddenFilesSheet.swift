import SwiftUI
import AppKit
import FinderRightKit

/// 管理「通过 FinderRight 隐藏的文件」弹窗。
struct HiddenFilesSheet: View {
    @Binding var isPresented: Bool

    @FRState private var snapshot: HiddenFileListSnapshot = .loaded([])
    @FRState private var isLoading = false
    @FRState private var busyRecordId: String?
    @FRState private var feedbackMessage: String?
    @FRState private var feedbackIsError = false
    @FRState private var refreshRevision: UInt64 = 0

    private let homePath = IPCBridge.realUserHomeDirectory.path

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerBar

            if let feedbackMessage {
                Text(verbatim: feedbackMessage)
                    .font(.system(size: 12))
                    .foregroundColor(feedbackIsError ? FRTheme.danger : FRTheme.mute)
                    .fixedSize(horizontal: false, vertical: true)
            }

            contentArea
                .frame(maxWidth: .infinity, minHeight: 280, maxHeight: 380, alignment: .topLeading)

            FRFootnote(Text("隐藏仅设置文件隐藏标记，不会加密或限制访问，搜索工具仍可能找到。在访达按 ⇧⌘. 可临时显示全部隐藏文件。"))
        }
        .padding(20)
        .frame(width: 580)
        .frWindowBackground()
        .onAppear { refreshList() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshList()
        }
        .onReceive(NotificationCenter.default.publisher(for: FinderRightService.hiddenFilesDidChangeNotification)) { _ in
            refreshList()
        }
    }

    // MARK: - 顶栏

    private var headerBar: some View {
        HStack(spacing: 12) {
            FRIconChip(systemName: "eye.slash", size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text("通过 FinderRight 隐藏的文件")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(FRTheme.text)
                Text("关闭右键开关或清空操作历史后，仍可在此找回")
                    .font(.system(size: 12))
                    .foregroundColor(FRTheme.mute)
            }
            Spacer(minLength: 8)
            Button("刷新") {
                refreshList()
            }
            .buttonStyle(.frSecondary)
            .disabled(isLoading || busyRecordId != nil)
            Button("完成") {
                isPresented = false
            }
            .keyboardShortcut(.cancelAction)
            .buttonStyle(.frPrimary)
        }
    }

    // MARK: - 列表内容

    @ViewBuilder
    private var contentArea: some View {
        switch snapshot {
        case .storageCorrupted:
            FRCard {
                VStack(spacing: 12) {
                    FRIconChip(systemName: "exclamationmark.triangle", size: 38)
                    Text("已隐藏文件记录损坏，已保留原文件且未更改任何隐藏标记")
                        .font(.system(size: 13))
                        .foregroundColor(FRTheme.warnText)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("你仍可在访达按 ⇧⌘. 显示隐藏文件，再选中目标右键取消隐藏。")
                        .font(.system(size: 12))
                        .foregroundColor(FRTheme.mute)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("重试") {
                        refreshList()
                    }
                    .buttonStyle(.frSecondary)
                    .controlSize(.small)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

        case .loaded(let items):
            FRCard {
                if items.isEmpty {
                    VStack(spacing: 10) {
                        FRIconChip(systemName: "eye", size: 36)
                        Text("通过 FinderRight 隐藏的文件会显示在这里")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(FRTheme.text)
                        Text("在访达按 ⇧⌘. 可临时显示并恢复其他隐藏文件。")
                            .font(.system(size: 12))
                            .foregroundColor(FRTheme.mute)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(24)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                                if idx > 0 { FRDivider() }
                                itemRow(item)
                            }
                        }
                    }
                }
            }
        }
    }

    private func itemRow(_ item: HiddenFileResolvedItem) -> some View {
        let abbreviatedDir = PathFormatter.abbreviatingHome(item.record.directoryPath, home: homePath)
        let isBusy = busyRecordId == item.id

        return HStack(spacing: 10) {
            Image(systemName: rowSymbol(for: item.status))
                .font(.system(size: 15))
                .foregroundColor(rowIconColor(for: item.status))
                .frame(width: 22, height: 22)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: item.record.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(FRTheme.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if case .unavailable = item.status {
                        FRChip(text: Text("暂不可用"), kind: .warn)
                    }
                }
                Text(verbatim: abbreviatedDir)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundColor(FRTheme.mute)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.record.directoryPath)
                if case .unavailable(let reason) = item.status {
                    Text(LocalizedStringKey(reason.messageKey))
                        .font(.system(size: 11))
                        .foregroundColor(FRTheme.warnText)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 8)

            switch item.status {
            case .available:
                HStack(spacing: 6) {
                    Button("打开所在文件夹") {
                        openFolder(for: item.id)
                    }
                    .buttonStyle(.frSecondary)
                    .controlSize(.small)
                    .disabled(busyRecordId != nil)

                    Button("取消隐藏") {
                        unhideItem(id: item.id)
                    }
                    .buttonStyle(.frPrimary)
                    .controlSize(.small)
                    .disabled(busyRecordId != nil)
                }
            case .unavailable:
                HStack(spacing: 6) {
                    Button("重试") {
                        refreshList()
                    }
                    .buttonStyle(.frSecondary)
                    .controlSize(.small)
                    .disabled(isLoading || isBusy || busyRecordId != nil)

                    Button("移除记录") {
                        removeRecord(id: item.id)
                    }
                    .buttonStyle(.frDestructive)
                    .controlSize(.small)
                    .disabled(busyRecordId != nil)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func rowSymbol(for status: HiddenFileEntryStatus) -> String {
        switch status {
        case .available: return "eye.slash"
        case .unavailable: return "questionmark.circle"
        }
    }

    private func rowIconColor(for status: HiddenFileEntryStatus) -> Color {
        switch status {
        case .available: return FRTheme.accentText
        case .unavailable: return FRTheme.warnText
        }
    }

    // MARK: - 串行操作

    private func refreshList(clearFeedback: Bool = true) {
        refreshRevision &+= 1
        let targetRevision = refreshRevision
        isLoading = true
        if clearFeedback {
            feedbackMessage = nil
        }
        let coordinator = FinderRightService.makeHiddenFilesCoordinator()
        FinderRightService.hiddenFilesQueue.async {
            let result = coordinator.refreshList()
            DispatchQueue.main.async {
                guard targetRevision == refreshRevision else { return }
                snapshot = result
                isLoading = false
            }
        }
    }

    private func openFolder(for id: String) {
        busyRecordId = id
        feedbackMessage = nil
        let coordinator = FinderRightService.makeHiddenFilesCoordinator()
        FinderRightService.hiddenFilesQueue.async {
            let result = coordinator.resolveFolderForRecord(id: id)
            DispatchQueue.main.async {
                busyRecordId = nil
                switch result {
                case .success(let folderURL):
                    if !NSWorkspace.shared.open(folderURL) {
                        feedbackIsError = true
                        feedbackMessage = NSLocalizedString("无法打开所在文件夹", comment: "")
                    }
                case .failure(let reason):
                    feedbackIsError = true
                    feedbackMessage = NSLocalizedString(reason.messageKey, comment: "")
                    refreshList(clearFeedback: false)
                }
            }
        }
    }

    private func unhideItem(id: String) {
        busyRecordId = id
        feedbackMessage = nil
        let coordinator = FinderRightService.makeHiddenFilesCoordinator()
        FinderRightService.hiddenFilesQueue.async {
            let result = coordinator.unhideRecord(id: id)
            let updated = coordinator.refreshList()
            DispatchQueue.main.async {
                refreshRevision &+= 1
                busyRecordId = nil
                snapshot = updated
                switch result {
                case .restored:
                    feedbackIsError = false
                    feedbackMessage = NSLocalizedString("已取消隐藏", comment: "")
                case .alreadyVisibleRemoved:
                    feedbackIsError = false
                    feedbackMessage = NSLocalizedString("文件已在外部取消隐藏，已移除记录", comment: "")
                case .failed(let messageKey):
                    feedbackIsError = true
                    feedbackMessage = NSLocalizedString(messageKey, comment: "")
                }
            }
        }
    }

    private func removeRecord(id: String) {
        busyRecordId = id
        feedbackMessage = nil
        let coordinator = FinderRightService.makeHiddenFilesCoordinator()
        FinderRightService.hiddenFilesQueue.async {
            let removeResult = Result { try coordinator.removeRecord(id: id) }
            let updated = coordinator.refreshList()
            DispatchQueue.main.async {
                refreshRevision &+= 1
                busyRecordId = nil
                snapshot = updated
                switch removeResult {
                case .success:
                    feedbackIsError = false
                    feedbackMessage = NSLocalizedString("已移除记录（未修改原文件）", comment: "")
                case .failure(let error):
                    feedbackIsError = true
                    let key = (error as? HiddenFileStoreError)?.messageKey ?? "无法移除记录"
                    feedbackMessage = NSLocalizedString(key, comment: "")
                }
            }
        }
    }
}
