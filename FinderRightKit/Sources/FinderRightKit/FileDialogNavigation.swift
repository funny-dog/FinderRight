import Foundation

public enum FileDialogNavigation {
    public enum Kind: String {
        case open = "open-panel"
        case save = "save-panel"
    }

    public static func kind(role: String?, identifier: String?) -> Kind? {
        guard role == "AXWindow" || role == "AXSheet", let identifier else { return nil }
        return Kind(rawValue: identifier)
    }

    /// 仅保留有实际目录的访达窗口，按窗口顺序去重。路径框不接受控制字符。
    public static func folders(documents: [String]) -> [URL] {
        var seen = Set<String>()
        return documents.compactMap { document in
            guard let url = URL(string: document), url.isFileURL,
                  url.host?.isEmpty != false || url.host == "localhost",
                  url.path.hasPrefix("/"), url.path.rangeOfCharacter(from: .controlCharacters) == nil,
                  let directory = QuickSearchContextParser.directory(fromDocument: document),
                  seen.insert(directory.path).inserted else { return nil }
            return directory
        }
    }

    public static func matchesPath(_ value: String?, directory: URL) -> Bool {
        guard let value else { return false }
        let path = (value as NSString).expandingTildeInPath
        return path == directory.path || path == directory.path + "/"
    }

    /// 优先贴在右侧，再尝试左侧或上下方。空间不足时避开底部的确认按钮。
    public static func frame(dialog: CGRect, visible: CGRect, size: CGSize) -> CGRect {
        let gap: CGFloat = 8
        var x = dialog.maxX + gap
        var y = dialog.maxY - size.height
        if x + size.width > visible.maxX {
            x = dialog.minX - gap - size.width
            if x < visible.minX {
                if dialog.minY - gap - size.height >= visible.minY {
                    x = dialog.maxX - size.width
                    y = dialog.minY - gap - size.height
                } else if dialog.maxY + gap + size.height <= visible.maxY {
                    x = dialog.maxX - size.width
                    y = dialog.maxY + gap
                } else {
                    x = visible.maxX - size.width
                    y = dialog.midY - size.height / 2
                }
            }
        }
        return CGRect(x: max(visible.minX, min(visible.maxX - size.width, x)),
                      y: max(visible.minY, min(visible.maxY - size.height, y)),
                      width: size.width, height: size.height)
    }
}
