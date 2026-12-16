import Foundation

/// 一次撤销的结果：哪些项撤销了，哪些跳过了、为什么。
public struct UndoOutcome: Equatable {

    public enum SkipReason: Equatable {
        /// 操作后的位置上已经没有它（被删除、改名或挪走）
        case missing
        /// 还在，但已被修改或替换成别的文件
        case modified
        /// 原位置已有同名项目：绝不覆盖
        case originalOccupied
        /// 原来所在的文件夹已不存在（或原父目录未能恢复）
        case originalFolderMissing
        /// 移动或送进废纸篓时出错
        case failed(String)
        /// 撤销提交失败且原位置已被占用，文件已安全恢复到同目录的可见编号路径
        case restoredToAlternate(cause: String, restoredURL: URL)
        /// 撤销提交失败且回滚也失败，文件仍保留在隐藏临时路径，需用户手动恢复
        case rollbackFailed(cause: String, rollbackError: String, tempURL: URL)

        /// 严重程度：回滚失败（遗留隐藏临时文件）最高，改名恢复次之，其余普通跳过最低。
        public var severity: Int {
            switch self {
            case .rollbackFailed: return 2
            case .restoredToAlternate: return 1
            case .missing, .modified, .originalOccupied, .originalFolderMissing, .failed: return 0
            }
        }
    }

    public struct Skip: Equatable {
        public let name: String
        public let reason: SkipReason

        public init(name: String, reason: SkipReason) {
            self.name = name
            self.reason = reason
        }
    }

    public enum Status: Equatable {
        case success, partial, failure
    }

    /// 撤销成功的项：移回后的原路径，或被送进废纸篓的项目在撤销前的路径
    public var undone: [URL]
    public var skipped: [Skip]

    public init(undone: [URL] = [], skipped: [Skip] = []) {
        self.undone = undone
        self.skipped = skipped
    }

    public var status: Status {
        if skipped.isEmpty { return .success }
        return undone.isEmpty ? .failure : .partial
    }

    /// 存在回滚遗留或异地恢复项时，返回最高严重级别项目所在的目录，便于操作历史直接定位。
    public var primaryRecoveryLocation: URL? {
        for skip in skipped {
            if case .rollbackFailed(_, _, let tempURL) = skip.reason {
                return tempURL.deletingLastPathComponent()
            }
        }
        for skip in skipped {
            if case .restoredToAlternate(_, let restoredURL) = skip.reason {
                return restoredURL.deletingLastPathComponent()
            }
        }
        return nil
    }
}

/// 按记录逐项撤销。不硬撤销：任何一项不满足条件就跳过并记下原因，其余照常处理。
public enum UndoExecutor {

    private struct MoveCandidate {
        let displayName: String
        var current: URL
        var currentPath: String
        let original: URL
        let originalPath: String
        let fingerprint: FileFingerprint
    }

    private struct FileIdentity: Hashable {
        let device: Int
        let fileNumber: UInt64

        init(_ fingerprint: FileFingerprint) {
            self.device = fingerprint.device
            self.fileNumber = fingerprint.fileNumber
        }
    }

    /// - trash: 送进废纸篓的实现（主 App 传 `FileManager.trashItem`，测试传临时目录）
    public static func run(_ record: UndoRecord, fileManager: FileManager = .default,
                           trash: (URL) throws -> Void) -> UndoOutcome {
        guard record.restoresByMoving else {
            return runTrash(record, trash: trash)
        }
        return runMoves(record, fileManager: fileManager, trash: trash)
    }

    private static func runTrash(_ record: UndoRecord, trash: (URL) throws -> Void) -> UndoOutcome {
        var outcome = UndoOutcome()
        for item in record.items {
            let name = item.current.lastPathComponent
            guard let reason = validateFingerprint(of: item) else {
                do {
                    try trash(item.current)
                    outcome.undone.append(item.current)
                } catch {
                    outcome.skipped.append(.init(name: name, reason: .failed(error.localizedDescription)))
                }
                continue
            }
            outcome.skipped.append(.init(name: name, reason: reason))
        }
        return outcome
    }

    private static func runMoves(_ record: UndoRecord, fileManager: FileManager,
                                 trash: (URL) throws -> Void) -> UndoOutcome {
        var outcome = UndoOutcome()
        var candidates: [MoveCandidate] = []
        /// 记录未能恢复到原路径的目录（标准化 original 路径），阻止其原下属子项被误移进占位的同名新目录
        var failedOriginalDirs = Set<String>()

        // 1. 动文件前先一次性完成全部指纹校验，避免先移动子项破坏父目录指纹或先移走某项影响链路判断
        for item in record.items {
            let name = item.current.lastPathComponent
            if let reason = validateFingerprint(of: item) {
                outcome.skipped.append(.init(name: name, reason: reason))
                if item.fingerprint.isDirectory, let original = item.original {
                    let currentPath = item.current.standardizedFileURL.path
                    let originalPath = original.standardizedFileURL.path
                    if currentPath != originalPath {
                        failedOriginalDirs.insert(originalPath)
                    }
                }
                continue
            }
            guard let original = item.original else {
                do {
                    try trash(item.current)
                    outcome.undone.append(item.current)
                } catch {
                    outcome.skipped.append(.init(name: name, reason: .failed(error.localizedDescription)))
                }
                continue
            }
            candidates.append(MoveCandidate(
                displayName: name,
                current: item.current,
                currentPath: item.current.standardizedFileURL.path,
                original: original,
                originalPath: original.standardizedFileURL.path,
                fingerprint: item.fingerprint
            ))
        }

        guard !candidates.isEmpty else { return outcome }

        // 2. 在分层前先过滤原父目录已在指纹校验阶段失败的子项，避免子文件被移入原位置新建的同名目录
        if !failedOriginalDirs.isEmpty {
            var kept: [MoveCandidate] = []
            kept.reserveCapacity(candidates.count)
            for candidate in candidates {
                if hasAncestor(in: failedOriginalDirs, forPath: candidate.originalPath) {
                    outcome.skipped.append(.init(name: candidate.displayName, reason: .originalFolderMissing))
                    if candidate.fingerprint.isDirectory, candidate.currentPath != candidate.originalPath {
                        failedOriginalDirs.insert(candidate.originalPath)
                    }
                    continue
                }
                kept.append(candidate)
            }
            candidates = kept
        }

        guard !candidates.isEmpty else { return outcome }

        // 3. 按候选集合内部目录祖先依赖分层（从浅到深），O(N·D)：
        //    同时覆盖 current 祖先（父目录移回会改变子项当前路径）与 original 祖先（子项移回依赖父目录先恢复）；
        //    无父子关系的项（含首尾相接、环形互换）处于同一层。
        var currentDirIndex: [String: Int] = [:]
        var originalDirIndex: [String: Int] = [:]
        for (idx, candidate) in candidates.enumerated() where candidate.fingerprint.isDirectory {
            currentDirIndex[candidate.currentPath] = idx
            originalDirIndex[candidate.originalPath] = idx
        }

        let layers: [[MoveCandidate]]
        if currentDirIndex.isEmpty && originalDirIndex.isEmpty {
            layers = [candidates]
        } else {
            var memoDepth = Array(repeating: -1, count: candidates.count)
            var visiting = Set<Int>()
            func depth(of index: Int) -> Int {
                if memoDepth[index] >= 0 { return memoDepth[index] }
                guard visiting.insert(index).inserted else { return 0 }
                var best = 0
                PathFormatter.enumerateStrictAncestors(of: candidates[index].currentPath) { ancestor in
                    if let parentIdx = currentDirIndex[ancestor], parentIdx != index {
                        best = max(best, depth(of: parentIdx) + 1)
                    }
                    return false
                }
                PathFormatter.enumerateStrictAncestors(of: candidates[index].originalPath) { ancestor in
                    if let parentIdx = originalDirIndex[ancestor], parentIdx != index {
                        best = max(best, depth(of: parentIdx) + 1)
                    }
                    return false
                }
                visiting.remove(index)
                memoDepth[index] = best
                return best
            }

            var maxLayer = 0
            for idx in candidates.indices {
                maxLayer = max(maxLayer, depth(of: idx))
            }
            var grouped: [[MoveCandidate]] = Array(repeating: [], count: maxLayer + 1)
            for (idx, candidate) in candidates.enumerated() {
                grouped[memoDepth[idx]].append(candidate)
            }
            layers = grouped
        }

        // 每层成功还原的目录映射（按层保存，逐层至多匹配一次，既支持多层嵌套又不发生同层首尾相接连锁替换）
        var renamedLayers: [[String: String]] = []

        for layer in layers {
            guard !layer.isEmpty else { continue }
            var prepared: [MoveCandidate] = []
            prepared.reserveCapacity(layer.count)
            for var candidate in layer {
                if !failedOriginalDirs.isEmpty && hasAncestor(in: failedOriginalDirs, forPath: candidate.originalPath) {
                    outcome.skipped.append(.init(name: candidate.displayName, reason: .originalFolderMissing))
                    if candidate.fingerprint.isDirectory, candidate.currentPath != candidate.originalPath {
                        failedOriginalDirs.insert(candidate.originalPath)
                    }
                    continue
                }
                if !renamedLayers.isEmpty {
                    var rewrittenPath = candidate.currentPath
                    for layerMap in renamedLayers {
                        rewrittenPath = PathFormatter.rewriteAncestorPrefix(of: rewrittenPath, using: layerMap)
                    }
                    if rewrittenPath != candidate.currentPath {
                        candidate.currentPath = rewrittenPath
                        candidate.current = URL(fileURLWithPath: rewrittenPath)
                    }
                }
                prepared.append(candidate)
            }
            guard !prepared.isEmpty else { continue }

            let layerResult = executeMoveLayer(prepared, fileManager: fileManager, outcome: &outcome)
            if !layerResult.failedOriginalDirs.isEmpty {
                failedOriginalDirs.formUnion(layerResult.failedOriginalDirs)
            }
            if !layerResult.renamedDirectories.isEmpty {
                renamedLayers.append(layerResult.renamedDirectories)
            }
        }

        return outcome
    }

    private struct LayerResult {
        var renamedDirectories: [String: String] = [:]
        var failedOriginalDirs = Set<String>()
    }

    private static func executeMoveLayer(_ layer: [MoveCandidate], fileManager: FileManager,
                                         outcome: inout UndoOutcome) -> LayerResult {
        var result = LayerResult()
        var active: [MoveCandidate] = []
        active.reserveCapacity(layer.count)

        // 1. 过滤原父目录缺失的项（同层内缓存父目录存在性，避免同目录千项重复 stat）
        var parentExistsCache: [String: Bool] = [:]
        for candidate in layer {
            let parentDir = candidate.original.deletingLastPathComponent()
            let parentPath = parentDir.path
            let exists: Bool
            if let cached = parentExistsCache[parentPath] {
                exists = cached
            } else {
                let checked = directoryExists(parentDir, fileManager: fileManager)
                parentExistsCache[parentPath] = checked
                exists = checked
            }
            guard exists else {
                outcome.skipped.append(.init(name: candidate.displayName, reason: .originalFolderMissing))
                recordFailedDirectoryIfNeeded(candidate, into: &result)
                continue
            }
            active.append(candidate)
        }

        guard !active.isEmpty else { return result }

        // 2. O(N) 占用检查与反向依赖传播：
        //    - 每项仅读取一次 original 身份，避免循环内重复 stat；
        //    - 目标位置的文件与自身相同（大小写不敏感文件系统上的纯大小写改名）或属于本层仍待移走的项不视为占用；
        //    - 若某项因外部占用或目标重复被剔除，沿反向依赖队列级联剔除依赖它腾出位置的前驱项。
        let originalIdentities: [FileIdentity?] = active.map {
            FileFingerprint.captureIdentity($0.original).map(FileIdentity.init)
        }
        let targetKeys: [String] = active.map { $0.originalPath.lowercased() }
        var targetCounts: [String: Int] = [:]
        targetCounts.reserveCapacity(active.count)
        for key in targetKeys {
            targetCounts[key, default: 0] += 1
        }

        var removed = Array(repeating: false, count: active.count)
        var activeIndicesByIdentity: [FileIdentity: Set<Int>] = [:]
        var waitersByIdentity: [FileIdentity: [Int]] = [:]

        for i in active.indices {
            if targetCounts[targetKeys[i], default: 0] > 1 {
                removed[i] = true
            } else {
                let selfId = FileIdentity(active[i].fingerprint)
                activeIndicesByIdentity[selfId, default: []].insert(i)
                if let occId = originalIdentities[i] {
                    waitersByIdentity[occId, default: []].append(i)
                }
            }
        }

        var queue: [Int] = []
        for i in active.indices where !removed[i] {
            if let occId = originalIdentities[i], activeIndicesByIdentity[occId]?.isEmpty ?? true {
                removed[i] = true
                queue.append(i)
            }
        }

        var head = 0
        while head < queue.count {
            let idx = queue[head]
            head += 1
            let selfId = FileIdentity(active[idx].fingerprint)
            activeIndicesByIdentity[selfId]?.remove(idx)
            if activeIndicesByIdentity[selfId]?.isEmpty ?? true {
                activeIndicesByIdentity.removeValue(forKey: selfId)
                if let waiters = waitersByIdentity[selfId] {
                    for waiter in waiters where !removed[waiter] {
                        removed[waiter] = true
                        queue.append(waiter)
                    }
                }
            }
        }

        var survivingIndices: [Int] = []
        survivingIndices.reserveCapacity(active.count)
        for i in active.indices {
            if removed[i] {
                outcome.skipped.append(.init(name: active[i].displayName, reason: .originalOccupied))
                recordFailedDirectoryIfNeeded(active[i], into: &result)
            } else {
                survivingIndices.append(i)
            }
        }

        guard !survivingIndices.isEmpty else { return result }

        // 3. O(N) 识别需要通过临时名中转的项：凡是其 current 位置被本层任意项（包括自己）作为 original 占用的，先移到同目录临时名
        var needsStaging = Set<Int>()
        for i in survivingIndices {
            if let occId = originalIdentities[i], let peers = activeIndicesByIdentity[occId] {
                needsStaging.formUnion(peers)
            }
        }

        var moveSources: [Int: URL] = [:]
        var stagedFlags = Set<Int>()
        var readyIndices: [Int] = []
        readyIndices.reserveCapacity(survivingIndices.count)

        for idx in survivingIndices {
            let candidate = active[idx]
            if needsStaging.contains(idx) {
                do {
                    let temp = try ExclusiveRename.stage(candidate.current, prefix: "finderright-undo", fileManager: fileManager)
                    moveSources[idx] = temp
                    stagedFlags.insert(idx)
                    readyIndices.append(idx)
                } catch {
                    outcome.skipped.append(.init(name: candidate.displayName, reason: .failed(error.localizedDescription)))
                    recordFailedDirectoryIfNeeded(candidate, into: &result)
                }
            } else {
                moveSources[idx] = candidate.current
                readyIndices.append(idx)
            }
        }

        // 4. Phase 2：原子无覆盖移回 original；失败时安全回滚且保留结构化异常信息供上层高亮提示
        for idx in readyIndices {
            let candidate = active[idx]
            guard let sourceURL = moveSources[idx] else { continue }
            do {
                try ExclusiveRename.moveWithoutOverwriting(sourceURL, to: candidate.original, fileManager: fileManager)
                outcome.undone.append(candidate.original)
                if candidate.fingerprint.isDirectory && candidate.currentPath != candidate.originalPath {
                    result.renamedDirectories[candidate.currentPath] = candidate.originalPath
                }
            } catch {
                let isExists = (error as? ExclusiveRename.Failure)?.isDestinationExists ?? false
                let reason: UndoOutcome.SkipReason
                if stagedFlags.contains(idx) {
                    let rollback = ExclusiveRename.rollbackStaged(
                        sourceURL, to: candidate.current,
                        isDirectory: candidate.fingerprint.isDirectory,
                        fileManager: fileManager
                    )
                    switch rollback {
                    case .restoredOriginal:
                        reason = isExists ? .originalOccupied : .failed(error.localizedDescription)
                    case .relocated(let restoredURL):
                        reason = .restoredToAlternate(cause: error.localizedDescription, restoredURL: restoredURL)
                    case .failed(let tempURL, let rollbackError):
                        reason = .rollbackFailed(
                            cause: error.localizedDescription,
                            rollbackError: rollbackError,
                            tempURL: tempURL
                        )
                    }
                } else {
                    reason = isExists ? .originalOccupied : .failed(error.localizedDescription)
                }
                outcome.skipped.append(.init(name: candidate.displayName, reason: reason))
                recordFailedDirectoryIfNeeded(candidate, into: &result)
            }
        }

        return result
    }

    private static func recordFailedDirectoryIfNeeded(_ candidate: MoveCandidate, into result: inout LayerResult) {
        guard candidate.fingerprint.isDirectory else { return }
        if candidate.currentPath != candidate.originalPath {
            result.failedOriginalDirs.insert(candidate.originalPath)
        }
    }

    private static func hasAncestor(in directoryPaths: Set<String>, forPath path: String) -> Bool {
        var matched = false
        PathFormatter.enumerateStrictAncestors(of: path) { ancestor in
            if directoryPaths.contains(ancestor) {
                matched = true
                return true
            }
            return false
        }
        return matched
    }

    private static func validateFingerprint(of item: UndoRecord.Item) -> UndoOutcome.SkipReason? {
        switch item.fingerprint.validateOnDisk(at: item.current) {
        case .matched:
            return nil
        case .missing:
            return .missing
        case .modified:
            return .modified
        }
    }

    private static func directoryExists(_ url: URL, fileManager: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }
}
