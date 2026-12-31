import Foundation
import FinderRightKit

enum FileDialogNavigationTests {
    static func run() {
        runTest("文件对话框：仅识别原生打开和保存窗口，排除路径框和普通控件") {
            try assertEqual(FileDialogNavigation.kind(role: "AXSheet", identifier: "save-panel"), .save)
            try assertEqual(FileDialogNavigation.kind(role: "AXWindow", identifier: "open-panel"), .open)
            try assertNil(FileDialogNavigation.kind(role: "AXSheet", identifier: "GoToWindow"))
            try assertNil(FileDialogNavigation.kind(role: "AXButton", identifier: "open-panel"))
        }

        runTest("文件对话框：访达目录保序去重，排除文件、无效目录、虚拟位置与控制字符") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let sub = root.appendingPathComponent("测试 folder", isDirectory: true)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: false)
            let file = root.appendingPathComponent("example.txt")
            try Data().write(to: file)
            let result = FileDialogNavigation.folders(documents: [
                sub.absoluteString,
                "x-finder://recent",
                file.absoluteString,
                root.absoluteString,
                root.appendingPathComponent("missing").absoluteString,
                sub.absoluteString
            ])
            try assertEqual(result.map(\.path), [sub, root].map { $0.standardizedFileURL.path })
        }

        runTest("文件对话框：常用目录仅保留真实存在的目录并保序去重") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let dirA = root.appendingPathComponent("项目A", isDirectory: true)
            try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: false)
            let file = root.appendingPathComponent("note.txt")
            try Data().write(to: file)

            let result = FileDialogNavigation.favoriteFolders(paths: [
                dirA.path,
                file.path,
                root.appendingPathComponent("不存在").path,
                "relative/path",
                dirA.path + "/",
                root.path
            ])
            try assertEqual(
                result.map { FileDialogNavigation.canonicalPath(for: $0) },
                [dirA, root].map { FileDialogNavigation.canonicalPath(for: $0) }
            )
        }

        runTest("文件对话框：路径匹配兼容尾斜杠、符号链接与 NFC/NFD，拒绝前缀或空值") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let folder = root.appendingPathComponent("目录 Cafe\u{00E9}", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let symlink = root.appendingPathComponent("alias-dir")
            try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: folder)

            let nfdPath = folder.path.decomposedStringWithCanonicalMapping
            try assertTrue(FileDialogNavigation.matchesPath(folder.path + "/", directory: folder))
            try assertTrue(FileDialogNavigation.matchesPath(nfdPath, directory: folder))
            try assertTrue(FileDialogNavigation.matchesPath(symlink.path, directory: folder))
            try assertTrue(FileDialogNavigation.sameDirectory(symlink, folder))
            try assertTrue(!FileDialogNavigation.matchesPath(folder.path + "B", directory: folder))
            try assertTrue(!FileDialogNavigation.matchesPath("relative/dir", directory: folder))
            try assertTrue(!FileDialogNavigation.matchesPath(nil, directory: folder))
        }

        runTest("文件对话框：贴边浮窗优先放右侧，右侧不足时切左侧，均不足时避让且不超出屏幕") {
            let screen = CGRect(x: -1200, y: 0, width: 1200, height: 800)
            let size = CGSize(width: 228, height: 240)

            let centered = CGRect(x: -950, y: 200, width: 600, height: 420)
            let onRight = FileDialogNavigation.frame(dialog: centered, visible: screen, size: size)
            try assertTrue(screen.contains(onRight))
            try assertEqual(onRight.minX, centered.maxX + 8)
            try assertEqual(onRight.maxY, centered.maxY)

            let nearRight = CGRect(x: -550, y: 200, width: 540, height: 420)
            let onLeft = FileDialogNavigation.frame(dialog: nearRight, visible: screen, size: size)
            try assertTrue(screen.contains(onLeft))
            try assertEqual(onLeft.maxX, nearRight.minX - 8)

            let wide = CGRect(x: -1160, y: 120, width: 1120, height: 400)
            let above = FileDialogNavigation.frame(dialog: wide, visible: screen, size: size)
            try assertTrue(screen.contains(above))
            try assertEqual(above.minY, wide.maxY + 8)
        }

        runTest("文件对话框：快速搜索目标解析区分打开与保存窗口，并支持路径框值与匹配") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let sub = root.appendingPathComponent("docs", isDirectory: true)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: false)
            let file = sub.appendingPathComponent("report.pdf")
            try Data("pdf".utf8).write(to: file)

            let openDir = FileDialogNavigation.target(forPath: sub.path, in: .open)
            try assertEqual(openDir, .directory(sub.standardizedFileURL))
            try assertEqual(openDir.map(FileDialogNavigation.pathFieldValue(for:)), sub.standardizedFileURL.path + "/")

            let openFile = FileDialogNavigation.target(forPath: file.path, in: .open)
            try assertEqual(openFile, .file(file.standardizedFileURL))
            try assertEqual(openFile.map(FileDialogNavigation.pathFieldValue(for:)), file.standardizedFileURL.path)
            try assertTrue(FileDialogNavigation.matchesPath(file.path, target: .file(file)))
            try assertTrue(!FileDialogNavigation.matchesPath(sub.path, target: .file(file)))

            let openFileDirOnly = FileDialogNavigation.target(forPath: file.path, in: .open, directoryOnly: true)
            try assertEqual(openFileDirOnly, .directory(sub.standardizedFileURL))

            let saveFile = FileDialogNavigation.target(forPath: file.path, in: .save)
            try assertEqual(saveFile, .directory(sub.standardizedFileURL))

            try assertNil(FileDialogNavigation.target(forPath: root.appendingPathComponent("missing.txt").path, in: .open))
            try assertNil(FileDialogNavigation.target(forPath: "relative/file.txt", in: .open))
            try assertNil(FileDialogNavigation.target(forPath: file.path + "\n", in: .open))
        }

        runTest("文件对话框：快速搜索过滤应用包，路径模式仍放行") {
            let appItem = QuickSearchResultItem(
                path: "/Applications/Safari.app",
                name: "Safari.app",
                displayParentPath: "/Applications",
                isDirectory: true,
                isPackage: true,
                kind: .indexedMatch
            )
            let docItem = QuickSearchResultItem(
                path: "/tmp/notes.md",
                name: "notes.md",
                displayParentPath: "/tmp",
                isDirectory: false,
                isPackage: false,
                kind: .indexedMatch
            )
            try assertTrue(!FileDialogNavigation.shouldIncludeSearchItem(appItem, mode: .files))
            try assertTrue(!FileDialogNavigation.shouldIncludeSearchItem(appItem, mode: .favorites))
            try assertTrue(FileDialogNavigation.shouldIncludeSearchItem(appItem, mode: .path))
            try assertTrue(FileDialogNavigation.shouldIncludeSearchItem(docItem, mode: .files))
            try assertTrue(FileDialogNavigation.shouldIncludeSearchItem(docItem, mode: .favorites))
        }
    }
}
