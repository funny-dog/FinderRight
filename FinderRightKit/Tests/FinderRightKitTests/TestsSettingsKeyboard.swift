import Foundation
import FinderRightKit

enum SettingsKeyboardTests {
    static func run() {
        runTest("设置窗口键盘：⌘W 在完整与简洁模式下均关闭窗口，但弹窗或录制中放行") {
            let cmdW = SettingsKeyInput(charactersIgnoringModifiers: "w", hasCommand: true)
            let cmdUpperW = SettingsKeyInput(charactersIgnoringModifiers: "W", hasCommand: true)
            try assertEqual(SettingsKeyboardNavigation.command(for: cmdW, context: SettingsKeyboardContext()),
                            .closeWindow)
            try assertEqual(SettingsKeyboardNavigation.command(for: cmdUpperW, context: SettingsKeyboardContext()),
                            .closeWindow)
            try assertEqual(
                SettingsKeyboardNavigation.command(for: cmdW, context: SettingsKeyboardContext(isCompactMode: true)),
                .closeWindow,
                "简洁模式也应支持 ⌘W 关闭"
            )
            try assertEqual(
                SettingsKeyboardNavigation.command(for: cmdW, context: SettingsKeyboardContext(isEditingText: true)),
                .closeWindow,
                "文本编辑中也应支持 ⌘W 关闭"
            )
            try assertNil(
                SettingsKeyboardNavigation.command(for: cmdW, context: SettingsKeyboardContext(hasPresentedSheet: true)),
                "弹窗打开时不关闭底下的设置窗口"
            )
            try assertNil(
                SettingsKeyboardNavigation.command(for: cmdW, context: SettingsKeyboardContext(isRecordingShortcut: true)),
                "录制快捷键时放行给录制器"
            )
            let cmdShiftW = SettingsKeyInput(charactersIgnoringModifiers: "w", hasCommand: true, hasShift: true)
            try assertNil(SettingsKeyboardNavigation.command(for: cmdShiftW, context: SettingsKeyboardContext()))
        }

        runTest("设置窗口键盘：⌘1–⌘9、⌃Tab/⌃⇧Tab、⌘[/⌘] 与 ↑/↓ 正确映射") {
            let full = SettingsKeyboardContext()

            for digit in 1...9 {
                let input = SettingsKeyInput(charactersIgnoringModifiers: "\(digit)", hasCommand: true)
                try assertEqual(
                    SettingsKeyboardNavigation.command(for: input, context: full),
                    .selectTab(index: digit - 1)
                )
            }
            try assertNil(
                SettingsKeyboardNavigation.command(
                    for: SettingsKeyInput(charactersIgnoringModifiers: "0", hasCommand: true),
                    context: full
                )
            )

            let ctrlTab = SettingsKeyInput(keyCode: SettingsKeyboardNavigation.tabKeyCode, hasControl: true)
            let ctrlShiftTab = SettingsKeyInput(keyCode: SettingsKeyboardNavigation.tabKeyCode,
                                                hasControl: true, hasShift: true)
            try assertEqual(SettingsKeyboardNavigation.command(for: ctrlTab, context: full),
                            .selectNextTab(wrap: true))
            try assertEqual(SettingsKeyboardNavigation.command(for: ctrlShiftTab, context: full),
                            .selectPreviousTab(wrap: true))

            try assertEqual(
                SettingsKeyboardNavigation.command(
                    for: SettingsKeyInput(charactersIgnoringModifiers: "[", hasCommand: true),
                    context: full
                ),
                .selectPreviousTab(wrap: false)
            )
            try assertEqual(
                SettingsKeyboardNavigation.command(
                    for: SettingsKeyInput(charactersIgnoringModifiers: "】", hasCommand: true),
                    context: full
                ),
                .selectNextTab(wrap: false)
            )

            let up = SettingsKeyInput(keyCode: SettingsKeyboardNavigation.upArrowKeyCode)
            let down = SettingsKeyInput(keyCode: SettingsKeyboardNavigation.downArrowKeyCode)
            try assertEqual(SettingsKeyboardNavigation.command(for: up, context: full),
                            .selectPreviousTab(wrap: false))
            try assertEqual(SettingsKeyboardNavigation.command(for: down, context: full),
                            .selectNextTab(wrap: false))
        }

        runTest("设置窗口键盘：简洁模式、过渡态、文本编辑与控件焦点下按预期放行") {
            let cmd2 = SettingsKeyInput(charactersIgnoringModifiers: "2", hasCommand: true)
            let ctrlTab = SettingsKeyInput(keyCode: SettingsKeyboardNavigation.tabKeyCode, hasControl: true)
            let cmdLeft = SettingsKeyInput(charactersIgnoringModifiers: "[", hasCommand: true)
            let down = SettingsKeyInput(keyCode: SettingsKeyboardNavigation.downArrowKeyCode)

            // 简洁模式与过渡态均不切页
            try assertNil(SettingsKeyboardNavigation.command(
                for: cmd2, context: SettingsKeyboardContext(isCompactMode: true)
            ))
            try assertNil(SettingsKeyboardNavigation.command(
                for: down, context: SettingsKeyboardContext(isCompactMode: true)
            ))
            try assertNil(SettingsKeyboardNavigation.command(
                for: ctrlTab, context: SettingsKeyboardContext(isTransitioning: true)
            ))

            // 文本编辑态放行 ↑/↓ 和 ⌘[/⌘]，但允许 ⌘1–⌘9 与 ⌃Tab
            let editing = SettingsKeyboardContext(isEditingText: true)
            try assertNil(SettingsKeyboardNavigation.command(for: down, context: editing))
            try assertNil(SettingsKeyboardNavigation.command(for: cmdLeft, context: editing))
            try assertEqual(SettingsKeyboardNavigation.command(for: cmd2, context: editing), .selectTab(index: 1))
            try assertEqual(SettingsKeyboardNavigation.command(for: ctrlTab, context: editing), .selectNextTab(wrap: true))

            // 下拉框/滑块等特殊控件获焦时放行 ↑/↓，避免抢占控件导航
            let controlFocused = SettingsKeyboardContext(isControlFocused: true)
            try assertNil(SettingsKeyboardNavigation.command(for: down, context: controlFocused))
            try assertEqual(SettingsKeyboardNavigation.command(for: cmd2, context: controlFocused), .selectTab(index: 1))
        }

        runTest("设置窗口键盘：targetIndex 正确处理边界钳制、首尾循环与越界") {
            try assertEqual(SettingsKeyboardNavigation.targetIndex(for: .selectTab(index: 3), currentIndex: 0, tabCount: 12), 3)
            try assertNil(SettingsKeyboardNavigation.targetIndex(for: .selectTab(index: 12), currentIndex: 0, tabCount: 12))
            try assertNil(SettingsKeyboardNavigation.targetIndex(for: .selectTab(index: -1), currentIndex: 0, tabCount: 12))
            try assertNil(SettingsKeyboardNavigation.targetIndex(for: .closeWindow, currentIndex: 0, tabCount: 12))
            try assertNil(SettingsKeyboardNavigation.targetIndex(for: .selectNextTab(wrap: true), currentIndex: 0, tabCount: 0))

            // 不循环（↑/↓、⌘[/⌘]）：在首尾停住
            try assertEqual(SettingsKeyboardNavigation.targetIndex(for: .selectPreviousTab(wrap: false), currentIndex: 0, tabCount: 12), 0)
            try assertEqual(SettingsKeyboardNavigation.targetIndex(for: .selectNextTab(wrap: false), currentIndex: 11, tabCount: 12), 11)
            try assertEqual(SettingsKeyboardNavigation.targetIndex(for: .selectNextTab(wrap: false), currentIndex: 5, tabCount: 12), 6)

            // 循环（⌃Tab / ⌃⇧Tab）：首尾绕回
            try assertEqual(SettingsKeyboardNavigation.targetIndex(for: .selectPreviousTab(wrap: true), currentIndex: 0, tabCount: 12), 11)
            try assertEqual(SettingsKeyboardNavigation.targetIndex(for: .selectNextTab(wrap: true), currentIndex: 11, tabCount: 12), 0)
        }
    }
}
