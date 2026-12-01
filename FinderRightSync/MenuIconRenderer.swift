import Cocoa
import FinderRightKit

// MARK: - 菜单图标


/// 菜单图标渲染：预渲染为 2x 位图并按「风格 + 符号 + 颜色 + 明暗」缓存。
///
/// 菜单要跨进程交给 Finder 绘制，图片在构建菜单时就得定型 —— 不能依赖延迟绘制或动态颜色，
/// 所以按当前系统明暗各画一份。代价是悬停高亮时彩色线条不会反白（模板图才会）。
enum MenuIconRenderer {
    private static var cache: [String: NSImage] = [:]
    private static let lock = NSLock()
    private static let side: CGFloat = 16

    /// 加锁的通用缓存查询/写回
    private static func cached(key: String, make: () -> NSImage?) -> NSImage? {
        lock.lock()
        if let hit = cache[key] { lock.unlock(); return hit }
        lock.unlock()
        guard let image = make() else { return nil }
        lock.lock()
        cache[key] = image
        lock.unlock()
        return image
    }

    /// 用任意主题色渲染图标。
    ///
    /// 菜单项的文字颜色由 Finder 决定（它复制菜单时丢弃 attributedTitle 的颜色），
    /// 所以「用主题色显示」只能落在图标上：这里把主题 accent 色画进图标。
    static func image(symbol: String, color: NSColor, style: MenuIconStyle) -> NSImage? {
        let appearance = NSApplication.shared.effectiveAppearance
        let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        // 颜色与外观一起进缓存键：主题色与预设配色可能并存，不能互相覆盖
        let key = "custom|\(style.rawValue)|\(symbol)|\(dark ? "dark" : "light")|" + color.accessibilityName + color.description
        return cached(key: key) {
            var rendered: NSImage?
            appearance.performAsCurrentDrawingAppearance {
                rendered = render(symbol: symbol, glyphColor: color, style: style, dark: dark)
            }
            return rendered
        }
    }

    static func image(symbol: String, tint: MenuTint, style: MenuIconStyle) -> NSImage? {
        let appearance = NSApplication.shared.effectiveAppearance
        let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let key = "\(style.rawValue)|\(symbol)|\(tint.name)|\(dark ? "dark" : "light")"
        return cached(key: key) {
            var rendered: NSImage?
            appearance.performAsCurrentDrawingAppearance {
                rendered = render(symbol: symbol, style: style, dark: dark, explicitGlyph: nil, tint: tint)
            }
            return rendered
        }
    }

    /// 渲染带自定义主题色（纯色或渐变）的图标：在单色模式下也保持彩色线条，仅在「无图标」下隐藏。
    static func image(symbol: String, theme: FRThemeID, style: MenuIconStyle) -> NSImage? {
        let resolvedStyle: MenuIconStyle = style == .tile ? .tile : .tinted
        let appearance = NSApplication.shared.effectiveAppearance
        let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let key = "\(resolvedStyle.rawValue)|\(symbol)|theme:\(theme.rawValue)|\(dark ? "dark" : "light")"
        return cached(key: key) {
            var rendered: NSImage?
            appearance.performAsCurrentDrawingAppearance {
                rendered = render(symbol: symbol, style: resolvedStyle, dark: dark, explicitGlyph: nil, theme: theme)
            }
            return rendered
        }
    }

    /// 按指定字形颜色渲染（主题色路径）
    private static func render(symbol: String, glyphColor: NSColor, style: MenuIconStyle, dark: Bool) -> NSImage? {
        render(symbol: symbol, style: style, dark: dark, explicitGlyph: glyphColor)
    }

    private static func render(symbol: String, style: MenuIconStyle, dark: Bool,
                               explicitGlyph: NSColor?, tint: MenuTint? = nil, theme: FRThemeID? = nil) -> NSImage? {
        guard let base = NSImage(systemSymbolName: symbol, accessibilityDescription: nil),
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(side * 2), pixelsHigh: Int(side * 2),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else {
            return nil
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: 2, y: 2)

        let glyphColor: NSColor
        let box: NSRect
        let config: NSImage.SymbolConfiguration
        let asTile = style == .tile && (tint != nil || theme != nil)
        if asTile, let theme {
            let rounded = NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: side, height: side), xRadius: 4, yRadius: 4)
            if let gradient = theme.palette.accentGradient {
                let start = dark ? gradient.start.dark : gradient.start.light
                let end = dark ? gradient.end.dark : gradient.end.light
                NSGraphicsContext.saveGraphicsState()
                rounded.addClip()
                NSGradient(starting: start, ending: end)?.draw(in: NSRect(x: 0, y: 0, width: side, height: side), angle: -45)
                NSGraphicsContext.restoreGraphicsState()
            } else {
                (dark ? theme.palette.accent.dark : theme.palette.accent.light).setFill()
                rounded.fill()
            }
            glyphColor = dark ? theme.palette.onAccent.dark : theme.palette.onAccent.light
            box = NSRect(x: 2, y: 2, width: 12, height: 12)
            config = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        } else if asTile, let tint {
            srgb(dark ? tint.tile.dark : tint.tile.light).setFill()
            NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: side, height: side), xRadius: 4, yRadius: 4).fill()
            glyphColor = tint.darkGlyph ? srgb(0x2B2200) : .white
            box = NSRect(x: 2, y: 2, width: 12, height: 12)
            config = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        } else {
            // 主题色路径优先：显式给了颜色或主题色就用它，否则按原有风格取色
            if let explicitGlyph {
                glyphColor = explicitGlyph
            } else if style == .modern {
                glyphColor = .labelColor
            } else if let theme {
                glyphColor = dark ? theme.palette.accent.dark : theme.palette.accent.light
            } else {
                glyphColor = srgb(dark ? tint!.line.dark : tint!.line.light)
            }
            box = NSRect(x: 0, y: 0, width: side, height: side)
            config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        }
        if asTile, let letter = tileLetter(for: symbol) {
            // 方块本身就是框：字母类符号（p.square 等）去掉外框，直接画字母，避免框套框
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11, weight: .bold),
                .foregroundColor: glyphColor,
            ]
            let size = (letter as NSString).size(withAttributes: attrs)
            (letter as NSString).draw(at: NSPoint(x: (side - size.width) / 2, y: (side - size.height) / 2), withAttributes: attrs)
        } else {
            let source = asTile ? tileSymbol(for: symbol).flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) } ?? base : base
            let glyph = source.withSymbolConfiguration(config.applying(.init(paletteColors: [glyphColor]))) ?? source
            glyph.draw(in: fitted(glyph.size, in: box))
            if !asTile, let gradient = theme?.palette.accentGradient {
                let start = dark ? gradient.start.dark : gradient.start.light
                let end = dark ? gradient.end.dark : gradient.end.light
                context.compositingOperation = .sourceAtop
                NSGradient(starting: start, ending: end)?.draw(in: NSRect(x: 0, y: 0, width: side, height: side), angle: 0)
                context.compositingOperation = .sourceOver
            }
        }

        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()

        rep.size = NSSize(width: side, height: side)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        // Finder 跨进程绘制时保留当前文字色，同时保留模板标记供菜单处理高亮。
        image.isTemplate = style == .modern
        return image
    }

    /// 单字母方框符号（如 p.square）在方块风格下改画的字母
    private static func tileLetter(for symbol: String) -> String? {
        guard symbol.hasSuffix(".square") else { return nil }
        let inner = symbol.dropLast(".square".count)
        return inner.count == 1 ? inner.uppercased() : nil
    }

    /// 自带外框的符号在方块风格下换成无框版本（如 dollarsign.square → dollarsign）
    private static func tileSymbol(for symbol: String) -> String? {
        switch symbol {
        case "dollarsign.square": return "dollarsign"
        case "play.rectangle": return "play.fill"
        default: return nil
        }
    }

    /// 等比缩小并居中，宽符号（如 </>）不会被拉伸或溢出
    private static func fitted(_ size: NSSize, in box: NSRect) -> NSRect {
        guard size.width > 0, size.height > 0 else { return box }
        let scale = min(1, box.width / size.width, box.height / size.height)
        let width = size.width * scale
        let height = size.height * scale
        return NSRect(x: box.midX - width / 2, y: box.midY - height / 2, width: width, height: height)
    }

    private static func srgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1)
    }
}
