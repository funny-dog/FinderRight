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
        runTest("文件对话框：访达目录保序去重，排除文件、无效目录及虚拟位置") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let sub = root.appendingPathComponent("测试 folder", isDirectory: true)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: false)
            let file = root.appendingPathComponent("example.txt")
            try Data().write(to: file)
            let result = FileDialogNavigation.folders(documents: [
                sub.absoluteString, "x-finder://recent", file.absoluteString, root.absoluteString,
                root.appendingPathComponent("missing").absoluteString, sub.absoluteString
            ])
            try assertEqual(result.map(\.path), [sub, root].map { $0.standardizedFileURL.path })
        }
        runTest("文件对话框：只确认写入的完整目录，不接受前缀或空值") {
            let target = URL(fileURLWithPath: "/tmp/目录 A", isDirectory: true)
            try assertTrue(FileDialogNavigation.matchesPath("/tmp/目录 A/", directory: target))
            try assertTrue(FileDialogNavigation.matchesPath("/tmp/目录 A", directory: target))
            try assertTrue(!FileDialogNavigation.matchesPath("/tmp/目录 AB", directory: target))
            try assertTrue(!FileDialogNavigation.matchesPath(nil, directory: target))
        }
        runTest("文件对话框：仅打开完整且一致的文件选区，拒绝保存、目录和部分匹配") {
            let dir = URL(fileURLWithPath: "/tmp/test", isDirectory: true)
            let a = dir.appendingPathComponent("a.txt"), b = dir.appendingPathComponent("b.txt")
            let items = [a, b].map { FileDialogNavigation.Item(url: $0, folder: false) }
            let target = FileDialogNavigation.Target(kind: .open, directory: dir, items: items, name: nil)
            try assertEqual(target?.canOpen(in: .open, selection: [b, a]), true)
            for selection: [URL?] in [[a], [a, a], [nil, b], [a, b, nil], [a, URL(fileURLWithPath: "/tmp/b.txt")]] {
                try assertEqual(target?.canOpen(in: .open, selection: selection), false)
            }
            try assertEqual(target?.canOpen(in: .save, selection: [a, b]), false)
            let folder = FileDialogNavigation.Target(kind: .open, directory: dir, items: [], name: nil)
            try assertEqual(folder?.canOpen(in: .open, selection: []), false)
        }
        runTest("文件对话框：覆盖副屏原窗口，紧凑保存框扩容且不超出屏幕") {
            let screen = CGRect(x: -1200, y: 0, width: 1200, height: 800)
            for dialog in [CGRect(x: -1190, y: 20, width: 450, height: 120),
                           CGRect(x: -970, y: 100, width: 970, height: 640)] {
                let box = FileDialogNavigation.frame(dialog: dialog, visible: screen)
                try assertTrue(screen.contains(box) && box.contains(dialog) && box.height >= 510)
            }
        }
        runTest("文件对话框：切换目录、当前目录筛选、隐藏文件和同目录多选") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let sub = root.appendingPathComponent("资料", isDirectory: true)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: false)
            for name in ["文档 2.txt", "文档 10.txt", ".hidden"] {
                try Data().write(to: sub.appendingPathComponent(name))
            }
            let items = try FileDialogNavigation.contents(of: sub, query: "文档", includeHidden: false) { _ in [] }
            try assertEqual(items.map { $0.url.lastPathComponent }, ["文档 2.txt", "文档 10.txt"])
            let all = try FileDialogNavigation.contents(of: sub, query: "", includeHidden: true) { _ in [] }
            try assertEqual(all.count, 3)
            let target = FileDialogNavigation.Target(kind: .open, directory: root, items: items, name: nil)
            try assertEqual(target?.files.count, 2)
            try assertEqual(target?.directory.resolvingSymlinksInPath().path, sub.resolvingSymlinksInPath().path)
            let other = FileDialogNavigation.Item(url: root.appendingPathComponent("a"), folder: false)
            try assertNil(FileDialogNavigation.Target(kind: .open, directory: root, items: items + [other], name: nil))
            try assertNil(FileDialogNavigation.Target(kind: .save, directory: root, items: [], name: "../a"))
            try assertEqual(FileDialogNavigation.Target(kind: .save, directory: root, items: [], name: "草稿.txt")?.name, "草稿.txt")
        }
    }
}
