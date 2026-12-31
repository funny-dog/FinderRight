import Foundation

/// 仅用于设置页的分组。访达仍按用户保存的全局顺序显示菜单。
public enum MenuSettingsGroup: String, CaseIterable {
    case copy = "复制信息"
    case files = "文件操作"
    case open = "搜索与打开"
    case media = "图片与打印"
    case archive = "压缩与解压"
    case display = "访达显示"

    public var features: [MenuFeature] {
        typealias Catalog = MenuFeatureCatalog
        let ids: [String]
        switch self {
        case .copy:
            ids = [Catalog.copyPath, Catalog.copyFileName, Catalog.copyFileContent, Catalog.copyAdaptiveLink]
        case .files:
            ids = [Catalog.newFile, Catalog.cut, Catalog.paste, Catalog.moveTo, Catalog.copyTo,
                   Catalog.toggleFavoriteDirectory, Catalog.batchRename, Catalog.hideItems, Catalog.undo]
        case .open:
            ids = [Catalog.goToDirectory, Catalog.openTerminal, Catalog.openEditor]
        case .media:
            ids = [Catalog.imageTools, Catalog.print]
        case .archive:
            ids = [Catalog.compress, Catalog.decompress]
        case .display:
            ids = [Catalog.diskUsage, Catalog.toggleHidden]
        }
        return ids.compactMap { Catalog.feature(forId: $0) }
    }
}

extension MenuFeatureCatalog {
    /// 仅在可见位置间重排，关闭项保留原来的槽位。无效拖放不写入配置。
    public static func movingEnabledItem(_ id: String, to target: String, in order: [String],
                                         enabled: Set<String>) -> [String]? {
        var visible = order.filter(enabled.contains)
        guard id != target, let from = visible.firstIndex(of: id),
              let to = visible.firstIndex(of: target) else { return nil }
        let item = visible.remove(at: from)
        visible.insert(item, at: to)
        var result = order
        var index = 0
        for slot in order.indices where enabled.contains(order[slot]) {
            result[slot] = visible[index]
            index += 1
        }
        return result
    }
}

/// 场景只提供示例输入，不读取访达选区、剪切队列或真实文件。
public enum MenuPreviewScene: String, CaseIterable {
    case text = "文本文件"
    case image = "单张图片"
    case folder = "单个文件夹"
    case multiple = "两个 ZIP 文件"
    case empty = "文件夹空白处"

    public func nodes(enabled: Set<String>, order: [String], hasPrinter: Bool,
                      showBackgroundActionsOnSelection: Bool = false) -> [MenuDataNode] {
        let selection: SelectionKind
        switch self {
        case .text: selection = .singleFile(isTextEligible: true, isArchive: false)
        case .image: selection = .singleFile(isTextEligible: false, isArchive: false)
        case .folder: selection = .singleFolder
        case .multiple: selection = .multiple(count: 2, hasRegularFiles: true, hasArchives: true)
        case .empty: selection = .empty
        }
        let input = MenuBuildInput(
            location: self == .empty ? .container : .items,
            selection: selection,
            enabledFeatureIds: enabled.intersection(MenuFeatureCatalog.regular.map(\.id)),
            menuOrder: order,
            newFileTemplates: [MenuTemplateData(id: "txt", displayName: "TXT", systemImage: nil, tint: .blue, tag: 0)],
            showBackgroundActionsOnSelection: showBackgroundActionsOnSelection,
            newFileDirectoryName: NSLocalizedString("下载", comment: "示例目录"),
            terminals: [MenuTerminalData(bundleIdentifier: "com.apple.Terminal", name: "Terminal", icon: nil, tag: 0)],
            editors: [MenuEditorData(bundleIdentifier: "com.apple.TextEdit", name: "TextEdit", icon: nil, tag: 0)],
            favoriteDirectories: [MenuFavoriteData(path: "/tmp", displayName: "tmp", isUnavailable: false,
                                                   canTransfer: true, tag: 0)],
            imageMenuState: self == .image ? ImageMenuState(isAllImages: true, formats: [.jpeg]) : nil,
            diskUsageTitle: self == .empty || self == .multiple ? nil : "2.4 MB",
            hasAvailablePrinters: hasPrinter,
            selectionHiddenState: self == .empty ? .none : .allVisible,
            favoriteToggleState: (self == .folder || self == .empty) ? .canAdd : .none
        )
        return MenuTreeBuilder.buildMenuTree(input: input)
    }
}
