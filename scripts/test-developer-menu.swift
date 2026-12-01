import Foundation
import FinderRightKit

@main
struct DeveloperMenuChecks {
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = SharedConfig(fileURL: directory.appendingPathComponent("settings.plist"))
        let hash = MenuFeatureCatalog.copyFileHash
        let symlink = MenuFeatureCatalog.createSymlink
        let relative = MenuFeatureCatalog.copyProjectRelativePath
        let tree = MenuFeatureCatalog.copyDirectoryTree
        let compare = MenuFeatureCatalog.compareFiles
        let git = MenuFeatureCatalog.gitStatus
        let perms = MenuFeatureCatalog.filePermissions
        let lines = MenuFeatureCatalog.lineCount
        let allDev = MenuFeatureCatalog.developerFeatureIds
        let devCount = allDev.count
        _ = perms
        _ = lines
        assert(!config.developerToolsEnabled && allDev.allSatisfy { !config.isActionEnabled($0) })
        config.developerToolsEnabled = true
        assert(allDev.allSatisfy { !config.isActionEnabled($0) }, "开启开发者工具总开关后，各项功能默认亦应关闭")
        config.setActionEnabled(relative, enabled: true)
        config.setActionEnabled(hash, enabled: true)
        config.setActionEnabled(symlink, enabled: true)
        assert(config.isActionEnabled(relative) && config.isActionEnabled(hash) && config.isActionEnabled(symlink) && !config.isActionEnabled(tree))
        config.developerToolsEnabled = false
        assert(!config.isActionEnabled(relative) && !config.isActionEnabled(hash) && !config.isActionEnabled(symlink))
        let reloaded = SharedConfig(fileURL: directory.appendingPathComponent("settings.plist"))
        reloaded.developerToolsEnabled = true
        assert(reloaded.isActionEnabled(relative) && reloaded.isActionEnabled(hash) && reloaded.isActionEnabled(symlink) && !reloaded.isActionEnabled(tree))

        let original = MenuFeatureCatalog.all.map(\.id).filter { !MenuFeatureCatalog.developerFeatureIds.contains($0) }.reversed()
        let upgraded = MenuFeatureCatalog.ordered(by: Array(original)).map(\.id)
        assert(Array(upgraded.suffix(devCount)) == allDev)
        assert(Array(upgraded.dropLast(devCount)) == Array(original))
        let reordered = MenuFeatureCatalog.ordered(by: [tree] + Array(original) + [relative]).map(\.id)
        assert(Array(reordered.suffix(devCount)) == allDev)
        let independent = MenuFeatureCatalog.ordered(by: Array(original), developerOrder: [tree, relative]).map(\.id)
        assert(Array(independent.dropLast(devCount)) == Array(original))
        assert(Array(independent.suffix(devCount)) == MenuFeatureCatalog.normalizedOrder([tree, relative], defaults: allDev))
        reloaded.developerMenuOrder = [tree, relative]
        assert(SharedConfig(fileURL: directory.appendingPathComponent("settings.plist")).developerMenuOrder == [tree, relative])

        let enabled = Set([relative, tree])
        let fileMenu = MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
            location: .items, selection: .singleFile(isTextEligible: true, isArchive: false), enabledFeatureIds: enabled))
        assert(fileMenu.map(\.id) == [relative])
        let folderMenu = MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
            location: .items, selection: .singleFolder, enabledFeatureIds: enabled))
        assert(folderMenu.map(\.id) == [relative, tree])
        for node in folderMenu {
            guard case .action = node.kind else { fatalError("开发者功能必须是同级操作，不能生成子菜单") }
        }
        let emptyMenu = MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
            location: .container, selection: .empty, enabledFeatureIds: enabled))
        assert(emptyMenu.map(\.id) == [tree])
        let multipleMenu = MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
            location: .items, selection: .multiple(count: 2, hasRegularFiles: true, hasArchives: false), enabledFeatureIds: enabled))
        assert(multipleMenu.map(\.id) == [relative])
        let disabledMenu = MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
            location: .items, selection: .singleFolder, enabledFeatureIds: []))
        assert(disabledMenu.isEmpty)
        for selection in [SelectionKind.singleFile(isTextEligible: true, isArchive: false, isComparable: true),
                          .multiple(count: 2, hasRegularFiles: true, hasArchives: false, canCompareFiles: true)] {
            let menu = MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
                location: .items, selection: selection, enabledFeatureIds: [compare]))
            assert(menu.map(\.id) == [compare])
            guard case .action(let action, _) = menu[0].kind else { fatalError("文件比较必须直接显示") }
            assert(action == "compareFiles")
        }
        for selection in [SelectionKind.empty, .singleFolder,
                          .singleFile(isTextEligible: false, isArchive: false, isComparable: false),
                          .multiple(count: 3, hasRegularFiles: true, hasArchives: false, canCompareFiles: false)] {
            assert(MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
                location: .items, selection: selection, enabledFeatureIds: [compare])).isEmpty)
        }
        assert(MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
            location: .container, selection: .empty, enabledFeatureIds: [compare])).isEmpty)

        for selection in [SelectionKind.empty, .singleFolder, .singleFile(isTextEligible: true, isArchive: false)] {
            let menu = MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
                location: .items, selection: selection, enabledFeatureIds: [git]))
            assert(menu.map(\.id) == [git])
            guard case .action(let action, _) = menu[0].kind else { fatalError("Git 状态必须直接显示") }
            assert(action == "gitStatus")
        }
        assert(MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
            location: .items, selection: .multiple(count: 2, hasRegularFiles: true, hasArchives: false), enabledFeatureIds: [git])).isEmpty)

        assert(MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
            location: .container, selection: .multiple(count: 2, hasRegularFiles: true, hasArchives: false), enabledFeatureIds: [git])).map(\.id) == [git])

        let command = DeveloperCommand(name: "检查项目", script: "pwd")
        reloaded.developerCommands = [command]
        assert(SharedConfig(fileURL: directory.appendingPathComponent("settings.plist")).developerCommands == [command])
        assert(reloaded.developerCommand(id: command.id) == command)
        assert(reloaded.developerCommand(id: UUID().uuidString) == nil)
        reloaded.developerToolsEnabled = false
        assert(reloaded.developerCommand(id: command.id) == nil)
        reloaded.developerToolsEnabled = true
        var hiddenCommand = command
        hiddenCommand.isEnabled = false
        reloaded.developerCommands = [hiddenCommand]
        assert(reloaded.developerCommand(id: command.id) == nil)
        reloaded.developerCommands = [command]
        let commandMenu = MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
            location: .items, selection: .singleFolder, enabledFeatureIds: [relative, tree, MenuFeatureCatalog.copyPath],
            menuOrder: [tree, MenuFeatureCatalog.copyPath, relative],
            developerMenuOrder: [command.menuId, tree, relative], developerCommands: [command]))
        assert(commandMenu.map(\.id) == [MenuFeatureCatalog.copyPath, command.menuId, tree, relative])
        guard case .action(let action, _) = commandMenu[1].kind else { fatalError("自定义命令必须直接显示") }
        assert(action == "runCustomCommand")
        assert(commandMenu[1].systemImage == DeveloperCommand.defaultSymbol)
        assert(commandMenu[1].themeColor == FRThemeID.current)
        assert(!commandMenu[1].isExplicitTheme)

        let boltCommand = DeveloperCommand(name: "闪电执行", script: "pwd", symbol: "bolt", color: "sunset")
        let auroraCommand = DeveloperCommand(name: "极光执行", script: "pwd", symbol: "sparkles", color: "aurora")
        let fallbackCommand = DeveloperCommand(name: "回退执行", script: "pwd", symbol: "not.a.real.symbol.xyz", color: "unknown")
        let iconMenu = MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
            location: .items, selection: .singleFolder, enabledFeatureIds: [],
            developerMenuOrder: [boltCommand.menuId, auroraCommand.menuId, fallbackCommand.menuId],
            developerCommands: [boltCommand, auroraCommand, fallbackCommand]))
        assert(iconMenu.map(\.systemImage) == ["bolt", "sparkles", DeveloperCommand.defaultSymbol])
        assert(iconMenu.map(\.themeColor) == [.sunset, .aurora, FRThemeID.current])
        assert(iconMenu.map(\.isExplicitTheme) == [true, true, false])

        let hiddenCommandMenu = MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
            location: .items, selection: .singleFolder, enabledFeatureIds: [], developerCommands: [hiddenCommand]))
        assert(hiddenCommandMenu.isEmpty)

        let service: [String: Any] = ["NSMenuItem": ["default": "FinderRight: Copy Directory Tree"], "NSMessage": "copyDirectoryTree"]
        let key = "test.bundle - FinderRight: Copy Directory Tree - copyDirectoryTree"
        let hidden = ServiceShortcuts.mergedStatus([:], bundleId: "test.bundle", shortcuts: [:],
                                                  services: [service], showsInServicesMenu: true,
                                                  serviceVisibility: ["copyDirectoryTree": false])
        assert((hidden[key] as? [String: Any])?["enabled_context_menu"] as? Bool == false)
        let shown = ServiceShortcuts.mergedStatus(hidden, bundleId: "test.bundle", shortcuts: [:],
                                                 services: [service], serviceVisibility: ["copyDirectoryTree": true])
        assert((shown[key] as? [String: Any])?["enabled_services_menu"] as? Bool == true)

        let permMenu = MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
            location: .items, selection: .singleFile(isTextEligible: true, isArchive: false),
            enabledFeatureIds: [perms], filePermissionsTitle: "权限：-rwxr-xr-x (755)"))
        assert(permMenu.map(\.id) == [perms])

        let lineMenu = MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
            location: .items, selection: .singleFolder, enabledFeatureIds: [lines]))
        assert(lineMenu.map(\.id) == [lines])
        assert(MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
            location: .items, selection: .singleFile(isTextEligible: true, isArchive: false, isLineCountable: true),
            enabledFeatureIds: [lines])).map(\.id) == [lines])
        assert(MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
            location: .items, selection: .singleFile(isTextEligible: false, isArchive: false, isLineCountable: false),
            enabledFeatureIds: [lines])).isEmpty)

        print("✓ 开发者菜单：默认关闭、配置保留、底部排序、同级入口、选择条件和服务显隐通过")
    }
}
