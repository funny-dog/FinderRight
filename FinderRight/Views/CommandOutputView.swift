import SwiftUI
import AppKit
import FinderRightKit

final class CommandExecution: ObservableObject {
    @Published var output = ""
    @Published var isRunning = true
    @Published var isStopping = false
    @Published var truncated = false
    @Published var status: Int32?
    @Published var error: String?
    @Published var cancelled = false
    let runner = DeveloperCommandRunner()

    func stop() {
        guard isRunning else { return }
        isStopping = true
        runner.cancel()
    }
}

struct CommandOutputView: View {
    @ObservedObject var execution: CommandExecution
    let directory: URL
    @AppStorage(FRThemeID.storageKey) private var themeRaw = FRThemeID.midnight.rawValue

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: directory.path)
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(FRTheme.mute)
                .textSelection(.enabled)
            CommandOutputTextView(text: execution.output)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(FRTheme.field))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(FRTheme.fieldBorder, lineWidth: 1))
            if execution.truncated {
                Text("仅显示最后 128 KiB 输出")
                    .font(.system(size: 12))
                    .foregroundColor(FRTheme.mute)
            }
            HStack(spacing: 10) {
                if execution.isRunning {
                    FRWorkingText(Text(LocalizedStringKey(execution.isStopping ? "正在停止…" : "正在运行…")))
                        .font(.system(size: 12, weight: .medium))
                } else if let error = execution.error {
                    Text(verbatim: error).foregroundColor(FRTheme.danger)
                } else if execution.cancelled {
                    Text("已停止")
                } else if let status = execution.status {
                    Text(String(format: NSLocalizedString("退出码：%d", comment: ""), status))
                        .foregroundColor(status == 0 ? FRTheme.okText : FRTheme.danger)
                }
                Spacer()
                Button("复制输出") {
                    NSPasteboard.general.clearContents()
                    if NSPasteboard.general.setString(execution.output, forType: .string) { ClipboardToast.showCopied() }
                }
                .buttonStyle(.frSecondary)
                .disabled(execution.output.isEmpty)
                if execution.isRunning {
                    Button("停止") { execution.stop() }
                        .buttonStyle(.frSecondary)
                        .disabled(execution.isStopping)
                }
            }
            .font(.system(size: 12))
        }
        .padding(18)
        .frame(minWidth: 520, minHeight: 300)
        .foregroundColor(FRTheme.text)
        .frWindowBackground()
        .id(themeRaw)
    }
}

/// 128 KiB 实时流式输出改用 NSTextView（开启非连续排版），避免 SwiftUI Text 重排卡顿主线程。
private struct CommandOutputTextView: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false

        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textColor = FRThemeID.current.palette.text.resolved(for: scrollView.effectiveAppearance)
        textView.textContainerInset = NSSize(width: 12, height: 12)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.layoutManager?.allowsNonContiguousLayout = true
        textView.string = text

        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        textView.textColor = FRThemeID.current.palette.text.resolved(for: scrollView.effectiveAppearance)
        guard textView.string != text else { return }
        let clipView = scrollView.contentView
        let docHeight = textView.bounds.height
        let wasAtBottom = docHeight <= clipView.bounds.height || (docHeight - clipView.bounds.maxY) <= 24
        textView.string = text
        if wasAtBottom {
            textView.scrollToEndOfDocument(nil)
        }
    }
}

/// 非静默命令由结果窗口持有任务（关窗停止）；静默命令在后台执行并在结束时轻提示。
final class CustomCommandController: NSObject, NSWindowDelegate {
    enum SilentOutcome: Equatable {
        case cancelled
        case success(String)
        case failure(String)
    }

    static let shared = CustomCommandController()
    private var windows: [UUID: (window: NSWindow, execution: CommandExecution)] = [:]
    private var silentExecutions: [UUID: CommandExecution] = [:]

    static func historyRecord(for command: DeveloperCommand, execution: CommandExecution, directory: URL) -> OperationRecord {
        if execution.cancelled {
            return OperationRecord(kind: .customCommand, subject: command.name, cancelled: true, location: directory)
        }
        if execution.error == nil, execution.status == 0 {
            return OperationRecord(kind: .customCommand, subject: command.name, location: directory)
        }
        if let error = execution.error {
            return OperationRecord(kind: .customCommand, subject: command.name, failure: error, location: directory)
        }
        let status = execution.status ?? -1
        let failure: String
        if let summary = OperationRecord.summary(of: execution.output) {
            failure = String(format: NSLocalizedString("退出码 %d\n%@", comment: ""), status, summary)
        } else {
            failure = String(format: NSLocalizedString("退出码 %d", comment: ""), status)
        }
        return OperationRecord(kind: .customCommand, subject: command.name, failure: failure, location: directory)
    }

    static func silentOutcome(for command: DeveloperCommand, execution: CommandExecution) -> SilentOutcome {
        if execution.cancelled { return .cancelled }
        if execution.error == nil, execution.status == 0 {
            return .success(String(format: NSLocalizedString("「%@」已完成", comment: ""), command.name))
        }
        if execution.error == nil, let status = execution.status {
            return .failure(String(format: NSLocalizedString("「%@」执行失败（退出码 %d）", comment: ""), command.name, status))
        }
        return .failure(String(format: NSLocalizedString("「%@」执行失败", comment: ""), command.name))
    }

    func run(_ command: DeveloperCommand, items: [URL], directory: URL) {
        SharedConfig.shared.reload()
        guard SharedConfig.shared.developerCommand(id: command.id) == command else {
            ClipboardToast.show(message: NSLocalizedString("命令不存在或已关闭", comment: ""), style: .failure)
            return
        }
        let execution = CommandExecution()
        let taskId = UUID()
        if command.isSilent {
            silentExecutions[taskId] = execution
        }
        guard FinderRightService.runGuarded(on: .global(qos: .userInitiated), work: {
            do {
                let result = try execution.runner.run(script: command.script, items: items, directory: directory) { output, truncated in
                    guard !command.isSilent else { return }
                    DispatchQueue.main.async {
                        execution.output = output
                        execution.truncated = truncated
                    }
                }
                DispatchQueue.main.async {
                    execution.output = result.output
                    execution.truncated = result.truncated
                    execution.status = result.status
                    execution.cancelled = result.cancelled
                    execution.isRunning = false
                    RecentOperations.shared.record(Self.historyRecord(for: command, execution: execution, directory: directory))
                    if command.isSilent {
                        self.finishSilent(taskId: taskId, command: command, execution: execution, directory: directory)
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    execution.error = error.localizedDescription
                    execution.isRunning = false
                    RecentOperations.shared.record(Self.historyRecord(for: command, execution: execution, directory: directory))
                    if command.isSilent {
                        self.finishSilent(taskId: taskId, command: command, execution: execution, directory: directory)
                    }
                }
            }
        }) else {
            silentExecutions.removeValue(forKey: taskId)
            FinderRightService.reportExitInProgress()
            return
        }

        if !command.isSilent {
            presentWindow(title: command.name, execution: execution, directory: directory)
        }
    }

    private func finishSilent(taskId: UUID, command: DeveloperCommand, execution: CommandExecution, directory: URL) {
        silentExecutions.removeValue(forKey: taskId)
        switch Self.silentOutcome(for: command, execution: execution) {
        case .cancelled:
            break
        case .success(let message):
            ClipboardToast.show(message: message, style: .success)
        case .failure(let message):
            ClipboardToast.show(
                message: message,
                style: .failure,
                actionTitle: NSLocalizedString("查看输出", comment: "")
            ) { [weak self] in
                self?.presentWindow(title: command.name, execution: execution, directory: directory)
            }
        }
    }

    private func presentWindow(title: String, execution: CommandExecution, directory: URL) {
        let window = FRTransientPanel(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 450),
            minSize: CGSize(width: 540, height: 340))
        window.title = title
        window.delegate = self
        window.contentView = NSHostingView(rootView: CommandOutputView(execution: execution, directory: directory))
        windows[UUID()] = (window, execution)
        window.center()
        TransientWindowManager.shared.present(window)
    }

    func cancelAll() {
        for entry in windows.values { entry.execution.stop() }
        for execution in silentExecutions.values { execution.stop() }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let id = windows.first(where: { $0.value.window === window })?.key else { return }
        windows[id]?.execution.stop()
        windows.removeValue(forKey: id)
    }
}
