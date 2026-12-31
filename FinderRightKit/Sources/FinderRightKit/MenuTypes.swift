import Foundation
import UniformTypeIdentifiers

/// 菜单右键触发的位置
public enum MenuTargetLocation: Equatable {
    case container // 窗口空白处（contextualMenuForContainer）
    case sidebar   // 侧边栏（contextualMenuForSidebar）
    case items     // 选中项上（contextualMenuForItems）

    /// 解析当前菜单上下文的目标目录。
    /// 侧边栏右键时，Finder 的 `targetedURL()` 仍是窗口当前打开目录，而 `selectedItemURLs().first`
    /// 才是光标右键点中的侧边栏目录，因此 `.sidebar` 在单选且确为目录时优先取 `selection.first`。
    public func resolvedDirectory(target: URL?, selection: [URL]) -> URL? {
        if self == .sidebar {
            if selection.count == 1, let first = selection.first, Self.isDirectoryURL(first) {
                return first
            }
            return target
        }
        return target ?? selection.first?.deletingLastPathComponent()
    }

    private static func isDirectoryURL(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) {
            return isDir.boolValue
        }
        return url.hasDirectoryPath
    }

    /// 右键选中项时只在同级新建。访达目标可以是所在目录或被点击的项目。
    public func newFileDirectory(target: URL?, selection: [URL]) -> URL? {
        if self == .sidebar {
            guard let dir = resolvedDirectory(target: target, selection: selection), dir.isFileURL else { return nil }
            return dir
        }
        guard let target, target.isFileURL else { return nil }
        guard self == .items, let first = selection.first else { return target }
        let parent = first.deletingLastPathComponent().standardizedFileURL
        let targetPath = target.standardizedFileURL.path
        guard parent.path != first.path,
              targetPath == parent.path || selection.contains(where: { $0.standardizedFileURL.path == targetPath }),
              selection.allSatisfy({ $0.isFileURL && $0.deletingLastPathComponent().standardizedFileURL.path == parent.path })
        else { return nil }
        return parent
    }
}

/// 选中项的纯数据类型判定
public enum SelectionKind: Equatable {
    case empty                                                          // 空白处（无选中项）
    case singleFolder                                                   // 单个文件夹
    case singleFile(isTextEligible: Bool, isArchive: Bool, isRegularFile: Bool = true, isLineCountable: Bool = false, isComparable: Bool = true, isPrintable: Bool = true) // 单个普通文件
    case multiple(count: Int, hasRegularFiles: Bool, hasArchives: Bool, canCompareFiles: Bool = false, hasPrintableFiles: Bool = false) // 多个文件/文件夹

    /// 右键菜单同步构建，只为当前场景已启用的操作检查文件属性。
    public static func resolve(_ urls: [URL], location: MenuTargetLocation, enabled: Set<String>,
                               hasPrinter: Bool, textMaxBytes: Int64) -> Self {
        guard location != .sidebar, let first = urls.first else { return .empty }
        typealias C = MenuFeatureCatalog
        let checkHash = enabled.contains(C.copyFileHash)
        let checkArchive = enabled.contains(C.decompress)
        let checkComparison = location == .items && enabled.contains(C.compareFiles)
        let checkPrint = location == .items && hasPrinter && enabled.contains(C.print)
        if urls.count > 1 {
            return .multiple(
                count: urls.count,
                hasRegularFiles: checkHash && urls.prefix(50).contains(where: FileHasher.isRegularFile),
                hasArchives: checkArchive && urls.contains { ArchiveKind.isArchive(fileName: $0.lastPathComponent) },
                canCompareFiles: checkComparison && urls.count == 2 && urls.allSatisfy(ComparisonDocument.isMenuEligible),
                hasPrintableFiles: checkPrint && urls.prefix(50).contains(where: PrintSupport.isPrintableForMenu)
            )
        }

        // 包与指向目录的符号链接都不触发文件夹操作。
        let attrs = try? FileManager.default.attributesOfItem(atPath: first.path)
        if (attrs?[.type] as? FileAttributeType) == .typeDirectory,
           (try? first.resourceValues(forKeys: [.isPackageKey]).isPackage) != true {
            return .singleFolder
        }
        return .singleFile(
            isTextEligible: enabled.contains(C.copyFileContent)
                && FileContentReader.isEligibleForCopying(url: first, maxBytes: textMaxBytes),
            isArchive: checkArchive && ArchiveKind.isArchive(fileName: first.lastPathComponent),
            isRegularFile: checkHash && FileHasher.isRegularFile(first),
            isLineCountable: location == .items && enabled.contains(C.lineCount) && LineCounter.isSupportedFile(first),
            isComparable: checkComparison && ComparisonDocument.isMenuEligible(first),
            isPrintable: checkPrint && PrintSupport.isPrintableForMenu(first)
        )
    }
}

/// 模板纯数据
public struct MenuTemplateData: Equatable {
    public let id: String
    public let displayName: String
    public let isCustom: Bool
    public let systemImage: String?
    public let tint: MenuTint
    public let tag: Int

    public init(id: String, displayName: String, systemImage: String?, tint: MenuTint, tag: Int, isCustom: Bool = false) {
        self.id = id
        self.displayName = displayName
        self.isCustom = isCustom
        self.systemImage = systemImage
        self.tint = tint
        self.tag = tag
    }
}

/// 终端纯数据
public struct MenuTerminalData: Equatable {
    public let bundleIdentifier: String
    public let name: String
    public let icon: String?
    public let tag: Int

    public init(bundleIdentifier: String, name: String, icon: String?, tag: Int) {
        self.bundleIdentifier = bundleIdentifier
        self.name = name
        self.icon = icon
        self.tag = tag
    }
}

/// 编辑器纯数据
public struct MenuEditorData: Equatable {
    public let bundleIdentifier: String
    public let name: String
    public let icon: String?
    public let tag: Int

    public init(bundleIdentifier: String, name: String, icon: String?, tag: Int) {
        self.bundleIdentifier = bundleIdentifier
        self.name = name
        self.icon = icon
        self.tag = tag
    }
}

/// 常用目录纯数据
public struct MenuFavoriteData: Equatable {
    public let path: String
    public let displayName: String
    public let isUnavailable: Bool
    public let canTransfer: Bool
    public let canCopy: Bool
    public let tag: Int

    public init(path: String, displayName: String, isUnavailable: Bool, canTransfer: Bool, tag: Int, canCopy: Bool = true) {
        self.path = path
        self.displayName = displayName
        self.isUnavailable = isUnavailable
        self.canTransfer = canTransfer
        self.canCopy = canCopy
        self.tag = tag
    }
}

/// 剪切队列状态纯数据
public struct CutState: Equatable {
    public let count: Int
    public let isSelectionSubsetOfCut: Bool
    /// 当前浏览目录是否可粘贴（队列中至少有一项来自其他目录，或未知目标目录）
    public let canPasteInCurrentDirectory: Bool

    public init(count: Int, isSelectionSubsetOfCut: Bool, canPasteInCurrentDirectory: Bool = true) {
        self.count = count
        self.isSelectionSubsetOfCut = isSelectionSubsetOfCut
        self.canPasteInCurrentDirectory = canPasteInCurrentDirectory
    }

    public static func evaluate(
        cutPaths: Set<String>,
        selectedPaths: [String],
        targetDirectory: String?
    ) -> CutState {
        let normalizedCut = Set(cutPaths.map(BadgeOwnershipProbe.normalize))
        let normalizedSelected = Set(selectedPaths.map(BadgeOwnershipProbe.normalize))
        let isSubset = !normalizedSelected.isEmpty && normalizedSelected.isSubset(of: normalizedCut)
        let canPaste: Bool
        if normalizedCut.isEmpty {
            canPaste = false
        } else if let targetDirectory {
            let target = BadgeOwnershipProbe.normalize(targetDirectory)
            canPaste = normalizedCut.contains {
                BadgeOwnershipProbe.normalize(($0 as NSString).deletingLastPathComponent) != target
            }
        } else {
            canPaste = true
        }
        return CutState(
            count: normalizedCut.count,
            isSelectionSubsetOfCut: isSubset,
            canPasteInCurrentDirectory: canPaste
        )
    }
}

/// 图片源格式分类
public enum ImageSourceFormat: String, Codable, Equatable, Hashable {
    case png
    case jpeg
    case heic
    case other

    public static func from(uti: CFString) -> ImageSourceFormat {
        let utiStr = uti as String
        switch utiStr {
        case "public.png":
            return .png
        case "public.jpeg":
            return .jpeg
        case "public.heic", "public.heif":
            return .heic
        default:
            return .other
        }
    }
}

/// 纯数据图片选中状态与菜单可用性判定
public struct ImageMenuState: Equatable {
    public let isAllImages: Bool
    public let formats: [ImageSourceFormat]

    public var allArePNG: Bool { !formats.isEmpty && formats.allSatisfy { $0 == .png } }
    public var allAreJPEG: Bool { !formats.isEmpty && formats.allSatisfy { $0 == .jpeg } }
    public var allAreHEIC: Bool { !formats.isEmpty && formats.allSatisfy { $0 == .heic } }

    public init(isAllImages: Bool, formats: [ImageSourceFormat] = []) {
        self.isAllImages = isAllImages
        self.formats = formats
    }

    /// 只按扩展名判断，不读文件内容：右键菜单在访达主线程上同步构建，既不能等 IPC 也不能读盘，
    /// 且沙箱扩展未必有权读取所选文件。损坏或改名伪装的文件由主 App 执行时逐个校验并说明原因。
    public static func evaluate(selection urls: [URL]) -> ImageMenuState {
        var formats: [ImageSourceFormat] = []
        for url in urls {
            guard !url.hasDirectoryPath,
                  let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image) else {
                return ImageMenuState(isAllImages: false)
            }
            formats.append(.from(uti: type.identifier as CFString))
        }
        return ImageMenuState(isAllImages: !formats.isEmpty, formats: formats)
    }
}

/// 选区隐藏状态判定（用于「隐藏与取消隐藏」菜单）
public enum SelectionHiddenState: Equatable {
    case none       // 无明确选区、策略拒绝，或已确认选区中无可处理项
    case allVisible // 可处理项全部未隐藏 → 「隐藏」
    case allHidden  // 可处理项全部已隐藏 → 「取消隐藏」
    case mixed      // 已隐藏与未隐藏混选 → 「隐藏」（仅隐藏未隐藏项）
    case uncertain  // 状态读不全或选区超过 50 项 → 「隐藏与取消隐藏」子菜单
}

/// 右键目标目录与「常用目录」的关系（用于「添加到常用目录 / 移出常用目录」）
public enum FavoriteDirectoryToggleState: Equatable {
    case none      // 非单目录场景或目标目录不在安全允许范围内
    case canAdd    // 尚未在常用目录中，可添加
    case canRemove // 已在常用目录中，可移出
}

/// 纯数据菜单树输入上下文
public struct MenuBuildInput: Equatable {
    public var location: MenuTargetLocation
    public var selection: SelectionKind
    public var enabledFeatureIds: Set<String>
    public var menuOrder: [String]
    public var developerMenuOrder: [String]
    public var developerCommands: [DeveloperCommand]
    public var cutState: CutState
    public var undoTitle: String?
    public var newFileTemplates: [MenuTemplateData]
    public var newFileFromClipboard: Bool
    public var showBackgroundActionsOnSelection: Bool
    public var newFileDirectoryName: String?
    public var terminals: [MenuTerminalData]
    public var editors: [MenuEditorData]
    public var favoriteDirectories: [MenuFavoriteData]
    public var hashAlgorithms: [String]
    public var imageMenuState: ImageMenuState?
    /// 选中项的磁盘占用文案（如「25.1 GB」）；nil 表示当前无法显示（多选、计算中、失败）
    public var diskUsageTitle: String?
    /// 磁盘占用行悬浮提示（全路径或「正在计算」引导）
    public var diskUsageToolTip: String?
    /// 磁盘占用行是否可交互（单选目录且拿到数字时允许点击查看详情）
    public var isDiskUsageInteractive: Bool
    /// 选中项的文件权限文案（如「权限：-rwxr-xr-x (755)」）；nil 表示当前无法显示（多选、失败）
    public var filePermissionsTitle: String?
    /// 文件权限行悬浮提示（所有者信息 + 点击复制引导）
    public var filePermissionsToolTip: String?
    /// 本机是否存在可用打印机（由主 App 刷新并写入共享配置，扩展直接读取缓存）
    public var hasAvailablePrinters: Bool
    /// 当前目录本身是否允许作为源路径（.source）；为 false 时隐藏依赖目录作为源的菜单项（如主目录）
    public var allowsDirectorySource: Bool
    /// 当前选中项是否全部允许作为源路径（.source）
    public var allowsSelectionSource: Bool
    /// 当前选区在隐藏标记方面的聚合状态（默认 .none 表示不展示菜单项）
    public var selectionHiddenState: SelectionHiddenState
    /// 右键目标目录在常用目录中的状态（默认 .none 表示不展示菜单项）
    public var favoriteToggleState: FavoriteDirectoryToggleState

    public init(
        location: MenuTargetLocation,
        selection: SelectionKind,
        enabledFeatureIds: Set<String>,
        menuOrder: [String] = MenuFeatureCatalog.all.map(\.id),
        developerMenuOrder: [String] = [],
        developerCommands: [DeveloperCommand] = [],
        cutState: CutState = CutState(count: 0, isSelectionSubsetOfCut: false),
        undoTitle: String? = nil,
        newFileTemplates: [MenuTemplateData] = [],
        newFileFromClipboard: Bool = true,
        showBackgroundActionsOnSelection: Bool = false,
        newFileDirectoryName: String? = nil,
        terminals: [MenuTerminalData] = [],
        editors: [MenuEditorData] = [],
        favoriteDirectories: [MenuFavoriteData] = [],
        hashAlgorithms: [String] = FileHasher.Algorithm.allCases.map(\.title),
        imageMenuState: ImageMenuState? = nil,
        diskUsageTitle: String? = nil,
        diskUsageToolTip: String? = nil,
        isDiskUsageInteractive: Bool = false,
        filePermissionsTitle: String? = nil,
        filePermissionsToolTip: String? = nil,
        hasAvailablePrinters: Bool = false,
        allowsDirectorySource: Bool = true,
        allowsSelectionSource: Bool = true,
        selectionHiddenState: SelectionHiddenState = .none,
        favoriteToggleState: FavoriteDirectoryToggleState = .none
    ) {
        self.location = location
        self.selection = selection
        self.enabledFeatureIds = enabledFeatureIds
        self.menuOrder = menuOrder
        self.developerMenuOrder = developerMenuOrder
        self.developerCommands = developerCommands
        self.cutState = cutState
        self.undoTitle = undoTitle
        self.newFileTemplates = newFileTemplates
        self.newFileFromClipboard = newFileFromClipboard
        self.showBackgroundActionsOnSelection = showBackgroundActionsOnSelection
        self.newFileDirectoryName = newFileDirectoryName
        self.terminals = terminals
        self.editors = editors
        self.favoriteDirectories = favoriteDirectories
        self.hashAlgorithms = hashAlgorithms
        self.imageMenuState = imageMenuState
        self.diskUsageTitle = diskUsageTitle
        self.diskUsageToolTip = diskUsageToolTip
        self.isDiskUsageInteractive = isDiskUsageInteractive
        self.filePermissionsTitle = filePermissionsTitle
        self.filePermissionsToolTip = filePermissionsToolTip
        self.hasAvailablePrinters = hasAvailablePrinters
        self.allowsDirectorySource = allowsDirectorySource
        self.allowsSelectionSource = allowsSelectionSource
        self.selectionHiddenState = selectionHiddenState
        self.favoriteToggleState = favoriteToggleState
    }
}

/// 纯数据菜单节点 —— 不依赖 AppKit/NSMenu 的单一数据源节点表示
public struct MenuDataNode: Equatable {
    public enum Kind: Equatable {
        case action(actionId: String, tag: Int = 0)
        case submenu(children: [MenuDataNode])
        case separator
    }

    public enum Title: Equatable {
        case key(String)
        case dynamic(String)
        case formatted(key: String, count: Int)
        case newFileInDirectory(String)
        case unavailableDirectory(String)
    }

    public let id: String
    public let title: Title
    public let systemImage: String?
    public let tint: MenuTint
    public let themeColor: FRThemeID?
    public let isExplicitTheme: Bool
    public let shortcutId: String?
    public let isEnabled: Bool
    public let toolTip: String?
    public let kind: Kind

    public func shortcut(in shortcuts: [String: ActionShortcut]) -> ActionShortcut? {
        guard let shortcutId, let shortcut = shortcuts[shortcutId], !shortcut.key.isEmpty else { return nil }
        return shortcut
    }

    public var titleKey: String {
        switch title {
        case .key(let k): return k
        case .dynamic(let d): return d
        case .formatted(let key, _): return key
        case .newFileInDirectory: return "在「%@」中新建文件"
        case .unavailableDirectory(let name): return name
        }
    }

    public func localizedTitle(_ localize: (String) -> String) -> String {
        switch title {
        case .key(let key): return localize(key)
        case .dynamic(let title): return title
        case .unavailableDirectory(let name): return name + " — " + localize("目录不可用")
        case .formatted(let key, let count): return String(format: localize(key), count)
        case .newFileInDirectory(let name):
            return String(format: localize(titleKey), OperationRecord.truncatedSubject(name, maxWidth: 24))
        }
    }

    public init(
        id: String,
        title: Title,
        systemImage: String? = nil,
        tint: MenuTint = .blue,
        themeColor: FRThemeID? = nil,
        isExplicitTheme: Bool = false,
        shortcutId: String? = nil,
        isEnabled: Bool = true,
        toolTip: String? = nil,
        kind: Kind
    ) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.tint = tint
        self.themeColor = themeColor
        self.isExplicitTheme = isExplicitTheme
        self.shortcutId = shortcutId
        self.isEnabled = isEnabled
        self.toolTip = toolTip
        self.kind = kind
    }
}

extension MenuDataNode {
    public static func action(
        id: String,
        titleKey: String,
        systemImage: String? = nil,
        tint: MenuTint = .blue,
        actionId: String,
        tag: Int = 0,
        shortcutId: String? = nil,
        isEnabled: Bool = true,
        toolTip: String? = nil
    ) -> MenuDataNode {
        MenuDataNode(
            id: id,
            title: .key(titleKey),
            systemImage: systemImage,
            tint: tint,
            shortcutId: shortcutId,
            isEnabled: isEnabled,
            toolTip: toolTip,
            kind: .action(actionId: actionId, tag: tag)
        )
    }

    public static func dynamicAction(
        id: String,
        title: String,
        systemImage: String? = nil,
        tint: MenuTint = .blue,
        themeColor: FRThemeID? = nil,
        isExplicitTheme: Bool = false,
        actionId: String,
        tag: Int = 0,
        shortcutId: String? = nil,
        isEnabled: Bool = true,
        toolTip: String? = nil
    ) -> MenuDataNode {
        MenuDataNode(
            id: id,
            title: .dynamic(title),
            systemImage: systemImage,
            tint: tint,
            themeColor: themeColor,
            isExplicitTheme: isExplicitTheme,
            shortcutId: shortcutId,
            isEnabled: isEnabled,
            toolTip: toolTip,
            kind: .action(actionId: actionId, tag: tag)
        )
    }

    public static func formattedAction(
        id: String,
        titleKey: String,
        count: Int,
        systemImage: String? = nil,
        tint: MenuTint = .blue,
        actionId: String,
        tag: Int = 0,
        shortcutId: String? = nil,
        isEnabled: Bool = true,
        toolTip: String? = nil
    ) -> MenuDataNode {
        MenuDataNode(
            id: id,
            title: .formatted(key: titleKey, count: count),
            systemImage: systemImage,
            tint: tint,
            shortcutId: shortcutId,
            isEnabled: isEnabled,
            toolTip: toolTip,
            kind: .action(actionId: actionId, tag: tag)
        )
    }

    public static func submenu(
        id: String,
        titleKey: String,
        systemImage: String? = nil,
        tint: MenuTint = .blue,
        shortcutId: String? = nil,
        isEnabled: Bool = true,
        children: [MenuDataNode]
    ) -> MenuDataNode {
        MenuDataNode(
            id: id,
            title: .key(titleKey),
            systemImage: systemImage,
            tint: tint,
            shortcutId: shortcutId,
            isEnabled: isEnabled,
            kind: .submenu(children: children)
        )
    }

    public static func formattedSubmenu(
        id: String,
        titleKey: String,
        count: Int,
        systemImage: String? = nil,
        tint: MenuTint = .blue,
        shortcutId: String? = nil,
        isEnabled: Bool = true,
        children: [MenuDataNode]
    ) -> MenuDataNode {
        MenuDataNode(
            id: id,
            title: .formatted(key: titleKey, count: count),
            systemImage: systemImage,
            tint: tint,
            shortcutId: shortcutId,
            isEnabled: isEnabled,
            kind: .submenu(children: children)
        )
    }

    public static func separator(id: String = "separator") -> MenuDataNode {
        MenuDataNode(
            id: id,
            title: .key(""),
            systemImage: nil,
            tint: .gray,
            kind: .separator
        )
    }
}
