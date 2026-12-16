import Foundation

// MARK: - 目标与上下文

/// 动作目标中的单个已解析项目。符号链接、包（.app 等）都按「文件」对待，只有真实目录才是 `.folder`。
public struct QuickSearchTargetItem: Equatable {
    public enum Kind: Equatable { case file, folder, package, missing }

    public let url: URL
    public let kind: Kind
    public let isArchive: Bool
    public let isRegularFile: Bool
    public let isTextEligible: Bool
    public let isPrintable: Bool

    public var name: String { url.lastPathComponent }
    public var isFolder: Bool { kind == .folder }
    public var isPresent: Bool { kind != .missing }

    public init(url: URL, kind: Kind, isArchive: Bool = false, isRegularFile: Bool = false, isTextEligible: Bool = false, isPrintable: Bool = false) {
        self.url = url
        self.kind = kind
        self.isArchive = isArchive
        self.isRegularFile = isRegularFile
        self.isTextEligible = isTextEligible
        self.isPrintable = isPrintable
    }

    /// 读取一次文件系统。符号链接即使指向目录也不是文件夹，避免误当成目录去移动 / 新建。
    public static func resolve(_ url: URL, textMaxBytes: Int64) -> QuickSearchTargetItem {
        let fm = FileManager.default
        guard let type = (try? fm.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType else {
            return QuickSearchTargetItem(url: url, kind: .missing)
        }
        if type == .typeDirectory {
            let isPackage = (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) ?? false
            return QuickSearchTargetItem(url: url, kind: isPackage ? .package : .folder,
                                         isArchive: false, isRegularFile: false, isTextEligible: false,
                                         isPrintable: isPackage && PrintSupport.isPrintableOnDisk(url))
        }
        return QuickSearchTargetItem(
            url: url, kind: .file,
            isArchive: ArchiveKind.isArchive(fileName: url.lastPathComponent),
            isRegularFile: FileHasher.isRegularFile(url),
            isTextEligible: FileContentReader.isEligible(url: url, maxBytes: textMaxBytes),
            isPrintable: PrintSupport.isPrintableOnDisk(url))
    }
}

/// 一次动作呼出的目标。保留来源、完整有序文件 URL 与推导出的工作目录。
/// `container` 只表示「可在此处新建 / 打开终端」的目录，绝不是已选项目。
public struct QuickSearchActionContext: Equatable {
    public enum Source: Equatable {
        case none            // 没有目标
        case finderDirectory // 访达当前窗口目录（容器）
        case finderSelection // 访达中显式选中的项目
        case result          // 搜索结果中被锁定的那一项
    }

    public enum Summary: Equatable {
        case resolving
        case none
        case directory(name: String, path: String)
        case single(name: String, path: String)
        case multiple(count: Int, names: String)
    }

    public static let maxItems = 2000

    public let source: Source
    public let items: [QuickSearchTargetItem]
    public let container: URL?
    public let isResolving: Bool

    public init(source: Source, items: [QuickSearchTargetItem] = [], container: URL? = nil, isResolving: Bool = false) {
        self.source = source
        self.items = items
        self.container = container
        self.isResolving = isResolving
    }

    public static let none = QuickSearchActionContext(source: .none)
    public static let resolving = QuickSearchActionContext(source: .none, isResolving: true)

    public static func directory(_ url: URL) -> QuickSearchActionContext {
        QuickSearchActionContext(source: .finderDirectory, container: url.standardizedFileURL)
    }

    /// 由已选 URL 构建：丢弃非文件 URL，按路径去重并保持顺序；数量超限视为不可信输入，整体拒绝。
    public static func selection(_ urls: [URL], source: Source = .finderSelection,
                                 textMaxBytes: Int64 = 1_048_576) -> QuickSearchActionContext {
        var seen = Set<String>()
        var unique: [URL] = []
        for url in urls where url.isFileURL {
            let standardized = url.standardizedFileURL
            if seen.insert(standardized.path).inserted { unique.append(standardized) }
        }
        guard !unique.isEmpty, unique.count <= maxItems else { return .none }
        let items = unique.map { QuickSearchTargetItem.resolve($0, textMaxBytes: textMaxBytes) }
        return QuickSearchActionContext(source: source, items: items)
    }

    /// 以最新磁盘状态重新解析同一批目标（执行前复核；目标丢失时对应项变为 missing）。
    public func refreshed(textMaxBytes: Int64 = 1_048_576) -> QuickSearchActionContext {
        guard !items.isEmpty else {
            guard let container else { return self }
            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: container.path, isDirectory: &isDir) && isDir.boolValue
            return exists ? self : .none
        }
        return QuickSearchActionContext(
            source: source,
            items: items.map { QuickSearchTargetItem.resolve($0.url, textMaxBytes: textMaxBytes) })
    }

    public var hasItems: Bool { !items.isEmpty }
    public var allPresent: Bool { !items.isEmpty && items.allSatisfy(\.isPresent) }

    /// 可新建 / 开终端 / 看 Git 的目录：容器本身；单个文件夹就是它自己；
    /// 否则只取所有项目共同所在的目录，跨目录时没有确定答案。
    public var workingDirectory: URL? {
        if let container, items.isEmpty { return container }
        guard allPresent else { return nil }
        if items.count == 1, let only = items.first, only.isFolder { return only.url }
        let parents = Set(items.map { $0.url.deletingLastPathComponent().standardizedFileURL.path })
        guard parents.count == 1, let parent = parents.first else { return nil }
        return URL(fileURLWithPath: parent, isDirectory: true)
    }

    public var summary: Summary {
        if isResolving { return .resolving }
        if items.isEmpty {
            guard let container else { return .none }
            return .directory(name: Self.displayName(container), path: container.path)
        }
        if items.count == 1, let first = items.first {
            return .single(name: first.name, path: first.url.path)
        }
        let names = items.prefix(3).map(\.name).joined(separator: "、") + (items.count > 3 ? "…" : "")
        return .multiple(count: items.count, names: names)
    }

    private static func displayName(_ url: URL) -> String {
        url.path == "/" ? "/" : url.lastPathComponent
    }
}

// MARK: - 动作定义

public struct QuickSearchActionDefinition: Identifiable, Equatable {
    /// 执行完成后的反馈方式：受理（后台继续，完成由既有通知给出）或已完成
    public enum Completion: Equatable { case accepted, done }

    public let id: String
    public let titleKey: String
    public let englishTitle: String
    public let aliases: [String]
    public let symbol: String
    public let featureId: String
    public let optionPromptKey: String?
    public let completion: Completion
    /// 动作把焦点交给终端、Git 等其他窗口：关闭面板后不能再把焦点还给旧应用
    public let handsOffFocus: Bool
}

public enum QuickSearchActionID {
    public static let newFile = "newFile"
    public static let openTerminal = "openTerminal"
    public static let gitStatus = "gitStatus"
    public static let compressZip = "compressZip"
    public static let decompress = "decompress"
    public static let moveTo = "moveTo"
    public static let copyTo = "copyTo"
    public static let copyFileContent = "copyFileContent"
    public static let copyAdaptiveLink = "copyAdaptiveLink"
    public static let copyFileHash = "copyFileHash"
    public static let convertImage = "convertImage"
    public static let scaleImage = "scaleImage"
    public static let printFiles = "printFiles"
    public static let toggleHidden = "toggleHidden"
    public static let undo = "undo"
    public static let cutQueue = "cutQueue"
}

public struct QuickSearchActionOption: Identifiable, Equatable {
    /// 执行参数：固定类型与值，不依赖标题、下标或菜单 tag
    public enum Value: Equatable {
        case officeTemplate(String)
        case textTemplate(ext: String, content: String)
        case favorite(String)
        case hashAlgorithm(String)
        case imageFormat(String)
        case imageMaxPixel(Int)
    }

    public let id: String
    public let title: String
    public let titleIsLocalizationKey: Bool
    public let subtitle: String?
    public let keywords: [String]
    public let value: Value
    public let disabledReasonKey: String?

    public var isEnabled: Bool { disabledReasonKey == nil }
}

public struct QuickSearchAvailableAction: Identifiable, Equatable {
    public enum Subtitle: Equatable {
        case directory(String)
        case itemCount(Int)
        case verbatim(String)
    }

    public let definition: QuickSearchActionDefinition
    public let subtitle: Subtitle?
    public let options: [QuickSearchActionOption]

    public var id: String { definition.id }
    public var hasOptions: Bool { definition.optionPromptKey != nil }
}

/// 执行前的纯数据快照，由主 App 从当前配置生成。
public struct QuickSearchActionSnapshot: Equatable {
    public struct Favorite: Equatable {
        public let path: String
        public let name: String
        public let isAvailable: Bool
        public init(path: String, name: String, isAvailable: Bool) {
            self.path = path
            self.name = name
            self.isAvailable = isAvailable
        }
    }

    public var enabledFeatureIds: Set<String>
    public var featureOrder: [String]
    public var templates: [NewFileTemplateItem]
    public var favorites: [Favorite]
    public var hashAlgorithms: [FileHasher.Algorithm]
    public var cutQueueCount: Int
    public var undoTitle: String?
    public var hasAvailablePrinters: Bool

    public init(enabledFeatureIds: Set<String>, featureOrder: [String] = MenuFeatureCatalog.all.map(\.id),
                templates: [NewFileTemplateItem] = [], favorites: [Favorite] = [],
                hashAlgorithms: [FileHasher.Algorithm] = FileHasher.Algorithm.allCases,
                cutQueueCount: Int = 0, undoTitle: String? = nil,
                hasAvailablePrinters: Bool = false) {
        self.enabledFeatureIds = enabledFeatureIds
        self.featureOrder = featureOrder
        self.templates = templates
        self.favorites = favorites
        self.hashAlgorithms = hashAlgorithms
        self.cutQueueCount = cutQueueCount
        self.undoTitle = undoTitle
        self.hasAvailablePrinters = hasAvailablePrinters
    }

    /// 读取当前配置。含文件系统探测（常用目录是否存在），调用方放后台线程。
    public static func current(config: SharedConfig = .shared, undoTitle: String?,
                               cutQueueCount: Int,
                               hasAvailablePrinters: Bool? = nil) -> QuickSearchActionSnapshot {
        config.reload()
        let allTemplates = NewFileTemplateCatalog.resolvedTemplates(
            order: config.newFileOrder, customTemplates: config.customFileTemplates)
        let hidden = config.hiddenNewFileTemplates
        let paths = config.orderedFavoriteDirectories
        let names = FavoriteDirectories.displayNames(for: paths, home: IPCBridge.realUserHomeDirectory.path)
        let favorites = zip(paths, names).map { path, name -> Favorite in
            var isDir: ObjCBool = false
            let ok = FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
            return Favorite(path: path, name: name, isAvailable: ok)
        }
        return QuickSearchActionSnapshot(
            enabledFeatureIds: Set(MenuFeatureCatalog.all.map(\.id).filter { config.isActionEnabled($0) }),
            featureOrder: config.menuOrder + (config.developerToolsEnabled ? config.developerMenuOrder : []),
            templates: allTemplates.filter { !hidden.contains($0.id) },
            favorites: favorites,
            cutQueueCount: cutQueueCount,
            undoTitle: undoTitle,
            hasAvailablePrinters: hasAvailablePrinters ?? config.hasAvailablePrinters)
    }
}

// MARK: - 查询解析与过滤

public enum QuickSearchActionQuery {
    /// 只在输入开头识别 `>`；返回去掉前缀与两侧空白的筛选词。路径或文件名中间的 `>` 不切模式。
    public static func filterText(from query: String) -> String? {
        guard query.hasPrefix(">") else { return nil }
        return String(query.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 多词都要命中；精确 > 前缀 > 包含，同分保持原顺序（稳定排序）。空筛选返回原列表。
    public static func rank<T>(_ items: [T], filter: String, keywords: (T) -> [String]) -> [T] {
        let terms = filter.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !terms.isEmpty else { return items }
        var scored: [(score: Int, index: Int, item: T)] = []
        for (index, item) in items.enumerated() {
            let words = keywords(item).map { $0.lowercased() }
            var total = 0
            var matched = true
            for term in terms {
                let best = words.compactMap { word -> Int? in
                    if word == term { return 0 }
                    if word.hasPrefix(term) { return 1 }
                    return word.contains(term) ? 2 : nil
                }.min()
                guard let best else { matched = false; break }
                total += best
            }
            if matched { scored.append((total, index, item)) }
        }
        return scored.sorted { ($0.score, $0.index) < ($1.score, $1.index) }.map(\.item)
    }
}

// MARK: - 动作目录

public enum QuickSearchActionCatalog {

    private static func def(_ id: String, _ title: String, _ english: String, _ aliases: [String], _ symbol: String,
                            _ feature: String, prompt: String? = nil, completion: QuickSearchActionDefinition.Completion = .accepted,
                            handsOff: Bool = false) -> QuickSearchActionDefinition {
        QuickSearchActionDefinition(id: id, titleKey: title, englishTitle: english, aliases: aliases, symbol: symbol,
                                    featureId: feature, optionPromptKey: prompt, completion: completion, handsOffFocus: handsOff)
    }

    /// 全部动作定义，顺序即同分时的兜底顺序。
    public static let definitions: [QuickSearchActionDefinition] = [
        def(QuickSearchActionID.newFile, "新建文件", "New File", ["create", "新建", "touch"], "doc.badge.plus",
            MenuFeatureCatalog.newFile, prompt: "选择模板", completion: .done),
        def(QuickSearchActionID.openTerminal, "打开终端", "Open in Terminal", ["terminal", "终端", "shell", "命令行"], "terminal",
            MenuFeatureCatalog.openTerminal, completion: .done, handsOff: true),
        def(QuickSearchActionID.gitStatus, "Git 状态…", "Git Status", ["git", "仓库", "提交", "commit"], "arrow.triangle.branch",
            MenuFeatureCatalog.gitStatus, completion: .done, handsOff: true),
        def(QuickSearchActionID.compressZip, "压缩为 ZIP", "Compress to ZIP", ["zip", "压缩", "打包", "archive"], "doc.zipper",
            MenuFeatureCatalog.compress),
        def(QuickSearchActionID.decompress, "解压到当前目录", "Extract Here", ["unzip", "extract", "解压", "解包"], "shippingbox.and.arrow.backward",
            MenuFeatureCatalog.decompress),
        def(QuickSearchActionID.moveTo, "移动到常用目录", "Move to Favorite Folder", ["move", "移动", "mv"], "arrowshape.turn.up.right",
            MenuFeatureCatalog.moveTo, prompt: "选择目标目录"),
        def(QuickSearchActionID.copyTo, "复制到常用目录", "Copy to Favorite Folder", ["copy", "复制", "cp"], "plus.square.on.square",
            MenuFeatureCatalog.copyTo, prompt: "选择目标目录"),
        def(QuickSearchActionID.copyFileContent, "复制文件内容", "Copy File Content", ["content", "内容", "文本", "text"], "doc.plaintext",
            MenuFeatureCatalog.copyFileContent, completion: .done),
        def(QuickSearchActionID.copyAdaptiveLink, "复制适应性链接", "Copy Adaptive Link", ["link", "adaptive", "hook", "hookmark", "链接", "适应性链接", "书签"], "link.circle",
            MenuFeatureCatalog.copyAdaptiveLink, completion: .done),
        def(QuickSearchActionID.copyFileHash, "复制哈希", "Copy Hash", ["hash", "sha", "md5", "checksum", "校验", "哈希"], "number",
            MenuFeatureCatalog.copyFileHash, prompt: "选择算法"),
        def(QuickSearchActionID.convertImage, "转换图片", "Convert Image", ["convert", "转换", "格式", "png", "jpeg", "jpg", "heic", "image", "图片"], "photo.on.rectangle.angled",
            MenuFeatureCatalog.imageTools, prompt: "选择格式"),
        def(QuickSearchActionID.scaleImage, "缩放图片", "Resize Image", ["resize", "scale", "缩放", "缩小", "尺寸", "image", "图片"], "arrow.up.left.and.down.right.magnifyingglass",
            MenuFeatureCatalog.imageTools, prompt: "选择尺寸"),
        def(QuickSearchActionID.printFiles, "打印", "Print", ["print", "printer", "打印", "打印机"], "printer",
            MenuFeatureCatalog.print, completion: .accepted, handsOff: true),
        def(QuickSearchActionID.toggleHidden, "切换隐藏文件", "Toggle Hidden Files", ["hidden", "隐藏", "dotfiles", "显示隐藏"], "eye",
            MenuFeatureCatalog.toggleHidden),
        def(QuickSearchActionID.undo, "撤销上次操作", "Undo Last Operation", ["undo", "撤销", "还原"], "arrow.uturn.backward",
            MenuFeatureCatalog.undo),
        def(QuickSearchActionID.cutQueue, "查看剪切队列", "View Cut Queue", ["cut", "queue", "剪切", "队列"], "scissors",
            MenuFeatureCatalog.cut, completion: .done, handsOff: true),
    ]

    public static func definition(forId id: String) -> QuickSearchActionDefinition? {
        definitions.first { $0.id == id }
    }

    /// 当前上下文与配置下可用的动作（未过滤），按设置里的功能顺序排序。
    public static func available(context: QuickSearchActionContext,
                                 snapshot: QuickSearchActionSnapshot) -> [QuickSearchAvailableAction] {
        guard !context.isResolving else { return [] }
        let order = snapshot.featureOrder
        let ranked = definitions.enumerated().sorted { lhs, rhs in
            let l = order.firstIndex(of: lhs.element.featureId) ?? Int.max
            let r = order.firstIndex(of: rhs.element.featureId) ?? Int.max
            return (l, lhs.offset) < (r, rhs.offset)
        }.map(\.element)
        return ranked.compactMap { build($0, context: context, snapshot: snapshot) }
    }

    public static func filter(_ actions: [QuickSearchAvailableAction], text: String) -> [QuickSearchAvailableAction] {
        QuickSearchActionQuery.rank(actions, filter: text) {
            [$0.definition.titleKey, $0.definition.englishTitle, $0.definition.id] + $0.definition.aliases
        }
    }

    public static func filter(_ options: [QuickSearchActionOption], text: String,
                              localizedTitle: ((QuickSearchActionOption) -> String)? = nil) -> [QuickSearchActionOption] {
        QuickSearchActionQuery.rank(options, filter: text) { option in
            var words = [option.title] + option.keywords
            if let localized = localizedTitle?(option), localized != option.title {
                words.append(localized)
            }
            if let subtitle = option.subtitle {
                words.append(subtitle)
            }
            return words
        }
    }

    private static func build(_ definition: QuickSearchActionDefinition, context: QuickSearchActionContext,
                              snapshot: QuickSearchActionSnapshot) -> QuickSearchAvailableAction? {
        let enabled = snapshot.enabledFeatureIds.contains(definition.featureId)
        let items = context.items
        func make(_ subtitle: QuickSearchAvailableAction.Subtitle? = nil,
                  options: [QuickSearchActionOption] = []) -> QuickSearchAvailableAction? {
            if definition.optionPromptKey != nil, options.isEmpty { return nil }
            return QuickSearchAvailableAction(definition: definition, subtitle: subtitle, options: options)
        }
        switch definition.id {
        case QuickSearchActionID.toggleHidden:
            return enabled ? make() : nil
        case QuickSearchActionID.undo:
            guard enabled, let title = snapshot.undoTitle else { return nil }
            return make(.verbatim(title))
        case QuickSearchActionID.cutQueue:
            // 队列里还有文件时即使关闭了剪切功能也要能查看，与既有 IPC 规则一致
            guard snapshot.cutQueueCount > 0 else { return nil }
            return make(.itemCount(snapshot.cutQueueCount))
        case QuickSearchActionID.openTerminal, QuickSearchActionID.gitStatus:
            guard enabled, let directory = context.workingDirectory else { return nil }
            return make(.directory(directory.path))
        case QuickSearchActionID.newFile:
            guard enabled, let directory = context.workingDirectory else { return nil }
            return make(.directory(directory.path), options: templateOptions(snapshot.templates))
        case QuickSearchActionID.compressZip:
            guard enabled, context.allPresent else { return nil }
            return make(.itemCount(items.count))
        case QuickSearchActionID.decompress:
            guard enabled, context.allPresent, items.allSatisfy(\.isArchive) else { return nil }
            return make(.itemCount(items.count))
        case QuickSearchActionID.moveTo, QuickSearchActionID.copyTo:
            guard enabled, context.allPresent else { return nil }
            let mode: FileTransferCheck.Mode = definition.id == QuickSearchActionID.moveTo ? .move : .copy
            return make(.itemCount(items.count), options: favoriteOptions(snapshot.favorites, items: items, mode: mode))
        case QuickSearchActionID.copyFileContent:
            guard enabled, items.count == 1, let only = items.first, only.kind == .file, only.isTextEligible else { return nil }
            return make()
        case QuickSearchActionID.copyAdaptiveLink:
            guard enabled, context.allPresent else { return nil }
            return make(items.count > 1 ? .itemCount(items.count) : nil)
        case QuickSearchActionID.copyFileHash:
            guard enabled, context.allPresent, items.prefix(50).contains(where: \.isRegularFile) else { return nil }
            return make(.itemCount(items.count), options: snapshot.hashAlgorithms.map {
                QuickSearchActionOption(id: "hash.\($0.rawValue)", title: $0.title, titleIsLocalizationKey: false,
                                        subtitle: nil, keywords: [$0.rawValue], value: .hashAlgorithm($0.rawValue),
                                        disabledReasonKey: nil)
            })
        case QuickSearchActionID.convertImage, QuickSearchActionID.scaleImage:
            guard enabled, context.allPresent, items.allSatisfy({ $0.kind == .file }),
                  let state = Optional(ImageMenuState.evaluate(selection: items.map(\.url))), state.isAllImages else { return nil }
            if definition.id == QuickSearchActionID.scaleImage {
                return make(.itemCount(items.count), options: [2560, 1920, 1280, 800].map {
                    QuickSearchActionOption(id: "scale.\($0)", title: "\($0) px", titleIsLocalizationKey: false,
                                            subtitle: nil, keywords: ["\($0)"], value: .imageMaxPixel($0), disabledReasonKey: nil)
                })
            }
            let sameFormat: (ImageTargetFormat) -> Bool = { target in
                switch target {
                case .png: return state.allArePNG
                case .jpeg: return state.allAreJPEG
                case .heic: return state.allAreHEIC
                }
            }
            return make(.itemCount(items.count), options: ImageTargetFormat.allCases.filter { !sameFormat($0) }.map {
                QuickSearchActionOption(id: "format.\($0.rawValue)", title: $0.rawValue.uppercased(), titleIsLocalizationKey: false,
                                        subtitle: nil, keywords: [$0.rawValue, $0.fileExtension], value: .imageFormat($0.rawValue),
                                        disabledReasonKey: nil)
            })
        case QuickSearchActionID.printFiles:
            guard enabled, snapshot.hasAvailablePrinters, context.allPresent else { return nil }
            let printableCount = items.filter(\.isPrintable).count
            guard printableCount > 0 else { return nil }
            return make(printableCount > 1 ? .itemCount(printableCount) : nil)
        default:
            return nil
        }
    }

    private static func templateOptions(_ templates: [NewFileTemplateItem]) -> [QuickSearchActionOption] {
        templates.map { item in
            let custom = item.isCustom
            let title = custom ? (item.name.isEmpty ? ".\(item.fileExtension)" : "\(item.name) (.\(item.fileExtension))") : item.name
            let value: QuickSearchActionOption.Value = item.isOffice ? .officeTemplate(item.fileExtension)
                : .textTemplate(ext: item.fileExtension, content: item.content)
            return QuickSearchActionOption(id: "template.\(item.id)", title: title, titleIsLocalizationKey: !custom,
                                           subtitle: nil, keywords: [item.fileExtension, item.id], value: value, disabledReasonKey: nil)
        }
    }

    private static func favoriteOptions(_ favorites: [QuickSearchActionSnapshot.Favorite], items: [QuickSearchTargetItem],
                                        mode: FileTransferCheck.Mode) -> [QuickSearchActionOption] {
        favorites.map { favorite in
            var reason: String?
            if !favorite.isAvailable {
                reason = "目录不可用"
            } else if !items.contains(where: {
                FileTransferCheck.check(source: $0.url.path, destinationDirectory: favorite.path, mode: mode) == .ok
            }) {
                reason = mode == .move ? "已在该目录或不能放入自身" : "不能放入自身"
            }
            return QuickSearchActionOption(
                id: "favorite.\(stableHash(favorite.path))", title: favorite.name, titleIsLocalizationKey: false,
                subtitle: favorite.path, keywords: [], value: .favorite(favorite.path), disabledReasonKey: reason)
        }
    }

    /// FNV-1a 64 位哈希，供索引配置校验与 UI 稳定标识共用。
    public static func fnv1a64(_ text: String) -> UInt64 {
        var hash: UInt64 = 14695981039346656037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return hash
    }

    /// 稳定短标识（FNV-1a）：不暴露原始路径，也不随排序、语言或筛选变化
    public static func stableHash(_ text: String) -> String {
        String(fnv1a64(text), radix: 16)
    }
}

// MARK: - 执行计划

public struct QuickSearchActionPlan: Equatable {
    public let actionId: String
    public let requests: [PlannedRequest]
    public let definition: QuickSearchActionDefinition

    public struct PlannedRequest: Equatable {
        public let action: String
        public let payload: [String: AnyJSONValue]
    }

    /// 每次执行都生成新的请求 ID
    public func ipcRequests() -> [IPCRequest] {
        requests.map { IPCRequest(id: UUID().uuidString, action: $0.action, payload: $0.payload.mapValues(\.json)) }
    }
}

/// IPC 载荷值的可比较形式（AnyJSON 本身不是 Equatable，测试要断言真实参数）
public enum AnyJSONValue: Equatable {
    case string(String)
    case stringArray([String])
    case int(Int)

    var json: AnyJSON {
        switch self {
        case .string(let v): return .string(v)
        case .stringArray(let v): return .stringArray(v)
        case .int(let v): return .int(v)
        }
    }
}

public enum QuickSearchActionPlanError: Error, Equatable {
    case unavailable       // 配置已关闭、目标已变化或动作不再适用
    case optionRequired
    case optionUnavailable // 选项已消失或被禁用
}

public extension QuickSearchActionCatalog {
    /// 按稳定 ID 复核后生成请求。输入的是动作 ID 与选项 ID，而不是标题或下标；
    /// 任何一层已不再可用时返回错误，不会偷换成相邻的行。
    static func plan(actionId: String, optionId: String?, context: QuickSearchActionContext,
                     snapshot: QuickSearchActionSnapshot,
                     terminalBundleId: String) -> Result<QuickSearchActionPlan, QuickSearchActionPlanError> {
        guard let action = available(context: context, snapshot: snapshot).first(where: { $0.id == actionId }) else {
            return .failure(.unavailable)
        }
        var option: QuickSearchActionOption?
        if action.hasOptions {
            guard let optionId else { return .failure(.optionRequired) }
            guard let found = action.options.first(where: { $0.id == optionId }), found.isEnabled else {
                return .failure(.optionUnavailable)
            }
            option = found
        }
        typealias P = QuickSearchActionPlan.PlannedRequest
        let paths = context.items.map(\.url.path)
        let directory = context.workingDirectory?.path ?? ""
        var requests: [P] = []
        switch actionId {
        case QuickSearchActionID.toggleHidden: requests = [P(action: "toggleHiddenFiles", payload: [:])]
        case QuickSearchActionID.undo: requests = [P(action: "undoLast", payload: [:])]
        case QuickSearchActionID.cutQueue: requests = [P(action: "showCutQueueDetail", payload: [:])]
        case QuickSearchActionID.openTerminal:
            requests = [P(action: "openTerminal", payload: ["directory": .string(directory), "bundleId": .string(terminalBundleId)])]
        case QuickSearchActionID.gitStatus: requests = [P(action: "gitStatus", payload: ["path": .string(directory)])]
        case QuickSearchActionID.compressZip: requests = [P(action: "compressZip", payload: ["items": .stringArray(paths)])]
        case QuickSearchActionID.decompress:
            requests = paths.map { P(action: "decompress", payload: ["archive": .string($0)]) }
        case QuickSearchActionID.copyFileContent: requests = [P(action: "copyFileContent", payload: ["path": .string(paths[0])])]
        case QuickSearchActionID.copyAdaptiveLink: requests = [P(action: "copyAdaptiveLink", payload: ["items": .stringArray(paths)])]
        case QuickSearchActionID.newFile:
            var payload: [String: AnyJSONValue] = ["directory": .string(directory), "baseName": .string("untitled")]
            switch option?.value {
            case .officeTemplate(let id): payload["template"] = .string(id)
            case .textTemplate(let ext, let content):
                payload["ext"] = .string(ext)
                payload["content"] = .string(content)
            default: return .failure(.optionUnavailable)
            }
            requests = [P(action: "createFile", payload: payload)]
        case QuickSearchActionID.moveTo, QuickSearchActionID.copyTo:
            guard case .favorite(let destination)? = option?.value else { return .failure(.optionUnavailable) }
            let mode = actionId == QuickSearchActionID.moveTo ? FileTransferCheck.Mode.move : .copy
            requests = [P(action: "transferItems", payload: [
                "items": .stringArray(paths), "destination": .string(destination), "mode": .string(mode.rawValue)])]
        case QuickSearchActionID.copyFileHash:
            guard case .hashAlgorithm(let algorithm)? = option?.value else { return .failure(.optionUnavailable) }
            requests = [P(action: "copyFileHash", payload: ["items": .stringArray(paths), "algorithm": .string(algorithm)])]
        case QuickSearchActionID.convertImage:
            guard case .imageFormat(let format)? = option?.value else { return .failure(.optionUnavailable) }
            requests = [P(action: "convertImage", payload: ["items": .stringArray(paths), "format": .string(format)])]
        case QuickSearchActionID.scaleImage:
            guard case .imageMaxPixel(let pixel)? = option?.value else { return .failure(.optionUnavailable) }
            requests = [P(action: "scaleImage", payload: ["items": .stringArray(paths), "maxPixel": .int(pixel)])]
        case QuickSearchActionID.printFiles:
            let printablePaths = context.items.filter(\.isPrintable).map(\.url.path)
            guard !printablePaths.isEmpty else { return .failure(.unavailable) }
            requests = [P(action: "printFiles", payload: ["items": .stringArray(printablePaths)])]
        default: return .failure(.unavailable)
        }
        return .success(QuickSearchActionPlan(actionId: actionId, requests: requests, definition: action.definition))
    }
}

// MARK: - 访达上下文输入解析

public enum QuickSearchContextParser {
    /// 访达窗口 `AXDocument`（file URL 字符串）→ 可用目录。处理百分号编码、空格与中文路径；
    /// 非 file URL、不存在、不是目录或不可读一律返回 nil，不猜测其他位置。
    public static func directory(fromDocument document: String?) -> URL? {
        guard let document, let url = URL(string: document), url.isFileURL else { return nil }
        let standardized = url.standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDir), isDir.boolValue,
              FileManager.default.isReadableFile(atPath: standardized.path) else { return nil }
        return URL(fileURLWithPath: standardized.path, isDirectory: true)
    }
}

// MARK: - 一次呼出的协调

/// 以「一次呼出」为单位协调服务回调与限时回退：同一轮只展示一个确定目标，
/// 迟到的回调既不重复开窗，也不覆盖已展示的目标。
///
/// 限制说明：macOS Services 不携带调用方自定义请求 ID。当上一轮已发出的服务请求尚未回调
/// （超时仍在途，或尚未超时即被新一轮打断）时，短时间窗口（`lateWindow`）内无法分辨后续回调归属：
/// 协调器禁止再发出并发服务请求，新一轮直接安全回退到明确的目录容器或无目标，并吸收该在途迟到回调；
/// 迟到回调到达（或时间窗过期）后自动恢复正常选区服务。
public final class QuickSearchLaunchCoordinator {
    public enum BeginDecision: Equatable {
        case waitForService(round: UInt64)
        case fallbackToDirectory(round: UInt64, ambiguousInFlightService: Bool)

        public var round: UInt64 {
            switch self {
            case .waitForService(let round), .fallbackToDirectory(let round, _):
                return round
            }
        }
    }

    public enum ServiceDecision: Equatable {
        case present(round: UInt64)
        case ignoreLate
    }

    private let lock = NSLock()
    private let lateWindow: TimeInterval
    private var round: UInt64 = 0
    private var pending: UInt64?
    private var pendingServiceTriggered = false
    /// 已触发（或可能仍会触发）但不再对应 `pending` 的旧服务截止时间队列；不随新一轮 `begin` 清空。
    private var inFlightStaleDeadlines: [Date] = []

    public init(lateWindow: TimeInterval = 3) {
        self.lateWindow = lateWindow
    }

    /// 推荐入口：在尝试触发系统服务前申请新一轮。
    /// 若仍有未结清的在途旧服务，返回 `.fallbackToDirectory(..., ambiguousInFlightService: true)`，
    /// 避免发出第二个无法区分来源的服务请求。
    public func beginLaunch(wantsService: Bool, now: Date = Date()) -> BeginDecision {
        lock.lock()
        defer { lock.unlock() }
        pruneExpiredLocked(now: now)
        retirePendingIfNeededLocked(now: now)
        round &+= 1
        guard wantsService else {
            return .fallbackToDirectory(round: round, ambiguousInFlightService: false)
        }
        guard inFlightStaleDeadlines.isEmpty else {
            return .fallbackToDirectory(round: round, ambiguousInFlightService: true)
        }
        pending = round
        pendingServiceTriggered = false
        return .waitForService(round: round)
    }

    /// 在后台线程真正点击访达「服务」菜单前调用：返回 true 方可触发服务，并标记本轮服务已发出；
    /// 若本轮在排队期间已被新一轮取代或回退，返回 false，跳过触发以避免制造无主回调。
    public func claimServiceTrigger(round target: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard pending == target, !pendingServiceTriggered else { return false }
        pendingServiceTriggered = true
        return true
    }

    /// 兼容入口：假设调用方传 `expectsService: true` 时会立刻触发一次服务。
    /// 不清空上一轮未结清的在途迟到窗口；若已存在在途旧服务，则不将新轮绑定到 `pending`，
    /// 并将新请求一并纳入歧义吸收队列，防止旧回调错绑给新轮或产生二次开窗。
    public func begin(expectsService: Bool, now: Date = Date()) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        pruneExpiredLocked(now: now)
        retirePendingIfNeededLocked(now: now)
        round &+= 1
        if expectsService {
            if inFlightStaleDeadlines.isEmpty {
                pending = round
                pendingServiceTriggered = true
            } else {
                inFlightStaleDeadlines.append(now.addingTimeInterval(lateWindow))
            }
        }
        return round
    }

    /// 服务回调到达：仅当存在唯一且无歧义的等待轮次时归给它；
    /// 若存在未结清的在途旧服务则吸收并忽略；都为空时视为用户直接从系统服务菜单调用，开新一轮。
    public func deliverService(now: Date = Date()) -> ServiceDecision {
        lock.lock()
        defer { lock.unlock() }
        pruneExpiredLocked(now: now)
        if let waiting = pending {
            pending = nil
            pendingServiceTriggered = false
            return .present(round: waiting)
        }
        if !inFlightStaleDeadlines.isEmpty {
            inFlightStaleDeadlines.removeFirst()
            return .ignoreLate
        }
        round &+= 1
        return .present(round: round)
    }

    /// 超时或按下失败时回退到目录。返回 true 表示本轮仍在等待，调用方应展示回退结果；
    /// `serviceMayStillFire` 为 true 时，将本轮记入在途迟到队列，直到回调被吸收或超过 `lateWindow`。
    public func fallback(round target: UInt64, serviceMayStillFire: Bool, now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        pruneExpiredLocked(now: now)
        guard pending == target else { return false }
        pending = nil
        pendingServiceTriggered = false
        if serviceMayStillFire {
            inFlightStaleDeadlines.append(now.addingTimeInterval(lateWindow))
        }
        return true
    }

    public var currentRound: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return round
    }

    private func pruneExpiredLocked(now: Date) {
        inFlightStaleDeadlines.removeAll { now >= $0 }
    }

    private func retirePendingIfNeededLocked(now: Date) {
        guard pending != nil else { return }
        if pendingServiceTriggered {
            inFlightStaleDeadlines.append(now.addingTimeInterval(lateWindow))
        }
        pending = nil
        pendingServiceTriggered = false
    }
}
