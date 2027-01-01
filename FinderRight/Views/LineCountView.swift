import SwiftUI
import AppKit
import FinderRightKit

// MARK: - 数据模型

final class LineCountModel: ObservableObject {
    @Published private(set) var targetURL: URL?
    @Published private(set) var result: LineCountResult?
    @Published private(set) var streamingProgress: LineCountProgress?
    @Published private(set) var finalSettlingLanguages: Set<String> = []
    @Published private(set) var isLoading: Bool = false
    @Published private(set) var errorMessage: String?
    @Published var copiedFeedback: Bool = false

    private let queue = DispatchQueue(label: "com.finderright.app.line-count-scan", qos: .userInitiated)
    private var scanRevision = 0
    private var scanOperation: BlockOperation?
    private var clearSettlingWork: DispatchWorkItem?

    func open(at url: URL) {
        targetURL = url
        result = nil
        streamingProgress = nil
        clearSettlingHighlight()
        errorMessage = nil
        refresh()
    }

    func refresh() {
        guard let url = targetURL else { return }
        scanRevision += 1
        let revision = scanRevision
        scanOperation?.cancel()
        streamingProgress = nil
        clearSettlingHighlight()
        isLoading = true
        errorMessage = nil

        let operation = BlockOperation()
        operation.addExecutionBlock { [weak self, weak operation] in
            guard let operation, !operation.isCancelled else { return }
            let countResult = LineCounter.count(
                at: url,
                isCancelled: { operation.isCancelled },
                onProgress: { [weak self, weak operation] progress in
                    DispatchQueue.main.async {
                        guard let self, let operation, !operation.isCancelled,
                              self.scanRevision == revision, self.isLoading else { return }
                        self.streamingProgress = progress
                    }
                }
            )
            DispatchQueue.main.async { [weak self] in
                guard let self, self.scanRevision == revision, !operation.isCancelled else { return }
                let trailingUpdated = self.streamingProgress?.updatedLanguages ?? []
                self.isLoading = false
                self.streamingProgress = nil
                if let countResult {
                    self.result = countResult
                    self.scheduleFinalSettlingHighlight(trailingUpdated, revision: revision)
                } else {
                    self.errorMessage = NSLocalizedString("无法统计该目录，请检查读取权限", comment: "")
                }
            }
        }
        scanOperation = operation
        queue.async { operation.start() }
    }

    func cancel() {
        scanRevision += 1
        scanOperation?.cancel()
        scanOperation = nil
        streamingProgress = nil
        clearSettlingHighlight()
        isLoading = false
    }

    private func clearSettlingHighlight() {
        clearSettlingWork?.cancel()
        clearSettlingWork = nil
        finalSettlingLanguages = []
    }

    private func scheduleFinalSettlingHighlight(_ languages: Set<String>, revision: Int) {
        clearSettlingHighlight()
        guard !languages.isEmpty else { return }
        finalSettlingLanguages = languages
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.scanRevision == revision else { return }
            withAnimation(.easeOut(duration: 0.28)) {
                self.finalSettlingLanguages = []
            }
        }
        clearSettlingWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.48, execute: work)
    }

    func copyTable(to pasteboard: NSPasteboard = .general) {
        guard let result else { return }
        pasteboard.clearContents()
        pasteboard.setString(result.formatTable(), forType: .string)
        copiedFeedback = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.copiedFeedback = false
        }
    }
}

// MARK: - 视图界面

struct LineCountView: View {
    @ObservedObject var model: LineCountModel
    @FRState private var isDropTargeted = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(FRThemeID.storageKey) private var themeRaw = FRThemeID.midnight.rawValue

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            FRDivider()
            contentArea
            if model.isLoading, let progress = model.streamingProgress, !progress.languages.isEmpty {
                FRDivider()
                footerSummary(
                    languageCount: progress.languages.count,
                    totalFiles: progress.totalFiles,
                    totalCode: progress.totalCode,
                    totalLines: progress.totalLines,
                    durationMs: nil
                )
            } else if let result = model.result, !result.languages.isEmpty {
                FRDivider()
                footerSummary(
                    languageCount: result.languages.count,
                    totalFiles: result.totalFiles,
                    totalCode: result.totalCode,
                    totalLines: result.totalLines,
                    durationMs: result.durationMs
                )
            }
        }
        .frame(minWidth: 520, minHeight: 380)
        .frWindowBackground()
        .id(themeRaw)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(FRTheme.accent, lineWidth: 2)
                .opacity(isDropTargeted ? 1 : 0)
        )
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, url.isFileURL else { return false }
            model.open(at: url)
            return true
        } isTargeted: { isDropTargeted = $0 }
    }

    // MARK: - 顶部导航栏

    private var headerBar: some View {
        HStack(spacing: 10) {
            FRIconChip(systemName: "number.square")

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(model.targetURL?.lastPathComponent ?? NSLocalizedString("代码行数统计", comment: ""))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(FRTheme.text)
                    if model.isLoading && model.result != nil {
                        FRWorkingText(Text("正在统计…"))
                            .font(.system(size: 11.5, weight: .medium))
                    }
                }
                if let path = model.targetURL?.path {
                    Text(path)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundColor(FRTheme.mute)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 12)

            Button(NSLocalizedString("选择…", comment: "")) {
                chooseTarget()
            }
            .buttonStyle(.frSecondary)

            if let targetURL = model.targetURL {
                Button {
                    NSWorkspace.shared.selectFile(targetURL.path, inFileViewerRootedAtPath: "")
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.frSecondary)
                .help(NSLocalizedString("在访达中显示", comment: ""))
            }

            Button {
                model.copyTable()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: model.copiedFeedback ? "checkmark" : "doc.on.doc")
                    Text(model.copiedFeedback ? NSLocalizedString("已复制", comment: "") : NSLocalizedString("复制表格", comment: ""))
                }
            }
            .buttonStyle(.frSecondary)
            .disabled(model.result == nil || model.result?.languages.isEmpty == true)

            Button {
                model.refresh()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.frSecondary)
            .disabled(model.isLoading || model.targetURL == nil)
            .help(NSLocalizedString("重新统计", comment: ""))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(FRTheme.card)
    }

    // MARK: - 内容区

    @ViewBuilder
    private var contentArea: some View {
        if model.isLoading, let progress = model.streamingProgress, !progress.languages.isEmpty {
            tableArea(
                languages: progress.languages,
                highlightedLanguages: progress.updatedLanguages,
                isStreaming: true
            )
        } else if model.isLoading && model.result == nil {
            VStack(spacing: 0) {
                tableHeader
                FRDivider()
                LineCountSkeletonArea()
            }
        } else if let error = model.errorMessage {
            VStack(spacing: 12) {
                Spacer()
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 28))
                    .foregroundColor(FRTheme.danger)
                Text(error)
                    .font(.system(size: 13))
                    .foregroundColor(FRTheme.text)
                Button(NSLocalizedString("重试", comment: "")) { model.refresh() }
                    .buttonStyle(.frSecondary)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let result = model.result {
            if result.languages.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 28))
                        .foregroundColor(FRTheme.mute)
                    Text(NSLocalizedString("未找到可识别的代码文件", comment: ""))
                        .font(.system(size: 13))
                        .foregroundColor(FRTheme.mute)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                tableArea(
                    languages: result.languages,
                    highlightedLanguages: reduceMotion ? [] : model.finalSettlingLanguages,
                    isStreaming: false
                )
            }
        } else {
            VStack(spacing: 10) {
                Spacer()
                Image(systemName: "folder")
                    .font(.system(size: 32))
                    .foregroundColor(FRTheme.mute)
                Text(NSLocalizedString("请选择或拖入需要统计代码的目录或文件", comment: ""))
                    .font(.system(size: 13))
                    .foregroundColor(FRTheme.mute)
                Button(NSLocalizedString("选择…", comment: "")) {
                    chooseTarget()
                }
                .buttonStyle(.frPrimary)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - 数据表格

    private var tableHeader: some View {
        HStack(spacing: 8) {
            Text(NSLocalizedString("语言", comment: ""))
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(NSLocalizedString("文件", comment: ""))
                .frame(width: 55, alignment: .trailing)
            Text(NSLocalizedString("代码", comment: ""))
                .frame(width: 70, alignment: .trailing)
            Text(NSLocalizedString("注释", comment: ""))
                .frame(width: 60, alignment: .trailing)
            Text(NSLocalizedString("空白", comment: ""))
                .frame(width: 55, alignment: .trailing)
            Text(NSLocalizedString("总计", comment: ""))
                .frame(width: 75, alignment: .trailing)
        }
        .font(.system(size: 11.5, weight: .semibold))
        .foregroundColor(FRTheme.mute)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(FRTheme.card)
    }

    private func tableArea(
        languages: [LanguageStats],
        highlightedLanguages: Set<String>,
        isStreaming: Bool
    ) -> some View {
        let languageIDs = languages.map(\.id)
        return VStack(spacing: 0) {
            tableHeader
            FRDivider()

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(languages.enumerated()), id: \.element.id) { index, stat in
                        let framePosition = FRStreamRowFramePosition.resolve(
                            at: index,
                            ids: languageIDs,
                            highlighted: highlightedLanguages
                        )
                        HStack(spacing: 8) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(languageColor(for: stat.language))
                                    .frame(width: 8, height: 8)
                                Text(stat.language)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundColor(FRTheme.text)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            Text("\(stat.files)")
                                .frame(width: 55, alignment: .trailing)
                            Text("\(stat.code)")
                                .frame(width: 70, alignment: .trailing)
                                .foregroundColor(FRTheme.text)
                                .fontWeight(.medium)
                            Text("\(stat.comment)")
                                .frame(width: 60, alignment: .trailing)
                                .foregroundColor(FRTheme.mute)
                            Text("\(stat.blank)")
                                .frame(width: 55, alignment: .trailing)
                                .foregroundColor(FRTheme.mute)
                            Text("\(stat.total)")
                                .frame(width: 75, alignment: .trailing)
                                .foregroundColor(FRTheme.text)
                        }
                        .font(.system(size: 12, design: .monospaced))
                        .monospacedDigit()
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                        .frStreamRowFrame(
                            position: framePosition,
                            dashed: isStreaming,
                            dividerLeading: 30,
                            colorScheme: colorScheme,
                            reduceMotion: reduceMotion
                        )

                        if framePosition != .top && framePosition != .middle {
                            FRDivider().opacity(0.5)
                        }
                    }
                }
                .animation(reduceMotion || !isStreaming ? nil : .easeOut(duration: 0.18), value: languageIDs)
            }
        }
    }

    // MARK: - 底部统计汇总

    private func footerSummary(
        languageCount: Int,
        totalFiles: Int,
        totalCode: Int,
        totalLines: Int,
        durationMs: Double?
    ) -> some View {
        HStack(spacing: 16) {
            Text(String(format: NSLocalizedString("语言：%d", comment: ""), languageCount))
            Text(String(format: NSLocalizedString("文件：%d", comment: ""), totalFiles))
            Text(String(format: NSLocalizedString("代码：%d 行", comment: ""), totalCode))
                .fontWeight(.semibold)
                .foregroundColor(FRTheme.text)
            Text(String(format: NSLocalizedString("总计：%d 行", comment: ""), totalLines))
            Spacer()
            if let durationMs {
                Text(String(format: "%.0f ms", durationMs))
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundColor(FRTheme.mute)
            } else {
                FRWorkingText(Text(NSLocalizedString("正在统计…", comment: "")))
                    .font(.system(size: 11.5, weight: .medium))
            }
        }
        .font(.system(size: 12))
        .monospacedDigit()
        .foregroundColor(FRTheme.mute)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(FRTheme.card)
    }

    private func chooseTarget() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = NSLocalizedString("选择", comment: "")
        FRTransientPanel.presentOpenPanel(panel, over: LineCountController.shared.activeWindow) {
            model.open(at: $0)
        }
    }

    private func languageColor(for language: String) -> Color {
        switch language {
        case "Swift": return .orange
        case "TypeScript", "TypeScript (TSX)": return .blue
        case "JavaScript", "JavaScript (JSX)": return .yellow
        case "Python": return .green
        case "Go": return .cyan
        case "Rust": return Color(red: 0.8, green: 0.3, blue: 0.1)
        case "C", "C++", "C/C++ Header": return .purple
        case "Objective-C", "Objective-C++": return .indigo
        case "Java", "Kotlin": return Color(red: 0.9, green: 0.4, blue: 0.2)
        case "HTML", "Vue": return Color(red: 0.9, green: 0.3, blue: 0.2)
        case "CSS", "SCSS", "Sass", "Less": return .pink
        case "Shell": return .gray
        case "JSON", "YAML", "TOML", "XML": return Color(red: 0.4, green: 0.7, blue: 0.5)
        case "Markdown": return .teal
        default: return FRTheme.mute
        }
    }
}

// MARK: - 轻量静态骨架占位

private struct LineCountSkeletonArea: View {
    @Environment(\.colorScheme) private var colorScheme
    private static let nameWidths: [CGFloat] = [74, 96, 62, 112, 82, 68]

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                ForEach(0..<Self.nameWidths.count, id: \.self) { idx in
                    let fill = FRTheme.mute.opacity(colorScheme == .dark ? 0.16 : 0.11)
                    let dim = FRTheme.mute.opacity(colorScheme == .dark ? 0.11 : 0.075)
                    HStack(spacing: 8) {
                        HStack(spacing: 6) {
                            Circle().fill(fill).frame(width: 8, height: 8)
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(fill)
                                .frame(width: Self.nameWidths[idx], height: 10)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        RoundedRectangle(cornerRadius: 3, style: .continuous).fill(dim).frame(width: 24, height: 9).frame(width: 55, alignment: .trailing)
                        RoundedRectangle(cornerRadius: 3, style: .continuous).fill(fill).frame(width: 40, height: 9).frame(width: 70, alignment: .trailing)
                        RoundedRectangle(cornerRadius: 3, style: .continuous).fill(dim).frame(width: 30, height: 9).frame(width: 60, alignment: .trailing)
                        RoundedRectangle(cornerRadius: 3, style: .continuous).fill(dim).frame(width: 28, height: 9).frame(width: 55, alignment: .trailing)
                        RoundedRectangle(cornerRadius: 3, style: .continuous).fill(fill).frame(width: 44, height: 9).frame(width: 75, alignment: .trailing)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    FRDivider().opacity(0.5)
                }
                Spacer(minLength: 0)
            }

            FRCursorStatusPill(text: NSLocalizedString("正在扫描并统计代码行数…", comment: ""))
                .offset(x: 20, y: -10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - 控制器

final class LineCountController: NSObject, NSWindowDelegate {
    static let shared = LineCountController()
    private var window: NSWindow?
    private var model: LineCountModel?
    var activeWindow: NSWindow? { window }

    private static let defaultSize = CGSize(width: 580, height: 440)
    private static let minimumSize = CGSize(width: 500, height: 360)

    func show(at url: URL? = nil, openedFromExternalApplication: Bool = true) {
        if window == nil {
            let model = LineCountModel()
            let window = FRTransientPanel(
                contentRect: NSRect(origin: .zero, size: Self.defaultSize),
                minSize: Self.minimumSize,
                autosaveKey: "lineCount")
            window.title = NSLocalizedString("代码行数统计", comment: "")
            window.delegate = self
            window.contentView = NSHostingView(rootView: LineCountView(model: model))
            self.model = model
            self.window = window
        }

        if let url {
            model?.open(at: url)
        }

        if let window {
            TransientWindowManager.shared.present(
                window, openedFromExternalApplication: openedFromExternalApplication)
        }
    }

    func windowWillClose(_ notification: Notification) {
        model?.cancel()
        model = nil
        window = nil
    }
}
