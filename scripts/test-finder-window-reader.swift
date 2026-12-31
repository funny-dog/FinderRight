import Foundation

// 手动回归：在同一个访达窗口中打开至少两个指向不同本地目录的标签页。
// 仅在终端已有访达自动化授权时运行，不申请权限、不切换标签、不输出路径。
// kit="$(swift build -c release --package-path FinderRightKit --show-bin-path)"
// swiftc -I "$kit" -I "$kit/Modules" -L "$kit" -lFinderRightKit FinderRight/Services/FinderWindowReader.swift scripts/test-finder-window-reader.swift -o "$kit/test-finder-window-reader"
// "$kit/test-finder-window-reader"
@main
struct FinderWindowReaderCheck {
    static func main() {
        var usedFallback = false
        let result = FinderWindowReader.snapshot {
            usedFallback = true
            return [] // 模拟 AXDocument 未返回路径
        }
        guard !usedFallback, result.access == .granted else {
            print("无法读取访达标签页，请检查终端的自动化权限和访达窗口。")
            exit(1)
        }
        let paths = Set(result.folders.map(\.path))
        guard paths.count >= 2, paths.count == result.folders.count else {
            print("应至少读取两个不同目录，实际读取 \(paths.count) 个。")
            exit(1)
        }
        print("通过：辅助功能无目录时从访达读取了 \(paths.count) 个不同目录。")
    }
}
