import Foundation
import AppKit
import Darwin

public struct DeveloperCommandPreset: Identifiable, Equatable {
    public let id: String
    public let nameKey: String
    public let script: String
    public let symbol: String
    public let isSilent: Bool

    public init(id: String, nameKey: String, script: String, symbol: String, isSilent: Bool) {
        self.id = id
        self.nameKey = nameKey
        self.script = script
        self.symbol = symbol
        self.isSilent = isSilent
    }
}

public struct DeveloperCommand: Codable, Equatable, Identifiable {
    public static let defaultSymbol = "terminal"
    public static let presetSymbols: [String] = [
        "terminal", "bolt", "play", "hammer", "wrench.and.screwdriver",
        "gearshape", "icloud.and.arrow.up", "arrow.up.doc", "paperplane", "bell",
        "doc.text", "folder", "archivebox", "photo", "link",
        "magnifyingglass", "sparkles", "tag", "checkmark.shield", "trash",
    ]

    public static let presets: [DeveloperCommandPreset] = [
        DeveloperCommandPreset(
            id: "unquarantine",
            nameKey: "移除隔离属性",
            script: "xattr -dr com.apple.quarantine \"$@\"",
            symbol: "checkmark.shield",
            isSilent: true
        ),
        DeveloperCommandPreset(
            id: "chmod_x",
            nameKey: "赋予可执行权限",
            script: "chmod +x \"$@\"",
            symbol: "bolt",
            isSilent: true
        ),
        DeveloperCommandPreset(
            id: "file_info",
            nameKey: "查看文件类型与编码",
            script: "file -- \"$@\"",
            symbol: "magnifyingglass",
            isSilent: false
        ),
        DeveloperCommandPreset(
            id: "clean_ds_store",
            nameKey: "清理 .DS_Store",
            script: """
            for target in "$@"; do
              if [ -d "$target" ]; then
                find "$target" -name '.DS_Store' -type f -delete
              elif [ "$(basename "$target")" = ".DS_Store" ]; then
                rm -f "$target"
              fi
            done
            """,
            symbol: "trash",
            isSilent: true
        ),
    ]

    public var id: String
    public var name: String
    public var script: String
    public var isEnabled: Bool
    public var symbol: String?
    public var color: String?
    public var isSilent: Bool

    private enum CodingKeys: String, CodingKey {
        case id, name, script, isEnabled, symbol, color, isSilent
    }

    public init(id: String = UUID().uuidString, name: String, script: String, isEnabled: Bool = true,
                symbol: String? = nil, color: String? = nil, isSilent: Bool = false) {
        self.id = id
        self.name = name
        self.script = script
        self.isEnabled = isEnabled
        let normalized = Self.normalizedSymbol(symbol)
        self.symbol = normalized == Self.defaultSymbol ? nil : normalized
        self.color = Self.normalizedColor(color)
        self.isSilent = isSilent
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        script = try container.decode(String.self, forKey: .script)
        isEnabled = try container.decode(Bool.self, forKey: .isEnabled)
        let rawSymbol = try container.decodeIfPresent(String.self, forKey: .symbol)
        let normalized = Self.normalizedSymbol(rawSymbol)
        symbol = normalized == Self.defaultSymbol ? nil : normalized
        color = Self.normalizedColor(try container.decodeIfPresent(String.self, forKey: .color))
        isSilent = try container.decodeIfPresent(Bool.self, forKey: .isSilent) ?? false
    }

    public static func normalizedSymbol(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return trimmed
    }

    public static func normalizedColor(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, FRThemeID(rawValue: trimmed) != nil else { return nil }
        return trimmed
    }

    public static func isValidSymbol(_ raw: String) -> Bool {
        guard let name = normalizedSymbol(raw) else { return false }
        return NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
    }

    public var resolvedSymbol: String {
        guard let name = Self.normalizedSymbol(symbol),
              NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil else {
            return Self.defaultSymbol
        }
        return name
    }

    public var explicitTheme: FRThemeID? {
        Self.normalizedColor(color).flatMap(FRThemeID.init(rawValue:))
    }

    public var resolvedTheme: FRThemeID {
        explicitTheme ?? FRThemeID.current
    }

    public var menuId: String { "command.\(id)" }

    public var isValid: Bool {
        UUID(uuidString: id) != nil
            && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && name.rangeOfCharacter(from: .controlCharacters) == nil
            && !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !script.utf8.contains(0)
    }

    public static func context(selection: [URL], directory: URL?) throws -> (items: [URL], directory: URL) {
        let items = selection.isEmpty ? directory.map { [$0] } ?? [] : selection
        guard !items.isEmpty, items.allSatisfy(\.isFileURL) else { throw CocoaError(.fileReadInvalidFileName) }
        for item in items { _ = try FileManager.default.attributesOfItem(atPath: item.path) }
        var isDirectory: ObjCBool = false
        let workingDirectory: URL
        if items.count == 1, FileManager.default.fileExists(atPath: items[0].path, isDirectory: &isDirectory), isDirectory.boolValue {
            workingDirectory = items[0]
        } else {
            let parents = Set(items.map { $0.deletingLastPathComponent().standardizedFileURL })
            guard let parent = parents.count == 1 ? parents.first : directory else { throw CocoaError(.fileReadInvalidFileName) }
            workingDirectory = parent
        }
        guard FileManager.default.fileExists(atPath: workingDirectory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return (items, workingDirectory)
    }
}

/// 用户保存的脚本经 shell 执行，选中路径只通过位置参数传入。
public final class DeveloperCommandRunner {
    public struct Result {
        public let status: Int32
        public let output: String
        public let truncated: Bool
        public let cancelled: Bool
    }

    private let lock = NSLock()
    private var process: Process?
    private var group: pid_t?
    private var cancelled = false
    public static let outputLimit = 128 * 1024

    public init() {}

    public func run(script: String, items: [URL], directory: URL,
                    onOutput: (String, Bool) -> Void = { _, _ in }) throws -> Result {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/zsh")
        task.arguments = ["-l", "-c", script, "FinderRight"] + items.map(\.path)
        task.currentDirectoryURL = directory
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:" + (environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        task.environment = environment
        task.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        lock.lock()
        if cancelled {
            lock.unlock()
            return Result(status: -1, output: "", truncated: false, cancelled: true)
        }
        do {
            try task.run()
            process = task
            // macOS Process 创建独立进程组；只在确认后才向整个组发信号。
            group = getpgid(task.processIdentifier) == task.processIdentifier ? task.processIdentifier : nil
            lock.unlock()
        } catch {
            lock.unlock()
            throw error
        }
        var tail = Data()
        var truncated = false
        var lastUpdate: TimeInterval = 0
        while true {
            let data = pipe.fileHandleForReading.availableData
            if data.isEmpty { break }
            tail.append(data)
            if tail.count > Self.outputLimit {
                tail = Data(tail.suffix(Self.outputLimit))
                while let first = tail.first, first & 0xC0 == 0x80 { tail.removeFirst() }
                truncated = true
            }
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastUpdate >= 0.1 {
                onOutput(String(decoding: tail, as: UTF8.self), truncated)
                lastUpdate = now
            }
        }
        task.waitUntilExit()
        lock.lock()
        process = nil
        group = nil
        let wasCancelled = cancelled
        lock.unlock()
        return Result(status: task.terminationStatus, output: String(decoding: tail, as: UTF8.self),
                      truncated: truncated, cancelled: wasCancelled)
    }

    public func cancel() {
        lock.lock()
        cancelled = true
        guard let task = process else { lock.unlock(); return }
        if let group { kill(-group, SIGTERM) }
        else if task.isRunning { task.terminate() }
        lock.unlock()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 2) { [weak self, weak task] in
            guard let self, let task else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            guard self.process === task else { return }
            if let group = self.group { kill(-group, SIGKILL) }
            else if task.isRunning { kill(task.processIdentifier, SIGKILL) }
        }
    }
}
