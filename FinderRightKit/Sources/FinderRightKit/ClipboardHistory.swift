import Foundation
import CoreGraphics

/// 剪贴板历史最大记录条数预设
public enum ClipboardHistoryLimitPreset: Int, CaseIterable, Identifiable {
    case five = 5
    case ten = 10
    case twenty = 20
    case fifty = 50
    case hundred = 100

    public static let defaultLimit = 5

    public var id: Int { rawValue }

    public var titleKey: String {
        switch self {
        case .five: return "5 条"
        case .ten: return "10 条"
        case .twenty: return "20 条"
        case .fifty: return "50 条"
        case .hundred: return "100 条"
        }
    }

    /// 规范化存储的条数配置：旧版预设 15 条平滑迁移为 20 条，其他非预设值回退为默认 5 条
    public static func normalize(_ value: Int) -> Int {
        if value == 15 { return Self.twenty.rawValue }
        return Self(rawValue: value)?.rawValue ?? defaultLimit
    }
}

/// 单条剪贴板历史记录
public struct ClipboardItem: Identifiable, Equatable {
    public enum Kind: Equatable {
        case text(String)
        case image(Data, pixelWidth: Int, pixelHeight: Int)
        case files([URL])
    }

    public let id: UUID
    public let kind: Kind
    public let copiedAt: Date

    public init(id: UUID = UUID(), kind: Kind, copiedAt: Date = Date()) {
        self.id = id
        self.kind = kind
        self.copiedAt = copiedAt
    }

    /// 列表展示用的单行摘要文本（折叠连续空白并限制长度，避免超长文本拖慢排版）
    public var previewText: String {
        switch kind {
        case .text(let text):
            let prefix = String(text.prefix(512))
            let collapsed = prefix
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            if collapsed.isEmpty {
                return text
            }
            return collapsed.count > 160 ? String(collapsed.prefix(160)) + "…" : collapsed
        case .image(_, let width, let height):
            return "\(width) × \(height)"
        case .files(let urls):
            guard let first = urls.first else { return "" }
            return first.lastPathComponent
        }
    }
}

/// 剪贴板历史内存存储（带容量上限与去重置顶）
public struct ClipboardHistoryStore: Equatable {
    public private(set) var items: [ClipboardItem] = []
    public private(set) var limit: Int

    public init(limit: Int = ClipboardHistoryLimitPreset.defaultLimit, items: [ClipboardItem] = []) {
        self.limit = ClipboardHistoryLimitPreset.normalize(limit)
        self.items = items
        trimToLimit()
    }

    /// 记录新内容：忽略空内容，若已存在相同内容则移至顶部，超出上限时淘汰最旧条目
    public mutating func record(_ kind: ClipboardItem.Kind, id: UUID = UUID(), now: Date = Date()) {
        guard Self.isValid(kind) else { return }

        items.removeAll { $0.kind == kind }
        items.insert(ClipboardItem(id: id, kind: kind, copiedAt: now), at: 0)
        trimToLimit()
    }

    /// 按捕获序号回填记录（供后台异步图片编码完成后归位）：
    /// - 若已存在相同内容且既有记录更新（序号更大或相等），则忽略本次较旧记录；
    /// - 否则移除较旧的重复项，按捕获序号降序插入正确位置并按 limit 淘汰最旧项，不淘汰更新的记录；
    /// - 返回是否对历史列表产生了实际变更。
    @discardableResult
    public mutating func recordOrdered(
        _ kind: ClipboardItem.Kind,
        id: UUID = UUID(),
        copiedAt: Date = Date(),
        sequence: UInt64,
        sequenceOf: (ClipboardItem) -> UInt64
    ) -> Bool {
        guard Self.isValid(kind) else { return false }

        if let existingIndex = items.firstIndex(where: { $0.kind == kind }) {
            if sequenceOf(items[existingIndex]) >= sequence {
                return false
            }
            items.remove(at: existingIndex)
        }

        let insertIndex = items.firstIndex(where: { sequenceOf($0) < sequence }) ?? items.endIndex
        guard insertIndex < limit else { return false }
        items.insert(ClipboardItem(id: id, kind: kind, copiedAt: copiedAt), at: insertIndex)
        trimToLimit()
        return true
    }

    private static func isValid(_ kind: ClipboardItem.Kind) -> Bool {
        switch kind {
        case .text(let string):
            return !string.isEmpty
        case .image(let data, let width, let height):
            return !data.isEmpty && width > 0 && height > 0
        case .files(let urls):
            return !urls.isEmpty
        }
    }

    public mutating func setLimit(_ newLimit: Int) {
        limit = ClipboardHistoryLimitPreset.normalize(newLimit)
        trimToLimit()
    }

    public mutating func remove(id: UUID) {
        items.removeAll { $0.id == id }
    }

    public mutating func clear() {
        items.removeAll()
    }

    /// 按搜索词大小写不敏感过滤条目（空白搜索词返回原列表并保持顺序）。
    /// 匹配文本正文、文件条目的文件名与路径；纯图片条目在有搜索词时不匹配。
    public static func filteredItems(_ items: [ClipboardItem], query: String) -> [ClipboardItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return items }
        return items.filter { matches($0, query: trimmed) }
    }

    private static func matches(_ item: ClipboardItem, query: String) -> Bool {
        switch item.kind {
        case .text(let text):
            return text.localizedCaseInsensitiveContains(query)
        case .files(let urls):
            return urls.contains { url in
                url.lastPathComponent.localizedCaseInsensitiveContains(query)
                    || url.path.localizedCaseInsensitiveContains(query)
            }
        case .image:
            return false
        }
    }

    /// 键盘上下切换条目：未选中或当前项不存在时落回首项，到达首尾时夹紧不越界。
    public static func adjacentItemId(in items: [ClipboardItem], currentId: UUID?, movingDown: Bool) -> UUID? {
        guard !items.isEmpty else { return nil }
        guard let currentId, let index = items.firstIndex(where: { $0.id == currentId }) else {
            return items[0].id
        }
        let nextIndex = movingDown ? min(items.count - 1, index + 1) : max(0, index - 1)
        return items[nextIndex].id
    }

    /// 删除指定条目后应选中的下一项：优先同位置后继，末尾被删则退回前驱，仅剩一项被删则为 nil。
    public static func nextSelectedIdAfterRemoval(in itemsBeforeRemoval: [ClipboardItem], removingId: UUID) -> UUID? {
        guard let index = itemsBeforeRemoval.firstIndex(where: { $0.id == removingId }) else {
            return itemsBeforeRemoval.first?.id
        }
        guard itemsBeforeRemoval.count > 1 else { return nil }
        return index + 1 < itemsBeforeRemoval.count
            ? itemsBeforeRemoval[index + 1].id
            : itemsBeforeRemoval[index - 1].id
    }

    /// 过滤并去重拖入的本地文件 URL（保留原顺序，排除指定目录及其子路径）。
    public static func normalizedFileURLs(_ urls: [URL], excludingDirectory: URL? = nil) -> [URL] {
        let excludedPath = excludingDirectory?.standardizedFileURL.path
        var seen: Set<String> = []
        var result: [URL] = []
        result.reserveCapacity(urls.count)
        for url in urls where url.isFileURL && !url.path.isEmpty {
            let standardized = url.standardizedFileURL
            let path = standardized.path
            guard !path.isEmpty else { continue }
            if let excludedPath, path == excludedPath || path.hasPrefix(excludedPath + "/") {
                continue
            }
            if seen.insert(path).inserted {
                result.append(standardized)
            }
        }
        return result
    }

    /// 密码管理器与自动输入工具约定的敏感 / 临时剪贴板标记类型（nspasteboard.org 规范及常见历史标记）。
    public static let sensitivePasteboardTypeIdentifiers: Set<String> = [
        "org.nspasteboard.ConcealedType",
        "org.nspasteboard.TransientType",
        "org.nspasteboard.AutoGeneratedType",
        "de.petermaurer.TransientPasteboardType",
        "com.agilebits.onepassword",
    ]

    /// 悬浮菜单栏密码弹窗（LSUIElement，不切换前台应用）。
    public static let sensitiveMenuBarBundleIdentifiers: Set<String> = [
        "com.apple.Passwords.MenuBarExtra",
    ]

    /// 不会写入标准剪贴板隐私标记的系统密码应用。
    public static let sensitiveSourceBundleIdentifiers: Set<String> = Set([
        "com.apple.Passwords",
        "com.apple.keychainaccess",
    ]).union(sensitiveMenuBarBundleIdentifiers)

    /// 判断屏幕窗口是否属于敏感菜单栏弹窗（排除状态栏图标壳）。
    public static func isSensitiveMenuBarPopover(
        ownerBundleIdentifier: String?,
        bounds: CGRect,
        layer: Int
    ) -> Bool {
        guard let ownerBundleIdentifier,
              sensitiveMenuBarBundleIdentifiers.contains(ownerBundleIdentifier) else {
            return false
        }
        return layer >= 100 || (bounds.height > 40 && bounds.width > 40)
    }

    /// Cocoa 全局坐标（主屏左下角为原点）转换为 Quartz 全局坐标（主屏左上角为原点）。
    public static func quartzPoint(fromCocoaPoint point: CGPoint, primaryScreenHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryScreenHeight - point.y)
    }

    /// 跟踪菜单栏密码弹窗短暂活跃状态，覆盖点击复制后弹窗立即关闭的轮询间隙。
    public struct SensitiveMenuBarTracker: Equatable {
        private var expiresAt: Date?
        private var armedChangeCount: Int?

        public init() {}

        public mutating func arm(changeCount: Int, now: Date = Date(), graceInterval: TimeInterval = 1.5) {
            expiresAt = now.addingTimeInterval(graceInterval)
            armedChangeCount = changeCount
        }

        public mutating func clear() {
            expiresAt = nil
            armedChangeCount = nil
        }

        public mutating func consumeIfActive(newChangeCount: Int, now: Date = Date()) -> Bool {
            defer { clear() }
            guard let expiresAt, let armedChangeCount,
                  now <= expiresAt,
                  newChangeCount > armedChangeCount else {
                return false
            }
            return true
        }
    }

    /// 当未开启记录敏感内容时，跳过带有敏感 / 临时标记或来自系统密码应用的剪贴板变更。
    public static func shouldIgnorePasteboard(
        typeIdentifiers: [String],
        sourceBundleIdentifiers: [String] = [],
        allowSensitive: Bool
    ) -> Bool {
        guard !allowSensitive else { return false }
        if typeIdentifiers.contains(where: { sensitivePasteboardTypeIdentifiers.contains($0) }) {
            return true
        }
        return sourceBundleIdentifiers.contains { sensitiveSourceBundleIdentifiers.contains($0) }
    }

    private mutating func trimToLimit() {
        if items.count > limit {
            items.removeSubrange(limit...)
        }
    }
}

/// 剪贴板历史本地持久化：
/// 索引存放在 `index.json`，图片按独立 PNG 文件保存；目录收紧为 0700、文件收紧为 0600 并排除系统备份。
public struct ClipboardHistoryPersistence {
    public static let defaultDirectory: URL = IPCBridge.rootDirectory
        .appendingPathComponent("clipboard-history", isDirectory: true)
    public static let maxTextUTF8Bytes = 1_048_576
    public static let maxImageBytes = 20 * 1024 * 1024
    private static let indexFileName = "index.json"

    public let directoryURL: URL

    public var indexFileURL: URL {
        directoryURL.appendingPathComponent(Self.indexFileName, isDirectory: false)
    }

    public init(directoryURL: URL = ClipboardHistoryPersistence.defaultDirectory) {
        self.directoryURL = directoryURL
    }

    /// 从磁盘恢复历史条目，跳过损坏、超限或不合法的记录。
    public func load(limit: Int) -> [ClipboardItem] {
        let maxCount = ClipboardHistoryLimitPreset.normalize(limit)
        let fm = FileManager.default
        guard !isSymbolicLink(indexFileURL),
              let data = try? Data(contentsOf: indexFileURL),
              let decoded = try? JSONDecoder().decode([LossyRecord].self, from: data) else {
            return []
        }

        var loaded: [ClipboardItem] = []
        loaded.reserveCapacity(min(decoded.count, maxCount))
        for wrapper in decoded {
            guard loaded.count < maxCount, let record = wrapper.record else { continue }
            guard let item = materialize(record, fileManager: fm) else { continue }
            loaded.append(item)
        }
        return loaded
    }

    /// 将当前历史写入磁盘并清理已淘汰或移除的孤立图片；列表为空时直接删除整个目录。
    public func save(_ items: [ClipboardItem]) {
        guard !items.isEmpty else {
            clear()
            return
        }

        let validItems = items.filter(isPersistable)
        guard !validItems.isEmpty else {
            clear()
            return
        }

        let fm = FileManager.default
        do {
            let directoryExisted = fm.fileExists(atPath: directoryURL.path)
            try PrivateStorage.ensurePrivateDirectory(directoryURL)
            if !directoryExisted {
                var dirURL = directoryURL
                var resourceValues = URLResourceValues()
                resourceValues.isExcludedFromBackup = true
                try? dirURL.setResourceValues(resourceValues)
            }

            var records: [Record] = []
            records.reserveCapacity(validItems.count)
            var referencedFiles: Set<String> = []

            for item in validItems {
                switch item.kind {
                case .text(let text):
                    records.append(Record(
                        id: item.id,
                        copiedAt: item.copiedAt,
                        type: .text,
                        text: text,
                        filePaths: nil,
                        imageFileName: nil,
                        pixelWidth: nil,
                        pixelHeight: nil
                    ))
                case .files(let urls):
                    let paths = urls.filter(\.isFileURL).map(\.path).filter { !$0.isEmpty }
                    guard !paths.isEmpty else { continue }
                    records.append(Record(
                        id: item.id,
                        copiedAt: item.copiedAt,
                        type: .files,
                        text: nil,
                        filePaths: paths,
                        imageFileName: nil,
                        pixelWidth: nil,
                        pixelHeight: nil
                    ))
                case .image(let data, let width, let height):
                    let fileName = "\(item.id.uuidString).png"
                    let imageURL = directoryURL.appendingPathComponent(fileName, isDirectory: false)
                    if isSymbolicLink(imageURL) {
                        try? fm.removeItem(at: imageURL)
                    }
                    if !fm.fileExists(atPath: imageURL.path) {
                        try data.write(to: imageURL, options: .atomic)
                        PrivateStorage.restrictFile(imageURL)
                    }
                    referencedFiles.insert(fileName)
                    records.append(Record(
                        id: item.id,
                        copiedAt: item.copiedAt,
                        type: .image,
                        text: nil,
                        filePaths: nil,
                        imageFileName: fileName,
                        pixelWidth: width,
                        pixelHeight: height
                    ))
                }
            }

            guard !records.isEmpty else {
                clear()
                return
            }

            let encoded = try JSONEncoder().encode(records)
            if isSymbolicLink(indexFileURL) {
                try? fm.removeItem(at: indexFileURL)
            }
            try encoded.write(to: indexFileURL, options: .atomic)
            PrivateStorage.restrictFile(indexFileURL)

            if let existing = try? fm.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil) {
                for url in existing {
                    let name = url.lastPathComponent
                    if name != Self.indexFileName && !referencedFiles.contains(name) {
                        try? fm.removeItem(at: url)
                    }
                }
            }
        } catch {
            let nsError = error as NSError
            NSLog("[ClipboardHistoryPersistence] 保存失败（%@:%ld）", nsError.domain, nsError.code)
        }
    }

    /// 删除整个剪贴板持久化目录。
    public func clear() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directoryURL.path) || isSymbolicLink(directoryURL) else { return }
        try? fm.removeItem(at: directoryURL)
    }

    private func isPersistable(_ item: ClipboardItem) -> Bool {
        switch item.kind {
        case .text(let text):
            return !text.isEmpty && text.utf8.count <= Self.maxTextUTF8Bytes
        case .image(let data, let width, let height):
            return !data.isEmpty && data.count <= Self.maxImageBytes && width > 0 && height > 0
        case .files(let urls):
            return urls.contains(where: { $0.isFileURL && !$0.path.isEmpty })
        }
    }

    private func materialize(_ record: Record, fileManager: FileManager) -> ClipboardItem? {
        switch record.type {
        case .text:
            guard let text = record.text, !text.isEmpty, text.utf8.count <= Self.maxTextUTF8Bytes else {
                return nil
            }
            return ClipboardItem(id: record.id, kind: .text(text), copiedAt: record.copiedAt)

        case .files:
            guard let paths = record.filePaths else { return nil }
            let urls = paths.filter { !$0.isEmpty }.map { URL(fileURLWithPath: $0) }
            guard !urls.isEmpty else { return nil }
            return ClipboardItem(id: record.id, kind: .files(urls), copiedAt: record.copiedAt)

        case .image:
            guard let fileName = record.imageFileName,
                  Self.isSafeImageFileName(fileName),
                  let width = record.pixelWidth, width > 0,
                  let height = record.pixelHeight, height > 0 else {
                return nil
            }
            let imageURL = directoryURL.appendingPathComponent(fileName, isDirectory: false)
            guard !isSymbolicLink(imageURL),
                  fileManager.fileExists(atPath: imageURL.path),
                  let data = try? Data(contentsOf: imageURL),
                  !data.isEmpty, data.count <= Self.maxImageBytes else {
                return nil
            }
            return ClipboardItem(
                id: record.id,
                kind: .image(data, pixelWidth: width, pixelHeight: height),
                copiedAt: record.copiedAt
            )
        }
    }

    private static func isSafeImageFileName(_ name: String) -> Bool {
        guard !name.isEmpty,
              name != ".",
              name != "..",
              !name.contains("/"),
              !name.contains("\\"),
              name.lowercased().hasSuffix(".png") else {
            return false
        }
        return true
    }

    private func isSymbolicLink(_ url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    private enum KindType: String, Codable {
        case text
        case image
        case files
    }

    private struct Record: Codable {
        let id: UUID
        let copiedAt: Date
        let type: KindType
        let text: String?
        let filePaths: [String]?
        let imageFileName: String?
        let pixelWidth: Int?
        let pixelHeight: Int?
    }

    private struct LossyRecord: Decodable {
        let record: Record?

        init(from decoder: Decoder) throws {
            record = try? Record(from: decoder)
        }
    }
}

/// 剪贴板窗口在简略态与详情展开态之间切换的布局计算与状态编解码
public enum ClipboardWindowLayout {
    public struct ScreenBounds: Equatable {
        public let frame: CGRect
        public let visibleFrame: CGRect

        public init(frame: CGRect, visibleFrame: CGRect) {
            self.frame = frame
            self.visibleFrame = visibleFrame
        }
    }

    public struct TransitionResult: Equatable {
        public let frame: CGRect
        public let savedCompactFrame: CGRect?

        public init(frame: CGRect, savedCompactFrame: CGRect?) {
            self.frame = frame
            self.savedCompactFrame = savedCompactFrame
        }
    }

    /// 计算剪贴板窗口切换展开/收起后的目标 frame 与需保存的简略态位置尺寸。
    public static func transitionFrame(
        currentFrame: CGRect,
        showDetails: Bool,
        savedCompactFrame: CGRect?,
        minFrameSize: CGSize,
        targetFrameSize: CGSize,
        screens: [ScreenBounds],
        fallbackVisibleFrame: CGRect?
    ) -> TransitionResult {
        var frame = currentFrame
        let nextSaved: CGRect?
        let clampVisibleFrame: CGRect?

        if showDetails {
            nextSaved = savedCompactFrame ?? currentFrame
            frame.size.width = max(minFrameSize.width, targetFrameSize.width)
            frame.size.height = max(minFrameSize.height, max(currentFrame.height, targetFrameSize.height))
            frame.origin.y = currentFrame.maxY - frame.size.height
            clampVisibleFrame = fallbackVisibleFrame ?? matchingVisibleFrame(for: currentFrame, in: screens)
        } else if let saved = savedCompactFrame {
            nextSaved = nil
            frame = saved
            frame.size.width = max(minFrameSize.width, saved.width)
            frame.size.height = max(minFrameSize.height, saved.height)
            frame.origin.y = saved.maxY - frame.size.height
            clampVisibleFrame = matchingVisibleFrame(for: frame, in: screens) ?? fallbackVisibleFrame
        } else {
            nextSaved = nil
            frame.size.width = max(minFrameSize.width, targetFrameSize.width)
            frame.size.height = max(minFrameSize.height, min(currentFrame.height, targetFrameSize.height))
            frame.origin.y = currentFrame.maxY - frame.size.height
            clampVisibleFrame = fallbackVisibleFrame ?? matchingVisibleFrame(for: currentFrame, in: screens)
        }

        if let visible = clampVisibleFrame {
            frame = clamped(frame, to: visible, minSize: minFrameSize)
        }
        return TransitionResult(frame: frame, savedCompactFrame: nextSaved)
    }

    public static func encodeFrame(_ rect: CGRect) -> [Double] {
        [Double(rect.origin.x), Double(rect.origin.y), Double(rect.size.width), Double(rect.size.height)]
    }

    public static func decodeFrame(_ raw: Any?) -> CGRect? {
        let values: [Double]
        if let doubles = raw as? [Double] {
            values = doubles
        } else if let numbers = raw as? [NSNumber] {
            values = numbers.map(\.doubleValue)
        } else {
            return nil
        }
        guard values.count == 4, values.allSatisfy(\.isFinite) else { return nil }
        let width = values[2]
        let height = values[3]
        guard width > 0, height > 0 else { return nil }
        return CGRect(x: values[0], y: values[1], width: width, height: height)
    }

    private static func matchingVisibleFrame(for rect: CGRect, in screens: [ScreenBounds]) -> CGRect? {
        var bestVisible: CGRect?
        var bestArea: CGFloat = 0
        for screen in screens {
            let intersection = rect.intersection(screen.frame)
            guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else { continue }
            let area = intersection.width * intersection.height
            if area > bestArea {
                bestArea = area
                bestVisible = screen.visibleFrame
            }
        }
        return bestVisible
    }

    private static func clamped(_ rect: CGRect, to visible: CGRect, minSize: CGSize) -> CGRect {
        var frame = rect
        if visible.width > 0 {
            frame.size.width = max(minSize.width, min(frame.size.width, visible.width))
        }
        if visible.height > 0 {
            frame.size.height = max(minSize.height, min(frame.size.height, visible.height))
        }
        if frame.maxX > visible.maxX {
            frame.origin.x = max(visible.minX, visible.maxX - frame.width)
        }
        if frame.minX < visible.minX {
            frame.origin.x = visible.minX
        }
        if frame.minY < visible.minY {
            frame.origin.y = visible.minY
        }
        if frame.maxY > visible.maxY {
            frame.origin.y = max(visible.minY, visible.maxY - frame.height)
        }
        return frame
    }
}

/// 剪贴板面板键盘事件决策动作（纯逻辑，供控制器与单元测试共用）。
public enum ClipboardKeyboardAction: Equatable {
    case focusSearch
    case clearSearch
    case closePanel
    case moveSelection(down: Bool)
    case copyActive
    case deleteActive
}

public enum ClipboardKeyboardNavigation {
    public static let returnKeyCode: UInt16 = 36
    public static let deleteKeyCode: UInt16 = 51
    public static let escapeKeyCode: UInt16 = 53
    public static let keypadEnterKeyCode: UInt16 = 76
    public static let forwardDeleteKeyCode: UInt16 = 117
    public static let downArrowKeyCode: UInt16 = 125
    public static let upArrowKeyCode: UInt16 = 126

    public static func action(
        keyCode: UInt16,
        charactersIgnoringModifiers: String?,
        hasCommand: Bool,
        hasOption: Bool,
        hasControl: Bool,
        hasShift: Bool,
        showDetails: Bool,
        hasAnyItems: Bool,
        hasVisibleItems: Bool,
        hasSearchQuery: Bool,
        isEditingSearchField: Bool,
        isComposingText: Bool
    ) -> ClipboardKeyboardAction? {
        // 输入法组字中全部放行，避免回车上屏或 Esc 取消组字被误拦截
        guard !isComposingText else { return nil }

        let noMods = !hasCommand && !hasOption && !hasControl && !hasShift
        let commandOnly = hasCommand && !hasOption && !hasControl && !hasShift

        // ⌘F 在展开态聚焦搜索框
        if commandOnly, charactersIgnoringModifiers?.lowercased() == "f",
           showDetails, hasAnyItems {
            return .focusSearch
        }

        // Esc：展开态有搜索词时优先清空，否则关闭面板
        if noMods, keyCode == escapeKeyCode {
            return (showDetails && hasSearchQuery) ? .clearSearch : .closePanel
        }

        guard hasVisibleItems else { return nil }

        if noMods, keyCode == upArrowKeyCode {
            return .moveSelection(down: false)
        }
        if noMods, keyCode == downArrowKeyCode {
            return .moveSelection(down: true)
        }
        if noMods, keyCode == returnKeyCode || keyCode == keypadEnterKeyCode {
            return .copyActive
        }
        if keyCode == deleteKeyCode || keyCode == forwardDeleteKeyCode {
            if commandOnly {
                return .deleteActive
            }
            if noMods, !isEditingSearchField {
                return .deleteActive
            }
        }
        return nil
    }
}
