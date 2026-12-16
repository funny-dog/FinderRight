import Foundation
import FinderRightKit

/// 快速搜索动作执行结果：明确区分完成、已受理（后台继续）、等待用户确认与失败，
/// 不依赖解析本地化消息判断状态，避免提前报成功或重复 Toast。
enum QuickSearchExecutionOutcome: Equatable {
    case succeeded(actionTitle: String, handsOffFocus: Bool)
    case accepted(actionTitle: String, handsOffFocus: Bool)
    case awaitingConfirmation(actionTitle: String)
    case failed(message: String)
}

/// 统一执行快速搜索动作（访达上下文入口与结果入口共用）。
/// 持有长生命周期 `FinderRightService`，面板关闭后后台任务、历史与撤销登记仍继续完成。
final class QuickSearchActionExecutor {

    static let sharedService = FinderRightService()

    private let config: SharedConfig
    private let workQueue: DispatchQueue
    private let snapshotProvider: () -> QuickSearchActionSnapshot
    private let terminalBundleIdProvider: () -> String
    private let isAccessibilityTrusted: () -> Bool
    private let requestHandler: (IPCRequest) -> IPCResponse

    init(
        config: SharedConfig = .shared,
        workQueue: DispatchQueue = DispatchQueue(label: "com.finderright.app.quickSearch.action", qos: .userInitiated),
        snapshotProvider: (() -> QuickSearchActionSnapshot)? = nil,
        terminalBundleIdProvider: (() -> String)? = nil,
        isAccessibilityTrusted: @escaping () -> Bool = {
            FinderShortcutInterceptor.isAccessibilityTrustedSilently()
        },
        requestHandler: ((IPCRequest) -> IPCResponse)? = nil
    ) {
        self.config = config
        self.workQueue = workQueue
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.snapshotProvider = snapshotProvider ?? {
            let undoTitle: String?
            if let state = UndoMenuState.read(), state.showsInContextMenu {
                undoTitle = UndoText.menuTitle(for: state, localize: { NSLocalizedString($0, comment: "undo") })
            } else {
                undoTitle = nil
            }
            let cutCount = FinderRightService.pendingCutPaths().count
            return QuickSearchActionSnapshot.current(
                config: config,
                undoTitle: undoTitle,
                cutQueueCount: cutCount
            )
        }
        self.terminalBundleIdProvider = terminalBundleIdProvider ?? {
            config.reload()
            return TerminalCatalog.resolvedDefault(preferred: config.preferredTerminal)
        }
        self.requestHandler = requestHandler ?? { req in
            Self.sharedService.handle(req)
        }
    }

    /// 在后台队列拉取最新配置与动态状态快照，避免阻塞主线程与按键事件。
    func loadSnapshot(completion: @escaping (QuickSearchActionSnapshot) -> Void) {
        performOnWorkQueue({ $0 }, completion: completion)
    }

    /// 在后台队列拉取快照并执行纯/磁盘计算后回传主线程。
    func performOnWorkQueue<T>(
        _ work: @escaping (QuickSearchActionSnapshot) -> T,
        completion: @escaping (T) -> Void
    ) {
        workQueue.async { [snapshotProvider] in
            let snapshot = snapshotProvider()
            let output = work(snapshot)
            DispatchQueue.main.async {
                completion(output)
            }
        }
    }

    /// 同步获取当前快照（仅供后台队列或测试使用）。
    func currentSnapshot() -> QuickSearchActionSnapshot {
        snapshotProvider()
    }

    /// 执行前在后台队列重新校验磁盘目标、最新配置与选项有效性，再逐条提交真实 `IPCRequest`。
    func execute(
        actionId: String,
        optionId: String?,
        context: QuickSearchActionContext,
        completion: @escaping (QuickSearchExecutionOutcome) -> Void
    ) {
        workQueue.async { [weak self] in
            guard let self else { return }
            let outcome = self.performSynchronously(actionId: actionId, optionId: optionId, context: context)
            DispatchQueue.main.async {
                completion(outcome)
            }
        }
    }

    private func performSynchronously(
        actionId: String,
        optionId: String?,
        context: QuickSearchActionContext
    ) -> QuickSearchExecutionOutcome {
        config.reload()
        let refreshedContext = context.refreshed(textMaxBytes: config.copyFileContentMaxBytes)
        if context.hasItems && !refreshedContext.allPresent {
            return .failed(message: NSLocalizedString("目标文件已不存在或已被移动", comment: ""))
        }
        if context.source == .finderDirectory && !refreshedContext.hasItems && refreshedContext.container == nil {
            return .failed(message: NSLocalizedString("目标目录已不可用", comment: ""))
        }

        let snapshot = snapshotProvider()
        let terminalBundleId = terminalBundleIdProvider()
        let planResult = QuickSearchActionCatalog.plan(
            actionId: actionId,
            optionId: optionId,
            context: refreshedContext,
            snapshot: snapshot,
            terminalBundleId: terminalBundleId
        )

        let plan: QuickSearchActionPlan
        switch planResult {
        case .success(let planned):
            plan = planned
        case .failure(.unavailable):
            return .failed(message: NSLocalizedString("该动作当前不可用，可能已关闭或目标已变化", comment: ""))
        case .failure(.optionRequired):
            return .failed(message: NSLocalizedString("请先选择一个选项", comment: ""))
        case .failure(.optionUnavailable):
            return .failed(message: NSLocalizedString("所选选项已不可用，请重新选择", comment: ""))
        }

        let localizedTitle = NSLocalizedString(plan.definition.titleKey, comment: "")
        let awaitingToggleConfirm = (plan.actionId == QuickSearchActionID.toggleHidden) && !isAccessibilityTrusted()
        let ipcRequests = plan.ipcRequests()

        var succeeded = 0
        var firstError: String?
        for req in ipcRequests {
            let response = requestHandler(req)
            if response.success {
                succeeded += 1
            } else if firstError == nil {
                firstError = response.message ?? NSLocalizedString("操作未能完成", comment: "")
            }
        }

        let failedCount = ipcRequests.count - succeeded
        if failedCount > 0 {
            let reason = firstError ?? NSLocalizedString("操作未能完成", comment: "")
            if succeeded > 0 {
                let partial = String(
                    format: NSLocalizedString("已受理 %d 项，%d 项失败：%@", comment: ""),
                    succeeded,
                    failedCount,
                    reason
                )
                return .failed(message: partial)
            }
            return .failed(message: reason)
        }

        if awaitingToggleConfirm {
            return .awaitingConfirmation(actionTitle: localizedTitle)
        }

        let handsOffFocus = plan.definition.handsOffFocus || plan.actionId == QuickSearchActionID.newFile
        if plan.actionId == QuickSearchActionID.toggleHidden {
            return .succeeded(actionTitle: localizedTitle, handsOffFocus: false)
        }
        switch plan.definition.completion {
        case .accepted:
            return .accepted(actionTitle: localizedTitle, handsOffFocus: handsOffFocus)
        case .done:
            return .succeeded(actionTitle: localizedTitle, handsOffFocus: handsOffFocus)
        }
    }
}
