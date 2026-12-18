import Foundation
import Combine
import FinderRightKit

private func L(_ key: String) -> String { NSLocalizedString(key, comment: "transfer") }

/// 单批「移动到 / 复制到常用目录」或「解压」在当前会话中的进度、结果与撤销状态。
struct TransferBatchTask: Identifiable, Equatable {
    enum Operation: Equatable {
        case move
        case copy
        case decompress

        init(_ mode: FileTransferCheck.Mode) {
            switch mode {
            case .move: self = .move
            case .copy: self = .copy
            }
        }

        var transferMode: FileTransferCheck.Mode? {
            switch self {
            case .move: return .move
            case .copy: return .copy
            case .decompress: return nil
            }
        }

        var recordKind: OperationRecord.Kind {
            switch self {
            case .move: return .move
            case .copy: return .copy
            case .decompress: return .decompress
            }
        }
    }

    enum Phase: Equatable {
        case queued
        case running
        case cancelling
        case completed
        case partialFailure
        case failed
        case cancelled

        var isActive: Bool {
            switch self {
            case .queued, .running, .cancelling: return true
            case .completed, .partialFailure, .failed, .cancelled: return false
            }
        }
    }

    enum UndoState: Equatable {
        case none
        case available(count: Int)
        case undoing
        case undone(summary: String)
        case partiallyUndone(summary: String)
        case undoFailed(summary: String)
        case replacedOrUnavailable
    }

    let id: UUID
    let operation: Operation
    let destination: URL
    let sourcePaths: [String]
    let subject: String
    let createdAt: Date

    var phase: Phase
    var processedCount: Int
    var totalCount: Int
    var completedCount: Int
    var failedCount: Int
    var skippedCount: Int
    var cancelledCount: Int
    var notStartedCount: Int
    var currentIndex: Int?
    var currentSourcePath: String?
    var currentItemBytes: FileTransferByteProgress?
    var waitingForPassword: Bool
    var decompressCancellationReason: ArchiveExtractor.CancellationReason?
    var itemResults: [FileTransferItemResult]
    var undoableCount: Int
    var fingerprintFailedCount: Int
    var undoState: UndoState
    var cancelHint: String?
    var errorMessage: String?
    var operationRecordId: UUID?
    var finishedAt: Date?

    init(
        id: UUID,
        operation: Operation,
        destination: URL,
        sourcePaths: [String],
        subject: String,
        createdAt: Date,
        phase: Phase,
        processedCount: Int,
        totalCount: Int,
        completedCount: Int,
        failedCount: Int,
        skippedCount: Int,
        cancelledCount: Int = 0,
        notStartedCount: Int,
        currentIndex: Int?,
        currentSourcePath: String?,
        currentItemBytes: FileTransferByteProgress? = nil,
        waitingForPassword: Bool = false,
        decompressCancellationReason: ArchiveExtractor.CancellationReason? = nil,
        itemResults: [FileTransferItemResult],
        undoableCount: Int,
        fingerprintFailedCount: Int,
        undoState: UndoState,
        cancelHint: String?,
        errorMessage: String?,
        operationRecordId: UUID?,
        finishedAt: Date?
    ) {
        self.id = id
        self.operation = operation
        self.destination = destination
        self.sourcePaths = sourcePaths
        self.subject = subject
        self.createdAt = createdAt
        self.phase = phase
        self.processedCount = processedCount
        self.totalCount = totalCount
        self.completedCount = completedCount
        self.failedCount = failedCount
        self.skippedCount = skippedCount
        self.cancelledCount = cancelledCount
        self.notStartedCount = notStartedCount
        self.currentIndex = currentIndex
        self.currentSourcePath = currentSourcePath
        self.currentItemBytes = currentItemBytes
        self.waitingForPassword = waitingForPassword
        self.decompressCancellationReason = decompressCancellationReason
        self.itemResults = itemResults
        self.undoableCount = undoableCount
        self.fingerprintFailedCount = fingerprintFailedCount
        self.undoState = undoState
        self.cancelHint = cancelHint
        self.errorMessage = errorMessage
        self.operationRecordId = operationRecordId
        self.finishedAt = finishedAt
    }

    init(
        id: UUID,
        mode: FileTransferCheck.Mode,
        destination: URL,
        sourcePaths: [String],
        subject: String,
        createdAt: Date,
        phase: Phase,
        processedCount: Int,
        totalCount: Int,
        completedCount: Int,
        failedCount: Int,
        skippedCount: Int,
        cancelledCount: Int = 0,
        notStartedCount: Int,
        currentIndex: Int?,
        currentSourcePath: String?,
        currentItemBytes: FileTransferByteProgress? = nil,
        itemResults: [FileTransferItemResult],
        undoableCount: Int,
        fingerprintFailedCount: Int,
        undoState: UndoState,
        cancelHint: String?,
        errorMessage: String?,
        operationRecordId: UUID?,
        finishedAt: Date?
    ) {
        self.init(
            id: id,
            operation: Operation(mode),
            destination: destination,
            sourcePaths: sourcePaths,
            subject: subject,
            createdAt: createdAt,
            phase: phase,
            processedCount: processedCount,
            totalCount: totalCount,
            completedCount: completedCount,
            failedCount: failedCount,
            skippedCount: skippedCount,
            cancelledCount: cancelledCount,
            notStartedCount: notStartedCount,
            currentIndex: currentIndex,
            currentSourcePath: currentSourcePath,
            currentItemBytes: currentItemBytes,
            waitingForPassword: false,
            decompressCancellationReason: nil,
            itemResults: itemResults,
            undoableCount: undoableCount,
            fingerprintFailedCount: fingerprintFailedCount,
            undoState: undoState,
            cancelHint: cancelHint,
            errorMessage: errorMessage,
            operationRecordId: operationRecordId,
            finishedAt: finishedAt
        )
    }

    var mode: FileTransferCheck.Mode {
        operation.transferMode ?? .copy
    }

    var isDecompress: Bool {
        operation == .decompress
    }

    var isLastItemRunning: Bool {
        guard phase == .running || phase == .cancelling,
              totalCount > 0,
              let currentIndex else {
            return false
        }
        return currentIndex + 1 >= totalCount
    }

    var canRequestCancel: Bool {
        switch phase {
        case .queued:
            return true
        case .running:
            // 单大文件与最后一项均支持中途取消；仅加密压缩包等待密码输入时由密码窗口本身处理取消。
            return !waitingForPassword
        case .cancelling, .completed, .partialFailure, .failed, .cancelled:
            return false
        }
    }

    var currentItemName: String? {
        currentSourcePath.map { URL(fileURLWithPath: $0).lastPathComponent }
    }

    var destinationName: String {
        destination.lastPathComponent
    }
}

/// 批量移动 / 复制与压缩包解压任务调度器及会话内状态中心。
///
/// - 取消状态由独立 `stateLock` 实时读写，绝不排在忙碌的 `transferQueue` / `archiveQueue` 后方；
/// - 排队中的任务取消后直接终结（零磁盘写入），队列轮到时直接跳过；
/// - 运行中的单大文件复制、跨卷移动或压缩包解压均支持中途取消并清理半成品/暂存目录；
/// - 进度回调按轻量时间窗节流，终态直通主线程并按批次 ID 精确更新，跨批次不串台；
/// - 撤销按钮严格绑定批次 ID，在 `UndoCenter` 锁内原子校验后领取。
final class TransferBatchManager: ObservableObject {

    static let shared = TransferBatchManager()

    @Published private(set) var tasks: [TransferBatchTask] = []
    @Published var selectedTaskId: UUID? {
        didSet {
            withStateLock {
                mirroredSelectedTaskId = selectedTaskId
            }
        }
    }

    private struct ControlEntry {
        enum Lifecycle {
            case queued
            case running
            case finalized
        }

        let operation: TransferBatchTask.Operation
        let destination: URL
        let sourcePaths: [String]
        let subject: String
        let initialTask: TransferBatchTask
        var lifecycle: Lifecycle
        var cancelRequested: Bool
        var waitingForPassword: Bool
        var processedCount: Int
        var totalCount: Int
        var currentIndex: Int?
        var lastProgressEmitUptime: TimeInterval
        var recordId: UUID?
        var revealWorkItem: DispatchWorkItem?
        var cancellationToken: ProcessCancellationToken?
        var decompressCancellationReason: ArchiveExtractor.CancellationReason?
    }

    private let transferQueue: DispatchQueue
    private let archiveQueue: DispatchQueue
    private let undoCenter: UndoCenter
    private let recentOperations: RecentOperations
    private let fileManager: FileManager
    private let scratchRegistry: ScratchDirectoryRegistry
    private let chunkSize: Int
    private let forceCrossVolumeMove: Bool
    private let revealDelay: TimeInterval
    private let progressThrottleInterval: TimeInterval
    private let maxRetainedFinishedTasks: Int
    private let runGuarded: (DispatchQueue, @escaping () -> Void) -> Bool
    private let runArchiveTool: ((ArchiveExtractor.ToolCommand, ProcessCancellationToken) throws -> ProcessRunner.Result)?
    private let captureFingerprint: (URL) -> FileFingerprint?
    private let finderSnapshotProvider: () -> FinderUndoSnapshot?
    private let scheduleRemovalCheck: () -> Void
    private let trashItem: (URL) throws -> Void
    private let onToast: (String, ClipboardToast.Style) -> Void
    private let onWarningToast: (String) -> Void
    private let logHandler: (String) -> Void

    /// 由进度面板控制器挂接，负责延迟弹出面板（自动展示不抢走用户当前有效选择）。
    var onAutoReveal: ((UUID) -> Void)?

    private let stateLock = NSLock()
    private var entries: [UUID: ControlEntry] = [:]
    private var recordToBatchId: [UUID: UUID] = [:]
    private var mirroredPanelVisible = false
    private var mirroredSelectedTaskId: UUID?
    private var undoObserver: NSObjectProtocol?

    init(
        transferQueue: DispatchQueue = FinderRightService.transferQueue,
        archiveQueue: DispatchQueue = FinderRightService.archiveQueue,
        undoCenter: UndoCenter = .shared,
        recentOperations: RecentOperations = .shared,
        fileManager: FileManager = .default,
        scratchRegistry: ScratchDirectoryRegistry = ScratchDirectoryRegistry(),
        chunkSize: Int = FileTransferExecutor.defaultChunkSize,
        forceCrossVolumeMove: Bool = false,
        revealDelay: TimeInterval = 0.35,
        progressThrottleInterval: TimeInterval = 0.08,
        maxRetainedFinishedTasks: Int = 20,
        runGuarded: @escaping (DispatchQueue, @escaping () -> Void) -> Bool = { queue, work in
            FinderRightService.runGuarded(on: queue, work: work)
        },
        runArchiveTool: ((ArchiveExtractor.ToolCommand, ProcessCancellationToken) throws -> ProcessRunner.Result)? = nil,
        captureFingerprint: @escaping (URL) -> FileFingerprint? = FileFingerprint.capture,
        finderSnapshotProvider: @escaping () -> FinderUndoSnapshot? = { FinderUndoMenu.snapshot() },
        scheduleRemovalCheck: @escaping () -> Void = { FinderRightService.scheduleRemovalCheck() },
        trashItem: @escaping (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) },
        onToast: @escaping (String, ClipboardToast.Style) -> Void = { ClipboardToast.show(message: $0, style: $1) },
        onWarningToast: @escaping (String) -> Void = { ClipboardToast.showCopied(message: $0, isWarning: true) },
        logHandler: @escaping (String) -> Void = { NSLog("[TransferBatchManager] %@", LogRedaction.redactPaths($0)) }
    ) {
        self.transferQueue = transferQueue
        self.archiveQueue = archiveQueue
        self.undoCenter = undoCenter
        self.recentOperations = recentOperations
        self.fileManager = fileManager
        self.scratchRegistry = scratchRegistry
        self.chunkSize = chunkSize
        self.forceCrossVolumeMove = forceCrossVolumeMove
        self.revealDelay = revealDelay
        self.progressThrottleInterval = progressThrottleInterval
        self.maxRetainedFinishedTasks = maxRetainedFinishedTasks
        self.runGuarded = runGuarded
        self.runArchiveTool = runArchiveTool
        self.captureFingerprint = captureFingerprint
        self.finderSnapshotProvider = finderSnapshotProvider
        self.scheduleRemovalCheck = scheduleRemovalCheck
        self.trashItem = trashItem
        self.onToast = onToast
        self.onWarningToast = onWarningToast
        self.logHandler = logHandler

        undoObserver = NotificationCenter.default.addObserver(
            forName: UndoCenter.didChangeNotification,
            object: undoCenter,
            queue: .main
        ) { [weak self] _ in
            self?.syncUndoAvailabilityFromCenter()
        }
    }

    deinit {
        if let undoObserver {
            NotificationCenter.default.removeObserver(undoObserver)
        }
    }

    // MARK: - 查询辅助

    var hasActiveTasks: Bool {
        tasks.contains(where: { $0.phase.isActive })
    }

    var activeTaskCount: Int {
        tasks.filter { $0.phase.isActive }.count
    }

    var hasAnyTasks: Bool {
        !tasks.isEmpty
    }

    /// 面板当前选中的有效任务；与视图、取消按钮和 Esc 共用单一真相源，无效 ID 绝不悄悄回退到其他任务。
    var selectedTask: TransferBatchTask? {
        guard let id = selectedTaskId else { return nil }
        return tasks.first(where: { $0.id == id })
    }

    func task(for batchId: UUID) -> TransferBatchTask? {
        tasks.first(where: { $0.id == batchId })
    }

    /// 由进度面板控制器在主线程显式同步窗口可见性，避免后台线程直接读取 AppKit 窗口属性。
    func setPanelVisible(_ visible: Bool) {
        withStateLock {
            mirroredPanelVisible = visible
        }
    }

    /// 面板可见性（线程安全镜像，不访问 AppKit）。
    var isPanelCurrentlyVisible: Bool {
        withStateLock { mirroredPanelVisible }
    }

    /// 自动延迟展示时的选中策略：
    /// 面板已可见且用户当前正查看某个有效批次（无论是否已完成）时，严格保留用户选择与筛选；
    /// 仅在面板不可见或当前选中无效时，才选中自动浮现的批次。
    func applySelectionForAutoReveal(_ batchId: UUID) {
        let currentValid = selectedTask != nil
        if isPanelCurrentlyVisible && currentValid {
            return
        }
        if tasks.contains(where: { $0.id == batchId }) {
            selectedTaskId = batchId
        } else if !currentValid {
            selectedTaskId = tasks.first?.id
        }
    }

    /// 用户主动打开面板（菜单栏 / Toast「查看详情」）时的选中策略：
    /// 显式指定 `batchId` 时直达该批次；未指定时保留已有有效选中，无效时回退到首条任务。
    func applySelectionForUserOpen(selecting batchId: UUID?) {
        if let batchId, tasks.contains(where: { $0.id == batchId }) {
            selectedTaskId = batchId
            return
        }
        if selectedTask == nil {
            selectedTaskId = tasks.first?.id
        }
    }

    /// 仅当进度面板当前可见、且用户当前正在查看的正是该记录对应的同一批次时抑制重复 Toast；
    /// 若面板不可见，或面板正展示批次 A 而批次 B 失败/取消，必须返回 false 以保留可见反馈。
    func shouldSuppressToast(for record: OperationRecord) -> Bool {
        withStateLock {
            guard mirroredPanelVisible,
                  let batchId = recordToBatchId[record.id],
                  let currentSelected = mirroredSelectedTaskId else {
                return false
            }
            return currentSelected == batchId
        }
    }

    /// 是否属于「加密压缩包密码输入框点取消」产生的取消记录：用户刚刚主动关闭密码框，无需再弹多余 Toast。
    func isPasswordPromptCancellation(for recordId: UUID) -> Bool {
        withStateLock {
            guard let batchId = recordToBatchId[recordId] else { return false }
            return entries[batchId]?.decompressCancellationReason == .passwordPrompt
        }
    }

    /// 供取消 / 失败 Toast 的「查看详情」按钮或菜单栏入口重新定位到指定任务。
    func batchId(for recordId: UUID) -> UUID? {
        withStateLock { recordToBatchId[recordId] }
    }

    // MARK: - 入队与执行（移动到 / 复制到常用目录）

    /// 提交一批移动或复制任务。若应用正在退出（`runGuarded` 拒绝），返回 nil 且不留下排队任务。
    @discardableResult
    func enqueue(
        sourcePaths: [String],
        destDir: URL,
        mode: FileTransferCheck.Mode
    ) -> UUID? {
        let batchId = UUID()
        let subject = FinderRightService.subject(forPaths: sourcePaths)
        let now = Date()

        let initialTask = TransferBatchTask(
            id: batchId,
            operation: .init(mode),
            destination: destDir,
            sourcePaths: sourcePaths,
            subject: subject,
            createdAt: now,
            phase: .queued,
            processedCount: 0,
            totalCount: sourcePaths.count,
            completedCount: 0,
            failedCount: 0,
            skippedCount: 0,
            cancelledCount: 0,
            notStartedCount: 0,
            currentIndex: nil,
            currentSourcePath: nil,
            currentItemBytes: nil,
            waitingForPassword: false,
            decompressCancellationReason: nil,
            itemResults: [],
            undoableCount: 0,
            fingerprintFailedCount: 0,
            undoState: .none,
            cancelHint: nil,
            errorMessage: nil,
            operationRecordId: nil,
            finishedAt: nil
        )

        withStateLock {
            entries[batchId] = ControlEntry(
                operation: .init(mode),
                destination: destDir,
                sourcePaths: sourcePaths,
                subject: subject,
                initialTask: initialTask,
                lifecycle: .queued,
                cancelRequested: false,
                waitingForPassword: false,
                processedCount: 0,
                totalCount: sourcePaths.count,
                currentIndex: nil,
                lastProgressEmitUptime: 0,
                recordId: nil,
                revealWorkItem: nil,
                cancellationToken: nil,
                decompressCancellationReason: nil
            )
        }

        let accepted = runGuarded(transferQueue) { [weak self] in
            self?.runTransferBatchOnQueue(batchId: batchId, mode: mode)
        }

        guard accepted else {
            withStateLock {
                entries.removeValue(forKey: batchId)
            }
            return nil
        }

        dispatchToMain { [weak self] in
            guard let self else { return }
            self.ensureTaskInsertedOnMain(initialTask)
            self.scheduleAutoReveal(for: batchId)
        }

        return batchId
    }

    // MARK: - 入队与执行（解压压缩包）

    /// 提交一个解压任务到 `archiveQueue`，支持实时取消子进程、清理暂存目录与进度面板展示。
    @discardableResult
    func enqueueDecompress(
        archiveURL: URL,
        askPassword: ((String, Bool) -> String?)? = nil,
        onRevealOutput: ((URL) -> Void)? = nil
    ) -> UUID? {
        let batchId = UUID()
        let destDir = archiveURL.deletingLastPathComponent()
        let subject = archiveURL.lastPathComponent
        let now = Date()
        let token = ProcessCancellationToken()

        let initialTask = TransferBatchTask(
            id: batchId,
            operation: .decompress,
            destination: destDir,
            sourcePaths: [archiveURL.path],
            subject: subject,
            createdAt: now,
            phase: .queued,
            processedCount: 0,
            totalCount: 1,
            completedCount: 0,
            failedCount: 0,
            skippedCount: 0,
            cancelledCount: 0,
            notStartedCount: 0,
            currentIndex: nil,
            currentSourcePath: archiveURL.path,
            currentItemBytes: nil,
            waitingForPassword: false,
            decompressCancellationReason: nil,
            itemResults: [],
            undoableCount: 0,
            fingerprintFailedCount: 0,
            undoState: .none,
            cancelHint: nil,
            errorMessage: nil,
            operationRecordId: nil,
            finishedAt: nil
        )

        withStateLock {
            entries[batchId] = ControlEntry(
                operation: .decompress,
                destination: destDir,
                sourcePaths: [archiveURL.path],
                subject: subject,
                initialTask: initialTask,
                lifecycle: .queued,
                cancelRequested: false,
                waitingForPassword: false,
                processedCount: 0,
                totalCount: 1,
                currentIndex: nil,
                lastProgressEmitUptime: 0,
                recordId: nil,
                revealWorkItem: nil,
                cancellationToken: token,
                decompressCancellationReason: nil
            )
        }

        let accepted = runGuarded(archiveQueue) { [weak self] in
            self?.runDecompressOnQueue(
                batchId: batchId,
                archiveURL: archiveURL,
                token: token,
                askPassword: askPassword,
                onRevealOutput: onRevealOutput
            )
        }

        guard accepted else {
            withStateLock {
                entries.removeValue(forKey: batchId)
            }
            return nil
        }

        dispatchToMain { [weak self] in
            guard let self else { return }
            self.ensureTaskInsertedOnMain(initialTask)
            self.scheduleAutoReveal(for: batchId)
        }

        return batchId
    }

    // MARK: - 实时取消（不排在工作队列后面）

    /// 请求取消指定任务。
    /// - 排队中：立即终结为已取消（全部未开始，零磁盘写入）；
    /// - 运行中：立即置取消标志；解压任务立刻终止子进程，传输任务在当前分块边界立刻中止并清理未完成文件；
    /// - 已终结、正在等待加密包密码或已请求取消：幂等无副作用，绝不将已完成任务改为已取消。
    @discardableResult
    func requestCancel(batchId: UUID) -> Bool {
        enum Action {
            case ignore
            case cancelQueued(ControlEntry)
            case markCancelling(operation: TransferBatchTask.Operation, token: ProcessCancellationToken?)
        }

        let action: Action = withStateLock {
            guard var entry = entries[batchId] else { return .ignore }
            switch entry.lifecycle {
            case .finalized:
                return .ignore
            case .queued:
                entry.lifecycle = .finalized
                entry.cancelRequested = true
                entry.revealWorkItem?.cancel()
                entry.revealWorkItem = nil
                if entry.operation == .decompress {
                    entry.decompressCancellationReason = .userInterrupted
                }
                entries[batchId] = entry
                return .cancelQueued(entry)
            case .running:
                if entry.cancelRequested || entry.waitingForPassword {
                    return .ignore
                }
                entry.cancelRequested = true
                entries[batchId] = entry
                return .markCancelling(operation: entry.operation, token: entry.cancellationToken)
            }
        }

        switch action {
        case .ignore:
            return false

        case .cancelQueued(let entry):
            entry.cancellationToken?.cancel()
            let result = FileTransferBatchResult.cancelledBeforeStart(sourcePaths: entry.sourcePaths)
            let kind = entry.operation.recordKind
            let note: String?
            if let mode = entry.operation.transferMode {
                note = OperationHistoryPresentation.transferBatchNote(mode: mode, result: result)
            } else {
                note = L("排队中已取消，未开始解压")
            }
            let record = OperationRecord(
                kind: kind,
                subject: entry.subject,
                failure: nil,
                results: [],
                cancelled: true,
                location: entry.destination,
                note: note
            )
            withStateLock {
                entries[batchId]?.recordId = record.id
                recordToBatchId[record.id] = batchId
            }
            recentOperations.record(record)
            logHandler("task(\(kind.rawValue)) cancelled while queued: \(entry.sourcePaths.count) notStarted")

            dispatchToMain { [weak self] in
                self?.applyTerminalState(
                    batchId: batchId,
                    phase: .cancelled,
                    result: result,
                    errorMessage: nil,
                    recordId: record.id,
                    decompressCancellationReason: entry.decompressCancellationReason
                )
            }
            return true

        case .markCancelling(let operation, let token):
            token?.cancel()
            let hint = operation == .decompress
                ? L("正在停止解压并清理临时文件…")
                : L("正在停止传输并清理未完成文件…")
            let initial = withStateLock { entries[batchId]?.initialTask }
            dispatchToMain { [weak self] in
                guard let self else { return }
                if let initial {
                    self.ensureTaskInsertedOnMain(initial)
                }
                guard let index = self.tasks.firstIndex(where: { $0.id == batchId }),
                      self.tasks[index].phase.isActive else { return }
                self.tasks[index].phase = .cancelling
                self.tasks[index].cancelHint = hint
            }
            return true
        }
    }

    // MARK: - 批次锁定撤销

    /// 撤销指定批次：严格按 `batchId` 在 `UndoCenter` 锁内原子校验并领取，绝不误撤销其他批次。
    func undoBatch(batchId: UUID, completion: ((UndoOutcome?) -> Void)? = nil) {
        switch undoCenter.beginUndo(matchingBatchId: batchId) {
        case .alreadyUndoing:
            onWarningToast(L("正在执行撤销，请稍候"))
            completion?(nil)
            return

        case .unavailable:
            dispatchToMain { [weak self] in
                guard let self, let index = self.tasks.firstIndex(where: { $0.id == batchId }) else { return }
                if case .available = self.tasks[index].undoState {
                    self.tasks[index].undoState = .replacedOrUnavailable
                }
            }
            onToast(L("该批操作的撤销已失效或已被后续操作替换"), .failure)
            completion?(nil)
            return

        case .claimed(let record):
            dispatchToMain { [weak self] in
                guard let self, let index = self.tasks.firstIndex(where: { $0.id == batchId }) else { return }
                self.tasks[index].undoState = .undoing
            }

            let center = undoCenter
            let accepted = runGuarded(transferQueue) { [weak self] in
                defer {
                    center.endUndo()
                }
                guard let self else { return }
                let outcome = FinderRightService.executeUndoRecord(
                    record,
                    fileManager: self.fileManager,
                    recentOperations: self.recentOperations,
                    trash: self.trashItem,
                    onToast: self.onToast,
                    logHandler: self.logHandler
                )
                let summary = UndoText.feedback(for: record, outcome: outcome, localize: L)
                let newState: TransferBatchTask.UndoState
                switch outcome.status {
                case .success:
                    newState = .undone(summary: summary)
                case .partial:
                    newState = .partiallyUndone(summary: summary)
                case .failure:
                    newState = .undoFailed(summary: summary)
                }
                self.dispatchToMain { [weak self] in
                    guard let self, let index = self.tasks.firstIndex(where: { $0.id == batchId }) else { return }
                    self.tasks[index].undoState = newState
                    completion?(outcome)
                }
            }

            if !accepted {
                undoCenter.abortUndoStart(restoring: record)
                dispatchToMain { [weak self] in
                    self?.syncUndoAvailabilityFromCenter()
                    completion?(nil)
                }
                onToast(L("FinderRight 正在退出，请稍后重试"), .failure)
            }
        }
    }

    // MARK: - 清理会话已结束任务

    /// 面板聚焦按 Esc 时的唯一决策：仅当存在显式选中的有效任务且支持取消时取消该任务；
    /// 无效 ID 或已清空时绝不悄悄转移去取消其他任务，返回 false 供面板仅执行隐藏。
    @discardableResult
    func cancelSelectedTaskOnEscape() -> Bool {
        guard let task = selectedTask, task.canRequestCancel else {
            return false
        }
        return requestCancel(batchId: task.id)
    }

    /// 清理会话已结束任务
    func clearFinishedTasks() {
        dispatchToMain { [weak self] in
            guard let self else { return }
            let removedIds = Set(self.tasks.filter { !$0.phase.isActive && $0.undoState != .undoing }.map(\.id))
            self.tasks.removeAll { removedIds.contains($0.id) }
            // 当前查看的批次被清理后直接清空选择，绝不悄悄把选择和 Esc 转移到另一个活动任务上
            self.cleanupRemovedTasks(removedIds)
        }
    }

    private func cleanupRemovedTasks(_ removedIds: Set<UUID>) {
        guard !removedIds.isEmpty else { return }
        if let selected = selectedTaskId, !tasks.contains(where: { $0.id == selected }) {
            selectedTaskId = nil
        }
        withStateLock {
            for id in removedIds {
                if let recordId = entries[id]?.recordId {
                    recordToBatchId.removeValue(forKey: recordId)
                }
                entries.removeValue(forKey: id)
            }
        }
    }

    // MARK: - 后台执行主逻辑（移动 / 复制）

    private func runTransferBatchOnQueue(batchId: UUID, mode: FileTransferCheck.Mode) {
        let entry: ControlEntry? = withStateLock {
            guard var existing = entries[batchId], existing.lifecycle == .queued else {
                return nil
            }
            existing.lifecycle = .running
            entries[batchId] = existing
            return existing
        }
        guard let entry else { return }

        dispatchToMain { [weak self] in
            guard let self else { return }
            self.ensureTaskInsertedOnMain(entry.initialTask)
            guard let index = self.tasks.firstIndex(where: { $0.id == batchId }),
                  self.tasks[index].phase == .queued else { return }
            self.tasks[index].phase = .running
        }

        let kind: OperationRecord.Kind = mode == .move ? .move : .copy
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: entry.destination.path, isDirectory: &isDir), isDir.boolValue else {
            let failureText = String(format: L("常用目录不存在：%@"), entry.destination.path)
            let failedResults = entry.sourcePaths.map {
                FileTransferItemResult(sourcePath: $0, outcome: .failed(reason: failureText, isMissing: false))
            }
            var failedBatch = FileTransferBatchResult()
            failedBatch.failed = entry.sourcePaths.count
            failedBatch.firstError = failureText
            failedBatch.itemResults = failedResults
            let record = OperationRecord(
                kind: kind,
                subject: entry.subject,
                failure: failureText,
                results: [],
                cancelled: false,
                location: entry.destination
            )
            markFinalized(batchId: batchId, recordId: record.id)
            recentOperations.record(record)
            dispatchToMain { [weak self] in
                self?.applyTerminalState(
                    batchId: batchId,
                    phase: .failed,
                    result: failedBatch,
                    errorMessage: failureText,
                    recordId: record.id
                )
            }
            return
        }

        let result = FileTransferBatch.execute(
            sourcePaths: entry.sourcePaths,
            destDir: entry.destination,
            mode: mode,
            missingSourceMessage: L("源文件不存在"),
            destinationInsideSourceMessage: L("不能放进它自身内部"),
            fileManager: fileManager,
            chunkSize: chunkSize,
            scratchRegistry: scratchRegistry,
            forceCrossVolumeMove: forceCrossVolumeMove,
            isCancelled: { [weak self] in
                self?.isCancelRequested(batchId: batchId) ?? false
            },
            captureFingerprint: captureFingerprint,
            onProgress: { [weak self] progress in
                self?.handleProgress(batchId: batchId, progress: progress)
            }
        )

        // 先锁定终态，防止后续迟到的取消请求把已完成任务改写成已取消。
        markFinalized(batchId: batchId, recordId: nil)

        // 仅在存在实际通过指纹采集的可撤销项时登记单级撤销；0 项时不覆盖旧撤销记录。
        if !result.undoableItems.isEmpty {
            let snapshot = finderSnapshotProvider()
            undoCenter.register(
                UndoRecord(
                    kind: mode == .move ? .move : .copy,
                    name: entry.destination.lastPathComponent,
                    items: result.undoableItems,
                    cutQueueBefore: nil,
                    finderSnapshot: snapshot,
                    batchId: batchId
                )
            )
            logHandler("undo registered: \(mode.rawValue) batch=\(batchId.uuidString.prefix(8)) undoable=\(result.undoableItems.count) fpFailed=\(result.fingerprintFailedCount)")
            scheduleRemovalCheck()
        }

        let note = OperationHistoryPresentation.transferBatchNote(mode: mode, result: result)
        let failureMessage: String? = result.firstError.map { firstError in
            let format = mode == .move ? L("%d 项未能移动：%@") : L("%d 项未能复制：%@")
            return String(format: format, result.failed, firstError)
        }

        let terminalPhase: TransferBatchTask.Phase
        let recordFailure: String?
        let recordResults: [URL]
        let recordCancelled: Bool
        let recordNote: String?
        let panelErrorMessage: String?
        let logMessage: String

        if result.cancelled {
            terminalPhase = .cancelled
            recordFailure = failureMessage
            recordResults = result.done
            recordCancelled = true
            recordNote = note
            panelErrorMessage = failureMessage
            logMessage = "transferItems(\(mode.rawValue)) cancelled: done=\(result.done.count) failed=\(result.failed) skipped=\(result.alreadyInDestination) cancelledInFlight=\(result.cancelledInFlight) notStarted=\(result.notStarted)"
        } else if result.allSourcesMissing(totalCount: entry.sourcePaths.count) {
            terminalPhase = .failed
            let missingText = L("选中的文件均不存在")
            recordFailure = missingText
            recordResults = []
            recordCancelled = false
            recordNote = nil
            panelErrorMessage = missingText
            logMessage = "transferItems(\(mode.rawValue)) failed: all \(entry.sourcePaths.count) source(s) missing"
        } else if let failureMessage {
            terminalPhase = result.done.isEmpty ? .failed : .partialFailure
            recordFailure = failureMessage
            recordResults = result.done
            recordCancelled = false
            recordNote = note
            panelErrorMessage = failureMessage
            logMessage = "transferItems(\(mode.rawValue)) completed with \(result.failed) failure(s): \(result.firstError ?? "")"
        } else if !result.done.isEmpty {
            terminalPhase = .completed
            recordFailure = nil
            recordResults = result.done
            recordCancelled = false
            recordNote = note
            panelErrorMessage = nil
            logMessage = "transferItems(\(mode.rawValue)) succeeded: \(result.done.count) item(s)"
        } else {
            // 全部已在目标目录跳过（或空输入）：记一条带明确跳过说明的最终历史，绝不误报成功移动文件，不覆盖旧撤销
            let allSkipped = result.alreadyInDestination > 0
            terminalPhase = allSkipped ? .completed : .failed
            let notice = allSkipped ? L("所选项目已在目标文件夹中") : L("选中的文件均不存在")
            recordFailure = allSkipped ? nil : notice
            recordResults = []
            recordCancelled = false
            recordNote = allSkipped ? notice : nil
            panelErrorMessage = notice
            logMessage = "transferItems(\(mode.rawValue)) finished with 0 transferred: skipped=\(result.alreadyInDestination)"
        }

        let record = OperationRecord(
            kind: kind,
            subject: entry.subject,
            failure: recordFailure,
            results: recordResults,
            cancelled: recordCancelled,
            location: entry.destination,
            note: recordNote
        )
        let recordedId: UUID? = record.id
        setRecordId(batchId: batchId, recordId: record.id)
        logHandler(logMessage)
        recentOperations.record(record)

        dispatchToMain { [weak self] in
            self?.applyTerminalState(
                batchId: batchId,
                phase: terminalPhase,
                result: result,
                errorMessage: panelErrorMessage,
                recordId: recordedId
            )
        }
    }

    // MARK: - 后台执行主逻辑（解压压缩包）

    private func runDecompressOnQueue(
        batchId: UUID,
        archiveURL: URL,
        token: ProcessCancellationToken,
        askPassword: ((String, Bool) -> String?)?,
        onRevealOutput: ((URL) -> Void)?
    ) {
        let entry: ControlEntry? = withStateLock {
            guard var existing = entries[batchId], existing.lifecycle == .queued else {
                return nil
            }
            existing.lifecycle = .running
            existing.currentIndex = 0
            entries[batchId] = existing
            return existing
        }
        guard let entry else { return }

        dispatchToMain { [weak self] in
            guard let self else { return }
            self.ensureTaskInsertedOnMain(entry.initialTask)
            guard let index = self.tasks.firstIndex(where: { $0.id == batchId }),
                  self.tasks[index].phase == .queued else { return }
            self.tasks[index].phase = .running
            self.tasks[index].currentIndex = 0
            self.tasks[index].currentSourcePath = archiveURL.path
        }

        let outcome = ArchiveExtractor.extract(
            archiveURL: archiveURL,
            fileManager: fileManager,
            scratchRegistry: scratchRegistry,
            cancellationToken: token,
            askPassword: askPassword,
            runTool: runArchiveTool,
            onStage: { [weak self] stage in
                self?.handleDecompressStage(batchId: batchId, stage: stage)
            },
            logHandler: logHandler,
            localize: L
        )

        markFinalized(batchId: batchId, recordId: nil)

        switch outcome {
        case .extracted(let placed):
            var result = FileTransferBatchResult()
            let fp = captureFingerprint(placed)
            if let fp {
                result.undoableItems.append(UndoRecord.Item(current: placed, original: nil, fingerprint: fp))
            } else {
                result.fingerprintFailedCount = 1
            }
            result.done = [placed]
            result.transferred = [.init(current: placed, original: nil)]
            result.itemResults = [
                FileTransferItemResult(
                    sourcePath: archiveURL.path,
                    outcome: .completed(destination: placed, original: nil, fingerprint: fp)
                )
            ]

            if !result.undoableItems.isEmpty {
                let snapshot = finderSnapshotProvider()
                undoCenter.register(
                    UndoRecord(
                        kind: .decompress,
                        name: placed.lastPathComponent,
                        items: result.undoableItems,
                        cutQueueBefore: nil,
                        finderSnapshot: snapshot,
                        batchId: batchId
                    )
                )
                scheduleRemovalCheck()
            }
            onRevealOutput?(placed)

            let record = OperationRecord(
                kind: .decompress,
                subject: entry.subject,
                results: [placed],
                location: entry.destination
            )
            setRecordId(batchId: batchId, recordId: record.id)
            recentOperations.record(record)
            dispatchToMain { [weak self] in
                self?.applyTerminalState(
                    batchId: batchId,
                    phase: .completed,
                    result: result,
                    errorMessage: nil,
                    recordId: record.id
                )
            }

        case .cancelled(let reason):
            var result = FileTransferBatchResult()
            result.cancelled = true
            result.cancelledInFlight = 1
            result.itemResults = [
                FileTransferItemResult(sourcePath: archiveURL.path, outcome: .cancelled)
            ]
            let note = reason == .passwordPrompt
                ? L("已取消输入解压密码")
                : L("已中途取消解压，已清理临时文件")

            let record = OperationRecord(
                kind: .decompress,
                subject: entry.subject,
                failure: nil,
                results: [],
                cancelled: true,
                location: entry.destination,
                note: note
            )
            withStateLock {
                entries[batchId]?.decompressCancellationReason = reason
                entries[batchId]?.recordId = record.id
                recordToBatchId[record.id] = batchId
            }
            logHandler("decompress cancelled (\(reason)): \(archiveURL.lastPathComponent)")
            recentOperations.record(record)
            dispatchToMain { [weak self] in
                self?.applyTerminalState(
                    batchId: batchId,
                    phase: .cancelled,
                    result: result,
                    errorMessage: nil,
                    recordId: record.id,
                    decompressCancellationReason: reason
                )
            }

        case .failed(let message):
            var result = FileTransferBatchResult()
            result.failed = 1
            result.firstError = message
            result.itemResults = [
                FileTransferItemResult(
                    sourcePath: archiveURL.path,
                    outcome: .failed(reason: message, isMissing: false)
                )
            ]
            let record = OperationRecord(
                kind: .decompress,
                subject: entry.subject,
                failure: message,
                results: [],
                cancelled: false,
                location: entry.destination
            )
            setRecordId(batchId: batchId, recordId: record.id)
            recentOperations.record(record)
            dispatchToMain { [weak self] in
                self?.applyTerminalState(
                    batchId: batchId,
                    phase: .failed,
                    result: result,
                    errorMessage: message,
                    recordId: record.id
                )
            }
        }
    }

    // MARK: - 内部状态同步

    private func isCancelRequested(batchId: UUID) -> Bool {
        withStateLock { entries[batchId]?.cancelRequested ?? false }
    }

    private func markFinalized(batchId: UUID, recordId: UUID?) {
        withStateLock {
            if var entry = entries[batchId] {
                entry.lifecycle = .finalized
                entry.waitingForPassword = false
                entry.revealWorkItem?.cancel()
                entry.revealWorkItem = nil
                if let recordId {
                    entry.recordId = recordId
                    recordToBatchId[recordId] = batchId
                }
                entries[batchId] = entry
            }
        }
    }

    private func setRecordId(batchId: UUID, recordId: UUID) {
        withStateLock {
            entries[batchId]?.recordId = recordId
            recordToBatchId[recordId] = batchId
        }
    }

    private func handleProgress(batchId: UUID, progress: FileTransferBatchProgress) {
        let now = ProcessInfo.processInfo.systemUptime
        let shouldEmit: Bool = withStateLock {
            guard var entry = entries[batchId], entry.lifecycle == .running else { return false }
            let itemChanged = entry.currentIndex != progress.currentIndex || progress.latestResult != nil
            entry.processedCount = progress.processedCount
            entry.currentIndex = progress.currentIndex
            let isFirst = entry.lastProgressEmitUptime == 0
            let due = isFirst || itemChanged || (now - entry.lastProgressEmitUptime >= progressThrottleInterval)
            if due {
                entry.lastProgressEmitUptime = now
            }
            entries[batchId] = entry
            return due
        }

        guard shouldEmit else { return }
        let initial = withStateLock { entries[batchId]?.initialTask }
        dispatchToMain { [weak self] in
            guard let self else { return }
            if let initial {
                self.ensureTaskInsertedOnMain(initial)
            }
            guard let index = self.tasks.firstIndex(where: { $0.id == batchId }),
                  self.tasks[index].phase.isActive else { return }
            self.tasks[index].processedCount = progress.processedCount
            self.tasks[index].completedCount = progress.completedCount
            self.tasks[index].failedCount = progress.failedCount
            self.tasks[index].skippedCount = progress.skippedCount
            self.tasks[index].currentIndex = progress.currentIndex
            self.tasks[index].currentSourcePath = progress.currentSourcePath
            self.tasks[index].currentItemBytes = progress.currentItemBytes
        }
    }

    private func handleDecompressStage(batchId: UUID, stage: ArchiveExtractor.Stage) {
        let now = ProcessInfo.processInfo.systemUptime
        switch stage {
        case .waitingForPassword:
            withStateLock {
                if var entry = entries[batchId], entry.lifecycle == .running {
                    entry.waitingForPassword = true
                    entry.revealWorkItem?.cancel()
                    entry.revealWorkItem = nil
                    entries[batchId] = entry
                }
            }
            dispatchToMain { [weak self] in
                guard let self,
                      let index = self.tasks.firstIndex(where: { $0.id == batchId }),
                      self.tasks[index].phase.isActive else { return }
                self.tasks[index].waitingForPassword = true
            }

        case .extracting(let byteProgress):
            let (shouldEmit, resumedFromPassword): (Bool, Bool) = withStateLock {
                guard var entry = entries[batchId], entry.lifecycle == .running else { return (false, false) }
                let wasWaiting = entry.waitingForPassword
                entry.waitingForPassword = false
                let isFirst = entry.lastProgressEmitUptime == 0
                let due = wasWaiting || isFirst || byteProgress == nil
                    || (now - entry.lastProgressEmitUptime >= progressThrottleInterval)
                if due {
                    entry.lastProgressEmitUptime = now
                }
                entries[batchId] = entry
                return (due, wasWaiting)
            }
            guard shouldEmit else { return }
            dispatchToMain { [weak self] in
                guard let self,
                      let index = self.tasks.firstIndex(where: { $0.id == batchId }),
                      self.tasks[index].phase.isActive else { return }
                self.tasks[index].waitingForPassword = false
                self.tasks[index].currentItemBytes = byteProgress
                if resumedFromPassword {
                    self.scheduleAutoReveal(for: batchId)
                }
            }

        case .finalizing:
            withStateLock {
                if var entry = entries[batchId], entry.lifecycle == .running {
                    entry.waitingForPassword = false
                    entries[batchId] = entry
                }
            }
            dispatchToMain { [weak self] in
                guard let self,
                      let index = self.tasks.firstIndex(where: { $0.id == batchId }),
                      self.tasks[index].phase.isActive else { return }
                self.tasks[index].waitingForPassword = false
            }
        }
    }

    private func applyTerminalState(
        batchId: UUID,
        phase: TransferBatchTask.Phase,
        result: FileTransferBatchResult,
        errorMessage: String?,
        recordId: UUID?,
        decompressCancellationReason: ArchiveExtractor.CancellationReason? = nil
    ) {
        if let initial = withStateLock({ entries[batchId]?.initialTask }) {
            ensureTaskInsertedOnMain(initial)
        }
        guard let index = tasks.firstIndex(where: { $0.id == batchId }) else { return }
        var task = tasks[index]
        task.phase = phase
        task.processedCount = result.done.count + result.failed + result.alreadyInDestination
        task.completedCount = result.done.count
        task.failedCount = result.failed
        task.skippedCount = result.alreadyInDestination
        task.cancelledCount = result.cancelledInFlight
        task.notStartedCount = result.notStarted
        task.currentIndex = nil
        task.currentSourcePath = nil
        task.currentItemBytes = nil
        task.waitingForPassword = false
        task.decompressCancellationReason = decompressCancellationReason
        task.itemResults = result.itemResults
        task.undoableCount = result.undoableItems.count
        task.fingerprintFailedCount = result.fingerprintFailedCount
        task.cancelHint = nil
        task.errorMessage = errorMessage
        task.operationRecordId = recordId
        task.finishedAt = Date()

        if result.undoableItems.isEmpty {
            task.undoState = .none
        } else {
            switch undoCenter.batchUndoAvailability(for: batchId) {
            case .available(let count):
                task.undoState = .available(count: count)
            case .undoing:
                task.undoState = .undoing
            case .unavailable:
                task.undoState = .replacedOrUnavailable
            }
        }

        tasks[index] = task
        syncUndoAvailabilityFromCenter()
        trimFinishedTasksIfNeeded()
    }

    private func syncUndoAvailabilityFromCenter() {
        for index in tasks.indices {
            let task = tasks[index]
            guard !task.phase.isActive, task.undoableCount > 0 else { continue }
            switch task.undoState {
            case .undone, .partiallyUndone, .undoFailed, .none:
                continue
            case .available, .undoing, .replacedOrUnavailable:
                switch undoCenter.batchUndoAvailability(for: task.id) {
                case .available(let count):
                    tasks[index].undoState = .available(count: count)
                case .undoing:
                    // 若当前撤销不是本批次，保留 replacedOrUnavailable；仅在确实等待或当前已被替换时收敛。
                    if case .undoing = task.undoState {
                        tasks[index].undoState = .undoing
                    } else {
                        tasks[index].undoState = .replacedOrUnavailable
                    }
                case .unavailable:
                    tasks[index].undoState = .replacedOrUnavailable
                }
            }
        }
    }

    private func scheduleAutoReveal(for batchId: UUID) {
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let stillActive: Bool = self.withStateLock {
                guard let entry = self.entries[batchId] else { return false }
                return entry.lifecycle != .finalized && !entry.waitingForPassword
            }
            guard stillActive else { return }
            self.onAutoReveal?(batchId)
        }

        withStateLock {
            if var entry = entries[batchId], entry.lifecycle != .finalized, !entry.waitingForPassword {
                entry.revealWorkItem?.cancel()
                entry.revealWorkItem = workItem
                entries[batchId] = entry
            } else {
                workItem.cancel()
            }
        }

        guard !workItem.isCancelled else { return }
        if revealDelay <= 0 {
            DispatchQueue.main.async(execute: workItem)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + revealDelay, execute: workItem)
        }
    }

    private func trimFinishedTasksIfNeeded() {
        let finishedIndices = tasks.indices.filter { !tasks[$0].phase.isActive && tasks[$0].undoState != .undoing }
        guard finishedIndices.count > maxRetainedFinishedTasks else { return }
        let overflowCount = finishedIndices.count - maxRetainedFinishedTasks
        let indicesToRemove = finishedIndices.suffix(overflowCount)
        var removedIds: [UUID] = []
        for idx in indicesToRemove.reversed() {
            removedIds.append(tasks[idx].id)
            tasks.remove(at: idx)
        }
        cleanupRemovedTasks(Set(removedIds))
    }

    private func ensureTaskInsertedOnMain(_ initialTask: TransferBatchTask) {
        guard !tasks.contains(where: { $0.id == initialTask.id }) else { return }
        tasks.insert(initialTask, at: 0)
        trimFinishedTasksIfNeeded()
        // 面板已可见且用户正查看某个有效批次（包括已完成批次）时，绝不抢走选中状态
        let hasValidSelection = selectedTask != nil
        if isPanelCurrentlyVisible && hasValidSelection {
            return
        }
        if !hasValidSelection || !(selectedTask?.phase.isActive ?? false) {
            selectedTaskId = initialTask.id
        }
    }

    @discardableResult
    private func withStateLock<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    private func dispatchToMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }
}
