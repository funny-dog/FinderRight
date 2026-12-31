import Foundation

public enum FileDialogNavigation {
    public enum Kind: String {
        case open = "open-panel"
        case save = "save-panel"
    }

    public enum Target: Equatable {
        case directory(URL)
        case file(URL)

        public var url: URL {
            switch self {
            case .directory(let url), .file(let url):
                return url
            }
        }

        public var isDirectory: Bool {
            if case .directory = self { return true }
            return false
        }
    }

    public static func kind(role: String?, identifier: String?) -> Kind? {
        guard role == "AXWindow" || role == "AXSheet", let identifier else { return nil }
        return Kind(rawValue: identifier)
    }

    /// 统一路径形态：解析符号链接、消除尾斜杠并转 NFC，避免 /tmp 与 /private/tmp 或 NFD 目录名误判。
    public static func canonicalPath(for url: URL) -> String {
        let raw = url.standardizedFileURL.resolvingSymlinksInPath().path
            .precomposedStringWithCanonicalMapping
        if raw.count > 1 && raw.hasSuffix("/") {
            return String(raw.dropLast())
        }
        return raw
    }

    public static func sameDirectory(_ lhs: URL?, _ rhs: URL?) -> Bool {
        guard let lhs, let rhs, lhs.isFileURL, rhs.isFileURL else { return false }
        return canonicalPath(for: lhs) == canonicalPath(for: rhs)
    }

    /// 仅保留有实际目录的访达窗口，按窗口顺序去重。路径框不接受控制字符。
    public static func folders(documents: [String]) -> [URL] {
        var seen = Set<String>()
        return documents.compactMap { document in
            guard let url = URL(string: document), url.isFileURL,
                  url.host?.isEmpty != false || url.host == "localhost",
                  url.path.hasPrefix("/"), url.path.rangeOfCharacter(from: .controlCharacters) == nil,
                  let directory = QuickSearchContextParser.directory(fromDocument: document),
                  seen.insert(canonicalPath(for: directory)).inserted else { return nil }
            return directory
        }
    }

    /// 过滤常用目录列表，只保留本机真实存在且无控制字符的目录，按配置顺序去重。
    public static func favoriteFolders(paths: [String]) -> [URL] {
        var seen = Set<String>()
        return paths.compactMap { raw in
            let expanded = (raw as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/"), expanded.rangeOfCharacter(from: .controlCharacters) == nil else {
                return nil
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue else {
                return nil
            }
            let url = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
            guard seen.insert(canonicalPath(for: url)).inserted else { return nil }
            return url
        }
    }

    /// 将快速搜索选中路径解析为对话框定位目标：
    /// - 真实目录：打开和保存窗口都直接切换目录；
    /// - 文件、包或符号链接：打开窗口定位并选中该项；保存窗口（或显式要求目录时）安全切到其父目录。
    public static func target(forPath rawPath: String, in kind: Kind, directoryOnly: Bool = false) -> Target? {
        guard !rawPath.isEmpty,
              rawPath.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let expanded = (rawPath as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return nil }
        let standardized = URL(fileURLWithPath: expanded).standardizedFileURL
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: standardized.path),
              let type = attrs[.type] as? FileAttributeType else { return nil }

        if type == .typeDirectory {
            let isPackage = (try? standardized.resourceValues(forKeys: [.isPackageKey]).isPackage) ?? false
            if !isPackage {
                guard fm.isReadableFile(atPath: standardized.path) else { return nil }
                return .directory(URL(fileURLWithPath: standardized.path, isDirectory: true))
            }
        }

        if kind == .open && !directoryOnly {
            return .file(URL(fileURLWithPath: standardized.path, isDirectory: false))
        }

        let parent = standardized.deletingLastPathComponent().standardizedFileURL
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: parent.path, isDirectory: &isDir), isDir.boolValue,
              fm.isReadableFile(atPath: parent.path) else { return nil }
        return .directory(URL(fileURLWithPath: parent.path, isDirectory: true))
    }

    public static func pathFieldValue(for target: Target) -> String {
        switch target {
        case .directory(let url):
            return url.path == "/" ? "/" : url.path + "/"
        case .file(let url):
            return url.path
        }
    }

    /// 对话框定位模式下隐藏 `.app` 应用干扰（显式输入路径模式时仍放行）。
    public static func shouldIncludeSearchItem(_ item: QuickSearchResultItem, mode: QuickSearchMode) -> Bool {
        mode == .path || !item.isApplication
    }

    /// 供文件对话框贴边悬浮窗复用的轻量快速搜索：跳过应用优先分层并过滤 `.app`。
    public static func search(
        query rawInput: String,
        home: String,
        favoriteDirectories: [String],
        pinnedPaths: [String] = [],
        usage: QuickSearchUsage = QuickSearchUsage(),
        now: Date = Date(),
        recallScope: FileSearchIndexPolicy.PathMatcher? = nil,
        isCancelled: () -> Bool = { false },
        indexSearch: (_ query: String, _ limit: Int) -> [FileSearchMatch],
        limit: Int = 30
    ) -> (mode: QuickSearchMode, items: [QuickSearchResultItem]) {
        let result = QuickSearchEngine.search(
            query: rawInput,
            home: home,
            favoriteDirectories: favoriteDirectories,
            pinnedPaths: pinnedPaths,
            standardApps: [],
            usage: usage,
            now: now,
            recallScope: recallScope,
            isCancelled: isCancelled,
            indexSearch: indexSearch,
            limit: limit
        )
        let filtered = result.items.filter { shouldIncludeSearchItem($0, mode: result.mode) }
        return (result.mode, filtered)
    }

    public static func matchesPath(_ value: String?, directory: URL) -> Bool {
        matchesPath(value, target: .directory(directory))
    }

    public static func matchesPath(_ value: String?, target: Target) -> Bool {
        guard let value, !value.isEmpty,
              value.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
        let expanded = (value as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return false }
        let candidate = URL(fileURLWithPath: expanded, isDirectory: target.isDirectory)
        return canonicalPath(for: candidate) == canonicalPath(for: target.url)
    }

    /// 贴在原生对话框旁不遮挡正文：优先右侧，其次左侧，再尝试上方或下方，确保不超出屏幕可见区。
    public static func frame(dialog: CGRect, visible: CGRect, size: CGSize) -> CGRect {
        let gap: CGFloat = 8
        let width = min(size.width, visible.width)
        let height = min(size.height, visible.height)
        var x = dialog.maxX + gap
        var y = dialog.maxY - height
        if x + width > visible.maxX {
            x = dialog.minX - gap - width
            if x < visible.minX {
                if dialog.maxY + gap + height <= visible.maxY {
                    x = dialog.maxX - width
                    y = dialog.maxY + gap
                } else if dialog.minY - gap - height >= visible.minY {
                    x = dialog.maxX - width
                    y = dialog.minY - gap - height
                } else {
                    x = visible.maxX - width
                    y = dialog.maxY - height
                }
            }
        }
        return CGRect(
            x: max(visible.minX, min(visible.maxX - width, x)),
            y: max(visible.minY, min(visible.maxY - height, y)),
            width: width,
            height: height
        ).integral
    }
}
