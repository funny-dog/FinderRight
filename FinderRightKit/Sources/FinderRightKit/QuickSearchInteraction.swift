import Foundation

// MARK: - 快速搜索交互状态机（Quick Look 空格/Esc 决策）

/// 快速搜索输入与结果导航的交互模式。
///
/// 明确区分「正在编辑搜索词」与「主动导航结果」，确保正常多关键词空格输入不被拦截，
/// 同时允许在上下方向键或鼠标选中结果后按空格唤起系统 Quick Look。
public enum QuickSearchFocusMode: Equatable {
    case editing
    case navigating
}

/// 按下空格键时的动作决策。
public enum QuickSearchSpaceAction: Equatable {
    /// 放行给输入框正常输入空格（编辑态、IME 组合态、带修饰键、动作/选项层或无有效结果）
    case passToTextField
    /// 打开当前选中项的 Quick Look 预览
    case openPreview
    /// 关闭当前由快速搜索持有的 Quick Look 预览
    case closePreview
    /// 吞掉按键自动重复，避免长按空格导致预览反复开关闪烁
    case ignoreRepeat
}

/// 按下 Esc 键时的逐级关闭/返回决策。
public enum QuickSearchEscapeAction: Equatable {
    /// 优先关闭 Quick Look 预览，搜索窗口继续保留
    case closePreview
    /// 从动作层/选项层返回上一层
    case navigateBack
    /// 关闭快速搜索面板
    case closePanel
}

/// 管理快速搜索与 Quick Look 预览之间的按键与焦点决策（纯逻辑，可单测）。
public struct QuickSearchPreviewInteraction: Equatable {
    public private(set) var focusMode: QuickSearchFocusMode = .editing
    public private(set) var isPreviewVisible: Bool = false

    public init(focusMode: QuickSearchFocusMode = .editing, isPreviewVisible: Bool = false) {
        self.focusMode = focusMode
        self.isPreviewVisible = isPreviewVisible
    }

    /// 用户编辑输入文本（输入字符、退格、粘贴、清空、Tab 补全等）：回到编辑态。
    public mutating func didEditInput() {
        focusMode = .editing
    }

    /// 搜索结果刷新后自动选中第一项：保持当前交互态不变（不能把编辑态误切为导航态）。
    public mutating func didApplyAutomaticSelection(hasResults: Bool) {
        if !hasResults {
            focusMode = .editing
        }
    }

    /// 用户通过方向键（↑/↓、⌃P/⌃N）或鼠标明确选中结果项：进入结果导航态。
    public mutating func didExplicitlySelectResult(inSearchLayer: Bool, hasResults: Bool) {
        guard inSearchLayer && hasResults else { return }
        focusMode = .navigating
    }

    /// 切换层（进入动作层/选项层或返回搜索层）。
    public mutating func didChangeLayer(isSearchLayer: Bool) {
        if !isSearchLayer {
            focusMode = .editing
            isPreviewVisible = false
        }
    }

    /// 同步 Quick Look 面板显隐状态。
    public mutating func setPreviewVisible(_ visible: Bool) {
        isPreviewVisible = visible
        if visible {
            focusMode = .navigating
        }
    }

    /// 决策空格键行为。
    public func spaceKeyAction(
        isSearchLayer: Bool,
        hasMarkedText: Bool,
        hasModifiers: Bool,
        hasPreviewableItem: Bool,
        isRepeat: Bool = false
    ) -> QuickSearchSpaceAction {
        guard !hasMarkedText, !hasModifiers, isSearchLayer else {
            return .passToTextField
        }
        if isPreviewVisible {
            return isRepeat ? .ignoreRepeat : .closePreview
        }
        if focusMode == .navigating && hasPreviewableItem {
            return isRepeat ? .ignoreRepeat : .openPreview
        }
        return .passToTextField
    }

    /// 决策 Esc 键行为：预览开启时优先关闭预览，保留搜索窗口。
    public func escapeKeyAction(isSearchLayer: Bool) -> QuickSearchEscapeAction {
        if isPreviewVisible {
            return .closePreview
        }
        return isSearchLayer ? .closePanel : .navigateBack
    }
}

// MARK: - 搜索结果预览与拖放目标校验

/// 搜索结果的真实文件 URL 解析（供 Quick Look 预览与原生文件拖放共用）。
public enum QuickSearchFileTarget {

    /// 将搜索结果解析为可预览的真实 file URL；不存在或路径无效时返回 nil。
    public static func previewURL(
        for item: QuickSearchResultItem?,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> URL? {
        validatedFileURL(for: item, fileExists: fileExists)
    }

    /// 将搜索结果解析为可原生拖放的真实 file URL；不生成临时副本，不读取文件内容。
    public static func draggableURL(
        for item: QuickSearchResultItem?,
        fileExists: (String) -> Bool = { UniqueName.itemExists(atPath: $0) }
    ) -> URL? {
        validatedFileURL(for: item, fileExists: fileExists)
    }

    private static func validatedFileURL(
        for item: QuickSearchResultItem?,
        fileExists: (String) -> Bool
    ) -> URL? {
        guard let item else { return nil }
        let normalized = FileSearchIndexPolicy.normalizePath(item.path)
        guard normalized.hasPrefix("/"), fileExists(normalized) else { return nil }
        return URL(fileURLWithPath: normalized, isDirectory: item.isDirectory)
    }
}
