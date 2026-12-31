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
        runTest("文件对话框：副屏左右换边，窄屏上下避让，保持在可见范围") {
            let screen = CGRect(x: -1200, y: 0, width: 1200, height: 800)
            let size = CGSize(width: 224, height: 111)
            for x in [-1170, -860] {
                let dialog = CGRect(x: x, y: 100, width: 780, height: 450)
                let box = FileDialogNavigation.frame(dialog: dialog, visible: screen, size: size)
                try assertTrue(screen.contains(box) && !box.intersects(dialog) && box.maxY == dialog.maxY)
            }
            for y in [10, 300] {
                let dialog = CGRect(x: -1100, y: y, width: 1000, height: 440)
                let box = FileDialogNavigation.frame(dialog: dialog, visible: screen, size: size)
                try assertTrue(screen.contains(box) && !box.intersects(dialog))
            }
        }
    }
}
