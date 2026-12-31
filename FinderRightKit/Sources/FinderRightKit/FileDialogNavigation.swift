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

    /// 覆盖原生面板。折叠的保存框也要能容纳文件列表，边缘处优先保证按钮可见。
    public static func frame(dialog: CGRect, visible: CGRect) -> CGRect {
        let width = min(visible.width, max(820, dialog.width))
        let height = min(visible.height, max(510, dialog.height))
        return CGRect(x: max(visible.minX, min(visible.maxX - width, dialog.midX - width / 2)),
                      y: max(visible.minY, min(visible.maxY - height, dialog.midY - height / 2)),
                      width: width, height: height).integral
    }

    public struct Item: Identifiable {
        public let url: URL
        public let folder: Bool
        public var id: String { url.path }

        public init(url: URL, folder: Bool) {
            self.url = url
            self.folder = folder
        }
    }

    /// 首先匹配当前目录，再补全本机索引。关闭索引时仍可在当前目录搜索。
    public static func contents(of directory: URL, query: String, includeHidden: Bool,
                                indexed: (String) -> [FileSearchMatch]) throws -> [Item] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed = ParsedFileQuery.parse(term)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey]
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys), options: includeHidden ? [] : [.skipsHiddenFiles])
        var items = urls.compactMap { url -> Item? in
            let values = try? url.resourceValues(forKeys: keys)
            let folder = values?.isDirectory == true && values?.isPackage != true
            if !term.isEmpty && FileSearchIndex.matchScore(
                name: url.lastPathComponent, fullPath: url.path, isDirectory: folder,
                isPackage: values?.isPackage == true, isHidden: url.lastPathComponent.hasPrefix("."),
                mtime: 0, parsedQuery: parsed) == nil { return nil }
            return Item(url: url, folder: folder)
        }
        items.sort {
            if $0.folder != $1.folder { return $0.folder }
            return $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending
        }
        if !term.isEmpty {
            var seen = Set(items.map(\.id))
            for hit in indexed(term) where (includeHidden || !hit.isHiddenTier) && seen.insert(hit.path).inserted {
                items.append(Item(url: URL(fileURLWithPath: hit.path, isDirectory: hit.isDirectory),
                                  folder: hit.isDirectory && !hit.isPackage))
            }
        }
        return items
    }

    /// 一次交接只能在同一原生目录内选择。保存时仅传用户明确修改过的文件名。
    public struct Target {
        public let directory: URL
        public let files: [URL]
        public let name: String?

        public init?(kind: Kind, directory: URL, items: [Item], name: String?) {
            let folders = items.filter(\.folder)
            guard folders.isEmpty || items.count == 1, kind == .open || items.count <= 1 else { return nil }
            let files = items.filter { !$0.folder }.map(\.url)
            let destination = folders.first?.url ?? files.first?.deletingLastPathComponent() ?? directory
            guard destination.isFileURL, destination.path.rangeOfCharacter(from: .controlCharacters) == nil,
                  files.allSatisfy({ $0.isFileURL && $0.path.rangeOfCharacter(from: .controlCharacters) == nil &&
                      $0.deletingLastPathComponent().path == destination.path }) else { return nil }
            if let name {
                guard kind == .save, !name.isEmpty, name != ".", name != "..", !name.contains("/"),
                      name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            }
            self.directory = destination
            self.files = kind == .open ? files : []
            self.name = name
        }

        /// 每个选中项都必须能读回完整路径，不能忽略无法识别的额外选区。
        public func canOpen(in kind: Kind, selection: [URL?]) -> Bool {
            guard kind == .open, !files.isEmpty, files.count == selection.count else { return false }
            var remaining = Set(files.map { $0.standardizedFileURL.path })
            return selection.allSatisfy { url in
                guard let url, url.isFileURL else { return false }
                return remaining.remove(url.standardizedFileURL.path) != nil
            }
        }
    }
}
