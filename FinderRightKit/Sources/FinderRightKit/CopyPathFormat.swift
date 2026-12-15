import Foundation

/// 「复制路径」写入剪贴板的格式（设置里选择，默认绝对路径）。
public enum CopyPathFormat: String, CaseIterable, Identifiable {
    /// /Users/me/Documents/a b.txt
    case absolute
    /// ~/Documents/a b.txt
    case tilde
    /// a b.txt
    case name
    /// '/Users/me/Documents/a b.txt'（多项以空格分隔，可直接粘贴为命令参数）
    case shellEscaped
    /// file:///Users/me/Documents/a%20b.txt
    case fileURL

    public var id: String { rawValue }

    /// 设置界面显示名的本地化 key
    public var titleKey: String {
        switch self {
        case .absolute: return "绝对路径"
        case .tilde: return "以 ~ 开头的路径"
        case .name: return "仅文件名"
        case .shellEscaped: return "终端转义路径"
        case .fileURL: return "文件 URL"
        }
    }
}

/// 按 CopyPathFormat 生成剪贴板文本。纯函数，扩展与主 App（「服务」菜单）共用。
public enum PathFormatter {

    /// - Parameter home: 真实用户主目录（沙箱扩展必须传 IPCBridge.realUserHomeDirectory，而非容器目录）
    public static func string(for urls: [URL], format: CopyPathFormat, home: String) -> String {
        let items = urls.map { item(for: $0, format: format, home: home) }
        // 终端转义格式用空格连接，粘贴进终端即为多个参数；其余每行一项
        return items.joined(separator: format == .shellEscaped ? " " : "\n")
    }

    /// 拼接父目录路径与子项名，正确处理根目录 `"/"`。
    @inline(__always)
    public static func joinPath(_ parent: String, _ name: String) -> String {
        parent == "/" ? "/\(name)" : "\(parent)/\(name)"
    }

    /// 返回用于子路径前缀匹配的目录前缀（根目录保持 `"/"`，其余追加 `"/"`）。
    @inline(__always)
    public static func pathPrefix(for directory: String) -> String {
        directory == "/" ? "/" : directory + "/"
    }

    /// 剥离路径末尾多余的 `/`，保留根路径 `"/"` 与空串。
    public static func trimmingTrailingSlashes(_ path: String) -> String {
        guard path.count > 1 else { return path }
        var result = path
        while result.count > 1, result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    /// 从内到外遍历规范化路径的所有严格祖先目录路径（例如 `/a/b/c` -> `/a/b`、`/a`、`/`）。
    /// `visit` 返回 `true` 时提前停止遍历。
    public static func enumerateStrictAncestors(of path: String, _ visit: (String) -> Bool) {
        var end = path.endIndex
        while end > path.startIndex {
            guard let slash = path[..<end].lastIndex(of: "/") else { return }
            let ancestor: String
            if slash == path.startIndex {
                ancestor = "/"
                _ = visit(ancestor)
                return
            } else {
                ancestor = String(path[..<slash])
            }
            if visit(ancestor) { return }
            end = slash
        }
    }

    /// 若 `path` 的某个严格祖先目录在 `renames`（旧目录路径 -> 新目录路径）中，替换该祖先前缀（至多一次）。
    public static func rewriteAncestorPrefix(of path: String, using renames: [String: String]) -> String {
        guard !renames.isEmpty else { return path }
        var rewritten = path
        enumerateStrictAncestors(of: path) { ancestor in
            guard let newBase = renames[ancestor] else { return false }
            let suffix = path[ancestor.endIndex...]
            rewritten = newBase == "/" ? String(suffix) : newBase + suffix
            return true
        }
        return rewritten
    }

    /// 将处于用户主目录下的路径缩写为 `~` 开头；传入的 `home` 会先去除末尾斜杠。
    public static func abbreviatingHome(_ path: String, home: String) -> String {
        let normalizedHome = trimmingTrailingSlashes(home)
        guard !normalizedHome.isEmpty else { return path }
        if path == normalizedHome { return "~" }
        if path.hasPrefix(normalizedHome + "/") {
            return "~" + path.dropFirst(normalizedHome.count)
        }
        return path
    }

    static func item(for url: URL, format: CopyPathFormat, home: String) -> String {
        let path = url.path
        switch format {
        case .absolute:
            return path
        case .tilde:
            return abbreviatingHome(path, home: home)
        case .name:
            return url.lastPathComponent
        case .shellEscaped:
            return shellQuoted(path)
        case .fileURL:
            return URL(fileURLWithPath: path, isDirectory: url.hasDirectoryPath).absoluteString
        }
    }

    /// 只含安全字符时原样返回；否则用单引号包裹，内部单引号写成 '\''
    public static func shellQuoted(_ s: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_@%+=:,./-")
        if !s.isEmpty, s.unicodeScalars.allSatisfy({ safe.contains($0) }) { return s }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// 按 CopyFileNameFormat 生成剪贴板文本。
    /// - withoutExtension 只去掉普通文件最后一段扩展名；目录（含名称带点或 .app 包）与类型未知项保留全名。
    /// - full 不做文件系统访问。
    /// - 多选时每行一项。
    public static func fileNames(for urls: [URL], format: CopyFileNameFormat) -> String {
        urls.map { fileName(for: $0, format: format) }.joined(separator: "\n")
    }

    /// 单个 URL 的文件名格式化
    public static func fileName(for url: URL, format: CopyFileNameFormat) -> String {
        let fullName = url.lastPathComponent
        guard format == .withoutExtension,
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey]),
              values.isRegularFile == true else { return fullName }
        return (fullName as NSString).deletingPathExtension
    }
}

/// 「复制文件名」写入剪贴板的格式（设置里选择，默认包含扩展名）。
public enum CopyFileNameFormat: String, CaseIterable, Identifiable {
    /// 含扩展名：如 report.tar.gz、.gitignore、Folder.bundle
    case full
    /// 仅去除普通文件最后一段扩展名（report.tar.gz → report.tar），目录与无扩展名文件保持原名。
    case withoutExtension

    public var id: String { rawValue }

    /// 设置界面显示名的本地化 key
    public var titleKey: String {
        switch self {
        case .full: return "含扩展名"
        case .withoutExtension: return "不含扩展名"
        }
    }
}
