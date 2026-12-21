import Foundation
import Security

// MARK: - 数据模型

/// 单条由 FinderRight 隐藏的文件/文件夹找回记录。
/// 独立存放于 `~/Library/Application Support/FinderRight/hidden-files.json`，不与适应性链接共用。
public struct HiddenFileRecord: Codable, Equatable, Identifiable {
    public let id: String
    public var lastKnownPath: String
    public var bookmarkData: Data?
    public let volumeUUID: String
    public let inode: UInt64
    public let hiddenAt: Date

    public init(
        id: String,
        lastKnownPath: String,
        bookmarkData: Data?,
        volumeUUID: String,
        inode: UInt64,
        hiddenAt: Date = Date()
    ) {
        self.id = id
        self.lastKnownPath = lastKnownPath
        self.bookmarkData = bookmarkData
        self.volumeUUID = volumeUUID
        self.inode = inode
        self.hiddenAt = hiddenAt
    }

    public var identity: FileIdentity {
        FileIdentity(volumeUUID: volumeUUID, inode: inode)
    }

    public var name: String {
        URL(fileURLWithPath: lastKnownPath).lastPathComponent
    }

    public var directoryPath: String {
        let dir = URL(fileURLWithPath: lastKnownPath).deletingLastPathComponent().path
        return dir.isEmpty ? "/" : dir
    }
}

public enum HiddenFileUnavailableReason: Equatable, Error {
    case missingOrOffline
    case permissionDenied
    case inTrash
    case dotName
    case identityMismatch
    case policyDenied
    case unsupportedType

    public var messageKey: String {
        switch self {
        case .missingOrOffline: return "找不到原文件，可能已删除、移动或所在磁盘未挂载"
        case .permissionDenied: return "没有权限访问此位置"
        case .inTrash: return "文件已移入废纸篓"
        case .dotName: return "文件名已改为点号开头"
        case .identityMismatch: return "原位置文件已变化，无法确认是否为原文件"
        case .policyDenied: return "安全策略拒绝访问此位置"
        case .unsupportedType: return "文件类型不再支持恢复"
        }
    }
}

public enum HiddenFileEntryStatus: Equatable {
    case available(url: URL)
    case unavailable(reason: HiddenFileUnavailableReason)
}

public struct HiddenFileResolvedItem: Equatable, Identifiable {
    public let record: HiddenFileRecord
    public let status: HiddenFileEntryStatus

    public var id: String { record.id }

    public init(record: HiddenFileRecord, status: HiddenFileEntryStatus) {
        self.record = record
        self.status = status
    }
}

public enum HiddenFileListSnapshot: Equatable {
    case loaded([HiddenFileResolvedItem])
    case storageCorrupted
}

public enum HiddenFileStoreError: Error, Equatable, LocalizedError {
    case storageCorrupted
    case storageWriteFailed

    public var messageKey: String {
        switch self {
        case .storageCorrupted:
            return "已隐藏文件记录损坏，已保留原文件且未更改任何隐藏标记"
        case .storageWriteFailed:
            return "无法保存已隐藏文件记录，未更改任何隐藏标记"
        }
    }

    public var errorDescription: String? {
        messageKey
    }
}

/// 批量隐藏或取消隐藏的执行汇总结果。
public struct HiddenBatchOutcome: Equatable {
    public let changed: Int
    public let skipped: Int
    public let failed: Int
    public let bookmarkFailedCount: Int
    public let primarySkipReason: ItemVisibilitySkipReason?
    public let primaryFailureMessageKey: String?
    public let storageError: HiddenFileStoreError?

    public init(
        changed: Int,
        skipped: Int,
        failed: Int,
        bookmarkFailedCount: Int = 0,
        primarySkipReason: ItemVisibilitySkipReason? = nil,
        primaryFailureMessageKey: String? = nil,
        storageError: HiddenFileStoreError? = nil
    ) {
        self.changed = changed
        self.skipped = skipped
        self.failed = failed
        self.bookmarkFailedCount = bookmarkFailedCount
        self.primarySkipReason = primarySkipReason
        self.primaryFailureMessageKey = primaryFailureMessageKey
        self.storageError = storageError
    }
}

public enum HiddenRecordActionResult: Equatable {
    case restored
    case alreadyVisibleRemoved
    case failed(messageKey: String)
}

// MARK: - 持久化存储

/// 仅由主应用读写的已隐藏文件记录库。
public final class HiddenFileStore {
    private struct StoredDatabase: Codable {
        var version: Int
        var records: [HiddenFileRecord]
    }

    public static let sharedFileURL: URL = {
        let dir = IPCBridge.rootDirectory
        try? PrivateStorage.ensurePrivateDirectory(dir)
        return dir.appendingPathComponent("hidden-files.json")
    }()

    public static let shared = HiddenFileStore()

    private static let currentVersion = 1

    private struct FileStamp: Equatable {
        let mtime: Date?
        let size: UInt64?
        let inode: UInt64?
    }

    private let lock = NSRecursiveLock()
    private let fileURL: URL
    private let fileManager: FileManager
    private var records: [HiddenFileRecord] = []
    private var lastLoadedStamp: FileStamp?
    private var isCorruptOnDisk = false

    public init(fileURL: URL = HiddenFileStore.sharedFileURL, fileManager: FileManager = .default) {
        self.fileURL = fileURL
        self.fileManager = fileManager
        reloadLocked()
    }

    public var isCorrupted: Bool {
        lock.lock()
        defer { lock.unlock() }
        reloadLocked()
        return isCorruptOnDisk
    }

    public func readAll() throws -> [HiddenFileRecord] {
        lock.lock()
        defer { lock.unlock() }
        reloadLocked()
        if isCorruptOnDisk {
            throw HiddenFileStoreError.storageCorrupted
        }
        return records.sorted {
            if $0.hiddenAt != $1.hiddenAt { return $0.hiddenAt > $1.hiddenAt }
            return $0.id < $1.id
        }
    }

    public func record(forId id: String) throws -> HiddenFileRecord? {
        let all = try readAll()
        return all.first { $0.id == id }
    }

    /// 批量写入或更新记录（按 `(volumeUUID, inode)` 去重），原子写盘一次。
    @discardableResult
    public func upsertRecords(_ incoming: [HiddenFileRecord]) throws -> [HiddenFileRecord] {
        guard !incoming.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        reloadLocked()
        if isCorruptOnDisk {
            throw HiddenFileStoreError.storageCorrupted
        }

        var working = records
        var saved: [HiddenFileRecord] = []
        saved.reserveCapacity(incoming.count)

        for item in incoming {
            if let idx = working.firstIndex(where: { $0.identity == item.identity }) {
                let existing = working[idx]
                let merged = HiddenFileRecord(
                    id: existing.id,
                    lastKnownPath: item.lastKnownPath,
                    bookmarkData: item.bookmarkData ?? existing.bookmarkData,
                    volumeUUID: item.volumeUUID,
                    inode: item.inode,
                    hiddenAt: item.hiddenAt
                )
                working[idx] = merged
                saved.append(merged)
            } else {
                working.append(item)
                saved.append(item)
            }
        }

        records = working
        try saveLocked()
        return saved
    }

    /// 按记录 ID 批量原子删除。
    public func removeRecords(ids: Set<String>) throws {
        guard !ids.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        reloadLocked()
        if isCorruptOnDisk {
            throw HiddenFileStoreError.storageCorrupted
        }
        let filtered = records.filter { !ids.contains($0.id) }
        guard filtered.count != records.count else { return }
        records = filtered
        try saveLocked()
    }

    /// 仅按文件物理身份 `(volumeUUID, inode)` 删除匹配记录（右键取消隐藏时使用）。
    public func removeRecords(identities: Set<FileIdentity>) throws {
        guard !identities.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        reloadLocked()
        if isCorruptOnDisk {
            throw HiddenFileStoreError.storageCorrupted
        }
        let filtered = records.filter { !identities.contains($0.identity) }
        guard filtered.count != records.count else { return }
        records = filtered
        try saveLocked()
    }

    /// 在一次原子写盘中同时应用移除与路径/书签更新（刷新列表时使用）。
    public func applyBatch(removals: Set<String>, updates: [String: HiddenFileRecord]) throws {
        guard !removals.isEmpty || !updates.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        reloadLocked()
        if isCorruptOnDisk {
            throw HiddenFileStoreError.storageCorrupted
        }
        var changed = false
        var next: [HiddenFileRecord] = []
        next.reserveCapacity(records.count)
        for rec in records {
            if removals.contains(rec.id) {
                changed = true
                continue
            }
            if let updated = updates[rec.id], updated != rec {
                next.append(updated)
                changed = true
            } else {
                next.append(rec)
            }
        }
        guard changed else { return }
        records = next
        try saveLocked()
    }

    /// 生成不重复的不透明记录 ID。
    public func generateId(existingIds: Set<String> = []) -> String {
        for _ in 0..<16 {
            var bytes = [UInt8](repeating: 0, count: 8)
            let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            let candidate: String
            if status == errSecSuccess {
                candidate = bytes.map { String(format: "%02x", $0) }.joined()
            } else {
                candidate = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased()
            }
            if !existingIds.contains(candidate) {
                return candidate
            }
        }
        return UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    // MARK: - 内部读写

    private func currentFileStamp() -> FileStamp? {
        guard let attrs = try? fileManager.attributesOfItem(atPath: fileURL.path) else { return nil }
        return FileStamp(
            mtime: attrs[.modificationDate] as? Date,
            size: (attrs[.size] as? NSNumber)?.uint64Value,
            inode: (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
        )
    }

    private func reloadLocked() {
        guard fileManager.fileExists(atPath: fileURL.path) else {
            records = []
            lastLoadedStamp = nil
            isCorruptOnDisk = false
            return
        }
        let stamp = currentFileStamp()
        if let stamp, let lastLoadedStamp, stamp == lastLoadedStamp, !isCorruptOnDisk {
            return
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let db = try decoder.decode(StoredDatabase.self, from: data)
            guard db.version == Self.currentVersion else {
                NSLog("[HiddenFileStore] 不支持的记录版本，保留原文件以免覆盖")
                isCorruptOnDisk = true
                return
            }
            records = db.records
            lastLoadedStamp = stamp
            isCorruptOnDisk = false
        } catch {
            // 不记录任何路径或文件细节，保留磁盘原文件且禁止覆盖。
            NSLog("[HiddenFileStore] 读取记录库失败，保留原文件以免覆盖")
            isCorruptOnDisk = true
        }
    }

    private func saveLocked() throws {
        do {
            try PrivateStorage.ensurePrivateDirectory(fileURL.deletingLastPathComponent())
            let db = StoredDatabase(version: Self.currentVersion, records: records)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(db)
            try data.write(to: fileURL, options: .atomic)
            PrivateStorage.restrictFile(fileURL)
            lastLoadedStamp = currentFileStamp()
            isCorruptOnDisk = false
        } catch {
            NSLog("[HiddenFileStore] 写入记录库失败")
            throw HiddenFileStoreError.storageWriteFailed
        }
    }
}

// MARK: - 协调器

/// 负责隐藏/取消隐藏/刷新找回列表与异常回滚的核心协调器（不依赖 UI，便于全面单测）。
public final class HiddenFilesCoordinator {
    public typealias FlagWriter = (_ path: String, _ hidden: Bool, _ expectedIdentity: FileIdentity?) -> ItemFlagApplyResult
    public typealias BookmarkCreator = (URL) throws -> Data
    public typealias BookmarkResolver = (Data) throws -> (url: URL, isStale: Bool)
    public typealias TrashChecker = (URL) -> Bool

    public let store: HiddenFileStore
    private let isPathAllowed: (String) -> Bool
    private let bookmarkCreator: BookmarkCreator
    private let bookmarkResolver: BookmarkResolver
    private let trashChecker: TrashChecker
    private let flagWriter: FlagWriter
    private let afterPreSaveHook: (() -> Void)?

    public init(
        store: HiddenFileStore,
        isPathAllowed: @escaping (String) -> Bool,
        bookmarkCreator: @escaping BookmarkCreator = { url in
            try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        },
        bookmarkResolver: @escaping BookmarkResolver = { data in
            var stale = false
            let url = try URL(
                resolvingBookmarkData: data,
                options: [.withoutUI, .withoutMounting],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            )
            return (url, stale)
        },
        trashChecker: @escaping TrashChecker = HiddenFilesCoordinator.defaultIsInTrash,
        flagWriter: @escaping FlagWriter = ItemVisibility.applyHiddenFlag,
        afterPreSaveHook: (() -> Void)? = nil
    ) {
        self.store = store
        self.isPathAllowed = isPathAllowed
        self.bookmarkCreator = bookmarkCreator
        self.bookmarkResolver = bookmarkResolver
        self.trashChecker = trashChecker
        self.flagWriter = flagWriter
        self.afterPreSaveHook = afterPreSaveHook
    }

    /// 批量隐藏选中项：先验证整批路径权限与目标状态，再先落盘记录、最后逐项设 `UF_HIDDEN`。
    public func hideItems(rawPaths: [String], now: Date = Date()) -> HiddenBatchOutcome {
        guard ItemVisibility.validateRawPaths(rawPaths) else {
            return HiddenBatchOutcome(
                changed: 0, skipped: 0, failed: rawPaths.count,
                primaryFailureMessageKey: ItemVisibilityError.invalidRequest.messageKey
            )
        }
        guard rawPaths.allSatisfy(isAllowedRawPath) else {
            return HiddenBatchOutcome(
                changed: 0, skipped: 0, failed: rawPaths.count,
                primaryFailureMessageKey: HiddenFileUnavailableReason.policyDenied.messageKey
            )
        }

        var seenPaths = Set<String>()
        var seenIdentities = Set<FileIdentity>()
        var pending: [ItemExecutionSnapshot] = []
        var skipped = 0
        var failed = 0
        var primarySkip: ItemVisibilitySkipReason?
        var primaryFail: String?

        func recordSkip(_ reason: ItemVisibilitySkipReason) {
            skipped += 1
            if primarySkip == nil { primarySkip = reason }
        }

        func recordFailure(_ messageKey: String) {
            failed += 1
            if primaryFail == nil { primaryFail = messageKey }
        }

        for raw in rawPaths {
            let canonical = ItemVisibility.canonicalEntryPath(raw)
            guard seenPaths.insert(canonical).inserted else { continue }

            switch ItemVisibility.inspectForExecution(at: raw) {
            case .eligible(let snap):
                if snap.isHidden {
                    // 混选或已隐藏项目：不重复写入，也不接管到记录库。
                    recordSkip(.alreadyInTargetState)
                    continue
                }
                guard seenIdentities.insert(snap.identity).inserted else {
                    continue
                }
                pending.append(snap)
            case .skipped(let reason):
                recordSkip(reason)
            case .failed(let error):
                recordFailure(error.messageKey)
            }
        }

        guard !pending.isEmpty else {
            return HiddenBatchOutcome(
                changed: 0,
                skipped: skipped,
                failed: failed,
                primarySkipReason: primarySkip,
                primaryFailureMessageKey: primaryFail
            )
        }

        // 先检查记录库状态，避免无意义创建书签；损坏或无法写入时零文件改动。
        var existingIds = Set<String>()
        do {
            let existing = try store.readAll()
            existingIds = Set(existing.map(\.id))
        } catch let error as HiddenFileStoreError {
            return HiddenBatchOutcome(
                changed: 0,
                skipped: skipped,
                failed: failed + pending.count,
                primarySkipReason: primarySkip,
                primaryFailureMessageKey: error.messageKey,
                storageError: error
            )
        } catch {
            return HiddenBatchOutcome(
                changed: 0,
                skipped: skipped,
                failed: failed + pending.count,
                primarySkipReason: primarySkip,
                primaryFailureMessageKey: HiddenFileStoreError.storageWriteFailed.messageKey,
                storageError: .storageWriteFailed
            )
        }

        var bookmarkFailedCount = 0
        var prepared: [HiddenFileRecord] = []
        prepared.reserveCapacity(pending.count)

        for snap in pending {
            let bookmark: Data?
            do {
                bookmark = try bookmarkCreator(snap.standardizedURL)
            } catch {
                bookmark = nil
                bookmarkFailedCount += 1
            }
            let id = store.generateId(existingIds: existingIds)
            existingIds.insert(id)
            prepared.append(HiddenFileRecord(
                id: id,
                lastKnownPath: snap.standardizedURL.path,
                bookmarkData: bookmark,
                volumeUUID: snap.identity.volumeUUID,
                inode: snap.identity.inode,
                hiddenAt: now
            ))
        }

        let savedRecords: [HiddenFileRecord]
        do {
            savedRecords = try store.upsertRecords(prepared)
        } catch let error as HiddenFileStoreError {
            return HiddenBatchOutcome(
                changed: 0,
                skipped: skipped,
                failed: failed + pending.count,
                primarySkipReason: primarySkip,
                primaryFailureMessageKey: error.messageKey,
                storageError: error
            )
        } catch {
            return HiddenBatchOutcome(
                changed: 0,
                skipped: skipped,
                failed: failed + pending.count,
                primarySkipReason: primarySkip,
                primaryFailureMessageKey: HiddenFileStoreError.storageWriteFailed.messageKey,
                storageError: .storageWriteFailed
            )
        }

        afterPreSaveHook?()

        var changed = 0
        var rollbackIds = Set<String>()

        for (snap, saved) in zip(pending, savedRecords) {
            switch flagWriter(snap.standardizedURL.path, true, snap.identity) {
            case .changed:
                changed += 1
            case .skipped(let reason):
                recordSkip(reason)
                if reason != .alreadyInTargetState,
                   ItemVisibility.isConfirmedVisible(at: snap.standardizedURL.path, expectedIdentity: snap.identity) {
                    rollbackIds.insert(saved.id)
                }
            case .failed(let error):
                recordFailure(error.messageKey)
                // 仅当确认原文件仍然可见时清掉预存记录；无法确认时保留记录待下次刷新核实。
                if ItemVisibility.isConfirmedVisible(at: snap.standardizedURL.path, expectedIdentity: snap.identity) {
                    rollbackIds.insert(saved.id)
                }
            }
        }

        if !rollbackIds.isEmpty {
            try? store.removeRecords(ids: rollbackIds)
        }

        return HiddenBatchOutcome(
            changed: changed,
            skipped: skipped,
            failed: failed,
            bookmarkFailedCount: bookmarkFailedCount,
            primarySkipReason: primarySkip,
            primaryFailureMessageKey: primaryFail
        )
    }

    /// 批量右键取消隐藏：即使记录库损坏或缺失记录也允许恢复，仅按物理身份清理匹配记录。
    public func unhideItems(rawPaths: [String]) -> HiddenBatchOutcome {
        guard ItemVisibility.validateRawPaths(rawPaths) else {
            return HiddenBatchOutcome(
                changed: 0, skipped: 0, failed: rawPaths.count,
                primaryFailureMessageKey: ItemVisibilityError.invalidRequest.messageKey
            )
        }
        guard rawPaths.allSatisfy(isAllowedRawPath) else {
            return HiddenBatchOutcome(
                changed: 0, skipped: 0, failed: rawPaths.count,
                primaryFailureMessageKey: HiddenFileUnavailableReason.policyDenied.messageKey
            )
        }

        var seenPaths = Set<String>()
        var changed = 0
        var skipped = 0
        var failed = 0
        var primarySkip: ItemVisibilitySkipReason?
        var primaryFail: String?
        var restoredIdentities = Set<FileIdentity>()

        for raw in rawPaths {
            let canonical = ItemVisibility.canonicalEntryPath(raw)
            guard seenPaths.insert(canonical).inserted else { continue }

            switch flagWriter(raw, false, nil) {
            case .changed(let identity):
                changed += 1
                restoredIdentities.insert(identity)
            case .skipped(let reason):
                skipped += 1
                if primarySkip == nil { primarySkip = reason }
            case .failed(let error):
                failed += 1
                if primaryFail == nil { primaryFail = error.messageKey }
            }
        }

        if !restoredIdentities.isEmpty {
            // 若记录库损坏或写入失败，保持文件已恢复状态，待下次刷新再清理。
            try? store.removeRecords(identities: restoredIdentities)
        }

        return HiddenBatchOutcome(
            changed: changed,
            skipped: skipped,
            failed: failed,
            primarySkipReason: primarySkip,
            primaryFailureMessageKey: primaryFail
        )
    }

    /// 刷新找回列表：逐条严格核验身份、策略、类型、废纸篓与当前隐藏标记。
    public func refreshList(now: Date = Date()) -> HiddenFileListSnapshot {
        let records: [HiddenFileRecord]
        do {
            records = try store.readAll()
        } catch {
            return .storageCorrupted
        }

        var items: [HiddenFileResolvedItem] = []
        items.reserveCapacity(records.count)
        var removals = Set<String>()
        var updates: [String: HiddenFileRecord] = [:]

        for record in records {
            switch resolveRecord(record) {
            case .available(let url, let needsRefresh):
                let displayRecord: HiddenFileRecord
                if needsRefresh {
                    let refreshedBookmark = try? bookmarkCreator(url)
                    let updated = HiddenFileRecord(
                        id: record.id,
                        lastKnownPath: url.path,
                        bookmarkData: refreshedBookmark ?? record.bookmarkData,
                        volumeUUID: record.volumeUUID,
                        inode: record.inode,
                        hiddenAt: record.hiddenAt
                    )
                    updates[record.id] = updated
                    displayRecord = updated
                } else {
                    displayRecord = record
                }
                items.append(HiddenFileResolvedItem(record: displayRecord, status: .available(url: url)))

            case .externallyUnhidden:
                removals.insert(record.id)

            case .unavailable(let reason):
                items.append(HiddenFileResolvedItem(record: record, status: .unavailable(reason: reason)))
            }
        }

        if !removals.isEmpty || !updates.isEmpty {
            try? store.applyBatch(removals: removals, updates: updates)
        }

        return .loaded(items)
    }

    /// 从列表按 ID 恢复隐藏项（不依赖右键菜单开关）。
    public func unhideRecord(id: String) -> HiddenRecordActionResult {
        let record: HiddenFileRecord
        do {
            guard let found = try store.record(forId: id) else {
                return .failed(messageKey: "未找到对应的隐藏记录")
            }
            record = found
        } catch let error as HiddenFileStoreError {
            return .failed(messageKey: error.messageKey)
        } catch {
            return .failed(messageKey: HiddenFileStoreError.storageCorrupted.messageKey)
        }

        switch resolveRecord(record) {
        case .available(let url, _):
            switch flagWriter(url.path, false, record.identity) {
            case .changed:
                try? store.removeRecords(ids: [record.id])
                return .restored
            case .skipped(.alreadyInTargetState):
                try? store.removeRecords(ids: [record.id])
                return .alreadyVisibleRemoved
            case .skipped(let reason):
                return .failed(messageKey: reason.messageKey)
            case .failed(let error):
                return .failed(messageKey: error.messageKey)
            }

        case .externallyUnhidden:
            try? store.removeRecords(ids: [record.id])
            return .alreadyVisibleRemoved

        case .unavailable(let reason):
            return .failed(messageKey: reason.messageKey)
        }
    }

    /// 从列表按 ID 重新解析并核验后返回其所在文件夹（不改变访达偏好）。
    public func resolveFolderForRecord(id: String) -> Result<URL, HiddenFileUnavailableReason> {
        guard let record = (try? store.record(forId: id)) ?? nil else {
            return .failure(.missingOrOffline)
        }
        switch resolveRecord(record) {
        case .available(let url, _):
            return .success(url.deletingLastPathComponent())
        case .externallyUnhidden:
            try? store.removeRecords(ids: [record.id])
            return .failure(.missingOrOffline)
        case .unavailable(let reason):
            return .failure(reason)
        }
    }

    /// 从列表手动移除记录（不修改磁盘文件）。
    public func removeRecord(id: String) throws {
        try store.removeRecords(ids: [id])
    }

    // MARK: - 候选解析与严格核验

    private enum RecordResolution {
        case available(url: URL, needsRefresh: Bool)
        case externallyUnhidden
        case unavailable(HiddenFileUnavailableReason)
    }

    private func resolveRecord(_ record: HiddenFileRecord) -> RecordResolution {
        var candidates: [(url: URL, fromBookmark: Bool, isStale: Bool)] = []

        if let data = record.bookmarkData,
           let resolved = try? bookmarkResolver(data) {
            candidates.append((resolved.url.standardizedFileURL, true, resolved.isStale))
        }
        let lastKnownURL = URL(fileURLWithPath: record.lastKnownPath).standardizedFileURL
        if !candidates.contains(where: { $0.url.path == lastKnownURL.path }) {
            candidates.append((lastKnownURL, false, false))
        }

        var fallbackReason: HiddenFileUnavailableReason = .missingOrOffline

        for candidate in candidates {
            let url = candidate.url
            if trashChecker(url) {
                fallbackReason = .inTrash
                continue
            }
            if !isAllowedRawPath(url.path) {
                fallbackReason = .policyDenied
                continue
            }

            switch ItemVisibility.probeCandidate(at: url) {
            case .success(let info):
                guard info.identity == record.identity else {
                    // 绝不接受原路径的同名替换文件。
                    fallbackReason = .identityMismatch
                    continue
                }
                if !info.isHidden {
                    return .externallyUnhidden
                }
                let pathChanged = ItemVisibility.canonicalEntryPath(info.url.path)
                    != ItemVisibility.canonicalEntryPath(record.lastKnownPath)
                let needsRefresh = pathChanged || (candidate.fromBookmark && candidate.isStale)
                return .available(url: info.url, needsRefresh: needsRefresh)

            case .failure(let failure):
                switch failure {
                case .dotName:
                    fallbackReason = .dotName
                case .permissionDenied:
                    fallbackReason = .permissionDenied
                case .unsupportedType, .missingIdentity:
                    fallbackReason = .unsupportedType
                case .missingOrOffline:
                    if fallbackReason == .missingOrOffline {
                        fallbackReason = .missingOrOffline
                    }
                }
            }
        }

        return .unavailable(fallbackReason)
    }

    private func isAllowedRawPath(_ rawPath: String) -> Bool {
        let expanded = (rawPath as NSString).expandingTildeInPath
        let resolved = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().path
        return isPathAllowed(resolved)
    }

    public static func defaultIsInTrash(_ url: URL) -> Bool {
        var relationship: FileManager.URLRelationship = .other
        if (try? FileManager.default.getRelationship(
            &relationship,
            of: .trashDirectory,
            in: .allDomainsMask,
            toItemAt: url
        )) != nil, relationship == .contains {
            return true
        }
        let path = url.standardizedFileURL.path
        return path.contains("/.Trash/") || path.contains("/.Trashes/")
    }
}
