import Foundation
import Darwin

/// 批量重命名规则。只改主文件名，扩展名保持不变（普通文件夹整体视为主文件名，文件包保留扩展名）。
public enum BatchRenameCase: Equatable {
    case lower, upper, capitalized
}

public enum BatchRenameRule: Equatable {
    /// 查找并替换；regex 为 true 时 `with` 支持 `$1` 捕获组
    case replace(find: String, with: String, regex: Bool)
    case affix(prefix: String, suffix: String)
    /// 「文本 + 序号」，序号按名称顺序从 start 起，不足 digits 位补零
    case sequence(text: String, start: Int, digits: Int)
    /// 把修改日期按 format 写进名称的开头或结尾，与原名用空格隔开
    case date(format: String, atStart: Bool)
    /// 修改名称的大小写（扩展名不变）
    case letterCase(BatchRenameCase)

    /// 正则不合法时规则无法生效，供界面提示
    public var isInvalid: Bool {
        if case .replace(let find, _, true) = self, !find.isEmpty {
            return (try? NSRegularExpression(pattern: find)) == nil
        }
        return false
    }
}

public struct BatchRenameEntry: Equatable {
    public enum Problem: Equatable {
        /// 新名称为空、含路径分隔符或控制字符，或过长
        case invalidName
        /// 与本批其他项的新名称相同（不区分大小写）
        case duplicate
        /// 目标位置已有同名项目（不属于本批）
        case exists
    }

    public let source: URL
    public let newName: String
    public let problem: Problem?

    public init(source: URL, newName: String, problem: Problem?) {
        self.source = source
        self.newName = newName
        self.problem = problem
    }

    public var isChanged: Bool { newName != source.lastPathComponent }
    public var isReady: Bool { problem == nil && isChanged }
}

public struct BatchRenameResult: Equatable {
    public struct Pair: Equatable {
        /// 改名前的原始路径
        public let from: URL
        /// 改名完成后在磁盘上的实际路径
        public let to: URL
        /// 撤销时应恢复到的实际目标路径；通常等于 `from`，若祖先目录改名失败并回滚到其他位置，则位于该实际目录内
        public let undoOriginal: URL

        public init(from: URL, to: URL, undoOriginal: URL? = nil) {
            self.from = from
            self.to = to
            self.undoOriginal = undoOriginal ?? from
        }
    }

    public init() {}

    public var renamed: [Pair] = []
    /// 未能改名的项：原文件名与原因
    public var failures: [(name: String, reason: String)] = []

    public static func == (lhs: BatchRenameResult, rhs: BatchRenameResult) -> Bool {
        lhs.renamed == rhs.renamed
            && lhs.failures.map(\.name) == rhs.failures.map(\.name)
            && lhs.failures.map(\.reason) == rhs.failures.map(\.reason)
    }
}

public enum BatchRename {

    /// 不随规则变化的文件预计算信息（排序结果、基名/扩展名、父目录前缀与修改日期），供批量重命名预览复用。
    public struct PreparedItem {
        public let source: URL
        public let sourceName: String
        public let baseName: String
        public let ext: String
        public let parentPath: String
        public let parentLowerPrefix: String
        public let modificationDate: Date?
    }

    public struct PreparedContext {
        public let items: [PreparedItem]
        public let sourcePathKeys: Set<String>
    }

    /// 一次性完成访达式自然排序、基名/扩展名拆分与文件修改时间采集。
    public static func prepare(items: [URL], fileManager: FileManager = .default) -> PreparedContext {
        let sorted = items.sorted {
            let cmp = $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return $0.path.localizedStandardCompare($1.path) == .orderedAscending
        }

        let isDefaultFM = fileManager === FileManager.default
        var preparedItems: [PreparedItem] = []
        preparedItems.reserveCapacity(sorted.count)
        var sourcePathKeys: Set<String> = []
        sourcePathKeys.reserveCapacity(sorted.count)

        for url in sorted {
            let (base, ext) = UniqueName.splitName(for: url, fileManager: fileManager)
            let standardized = url.standardizedFileURL
            let sourceName = url.lastPathComponent
            let parentPath = standardized.deletingLastPathComponent().path
            let parentLowerPrefix = PathFormatter.pathPrefix(for: parentPath.lowercased())
            sourcePathKeys.insert(standardized.path.lowercased())

            let modDate: Date?
            if isDefaultFM {
                var st = stat()
                if stat(url.path, &st) == 0 {
                    modDate = Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0)
                } else {
                    modDate = nil
                }
            } else {
                modDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            }

            preparedItems.append(PreparedItem(
                source: url,
                sourceName: sourceName,
                baseName: base,
                ext: ext,
                parentPath: parentPath,
                parentLowerPrefix: parentLowerPrefix,
                modificationDate: modDate
            ))
        }

        return PreparedContext(items: preparedItems, sourcePathKeys: sourcePathKeys)
    }

    /// 复用已预计算的排序与文件属性生成改名计划；中途取消时返回 `nil`。
    public static func plan(
        prepared: PreparedContext,
        rule: BatchRenameRule,
        fileManager: FileManager = .default,
        isCancelled: () -> Bool = { false }
    ) -> [BatchRenameEntry]? {
        guard !isCancelled() else { return nil }
        let items = prepared.items
        guard !items.isEmpty else { return [] }

        let regex: NSRegularExpression? = {
            if case .replace(let find, _, true) = rule, !find.isEmpty { return try? NSRegularExpression(pattern: find) }
            return nil
        }()
        let formatter: DateFormatter? = {
            if case .date(let format, _) = rule, !format.isEmpty {
                let f = DateFormatter()
                f.locale = Locale(identifier: "en_US_POSIX")
                f.dateFormat = format
                return f
            }
            return nil
        }()

        var names: [String] = []
        names.reserveCapacity(items.count)
        var targetKeys: [String] = []
        targetKeys.reserveCapacity(items.count)
        var counts: [String: Int] = [:]
        counts.reserveCapacity(items.count)

        for (index, item) in items.enumerated() {
            if (index & 255) == 0 && isCancelled() { return nil }
            let base = item.baseName
            let ext = item.ext
            let newBase: String
            switch rule {
            case .replace(let find, let replacement, let isRegex):
                if find.isEmpty {
                    newBase = base
                } else if isRegex {
                    if let regex {
                        newBase = regex.stringByReplacingMatches(
                            in: base, range: NSRange(base.startIndex..., in: base), withTemplate: replacement)
                    } else {
                        newBase = base
                    }
                } else {
                    newBase = base.replacingOccurrences(of: find, with: replacement)
                }
            case .affix(let prefix, let suffix):
                newBase = prefix + base + suffix
            case .sequence(let text, let start, let digits):
                newBase = text + formattedSequenceNumber(start: start, index: index, digits: digits)
            case .letterCase(let style):
                switch style {
                case .lower: newBase = base.lowercased()
                case .upper: newBase = base.uppercased()
                case .capitalized: newBase = base.capitalized
                }
            case .date(_, let atStart):
                if let formatter, let date = item.modificationDate {
                    let stamp = formatter.string(from: date)
                    newBase = atStart ? "\(stamp) \(base)" : "\(base) \(stamp)"
                } else {
                    newBase = base
                }
            }
            let name = ext.isEmpty ? newBase : "\(newBase).\(ext)"
            names.append(name)
            let key = item.parentLowerPrefix + name.lowercased()
            targetKeys.append(key)
            counts[key, default: 0] += 1
        }

        let isDefaultFM = fileManager === FileManager.default
        let sourcePaths = prepared.sourcePathKeys
        var result: [BatchRenameEntry] = []
        result.reserveCapacity(items.count)

        for index in items.indices {
            if (index & 255) == 0 && isCancelled() { return nil }
            let item = items[index]
            let name = names[index]
            let targetKey = targetKeys[index]
            var problem: BatchRenameEntry.Problem?
            if name != item.sourceName {
                let (base, ext) = split(name: name)
                if !SafeFileName.isValid(baseName: base, ext: ext) {
                    problem = .invalidName
                } else if counts[targetKey, default: 0] > 1 {
                    problem = .duplicate
                } else if !sourcePaths.contains(targetKey) {
                    let targetPath = PathFormatter.joinPath(item.parentPath, name)
                    let exists = isDefaultFM
                        ? UniqueName.itemExists(atPath: targetPath)
                        : (try? fileManager.attributesOfItem(atPath: targetPath)) != nil
                    if exists {
                        problem = .exists
                    }
                }
            }
            result.append(BatchRenameEntry(source: item.source, newName: name, problem: problem))
        }
        return result
    }

    /// 按规则算出每一项的新名称并标出冲突。结果按名称的访达式顺序排列，序号规则据此编号
    public static func plan(items: [URL], rule: BatchRenameRule, fileManager: FileManager = .default) -> [BatchRenameEntry] {
        let prepared = prepare(items: items, fileManager: fileManager)
        return plan(prepared: prepared, rule: rule, fileManager: fileManager) ?? []
    }

    private enum PendingFailure {
        case plain(name: String, reason: String)
        case rollback(name: String, cause: String, rollback: ExclusiveRename.RollbackOutcome)
    }

    /// 执行改名。按父目录从深到浅分批执行两阶段改名（先全部改成临时名再改成目标名），
    /// 因此既支持同时选择父目录与子文件，也能完成 a→b、b→c 这类首尾相接的改名；
    /// 目标名被抢占时不覆盖（沿用 ExclusiveRename 的追加编号），中途失败的项安全回滚且不静默忽略恢复失败。
    public static func apply(_ entries: [BatchRenameEntry], fileManager: FileManager = .default,
                             localize: (String) -> String = { $0 }) -> BatchRenameResult {
        var result = BatchRenameResult()
        let ready = entries.filter(\.isReady)
        guard !ready.isEmpty else { return result }

        // 按父目录分组，按路径深度从深到浅执行：先完成子目录内改名，再改父目录名
        var groupIndexByDir: [String: Int] = [:]
        var groups: [(directory: URL, depth: Int, order: Int, entries: [BatchRenameEntry])] = []
        for entry in ready {
            let dir = entry.source.deletingLastPathComponent().standardizedFileURL
            let dirKey = dir.path
            if let idx = groupIndexByDir[dirKey] {
                groups[idx].entries.append(entry)
            } else {
                groupIndexByDir[dirKey] = groups.count
                groups.append((dir, dir.pathComponents.count, groups.count, [entry]))
            }
        }
        groups.sort { lhs, rhs in
            if lhs.depth != rhs.depth { return lhs.depth > rhs.depth }
            return lhs.order < rhs.order
        }

        var pendingFailures: [PendingFailure] = []

        for group in groups {
            let countBeforeGroup = result.renamed.count
            let failureCountBeforeGroup = pendingFailures.count
            var staged: [(entry: BatchRenameEntry, temp: URL, isDirectory: Bool)] = []
            for entry in group.entries {
                do {
                    let isDir = UniqueName.isRealDirectory(entry.source, fileManager: fileManager)
                    let temp = try ExclusiveRename.stage(entry.source, prefix: "finderright-rename", fileManager: fileManager)
                    staged.append((entry, temp, isDir))
                } catch {
                    pendingFailures.append(.plain(name: entry.source.lastPathComponent, reason: error.localizedDescription))
                }
            }

            var directoryRelocations: [String: String] = [:]
            /// 仅记录改名失败但实际位置发生变化的目录（不会进入 result.renamed / 撤销记录），需同步重写子项的 undoOriginal
            var failedDirectoryRelocations: [String: String] = [:]
            for (entry, temp, isDir) in staged {
                let directory = entry.source.deletingLastPathComponent()
                let oldPath = entry.source.standardizedFileURL.path
                do {
                    let final = try ExclusiveRename.moveWithConflictResolution(
                        temp, into: directory, preferredName: entry.newName, isDirectory: isDir, fileManager: fileManager
                    )
                    result.renamed.append(.init(from: entry.source, to: final))
                    let newPath = final.standardizedFileURL.path
                    if isDir && oldPath != newPath {
                        directoryRelocations[oldPath] = newPath
                    }
                } catch {
                    let rollback = ExclusiveRename.rollbackStaged(
                        temp, to: entry.source, isDirectory: isDir, fileManager: fileManager
                    )
                    pendingFailures.append(.rollback(
                        name: entry.source.lastPathComponent,
                        cause: error.localizedDescription,
                        rollback: rollback
                    ))
                    if isDir {
                        switch rollback {
                        case .restoredOriginal:
                            break
                        case .relocated(let restoredURL):
                            let newPath = restoredURL.standardizedFileURL.path
                            if oldPath != newPath {
                                directoryRelocations[oldPath] = newPath
                                failedDirectoryRelocations[oldPath] = newPath
                            }
                        case .failed(let tempURL, _):
                            let newPath = tempURL.standardizedFileURL.path
                            if oldPath != newPath {
                                directoryRelocations[oldPath] = newPath
                                failedDirectoryRelocations[oldPath] = newPath
                            }
                        }
                    }
                }
            }

            // 父目录实际位置变化（改名成功、回滚到备用编号名或滞留临时路径）后，
            // 同步重写之前更深层所有子项的成功路径、备用恢复路径与隐藏临时文件路径（每项至多匹配一次）；
            // 若父目录改名失败而迁移到了新位置，同时重写子项的 undoOriginal，避免撤销时将子项移入外部占位目录
            if !directoryRelocations.isEmpty {
                for i in 0..<countBeforeGroup {
                    let pair = result.renamed[i]
                    let currentTo = pair.to.standardizedFileURL.path
                    let updatedTo = PathFormatter.rewriteAncestorPrefix(of: currentTo, using: directoryRelocations)
                    let currentUndo = pair.undoOriginal.standardizedFileURL.path
                    let updatedUndo = failedDirectoryRelocations.isEmpty
                        ? currentUndo
                        : PathFormatter.rewriteAncestorPrefix(of: currentUndo, using: failedDirectoryRelocations)
                    if updatedTo != currentTo || updatedUndo != currentUndo {
                        result.renamed[i] = .init(
                            from: pair.from,
                            to: updatedTo != currentTo ? URL(fileURLWithPath: updatedTo) : pair.to,
                            undoOriginal: updatedUndo != currentUndo ? URL(fileURLWithPath: updatedUndo) : pair.undoOriginal
                        )
                    }
                }
                for i in 0..<failureCountBeforeGroup {
                    guard case .rollback(let name, let cause, let rollback) = pendingFailures[i] else { continue }
                    switch rollback {
                    case .restoredOriginal:
                        break
                    case .relocated(let restoredURL):
                        let currentPath = restoredURL.standardizedFileURL.path
                        let updatedPath = PathFormatter.rewriteAncestorPrefix(of: currentPath, using: directoryRelocations)
                        if updatedPath != currentPath {
                            pendingFailures[i] = .rollback(
                                name: name, cause: cause, rollback: .relocated(URL(fileURLWithPath: updatedPath))
                            )
                        }
                    case .failed(let tempURL, let rollbackError):
                        let currentPath = tempURL.standardizedFileURL.path
                        let updatedPath = PathFormatter.rewriteAncestorPrefix(of: currentPath, using: directoryRelocations)
                        if updatedPath != currentPath {
                            pendingFailures[i] = .rollback(
                                name: name, cause: cause,
                                rollback: .failed(tempURL: URL(fileURLWithPath: updatedPath), errorMessage: rollbackError)
                            )
                        }
                    }
                }
            }
        }

        result.failures = pendingFailures.map { failure in
            switch failure {
            case .plain(let name, let reason):
                return (name, reason)
            case .rollback(let name, let cause, let rollback):
                return (name, ExclusiveRename.rollbackFailureDescription(cause: cause, rollback: rollback, localize: localize))
            }
        }
        return result
    }

    private static func formattedSequenceNumber(start: Int, index: Int, digits: Int) -> String {
        let clampedDigits = max(0, min(digits, 300))
        if start >= 0 {
            let raw = String(UInt64(start) + UInt64(index))
            return String(repeating: "0", count: max(0, clampedDigits - raw.count)) + raw
        }
        let value = start + index
        if value < 0 {
            let raw = String(value.magnitude)
            return "-" + String(repeating: "0", count: max(0, clampedDigits - raw.count)) + raw
        }
        let raw = String(value)
        return String(repeating: "0", count: max(0, clampedDigits - raw.count)) + raw
    }

    private static func split(name: String) -> (base: String, ext: String) {
        let ns = name as NSString
        return (ns.deletingPathExtension, ns.pathExtension)
    }
}

// MARK: - 字符级文件名差异（纯展示计算，不改变改名计划与执行语义）

public struct BatchRenameDiffSegment: Equatable {
    public enum Kind: Equatable {
        case unchanged
        case removed
        case added
    }

    public let text: String
    public let kind: Kind

    public init(text: String, kind: Kind) {
        self.text = text
        self.kind = kind
    }
}

public struct BatchRenameNameDiff: Equatable {
    public let oldSegments: [BatchRenameDiffSegment]
    public let newSegments: [BatchRenameDiffSegment]

    public init(oldSegments: [BatchRenameDiffSegment], newSegments: [BatchRenameDiffSegment]) {
        self.oldSegments = oldSegments
        self.newSegments = newSegments
    }
}

public extension BatchRename {
    /// 按 Swift `Character`（完整字形簇）计算原名与新名的字符级差异。
    /// - 保留多处分离变更之间未修改的文字，不只做首尾公共前后缀裁剪；
    /// - 重复字符按确定性规则对齐（LCS DP + 固定平局偏好），两侧片段始终可精确拼回完整原名与新名；
    /// - 对超长中间段提供有界回退，避免极端输入下的内存与时间开销。
    static func diff(oldName: String, newName: String) -> BatchRenameNameDiff {
        if oldName == newName {
            let segment = oldName.isEmpty ? [] : [BatchRenameDiffSegment(text: oldName, kind: .unchanged)]
            return BatchRenameNameDiff(oldSegments: segment, newSegments: segment)
        }

        let oldChars = Array(oldName)
        let newChars = Array(newName)
        let minCount = min(oldChars.count, newChars.count)

        var prefixLen = 0
        while prefixLen < minCount && oldChars[prefixLen] == newChars[prefixLen] {
            prefixLen += 1
        }

        var suffixLen = 0
        while suffixLen < (minCount - prefixLen)
                && oldChars[oldChars.count - 1 - suffixLen] == newChars[newChars.count - 1 - suffixLen] {
            suffixLen += 1
        }

        var oldSegments: [BatchRenameDiffSegment] = []
        var newSegments: [BatchRenameDiffSegment] = []

        func append(_ chars: ArraySlice<Character>, kind: BatchRenameDiffSegment.Kind, to target: inout [BatchRenameDiffSegment]) {
            guard !chars.isEmpty else { return }
            let text = String(chars)
            if let last = target.last, last.kind == kind {
                target[target.count - 1] = BatchRenameDiffSegment(text: last.text + text, kind: kind)
            } else {
                target.append(BatchRenameDiffSegment(text: text, kind: kind))
            }
        }

        if prefixLen > 0 {
            append(oldChars[0..<prefixLen], kind: .unchanged, to: &oldSegments)
            append(newChars[0..<prefixLen], kind: .unchanged, to: &newSegments)
        }

        let midOld = Array(oldChars[prefixLen..<(oldChars.count - suffixLen)])
        let midNew = Array(newChars[prefixLen..<(newChars.count - suffixLen)])
        let m = midOld.count
        let n = midNew.count

        if m == 0 {
            if n > 0 {
                append(midNew[0..<n], kind: .added, to: &newSegments)
            }
        } else if n == 0 {
            append(midOld[0..<m], kind: .removed, to: &oldSegments)
        } else if m * n <= 65_536 {
            // 递归按「最长公共连续子串」对齐（类似 difflib.SequenceMatcher）：
            // 既保留多处分离变更之间未修改的文字，又避免裸 LCS 把完整单词拆成零散单字母碎片；
            // 平局时固定取更靠左的匹配位置，保证重复字符对齐结果 100% 确定。
            func align(oldRange: Range<Int>, newRange: Range<Int>) {
                let oldLen = oldRange.count
                let newLen = newRange.count
                if oldLen == 0 {
                    if newLen > 0 { append(midNew[newRange], kind: .added, to: &newSegments) }
                    return
                }
                if newLen == 0 {
                    append(midOld[oldRange], kind: .removed, to: &oldSegments)
                    return
                }

                var prevRow = [Int](repeating: 0, count: newLen + 1)
                var currRow = [Int](repeating: 0, count: newLen + 1)
                var bestLen = 0
                var bestOldStart = oldRange.lowerBound
                var bestNewStart = newRange.lowerBound

                for oi in 0..<oldLen {
                    let cOld = midOld[oldRange.lowerBound + oi]
                    for ni in 0..<newLen {
                        if cOld == midNew[newRange.lowerBound + ni] {
                            let run = prevRow[ni] + 1
                            currRow[ni + 1] = run
                            if run > bestLen {
                                bestLen = run
                                bestOldStart = oldRange.lowerBound + oi + 1 - run
                                bestNewStart = newRange.lowerBound + ni + 1 - run
                            }
                        } else {
                            currRow[ni + 1] = 0
                        }
                    }
                    swap(&prevRow, &currRow)
                    for k in 0...newLen { currRow[k] = 0 }
                }

                guard bestLen > 0 else {
                    append(midOld[oldRange], kind: .removed, to: &oldSegments)
                    append(midNew[newRange], kind: .added, to: &newSegments)
                    return
                }

                align(oldRange: oldRange.lowerBound..<bestOldStart,
                      newRange: newRange.lowerBound..<bestNewStart)
                append(midOld[bestOldStart..<(bestOldStart + bestLen)], kind: .unchanged, to: &oldSegments)
                append(midNew[bestNewStart..<(bestNewStart + bestLen)], kind: .unchanged, to: &newSegments)
                align(oldRange: (bestOldStart + bestLen)..<oldRange.upperBound,
                      newRange: (bestNewStart + bestLen)..<newRange.upperBound)
            }

            align(oldRange: 0..<m, newRange: 0..<n)
        } else {
            // 极端超长中间段有界回退
            append(midOld[0..<m], kind: .removed, to: &oldSegments)
            append(midNew[0..<n], kind: .added, to: &newSegments)
        }

        if suffixLen > 0 {
            append(oldChars[(oldChars.count - suffixLen)..<oldChars.count], kind: .unchanged, to: &oldSegments)
            append(newChars[(newChars.count - suffixLen)..<newChars.count], kind: .unchanged, to: &newSegments)
        }

        return BatchRenameNameDiff(oldSegments: oldSegments, newSegments: newSegments)
    }
}
