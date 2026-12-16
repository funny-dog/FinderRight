import Foundation

/// 给扩展看的撤销状态：只有显示菜单项所需的信息，不含任何路径。
/// 文件存在即表示「现在有可撤销的操作」。
public struct UndoMenuState: Codable, Equatable {
    public let kind: UndoRecord.Kind
    public let count: Int
    public let name: String

    public static let fileName = "undo-state.json"

    /// 延迟剪切尚未改动磁盘文件，右键菜单已有独立的剪切队列与移出入口，避免与「取消剪切」重复；⌘Z 撤销照常生效。
    public var showsInContextMenu: Bool { kind != .cut }

    public init(kind: UndoRecord.Kind, count: Int, name: String) {
        self.kind = kind
        self.count = count
        self.name = name
    }

    public static func read(from directory: URL = IPCBridge.rootDirectory) -> UndoMenuState? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(fileName)) else { return nil }
        return try? JSONDecoder().decode(UndoMenuState.self, from: data)
    }
}

/// 撤销快捷键在拦截回调里的去向
public enum UndoShortcutDecision: Equatable {
    /// 交给访达（FinderRight 没有可撤销的记录，或访达之后又做过可撤销的操作）
    case passThrough
    /// 吞掉按键，撤销 FinderRight 的记录
    case undo
    /// 撤销进行中：吞掉按键，不重复执行，也不能落到访达手里撤销别的东西
    case ignore
}

/// 全局唯一的撤销记录（单级撤销）。主 App 各处串行或并发调用，内部加锁。
///
/// 记录只存内存；同时把显示信息写进共享目录的 `undo-state.json`，供沙箱扩展决定是否显示撤销菜单项。
public final class UndoCenter {

    public static let shared = UndoCenter(stateDirectory: IPCBridge.rootDirectory)

    /// 撤销记录或「撤销中」状态变化时发出（锁外在主线程异步通知），供界面实时刷新按钮可用性。
    public static let didChangeNotification = Notification.Name("com.finderright.undoCenterDidChange")

    /// 指定批次在当前单级撤销中心中的可用性。
    public enum BatchUndoAvailability: Equatable {
        case available(count: Int)
        case undoing
        case unavailable
    }

    /// 按批次身份原子领取撤销记录的结果。
    public enum BeginBatchUndoResult: Equatable {
        case claimed(UndoRecord)
        case alreadyUndoing
        case unavailable
    }

    private let stateURL: URL
    private let lock = NSLock()
    private var record: UndoRecord?
    private var undoing = false

    public init(stateDirectory: URL) {
        stateURL = stateDirectory.appendingPathComponent(UndoMenuState.fileName)
    }

    /// 登记一次新操作，覆盖旧记录。displayCount 用于剪切这类没有 items 的记录
    public func register(_ record: UndoRecord, displayCount: Int? = nil) {
        var record = record
        if let displayCount { record.displayCount = displayCount }
        locked {
            self.record = record
            writeState(UndoMenuState(kind: record.kind, count: record.count, name: record.name))
        }
        notifyChange()
    }

    public var current: UndoRecord? {
        locked { record }
    }

    /// 在锁内检查指定批次是否仍是当前唯一可撤销记录。
    public func batchUndoAvailability(for batchId: UUID) -> BatchUndoAvailability {
        locked {
            if undoing { return .undoing }
            guard let record, record.batchId == batchId else { return .unavailable }
            return .available(count: record.count)
        }
    }

    /// 取走记录准备撤销；没有记录或已在撤销中时返回 nil
    public func beginUndo() -> UndoRecord? {
        let taken: UndoRecord? = locked {
            guard !undoing, let taken = record else { return nil }
            undoing = true
            record = nil
            removeState()
            return taken
        }
        if taken != nil {
            notifyChange()
        }
        return taken
    }

    /// 在同一把锁内原子核对批次身份并取走记录；与 `beginUndo()`（⌘Z / 菜单）并发时最多只有一个调用方能领取成功。
    /// 若当前记录已属于其他批次或为空，绝不触碰当前记录。
    public func beginUndo(matchingBatchId batchId: UUID) -> BeginBatchUndoResult {
        let result: BeginBatchUndoResult = locked {
            if undoing { return .alreadyUndoing }
            guard let current = record, current.batchId == batchId else {
                return .unavailable
            }
            undoing = true
            record = nil
            removeState()
            return .claimed(current)
        }
        if case .claimed = result {
            notifyChange()
        }
        return result
    }

    /// 领取撤销记录后但未能提交到后台队列（例如应用正在退出）时调用：
    /// 清除「撤销中」标记，且仅在期间没有新记录登记时还原被取走的记录，避免状态卡死或覆盖新记录。
    public func abortUndoStart(restoring taken: UndoRecord) {
        locked {
            undoing = false
            if record == nil {
                record = taken
                writeState(UndoMenuState(kind: taken.kind, count: taken.count, name: taken.name))
            }
        }
        notifyChange()
    }

    /// 撤销结束：只清除「撤销中」标记，撤销期间登记的新记录保留
    public func endUndo() {
        let changed: Bool = locked {
            guard undoing else { return false }
            undoing = false
            return true
        }
        if changed {
            notifyChange()
        }
    }

    /// 当前记录是该类型时作废（如用户主动取消剪切后，剪切记录就不该再被撤销）
    public func invalidate(kind: UndoRecord.Kind) {
        let changed: Bool = locked {
            guard record?.kind == kind else { return false }
            record = nil
            removeState()
            return true
        }
        if changed {
            notifyChange()
        }
    }

    /// 按当前文件状态修订记录（见 `UndoRecord.pruningRemovedItems`）。transform 在锁内执行，
    /// 修订与登记新记录互斥，不会把刚登记的新记录覆盖成旧记录的修订版。返回记录是否有变化
    @discardableResult
    public func revalidate(_ transform: (UndoRecord) -> UndoRecord?) -> Bool {
        let changed: Bool = locked {
            guard let old = record else { return false }
            let new = transform(old)
            guard new != old else { return false }
            record = new
            if let new {
                writeState(UndoMenuState(kind: new.kind, count: new.count, name: new.name))
            } else {
                removeState()
            }
            return true
        }
        if changed {
            notifyChange()
        }
        return changed
    }

    /// 清空记录与状态文件。App 启动与退出时调用，避免崩溃后残留的状态文件让扩展显示无效菜单项
    public func clear() {
        let hadRecord: Bool = locked {
            let had = record != nil
            record = nil
            removeState()
            return had
        }
        if hadRecord {
            notifyChange()
        }
    }

    /// 按访达撤销项当前的样子决定 ⌘Z 归谁。任何一方的快照读不到都交还访达，绝不误吞
    public func shortcutDecision(finderSnapshot: FinderUndoSnapshot?) -> UndoShortcutDecision {
        locked {
            if undoing { return .ignore }
            guard let recorded = record?.finderSnapshot, let finderSnapshot, recorded == finderSnapshot else {
                return .passThrough
            }
            return .undo
        }
    }

    // MARK: - 私有

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func writeState(_ state: UndoMenuState) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? PrivateStorage.ensurePrivateDirectory(stateURL.deletingLastPathComponent())
        try? data.write(to: stateURL, options: .atomic)
    }

    private func removeState() {
        try? FileManager.default.removeItem(at: stateURL)
    }

    private func notifyChange() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
}
