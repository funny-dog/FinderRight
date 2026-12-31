import Foundation
import Darwin

/// 「移动到 / 复制到常用目录」的纯逻辑：菜单显示名与移动前检查。扩展与主 App 共用。
public enum FavoriteDirectories {

    /// 统一规范化常用目录路径（去除多余的 `..` 与尾斜杠），用于去重与匹配。
    public static func normalizedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    public static func contains(_ path: String, in paths: [String]) -> Bool {
        let target = normalizedPath(path)
        return paths.contains { normalizedPath($0) == target }
    }

    /// 尝试追加常用目录；已存在时返回 nil，调用方可区分「已添加」与「已在列表中」。
    public static func adding(_ path: String, to paths: [String]) -> [String]? {
        let target = normalizedPath(path)
        guard !contains(target, in: paths) else { return nil }
        return paths + [target]
    }

    /// 尝试移出常用目录；列表中不存在时返回 nil。
    public static func removing(_ path: String, from paths: [String]) -> [String]? {
        let target = normalizedPath(path)
        let filtered = paths.filter { normalizedPath($0) != target }
        return filtered.count == paths.count ? nil : filtered
    }

    /// 子菜单里每个常用目录的显示名：默认取目录名；目录名重复时附上上级路径加以区分
    /// （如两个 Downloads：「Downloads — ~」「Downloads — /Volumes/E」）。
    public static func displayNames(for paths: [String], home: String) -> [String] {
        let names = paths.map { path -> String in
            let name = (path as NSString).lastPathComponent
            return name.isEmpty ? path : name
        }
        var counts: [String: Int] = [:]
        names.forEach { counts[$0, default: 0] += 1 }
        return zip(paths, names).map { path, name in
            guard counts[name, default: 0] > 1 else { return name }
            let parent = URL(fileURLWithPath: (path as NSString).deletingLastPathComponent)
            return "\(name) — \(PathFormatter.string(for: [parent], format: .tilde, home: home))"
        }
    }

    /// 右键菜单、服务菜单与设置页共用的显示顺序，保证三处一致：
    /// 关闭「按最近使用排序」时就是手动顺序；开启时用过的目录按最近使用时间倒序排在前面，
    /// 从未用过的保持手动顺序排在后面。手动顺序本身不被改写，关掉开关即可恢复
    public static func ordered(_ paths: [String], lastUsed: [String: Double], byRecent: Bool) -> [String] {
        guard byRecent else { return paths }
        return paths.enumerated().sorted { a, b in
            switch (lastUsed[a.element], lastUsed[b.element]) {
            case let (x?, y?) where x != y: return x > y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.offset < b.offset
            }
        }.map(\.element)
    }

    /// 把设置页输入框里的文本拆成候选路径，兼容「复制路径」的各种格式：
    /// 绝对路径、~ 路径、file:// URL 每行一项；终端转义路径以空格分隔，支持单引号、双引号与反斜杠转义。
    /// 只做文本层面的拆分与反转义，存在性、是否目录与白名单由调用方校验。
    public static func candidatePaths(fromInput text: String) -> [String] {
        text.components(separatedBy: .newlines).flatMap { rawLine -> [String] in
            // 路径必以 / 或 ~ 开头，去掉行首空白不会误伤；行尾空格可能是真实目录名的一部分，保留
            let line = String(rawLine.drop(while: { $0 == " " || $0 == "\t" }))
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
            if line.lowercased().hasPrefix("file://") {
                guard let url = URL(string: line), url.isFileURL else { return [line] }
                return [url.path]
            }
            if line.contains(where: { $0 == "'" || $0 == "\"" || $0 == "\\" }),
               let words = shellWords(line) {
                return words
            }
            return [line]
        }
    }

    /// 按 shell 规则拆词；引号不配对时返回 nil，由调用方按普通路径处理（如目录名本身含单引号）
    static func shellWords(_ line: String) -> [String]? {
        var words: [String] = []
        var current = ""
        var inWord = false
        var chars = line.makeIterator()
        while let c = chars.next() {
            switch c {
            case " ", "\t":
                if inWord { words.append(current); current = ""; inWord = false }
            case "'":
                inWord = true
                var closed = false
                while let q = chars.next() {
                    if q == "'" { closed = true; break }
                    current.append(q)
                }
                guard closed else { return nil }
            case "\"":
                inWord = true
                var closed = false
                while let q = chars.next() {
                    if q == "\"" { closed = true; break }
                    if q == "\\" {
                        // 双引号内反斜杠只转义 " \ $ `，其余原样保留
                        guard let next = chars.next() else { return nil }
                        if !"\"\\$`".contains(next) { current.append(q) }
                        current.append(next)
                    } else {
                        current.append(q)
                    }
                }
                guard closed else { return nil }
            case "\\":
                inWord = true
                guard let next = chars.next() else { return nil }
                current.append(next)
            default:
                inWord = true
                current.append(c)
            }
        }
        if inWord { words.append(current) }
        return words
    }
}

/// Finder 菜单只读取内存；每个目录独立在后台检查，避免断开的网络盘阻塞右键或其他目录。
public final class FavoriteDirectoryAvailability {
    private let lock = NSLock()
    private var entries: [String: (unavailable: Bool, checkedAt: TimeInterval)] = [:]
    private var checking: Set<String> = []
    private let check: (String) -> Bool?

    public init(check: ((String) -> Bool?)? = nil) {
        self.check = check ?? Self.isAvailable
    }

    /// nil 表示权限或设备状态不明，不能据此认定目录失效；调用方须在后台检查。
    public static func isAvailable(_ path: String) -> Bool? {
        var info = stat()
        if stat(path, &info) == 0 { return info.st_mode & S_IFMT == S_IFDIR }
        return errno == ENOENT || errno == ENOTDIR ? false : nil
    }

    // shortcut: 按需每隔 5 秒后台复查，结果在下次展开菜单时生效；需要实时变化时接入目录事件通知。
    public func unavailablePaths(in paths: [String], now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Set<String> {
        let paths = Set(paths)
        lock.lock()
        entries = entries.filter { paths.contains($0.key) }
        let unavailable = Set(entries.filter { $0.value.unavailable }.keys)
        let refresh = paths.filter { path in
            !checking.contains(path) && (entries[path].map { now - $0.checkedAt >= 5 } ?? true)
        }
        checking.formUnion(refresh)
        lock.unlock()

        for path in refresh {
            DispatchQueue.global(qos: .utility).async {
                let unavailable = self.check(path) == false
                self.lock.lock()
                self.entries[path] = (unavailable, now)
                self.checking.remove(path)
                self.lock.unlock()
            }
        }
        return unavailable
    }
}

/// 移动 / 复制单个项目到目标目录前的检查。
public enum FileTransferCheck: Equatable {
    /// 可以执行
    case ok
    /// 移动到它当前所在的目录：无需操作
    case alreadyInDestination
    /// 目标就是该项目本身或位于它内部（文件夹放进自己里面）
    case destinationInsideSource

    public enum Mode: String {
        case move, copy
    }

    /// 只做路径层面的判断（不访问文件系统），调用方需传入已规范化的绝对路径
    public static func check(source: String, destinationDirectory: String, mode: Mode) -> FileTransferCheck {
        let src = PathFormatter.trimmingTrailingSlashes(source)
        let dest = PathFormatter.trimmingTrailingSlashes(destinationDirectory)
        if dest == src || dest.hasPrefix(src + "/") {
            return .destinationInsideSource
        }
        if mode == .move, (src as NSString).deletingLastPathComponent == dest {
            return .alreadyInDestination
        }
        return .ok
    }
}

/// 批量移动 / 复制中单个输入项的互斥结果分类。
public enum FileTransferItemOutcome: Equatable {
    /// 已完成移动或复制；`destination` 为自动编号后的真实落盘位置，`original` 仅移动时有值，`fingerprint` 为该项完成当下立即采集的指纹。
    case completed(destination: URL, original: URL?, fingerprint: FileFingerprint?)
    /// 未完成（包含源文件缺失、目标位于源内部、权限或磁盘写入失败）。
    case failed(reason: String, isMissing: Bool)
    /// 移动时源文件已在目标目录，无需改动。
    case skippedAlreadyInDestination
    /// 传输该项过程中被用户中途取消；未完成的目标产物已清理，源文件保持完好。
    case cancelled
    /// 用户取消批次后，在开始处理该项前即停止，未做任何磁盘写入。
    case notStarted
}

/// 批量移动 / 复制中单个输入项的结果记录（保持原始输入顺序）。
public struct FileTransferItemResult: Equatable {
    public let sourcePath: String
    public let outcome: FileTransferItemOutcome

    public init(sourcePath: String, outcome: FileTransferItemOutcome) {
        self.sourcePath = sourcePath
        self.outcome = outcome
    }

    public var sourceName: String {
        URL(fileURLWithPath: sourcePath).lastPathComponent
    }

    public var destinationURL: URL? {
        if case .completed(let destination, _, _) = outcome { return destination }
        return nil
    }

    public var originalURL: URL? {
        if case .completed(_, let original, _) = outcome { return original }
        return nil
    }
}

/// 批量移动 / 复制过程中的实时进度快照（包含整体项目数与当前项真实字节进度）。
public struct FileTransferBatchProgress: Equatable {
    public let processedCount: Int
    public let totalCount: Int
    public let currentIndex: Int?
    public let currentSourcePath: String?
    public let currentItemBytes: FileTransferByteProgress?
    public let completedCount: Int
    public let failedCount: Int
    public let skippedCount: Int
    public let latestResult: FileTransferItemResult?

    public init(
        processedCount: Int,
        totalCount: Int,
        currentIndex: Int?,
        currentSourcePath: String?,
        currentItemBytes: FileTransferByteProgress? = nil,
        completedCount: Int,
        failedCount: Int,
        skippedCount: Int,
        latestResult: FileTransferItemResult?
    ) {
        self.processedCount = processedCount
        self.totalCount = totalCount
        self.currentIndex = currentIndex
        self.currentSourcePath = currentSourcePath
        self.currentItemBytes = currentItemBytes
        self.completedCount = completedCount
        self.failedCount = failedCount
        self.skippedCount = skippedCount
        self.latestResult = latestResult
    }
}

/// 批量移动 / 复制结果：严格互斥区分已完成、失败（含缺失源）、已跳过、中途取消与未开始，保留编号后路径、原路径及逐项即时指纹。
public struct FileTransferBatchResult: Equatable {
    public struct Pair: Equatable {
        public let current: URL
        public let original: URL?

        public init(current: URL, original: URL?) {
            self.current = current
            self.original = original
        }
    }

    public var done: [URL] = []
    public var transferred: [Pair] = []
    public var undoableItems: [UndoRecord.Item] = []
    public var itemResults: [FileTransferItemResult] = []
    public var failed: Int = 0
    public var missing: Int = 0
    public var alreadyInDestination: Int = 0
    public var cancelledInFlight: Int = 0
    public var notStarted: Int = 0
    public var fingerprintFailedCount: Int = 0
    public var cancelled: Bool = false
    public var firstError: String?

    public init() {}

    /// 构造整批在开始前即被取消的结果（零磁盘写入，全部项标记为未开始）。
    public static func cancelledBeforeStart(sourcePaths: [String]) -> FileTransferBatchResult {
        var result = FileTransferBatchResult()
        result.cancelled = true
        result.notStarted = sourcePaths.count
        result.itemResults = sourcePaths.map { FileTransferItemResult(sourcePath: $0, outcome: .notStarted) }
        return result
    }

    /// 是否全部源文件均不存在（无成功、无已在目标目录、无中途取消、无未开始、且所有项均因源缺失失败）
    public func allSourcesMissing(totalCount: Int) -> Bool {
        done.isEmpty && alreadyInDestination == 0 && cancelledInFlight == 0 && notStarted == 0 && missing == totalCount && missing == failed
    }
}

public enum FileTransferBatch {

    /// 执行批量移动到 / 复制到目标目录（无取消回调兼容入口）。调用方须已确认 `destDir` 为存在的目录。
    public static func execute(
        sourcePaths: [String],
        destDir: URL,
        mode: FileTransferCheck.Mode,
        missingSourceMessage: String,
        destinationInsideSourceMessage: String,
        fileManager: FileManager = .default
    ) -> FileTransferBatchResult {
        execute(
            sourcePaths: sourcePaths,
            destDir: destDir,
            mode: mode,
            missingSourceMessage: missingSourceMessage,
            destinationInsideSourceMessage: destinationInsideSourceMessage,
            fileManager: fileManager,
            isCancelled: { false },
            captureFingerprint: nil,
            onProgress: nil
        )
    }

    /// 执行批量移动到 / 复制到目标目录，支持单项内分块字节进度与中途取消、逐项完成即采指纹与整体进度回调。
    ///
    /// 取消语义：
    /// - 取消发生在某项开始前：当前项及后续所有项标记为 `.notStarted`，置 `cancelled = true` 并立刻停止；
    /// - 取消发生在某项分块复制或跨卷移动途中：立即清理未完成的半成品目标并保持源文件完好，当前项标记为 `.cancelled`，
    ///   后续所有项标记为 `.notStarted`，置 `cancelled = true` 并立刻停止；此前已完成项仍保留且可安全撤销；
    /// - 取消信号在最后一项落盘完成后才到达：最后一项已落地且无未完成项，`cancelled` 保持 `false`。
    public static func execute(
        sourcePaths: [String],
        destDir: URL,
        mode: FileTransferCheck.Mode,
        missingSourceMessage: String,
        destinationInsideSourceMessage: String,
        fileManager: FileManager = .default,
        chunkSize: Int = FileTransferExecutor.defaultChunkSize,
        scratchRegistry: ScratchDirectoryRegistry = ScratchDirectoryRegistry(),
        forceCrossVolumeMove: Bool = false,
        isCancelled: () -> Bool = { false },
        captureFingerprint: ((URL) -> FileFingerprint?)? = FileFingerprint.capture,
        onProgress: ((FileTransferBatchProgress) -> Void)? = nil
    ) -> FileTransferBatchResult {
        let destPath = destDir.resolvingSymlinksInPath().path
        let totalCount = sourcePaths.count
        var result = FileTransferBatchResult()
        result.itemResults.reserveCapacity(totalCount)

        itemLoop: for index in 0..<totalCount {
            if isCancelled() {
                result.cancelled = true
                for remainingIndex in index..<totalCount {
                    result.notStarted += 1
                    result.itemResults.append(
                        FileTransferItemResult(sourcePath: sourcePaths[remainingIndex], outcome: .notStarted)
                    )
                }
                break itemLoop
            }

            let sourcePath = sourcePaths[index]
            let processedBefore = result.done.count + result.failed + result.alreadyInDestination
            onProgress?(FileTransferBatchProgress(
                processedCount: processedBefore,
                totalCount: totalCount,
                currentIndex: index,
                currentSourcePath: sourcePath,
                currentItemBytes: nil,
                completedCount: result.done.count,
                failedCount: result.failed,
                skippedCount: result.alreadyInDestination,
                latestResult: nil
            ))

            let sourceURL = URL(fileURLWithPath: sourcePath)
            let itemResult: FileTransferItemResult

            // 使用不跟随符号链接的检查，悬空符号链接仍按存在处理，真正缺失则计入失败
            if !UniqueName.itemExists(atPath: sourcePath) {
                result.missing += 1
                result.failed += 1
                if result.firstError == nil { result.firstError = missingSourceMessage }
                itemResult = FileTransferItemResult(
                    sourcePath: sourcePath,
                    outcome: .failed(reason: missingSourceMessage, isMissing: true)
                )
            } else {
                switch FileTransferCheck.check(
                    source: sourceURL.resolvingSymlinksInPath().path,
                    destinationDirectory: destPath,
                    mode: mode
                ) {
                case .alreadyInDestination:
                    result.alreadyInDestination += 1
                    itemResult = FileTransferItemResult(
                        sourcePath: sourcePath,
                        outcome: .skippedAlreadyInDestination
                    )
                case .destinationInsideSource:
                    result.failed += 1
                    if result.firstError == nil { result.firstError = destinationInsideSourceMessage }
                    itemResult = FileTransferItemResult(
                        sourcePath: sourcePath,
                        outcome: .failed(reason: destinationInsideSourceMessage, isMissing: false)
                    )
                case .ok:
                    do {
                        let destURL = try FileTransferExecutor.transferItem(
                            from: sourceURL,
                            into: destDir,
                            mode: mode,
                            chunkSize: chunkSize,
                            fileManager: fileManager,
                            scratchRegistry: scratchRegistry,
                            forceCrossVolumeMove: forceCrossVolumeMove,
                            isCancelled: isCancelled,
                            onProgress: { byteProgress in
                                onProgress?(FileTransferBatchProgress(
                                    processedCount: processedBefore,
                                    totalCount: totalCount,
                                    currentIndex: index,
                                    currentSourcePath: sourcePath,
                                    currentItemBytes: byteProgress,
                                    completedCount: result.done.count,
                                    failedCount: result.failed,
                                    skippedCount: result.alreadyInDestination,
                                    latestResult: nil
                                ))
                            }
                        )
                        let originalURL: URL? = mode == .move ? sourceURL : nil
                        let fingerprint = captureFingerprint?(destURL)
                        if let fingerprint {
                            result.undoableItems.append(
                                UndoRecord.Item(current: destURL, original: originalURL, fingerprint: fingerprint)
                            )
                        } else if captureFingerprint != nil {
                            result.fingerprintFailedCount += 1
                        }
                        result.done.append(destURL)
                        result.transferred.append(.init(current: destURL, original: originalURL))
                        itemResult = FileTransferItemResult(
                            sourcePath: sourcePath,
                            outcome: .completed(destination: destURL, original: originalURL, fingerprint: fingerprint)
                        )
                    } catch FileTransferExecutor.Failure.cancelled {
                        result.cancelled = true
                        result.cancelledInFlight += 1
                        result.itemResults.append(
                            FileTransferItemResult(sourcePath: sourcePath, outcome: .cancelled)
                        )
                        if index + 1 < totalCount {
                            for remainingIndex in (index + 1)..<totalCount {
                                result.notStarted += 1
                                result.itemResults.append(
                                    FileTransferItemResult(sourcePath: sourcePaths[remainingIndex], outcome: .notStarted)
                                )
                            }
                        }
                        break itemLoop
                    } catch {
                        result.failed += 1
                        let message = error.localizedDescription
                        if result.firstError == nil { result.firstError = message }
                        itemResult = FileTransferItemResult(
                            sourcePath: sourcePath,
                            outcome: .failed(reason: message, isMissing: false)
                        )
                    }
                }
            }

            result.itemResults.append(itemResult)
            let processedAfter = result.done.count + result.failed + result.alreadyInDestination
            onProgress?(FileTransferBatchProgress(
                processedCount: processedAfter,
                totalCount: totalCount,
                currentIndex: nil,
                currentSourcePath: nil,
                currentItemBytes: nil,
                completedCount: result.done.count,
                failedCount: result.failed,
                skippedCount: result.alreadyInDestination,
                latestResult: itemResult
            ))
        }

        return result
    }
}
