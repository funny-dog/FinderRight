import Foundation
import AppKit

/// 彩色图标的配色。按功能分组着色（剪切/粘贴同为橙色、移动到/复制到同为绿色……），长菜单里便于扫视定位
public struct MenuTint: Equatable, Hashable {
    /// 缓存键
    public let name: String
    /// 彩色方块的底色（浅色 / 深色菜单）
    public let tile: (light: UInt32, dark: UInt32)
    /// 彩色线条的颜色：浅色菜单下略加深，保证细线条在浅底上的对比度
    public let line: (light: UInt32, dark: UInt32)
    /// 底色过浅时，方块里的符号改用深色
    public var darkGlyph: Bool

    public init(name: String, tile: (light: UInt32, dark: UInt32), line: (light: UInt32, dark: UInt32), darkGlyph: Bool = false) {
        self.name = name
        self.tile = tile
        self.line = line
        self.darkGlyph = darkGlyph
    }

    public static func == (lhs: MenuTint, rhs: MenuTint) -> Bool {
        lhs.name == rhs.name
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(name)
    }

    public func tileNSColor(isDark: Bool) -> NSColor {
        NSColor(hex: isDark ? tile.dark : tile.light)
    }

    public func lineNSColor(isDark: Bool) -> NSColor {
        NSColor(hex: isDark ? line.dark : line.light)
    }

    public func dynamicTileColor() -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return self.tileNSColor(isDark: isDark)
        }
    }

    public func dynamicLineColor() -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return self.lineNSColor(isDark: isDark)
        }
    }

    public static let blue     = MenuTint(name: "blue",     tile: (0x007AFF, 0x0A84FF), line: (0x007AFF, 0x0A84FF))
    public static let indigo   = MenuTint(name: "indigo",   tile: (0x5856D6, 0x5E5CE6), line: (0x5856D6, 0x7D7AFF))
    public static let teal     = MenuTint(name: "teal",     tile: (0x30B0C7, 0x40C8E0), line: (0x1A9CB3, 0x40C8E0))
    public static let cyan     = MenuTint(name: "cyan",     tile: (0x32ADE6, 0x48B8EC), line: (0x1E9BD7, 0x64D2FF))
    public static let graphite = MenuTint(name: "graphite", tile: (0x48484A, 0x6C6C70), line: (0x48484A, 0xAEAEB2))
    public static let purple   = MenuTint(name: "purple",   tile: (0xAF52DE, 0xBF5AF2), line: (0xA447D6, 0xBF5AF2))
    public static let orange   = MenuTint(name: "orange",   tile: (0xFF9500, 0xFF9F0A), line: (0xF08A00, 0xFF9F0A))
    public static let green    = MenuTint(name: "green",    tile: (0x34C759, 0x30D158), line: (0x28A745, 0x30D158))
    public static let brown    = MenuTint(name: "brown",    tile: (0xA2845E, 0xAC8E68), line: (0x8F714B, 0xAC8E68))
    public static let pink     = MenuTint(name: "pink",     tile: (0xFF2D55, 0xFF375F), line: (0xF0244B, 0xFF375F))
    public static let red      = MenuTint(name: "red",      tile: (0xFF3B30, 0xFF453A), line: (0xE5332A, 0xFF453A))
    public static let gray     = MenuTint(name: "gray",     tile: (0x8E8E93, 0x7C7C80), line: (0x7C7C80, 0x98989D))
    public static let yellow   = MenuTint(name: "yellow",   tile: (0xFFCC00, 0xFFD60A), line: (0xD4A000, 0xFFD60A), darkGlyph: true)
}

/// 对应 macOS「服务」菜单的声明项
public struct ServiceMenuDeclaration: Equatable {
    /// 对应的 NSMessage selector 名（如 "copyPath"、"cutFiles"）
    public let message: String
    /// Info.plist 中 NSMenuItem 的 default 英文标题（同时也是 ServicesMenu.strings 的 key，如 "FinderRight: Copy Path"）
    public let menuItemTitle: String

    public init(message: String, menuItemTitle: String) {
        self.message = message
        self.menuItemTitle = menuItemTitle
    }
}

/// Finder 右键菜单中的一个功能项 —— 全应用的「单一事实来源」。
///
/// 主 App 设置界面据此渲染功能开关；FinderSync 扩展据此决定每个菜单项是否显示。
/// 两端共用同一份清单与同一套 id，避免「设置里的开关与右键菜单对不上」。
public struct MenuFeature: Identifiable, Equatable {
    /// 功能唯一标识（同时作为 SharedConfig 开关存储的 key）
    public let id: String
    /// 名称的本地化 key（中文做 key，en.lproj 提供英文）
    public let nameKey: String
    /// 描述的本地化 key
    public let descriptionKey: String
    /// SF Symbol 名
    public let systemImage: String
    /// 彩色模式下的主题色分组
    public let tint: MenuTint
    /// 若该功能进「服务」菜单，则提供对应的服务声明列表
    public let serviceDeclarations: [ServiceMenuDeclaration]

    public init(
        id: String,
        nameKey: String,
        descriptionKey: String,
        systemImage: String,
        tint: MenuTint = .blue,
        serviceDeclaration: ServiceMenuDeclaration? = nil,
        serviceDeclarations: [ServiceMenuDeclaration] = []
    ) {
        self.id = id
        self.nameKey = nameKey
        self.descriptionKey = descriptionKey
        self.systemImage = systemImage
        self.tint = tint
        if !serviceDeclarations.isEmpty {
            self.serviceDeclarations = serviceDeclarations
        } else if let serviceDeclaration {
            self.serviceDeclarations = [serviceDeclaration]
        } else {
            self.serviceDeclarations = []
        }
    }
}

/// 右键菜单图标风格
public enum MenuIconStyle: String, Codable, CaseIterable, Identifiable {
    case modern = "modern"     // 单色线条：SF Symbols 模板图，随菜单明暗自动反色
    case tinted = "tinted"     // 彩色线条：按功能分组着色的 SF Symbols
    case tile = "tile"         // 彩色方块：圆角色块 + 白色 SF Symbols
    case none = "none"         // 纯文本 (无图标)

    public var id: String { rawValue }

    public var titleKey: String {
        switch self {
        case .modern: return "单色线条"
        case .tinted: return "彩色线条"
        case .tile: return "彩色方块"
        case .none: return "无图标"
        }
    }

    /// 解析存储值。旧版的「彩色 (Emoji)」(classic) 已移除，迁移为同属彩色的彩色方块
    public init?(storedValue: String) {
        if storedValue == "classic" {
            self = .tile
        } else {
            self.init(rawValue: storedValue)
        }
    }
}

/// 内置功能清单。`all` 的顺序即右键菜单的顺序。
public enum MenuFeatureCatalog {
    public static let diskUsage    = "feature.diskUsage"
    public static let undo         = "feature.undo"
    public static let newFile      = "feature.newFile"
    public static let copyPath     = "feature.copyPath"
    public static let copyFileName = "feature.copyFileName"
    public static let copyFileContent = "feature.copyFileContent"
    public static let copyAdaptiveLink = "feature.copyAdaptiveLink"
    public static let copyFileHash = "feature.copyFileHash"
    public static let goToDirectory = "feature.goToDirectory"
    public static let openTerminal = "feature.openTerminal"
    public static let openEditor   = "feature.openEditor"
    public static let cut          = "feature.cut"
    public static let paste        = "feature.paste"
    public static let moveTo       = "feature.moveTo"
    public static let copyTo       = "feature.copyTo"
    public static let toggleFavoriteDirectory = "feature.toggleFavoriteDirectory"
    public static let batchRename  = "feature.batchRename"
    public static let hideItems    = "feature.hideItems"
    public static let createSymlink = "feature.createSymlink"
    public static let imageTools   = "feature.imageTools"
    public static let print        = "feature.print"
    public static let compress     = "feature.compress"
    public static let decompress   = "feature.decompress"
    public static let toggleHidden = "feature.toggleHidden"
    public static let copyProjectRelativePath = "feature.copyProjectRelativePath"
    public static let copyDirectoryTree = "feature.copyDirectoryTree"
    public static let compareFiles = "feature.compareFiles"
    public static let gitStatus = "feature.gitStatus"
    public static let filePermissions = "feature.filePermissions"
    public static let lineCount = "feature.lineCount"
    public static let developerFeatureIds = [copyFileHash, createSymlink, copyProjectRelativePath, copyDirectoryTree, compareFiles, gitStatus, filePermissions, lineCount]
    public static let shortcutGatedFeatureIds = developerFeatureIds + [copyAdaptiveLink, print]

    /// 显示选中项的磁盘占用。默认排在最前：它是一条状态信息，不是操作
    public static let diskUsageFeature = MenuFeature(
        id: diskUsage,
        nameKey: "显示大小",
        descriptionKey: "单选时在右键菜单显示磁盘占用",
        systemImage: "internaldrive",
        tint: .blue
    )

    public static let all: [MenuFeature] = [
        diskUsageFeature,
        // 只在有可撤销的操作时出现，放最前面便于发现
        MenuFeature(id: undo,         nameKey: "撤销",           descriptionKey: "撤销上一次文件操作", systemImage: "arrow.uturn.backward", tint: .gray, serviceDeclaration: nil),
        MenuFeature(id: newFile,      nameKey: "新建文件",       descriptionKey: "在当前目录新建文件",       systemImage: "doc.badge.plus", tint: .blue,
                    serviceDeclaration: ServiceMenuDeclaration(message: "newFile", menuItemTitle: "FinderRight: New File in This Folder…")),
        MenuFeature(id: copyPath,     nameKey: "复制路径",       descriptionKey: "复制文件或文件夹的完整路径", systemImage: "link", tint: .indigo,
                    serviceDeclaration: ServiceMenuDeclaration(message: "copyPath", menuItemTitle: "FinderRight: Copy Path")),
        MenuFeature(id: copyFileName, nameKey: "复制文件名",     descriptionKey: "复制文件名，多选每行一项", systemImage: "character.cursor.ibeam", tint: .indigo,
                    serviceDeclaration: ServiceMenuDeclaration(message: "copyFileName", menuItemTitle: "FinderRight: Copy File Name")),
        MenuFeature(id: copyFileContent, nameKey: "复制文件内容", descriptionKey: "复制单选文本文件内容", systemImage: "doc.plaintext", tint: .teal,
                    serviceDeclaration: ServiceMenuDeclaration(message: "copyFileContent", menuItemTitle: "FinderRight: Copy File Content")),
        MenuFeature(id: copyAdaptiveLink, nameKey: "复制适应性链接", descriptionKey: "复制追踪移动与改名的文件链接", systemImage: "link.circle", tint: .indigo,
                    serviceDeclaration: ServiceMenuDeclaration(message: "copyAdaptiveLink", menuItemTitle: "FinderRight: Copy Adaptive Link")),
        MenuFeature(id: goToDirectory, nameKey: "快速搜索…",     descriptionKey: "按文件名极速搜索或输入路径直达", systemImage: "magnifyingglass", tint: .cyan,
                    serviceDeclaration: ServiceMenuDeclaration(message: "goToDirectory", menuItemTitle: "FinderRight: Go to Folder…")),
        MenuFeature(id: openTerminal, nameKey: "打开终端",       descriptionKey: "使用默认终端打开当前目录",   systemImage: "terminal", tint: .graphite,
                    serviceDeclaration: ServiceMenuDeclaration(message: "openTerminal", menuItemTitle: "FinderRight: Open in Terminal")),
        MenuFeature(id: openEditor,   nameKey: "打开编辑器",     descriptionKey: "使用默认编辑器打开文件",     systemImage: "curlybraces", tint: .purple,
                    serviceDeclaration: ServiceMenuDeclaration(message: "openEditor", menuItemTitle: "FinderRight: Open in Editor")),
        MenuFeature(id: cut,          nameKey: "剪切",           descriptionKey: "剪切选中的文件",           systemImage: "scissors", tint: .orange,
                    serviceDeclaration: ServiceMenuDeclaration(message: "cutFiles", menuItemTitle: "FinderRight: Cut")),
        MenuFeature(id: paste,        nameKey: "粘贴",           descriptionKey: "粘贴已剪切的文件",         systemImage: "doc.on.clipboard", tint: .orange,
                    serviceDeclaration: ServiceMenuDeclaration(message: "pasteFiles", menuItemTitle: "FinderRight: Paste into This Folder")),
        MenuFeature(id: moveTo,       nameKey: "移动到",         descriptionKey: "把选中项移动到常用目录或任意文件夹", systemImage: "arrowshape.turn.up.right", tint: .green,
                    serviceDeclaration: ServiceMenuDeclaration(message: "moveToFavorite", menuItemTitle: "FinderRight: Move to Favorite Folder…")),
        MenuFeature(id: copyTo,       nameKey: "复制到",         descriptionKey: "把选中项复制到常用目录或任意文件夹", systemImage: "plus.square.on.square", tint: .green,
                    serviceDeclaration: ServiceMenuDeclaration(message: "copyToFavorite", menuItemTitle: "FinderRight: Copy to Favorite Folder…")),
        MenuFeature(id: toggleFavoriteDirectory, nameKey: "添加到常用目录", descriptionKey: "在文件夹右键将其加入或移出常用目录", systemImage: "star", tint: .green,
                    serviceDeclaration: nil),
        MenuFeature(id: batchRename,  nameKey: "批量重命名…",   descriptionKey: "多选文件后按规则批量改名，可预览与撤销", systemImage: "pencil.line", tint: .green,
                    serviceDeclaration: nil),
        MenuFeature(id: hideItems,    nameKey: "隐藏与取消隐藏", descriptionKey: "隐藏或恢复选中项；可在「设置 → 扩展功能 → 访达增强」找回", systemImage: "eye.slash", tint: .pink,
                    serviceDeclaration: nil),
        MenuFeature(id: imageTools,   nameKey: "图片",           descriptionKey: "转换图片格式或等比缩放", systemImage: "photo.on.rectangle.angled", tint: .teal,
                    serviceDeclarations: [
                        ServiceMenuDeclaration(message: "convertImageToPNG", menuItemTitle: "FinderRight: Convert to PNG"),
                        ServiceMenuDeclaration(message: "convertImageToJPEG", menuItemTitle: "FinderRight: Convert to JPEG"),
                        ServiceMenuDeclaration(message: "convertImageToHEIC", menuItemTitle: "FinderRight: Convert to HEIC")
                    ]),
        MenuFeature(id: print,        nameKey: "打印",           descriptionKey: "打印选中的文件（仅本机有可用打印机时显示）", systemImage: "printer", tint: .blue,
                    serviceDeclaration: ServiceMenuDeclaration(message: "printFiles", menuItemTitle: "FinderRight: Print")),
        MenuFeature(id: compress,     nameKey: "压缩为 ZIP",     descriptionKey: "打包为跨平台 UTF-8 编码 ZIP",     systemImage: "doc.zipper", tint: .brown,
                    serviceDeclaration: ServiceMenuDeclaration(message: "compressZip", menuItemTitle: "FinderRight: Compress to ZIP")),
        MenuFeature(id: decompress,   nameKey: "解压到当前目录", descriptionKey: "解压到当前目录，支持加密 ZIP",         systemImage: "shippingbox.and.arrow.backward", tint: .brown,
                    serviceDeclaration: ServiceMenuDeclaration(message: "decompress", menuItemTitle: "FinderRight: Extract Here")),
        MenuFeature(id: toggleHidden, nameKey: "切换隐藏文件显示", descriptionKey: "显示或隐藏隐藏文件",       systemImage: "eye", tint: .pink,
                    serviceDeclaration: nil),
        MenuFeature(id: copyFileHash, nameKey: "复制哈希",       descriptionKey: "计算并复制文件哈希值", systemImage: "number", tint: .teal,
                    serviceDeclaration: ServiceMenuDeclaration(message: "copyFileHash", menuItemTitle: "FinderRight: Copy SHA-256")),
        MenuFeature(id: createSymlink, nameKey: "创建符号链接",  descriptionKey: "在原位置创建符号链接", systemImage: "link.badge.plus", tint: .green,
                    serviceDeclaration: ServiceMenuDeclaration(message: "createSymlink", menuItemTitle: "FinderRight: Create Symbolic Link")),
        MenuFeature(id: copyProjectRelativePath, nameKey: "复制项目相对路径", descriptionKey: "复制相对 Git 根目录的路径", systemImage: "point.topleft.down.curvedto.point.bottomright.up", tint: .purple,
                    serviceDeclaration: ServiceMenuDeclaration(message: "copyProjectRelativePath", menuItemTitle: "FinderRight: Copy Project Relative Path")),
        MenuFeature(id: copyDirectoryTree, nameKey: "复制目录树", descriptionKey: "复制文件夹目录树结构", systemImage: "list.bullet.indent", tint: .purple,
                    serviceDeclaration: ServiceMenuDeclaration(message: "copyDirectoryTree", menuItemTitle: "FinderRight: Copy Directory Tree")),
        MenuFeature(id: compareFiles, nameKey: "比较文件…", descriptionKey: "拖入两个文本文件，并排查看差异", systemImage: "doc.on.doc", tint: .purple,
                    serviceDeclaration: nil),
        MenuFeature(id: gitStatus, nameKey: "Git 状态…", descriptionKey: "查看改动，切换分支、暂存与提交", systemImage: "arrow.triangle.branch", tint: .purple,
                    serviceDeclaration: nil),
        MenuFeature(id: filePermissions, nameKey: "文件权限", descriptionKey: "单选时显示权限，点击可复制", systemImage: "lock.shield", tint: .graphite,
                    serviceDeclaration: nil),
        MenuFeature(id: lineCount, nameKey: "代码行数统计…", descriptionKey: "统计各语言代码、注释与空行", systemImage: "number.square", tint: .purple,
                    serviceDeclaration: nil),
    ]

    /// 默认关闭的功能：用户从未设置过开关时视为关闭，显式开启后照常显示。
    /// - 压缩 / 解压与系统能力重叠，默认不占菜单位置；批量重命名使用频率低，按需开启。
    /// - 开发者工具各项功能默认亦关闭：开启开发者工具总开关后，各项功能仍需按需手动启用。
    public static let disabledByDefault: Set<String> = Set([copyAdaptiveLink, toggleFavoriteDirectory, compress, decompress, batchRename, hideItems] + developerFeatureIds)

    public static func feature(forId id: String) -> MenuFeature? {
        all.first { $0.id == id }
    }

    public static var regular: [MenuFeature] {
        all.filter { !developerFeatureIds.contains($0.id) }
    }

    /// 两组独立排序，开发者功能始终接在常规菜单之后。
    public static func ordered(by savedOrder: [String], developerOrder: [String] = []) -> [MenuFeature] {
        let order = normalizedOrder(savedOrder, defaults: regular.map(\.id))
            + normalizedOrder(developerOrder, defaults: developerFeatureIds)
        return order.compactMap { feature(forId: $0) }
    }

    /// 把用户保存的顺序归一化为 defaults 的一个排列：
    /// - 丢弃未知 id 与重复 id（功能被移除、配置被手改）；
    /// - 缺失的 id（新版本新增的功能）插到它在默认顺序里「最近的前一项」之后，
    ///   没有前一项时放到最前，使新功能出现在合理位置而不是一律堆到末尾。
    public static func normalizedOrder(_ saved: [String], defaults: [String]) -> [String] {
        let known = Set(defaults)
        var seen = Set<String>()
        var result = saved.filter { known.contains($0) && seen.insert($0).inserted }
        for (index, id) in defaults.enumerated() where !seen.contains(id) {
            let predecessor = defaults[..<index].last { result.contains($0) }
            if let predecessor, let position = result.firstIndex(of: predecessor) {
                result.insert(id, at: position + 1)
            } else {
                result.insert(id, at: 0)
            }
            seen.insert(id)
        }
        return result
    }
}

/// 服务菜单防漂移校验器：保证 MenuFeatureCatalog 声明与 Info.plist / ServicesProvider / ServicesMenu.strings 保持一致。
public enum ServiceMenuDriftChecker {

    public struct VerificationIssue: CustomStringConvertible, Equatable {
        public let featureId: String?
        public let message: String
        public let file: String
        public let reason: String

        public init(featureId: String?, message: String, file: String, reason: String) {
            self.featureId = featureId
            self.message = message
            self.file = file
            self.reason = reason
        }

        public var description: String {
            if let featureId {
                return "服务防漂移校验失败 [功能: \(featureId), 消息: \(message), 文件: \(file)]: \(reason)"
            } else {
                return "服务防漂移校验失败 [消息: \(message), 文件: \(file)]: \(reason)"
            }
        }
    }

    /// 从 Info.plist 的 NSServices 数据中提取 (message, defaultTitle)
    public static func parseNSServices(fromPlistData data: Data) -> [(message: String, title: String)] {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let services = plist["NSServices"] as? [[String: Any]] else {
            return []
        }
        var result: [(message: String, title: String)] = []
        for svc in services {
            guard let msg = svc["NSMessage"] as? String else { continue }
            let itemDict = svc["NSMenuItem"] as? [String: Any]
            let defaultTitle = (itemDict?["default"] as? String) ?? ""
            result.append((msg, defaultTitle))
        }
        return result
    }

    /// 从 ServicesMenu.strings 解析中文标题键集合
    public static func parseServicesMenuKeys(fromStringContent content: String) -> Set<String> {
        var keys = Set<String>()
        let lines = content.components(separatedBy: .newlines)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("//") || trimmed.hasPrefix("/*") { continue }
            if let quote1 = trimmed.firstIndex(of: "\"") {
                let rest = trimmed[trimmed.index(after: quote1)...]
                if let quote2 = rest.firstIndex(of: "\"") {
                    let key = String(rest[..<quote2])
                    keys.insert(key)
                }
            }
        }
        return keys
    }

    /// 校验 Catalog 声明的服务与 Plist / ServicesProvider / Strings 是否完整双向对齐
    public static func verify(
        features: [MenuFeature] = MenuFeatureCatalog.all,
        plistServices: [(message: String, title: String)],
        providerSource: String,
        servicesMenuKeys: Set<String>
    ) -> [VerificationIssue] {
        var issues: [VerificationIssue] = []

        // 1. 检查已声明的服务是否在三个地方都存在
        let declared = features.flatMap { f in
            f.serviceDeclarations.map { (feature: f, decl: $0) }
        }

        let plistMap = Dictionary(plistServices.map { ($0.message, $0.title) }, uniquingKeysWith: { a, _ in a })

        for (feature, decl) in declared {
            // 检查 Info.plist
            if let plistTitle = plistMap[decl.message] {
                if plistTitle != decl.menuItemTitle {
                    issues.append(VerificationIssue(
                        featureId: feature.id,
                        message: decl.message,
                        file: "FinderRight/Info.plist",
                        reason: "NSServices 中 default 标题 '\(plistTitle)' 与声明的 '\(decl.menuItemTitle)' 不一致"
                    ))
                }
            } else {
                issues.append(VerificationIssue(
                    featureId: feature.id,
                    message: decl.message,
                    file: "FinderRight/Info.plist",
                    reason: "缺少 NSServices 条目 (NSMessage: \(decl.message))"
                ))
            }

            // 检查 ServicesProvider.swift
            let hasMethod = providerSource.contains("func \(decl.message)(")
            if !hasMethod {
                issues.append(VerificationIssue(
                    featureId: feature.id,
                    message: decl.message,
                    file: "FinderRight/Services/ServicesProvider.swift",
                    reason: "缺少同名处理方法 func \(decl.message)(...)"
                ))
            }

            // 检查 ServicesMenu.strings
            if !servicesMenuKeys.contains(decl.menuItemTitle) {
                issues.append(VerificationIssue(
                    featureId: feature.id,
                    message: decl.message,
                    file: "FinderRight/zh-Hans.lproj/ServicesMenu.strings",
                    reason: "缺少中文标题本地化映射 ('\(decl.menuItemTitle)')"
                ))
            }
        }

        // 2. 反向检查：NSServices 里不能有未在 Catalog 中声明的条目
        let declaredMessages = Set(declared.map(\.decl.message))
        for (msg, _) in plistServices {
            if !declaredMessages.contains(msg) {
                issues.append(VerificationIssue(
                    featureId: nil,
                    message: msg,
                    file: "FinderRight/Info.plist",
                    reason: "NSServices 中存在未在 MenuFeatureCatalog 声明的多余服务: \(msg)"
                ))
            }
        }

        return issues
    }
}
