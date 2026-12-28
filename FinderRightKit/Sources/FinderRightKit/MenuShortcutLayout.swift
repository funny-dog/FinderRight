import AppKit

/// 访达只接收扩展提供的菜单项，最终菜单宽度由访达决定。
/// 用菜单字体测量同级标题，将快捷键的末尾对齐到共同的右边界。
public enum MenuShortcutLayout {
    public static func titles(for rows: [(title: String, shortcut: ActionShortcut?)]) -> [String] {
        guard rows.contains(where: { $0.shortcut != nil }) else { return rows.map(\.title) }
        let font = NSFont.menuFont(ofSize: 0)
        func width(_ text: String) -> CGFloat {
            (text as NSString).size(withAttributes: [.font: font]).width
        }

        let space = "\u{2002}", hair = "\u{200A}"
        let spaceWidth = width(space), hairWidth = width(hair)
        let labels = rows.map { $0.shortcut?.displayString }
        // 按每行实际内容取最大宽度，已有空白够用时不额外加宽菜单。
        let widths = rows.indices.map { i in
            width(rows[i].title) + (labels[i].map { spaceWidth + width($0) } ?? 0)
        }
        // 避免超长动态标题让其它行填充过多空格。
        let columnEnd = min(22 * font.pointSize, widths.max() ?? 0)
        return rows.indices.map { i in
            guard let label = labels[i] else { return rows[i].title }
            let extra = max(0, columnEnd - widths[i])
            let whole = Int(extra / spaceWidth)
            let remainder = Int((extra - CGFloat(whole) * spaceWidth) / hairWidth)
            let padding = String(repeating: space, count: 1 + whole) + String(repeating: hair, count: remainder)
            return rows[i].title + padding + label
        }
    }
}
