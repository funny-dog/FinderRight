import Foundation

// MARK: - 设置窗口键盘导航决策（纯逻辑，可单测）

/// 设置窗口可执行的键盘命令。
public enum SettingsKeyboardCommand: Equatable {
    /// 关闭设置窗口（⌘W）
    case closeWindow
    /// 直接切换到指定索引的侧边栏分页（⌘1–⌘9，0-based）
    case selectTab(index: Int)
    /// 切换到上一分页（↑、⌘[、⌃⇧Tab）
    case selectPreviousTab(wrap: Bool)
    /// 切换到下一分页（↓、⌘]、⌃Tab）
    case selectNextTab(wrap: Bool)
}

/// 设置窗口当前的交互状态快照，用于判断按键是否应由窗口导航接管。
public struct SettingsKeyboardContext: Equatable {
    public var isCompactMode: Bool
    public var isTransitioning: Bool
    public var hasPresentedSheet: Bool
    public var isRecordingShortcut: Bool
    public var isEditingText: Bool
    public var isControlFocused: Bool

    public init(
        isCompactMode: Bool = false,
        isTransitioning: Bool = false,
        hasPresentedSheet: Bool = false,
        isRecordingShortcut: Bool = false,
        isEditingText: Bool = false,
        isControlFocused: Bool = false
    ) {
        self.isCompactMode = isCompactMode
        self.isTransitioning = isTransitioning
        self.hasPresentedSheet = hasPresentedSheet
        self.isRecordingShortcut = isRecordingShortcut
        self.isEditingText = isEditingText
        self.isControlFocused = isControlFocused
    }
}

/// 标准化后的按键输入，剥离 AppKit NSEvent 依赖便于单元测试。
public struct SettingsKeyInput: Equatable {
    public var keyCode: UInt16
    public var charactersIgnoringModifiers: String?
    public var hasCommand: Bool
    public var hasControl: Bool
    public var hasOption: Bool
    public var hasShift: Bool

    public init(
        keyCode: UInt16 = 0,
        charactersIgnoringModifiers: String? = nil,
        hasCommand: Bool = false,
        hasControl: Bool = false,
        hasOption: Bool = false,
        hasShift: Bool = false
    ) {
        self.keyCode = keyCode
        self.charactersIgnoringModifiers = charactersIgnoringModifiers
        self.hasCommand = hasCommand
        self.hasControl = hasControl
        self.hasOption = hasOption
        self.hasShift = hasShift
    }
}

public enum SettingsKeyboardNavigation {
    public static let tabKeyCode: UInt16 = 48
    public static let downArrowKeyCode: UInt16 = 125
    public static let upArrowKeyCode: UInt16 = 126

    /// 根据按键输入与设置窗口状态，决策应执行的导航命令；返回 nil 表示放行给系统/控件处理。
    public static func command(
        for input: SettingsKeyInput,
        context: SettingsKeyboardContext
    ) -> SettingsKeyboardCommand? {
        // 录制快捷键或有弹窗 Sheet 时一律放行，避免与录制器或弹窗快捷键打架
        guard !context.isRecordingShortcut, !context.hasPresentedSheet else {
            return nil
        }

        let normalizedChar = input.charactersIgnoringModifiers?.lowercased()

        // ⌘W 关闭设置窗口（简洁与完整模式均生效）
        if input.hasCommand, !input.hasControl, !input.hasOption, !input.hasShift,
           normalizedChar == "w" {
            return .closeWindow
        }

        // 以下切页快捷键仅在完整模式且非切换过渡态下生效
        guard !context.isCompactMode, !context.isTransitioning else {
            return nil
        }

        // ⌃Tab / ⌃⇧Tab 循环切换侧边栏分页
        if input.hasControl, !input.hasCommand, !input.hasOption,
           input.keyCode == tabKeyCode {
            return input.hasShift ? .selectPreviousTab(wrap: true) : .selectNextTab(wrap: true)
        }

        // ⌘1–⌘9 直接跳转到对应侧边栏分页；⌘[ / ⌘] 切换上一页/下一页
        if input.hasCommand, !input.hasControl, !input.hasOption, !input.hasShift,
           let char = normalizedChar {
            if char.count == 1, let digit = Int(char), (1...9).contains(digit) {
                return .selectTab(index: digit - 1)
            }
            if !context.isEditingText {
                if char == "[" || char == "【" {
                    return .selectPreviousTab(wrap: false)
                }
                if char == "]" || char == "】" {
                    return .selectNextTab(wrap: false)
                }
            }
        }

        // 无修饰键的 ↑ / ↓ 切换上一页/下一页（文本编辑中或特殊控件获焦时放行）
        if !input.hasCommand, !input.hasControl, !input.hasOption, !input.hasShift,
           !context.isEditingText, !context.isControlFocused {
            if input.keyCode == upArrowKeyCode {
                return .selectPreviousTab(wrap: false)
            }
            if input.keyCode == downArrowKeyCode {
                return .selectNextTab(wrap: false)
            }
        }

        return nil
    }

    /// 根据命令与当前分页索引计算目标分页索引；非切页命令或越界时返回 nil。
    public static func targetIndex(
        for command: SettingsKeyboardCommand,
        currentIndex: Int,
        tabCount: Int
    ) -> Int? {
        guard tabCount > 0 else { return nil }
        let clampedCurrent = min(max(currentIndex, 0), tabCount - 1)
        switch command {
        case .closeWindow:
            return nil
        case .selectTab(let index):
            return (0..<tabCount).contains(index) ? index : nil
        case .selectPreviousTab(let wrap):
            if clampedCurrent > 0 {
                return clampedCurrent - 1
            }
            return wrap ? (tabCount - 1) : 0
        case .selectNextTab(let wrap):
            if clampedCurrent + 1 < tabCount {
                return clampedCurrent + 1
            }
            return wrap ? 0 : (tabCount - 1)
        }
    }
}
