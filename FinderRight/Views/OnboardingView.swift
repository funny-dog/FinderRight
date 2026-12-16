import SwiftUI
import FinderRightKit

struct OnboardingView: View {
    /// 由 AppKit 宿主（NSWindow）注入的关闭回调
    let onClose: () -> Void
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false
    @FRState private var currentStep: Int
    @ObservedObject private var guide = PermissionGuideController.shared
    @AppStorage(FRThemeID.storageKey) private var themeRaw = FRThemeID.midnight.rawValue
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private let totalSteps = 5

    /// 「启用 Finder 扩展」所在步骤：菜单栏检测到扩展未启用时直接从这一步打开
    static let extensionStep = 1

    private var currentStepAccessibilitySummary: String {
        let name: String
        switch currentStep {
        case 0: name = NSLocalizedString("欢迎使用 FinderRight", comment: "")
        case Self.extensionStep: name = NSLocalizedString("启用 Finder 扩展", comment: "")
        case 2: name = NSLocalizedString("授予完全磁盘访问（推荐）", comment: "")
        case 3: name = NSLocalizedString("授予辅助功能（可选）", comment: "")
        default: name = NSLocalizedString("完成设置", comment: "")
        }
        return String(format: NSLocalizedString("第 %d / %d 步：%@", comment: ""), currentStep + 1, totalSteps, name)
    }

    init(initialStep: Int = 0, onClose: @escaping () -> Void = {}) {
        self.onClose = onClose
        _currentStep = FRState(initialValue: initialStep)
    }

    var body: some View {
        ZStack {
            FRWindowBackground()
                .ignoresSafeArea()

            VStack(spacing: 0) {
                // 顶部分段进度条（为红绿灯留出位置）
                HStack(spacing: 6) {
                    ForEach(0..<totalSteps, id: \.self) { index in
                        Capsule()
                            .fill(index <= currentStep ? FRTheme.accentFill(for: colorScheme) : AnyShapeStyle(FRTheme.mute.opacity(0.25)))
                            .frame(height: 4)
                    }
                }
                .padding(.horizontal, 40)
                .padding(.top, 44)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: currentStep)

                // 内容区域：同一时刻只渲染当前步骤
                ZStack {
                    switch currentStep {
                    case 0:
                        WelcomeStep()
                    case Self.extensionStep:
                        PermissionStep(
                            icon: "puzzlepiece.extension.fill",
                            title: "启用 Finder 扩展",
                            subtitle: "右键菜单由访达扩展提供，需先启用。"
                        ) {
                            FRCard { FinderExtensionView(source: .onboarding(step: Self.extensionStep)) }
                        }
                    case 2:
                        PermissionStep(
                            icon: "externaldrive.fill.badge.checkmark",
                            title: "授予完全磁盘访问（推荐）",
                            subtitle: "用于受保护目录，可先跳过，稍后在设置中授权。"
                        ) {
                            FRCard { FullDiskAccessView(source: .onboarding(step: 2)) }
                        }
                    case 3:
                        PermissionStep(
                            icon: "accessibility",
                            title: "授予辅助功能（可选）",
                            subtitle: "用于免重启切换隐藏文件与快捷键，可先跳过。"
                        ) {
                            FRCard { AccessibilityView(source: .onboarding(step: 3)) }
                        }
                    default:
                        CompletionStep()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
                .id(currentStep)

                // 底部导航
                HStack {
                    Text(verbatim: "\(currentStep + 1) / \(totalSteps)")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(FRTheme.mute)
                        .accessibilityIdentifier("onboarding.step")
                        .accessibilityLabel(Text("当前引导步骤"))
                        .accessibilityValue(Text(verbatim: currentStepAccessibilitySummary))

                    Spacer()

                    HStack(spacing: 10) {
                        if currentStep > 0 {
                            Button("上一步") {
                                stepTo(currentStep - 1)
                            }
                            .buttonStyle(.frSecondary)
                            .accessibilityIdentifier("onboarding.previous")
                        }

                        if currentStep < totalSteps - 1 {
                            Button("下一步") {
                                stepTo(currentStep + 1)
                            }
                            .keyboardShortcut(.defaultAction)
                            .buttonStyle(.frPrimary)
                            .accessibilityIdentifier("onboarding.next")
                        } else {
                            Button("开始使用") {
                                hasCompletedOnboarding = true
                                guide.cancelIfSourceIsOnboarding()
                                onClose()
                            }
                            .keyboardShortcut(.defaultAction)
                            .buttonStyle(.frPrimary)
                            .accessibilityIdentifier("onboarding.finish")
                        }
                    }
                }
                .padding(.horizontal, 40)
                .padding(.bottom, 28)
            }

            if guide.activeSession?.showsFloatingCard == true {
                Button("") {
                    guide.dismissGuide()
                }
                .keyboardShortcut(.cancelAction)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
            }
        }
        // 设置窗口里切换主题色时同步重绘（步骤状态在本视图上，不受重建影响）
        .id(themeRaw)
        .frame(width: 600, height: 500)
        .onAppear {
            guide.attachOnboarding(currentStep: currentStep)
        }
        .onChange(of: currentStep) { newStep in
            guide.onboardingStepDidChange(to: newStep)
        }
        .onReceive(guide.$onboardingAdvanceRequest) { request in
            guard let request else { return }
            guide.consumeOnboardingAdvanceRequest(token: request.token)
            guard currentStep == request.fromStep, currentStep < totalSteps - 1 else { return }
            stepTo(currentStep + 1)
        }
        .onDisappear {
            guide.cancelIfSourceIsOnboarding()
        }
    }

    private func stepTo(_ nextStep: Int) {
        let clamped = max(0, min(totalSteps - 1, nextStep))
        guard clamped != currentStep else { return }
        if reduceMotion {
            currentStep = clamped
        } else {
            withAnimation(.easeInOut(duration: 0.25)) {
                currentStep = clamped
            }
        }
    }
}

// MARK: - Step 1: 欢迎页

struct WelcomeStep: View {
    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)

            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .scaledToFit()
                .frame(width: 96, height: 96)

            Text("欢迎使用 FinderRight")
                .font(.system(size: 28, weight: .bold))
                .foregroundColor(FRTheme.text)
                .padding(.top, 14)

            Text("增强你的 Finder 右键菜单")
                .font(.system(size: 15))
                .foregroundColor(FRTheme.mute)
                .padding(.top, 4)

            HStack(spacing: 12) {
                FeatureHighlight(
                    icon: "terminal",
                    title: "快速打开终端",
                    description: "在任意目录一键打开终端或编辑器"
                )
                FeatureHighlight(
                    icon: "doc.on.doc",
                    title: "高效文件操作",
                    description: "复制路径、新建文件、压缩等常用操作"
                )
                FeatureHighlight(
                    icon: "slider.horizontal.3",
                    title: "完全可定制",
                    description: "自由选择需要的功能，隐藏不需要的"
                )
            }
            .padding(.horizontal, 40)
            .padding(.top, 26)

            Spacer(minLength: 0)
        }
    }
}

struct FeatureHighlight: View {
    let icon: String
    let title: LocalizedStringKey
    let description: LocalizedStringKey

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            FRIconChip(systemName: icon)

            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(FRTheme.text)
                .padding(.top, 10)
            Text(description)
                .font(.system(size: 12))
                .foregroundColor(FRTheme.mute)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)

            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 124, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(FRTheme.card))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(FRTheme.border, lineWidth: 1))
    }
}

// MARK: - Step 2/3/4: 启用扩展与授权

/// 扩展与授权步骤的外壳：标题区 + 设置页同款状态视图（状态、跳转按钮、步骤说明都复用，不另写一套）
struct PermissionStep<Content: View>: View {
    let icon: String
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    @ViewBuilder let content: Content

    var body: some View {
        // 展开「授权步骤说明」后内容可能超出窗口高度，放进滚动视图
        ScrollView {
            VStack(spacing: 0) {
                FRIconChip(systemName: icon, size: 48)

                Text(title)
                    .font(.system(size: 24, weight: .bold))
                    .foregroundColor(FRTheme.text)
                    .padding(.top, 14)

                Text(subtitle)
                    .font(.system(size: 13.5))
                    .foregroundColor(FRTheme.mute)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 50)
                    .padding(.top, 6)

                content
                    .frame(maxWidth: 440)
                    .padding(.top, 20)
            }
            .padding(.top, 26)
            .padding(.horizontal, 40)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity)
        }
    }
}

// MARK: - Step 5: 完成

struct CompletionStep: View {
    @FRState private var showCheckmark = false
    /// 扩展未启用时不说「一切就绪」，提示右键菜单暂不可用
    @FRState private var extensionEnabled = FinderExtensionChecker.check()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)

            // 动画勾选
            ZStack {
                Circle()
                    .fill(FRTheme.selection)
                    .frame(width: 96, height: 96)

                Image(systemName: "checkmark")
                    .font(.system(size: 40, weight: .bold))
                    .foregroundColor(FRTheme.accentText)
                    .scaleEffect(showCheckmark || reduceMotion ? 1.0 : 0.5)
                    .opacity(showCheckmark || reduceMotion ? 1.0 : 0.0)
                    .animation(reduceMotion ? nil : .spring(response: 0.5, dampingFraction: 0.6), value: showCheckmark)
            }

            Text(LocalizedStringKey(extensionEnabled ? "一切就绪！" : "差一步就好"))
                .font(.system(size: 26, weight: .bold))
                .foregroundColor(FRTheme.text)
                .padding(.top, 16)

            Text(LocalizedStringKey(extensionEnabled
                 ? "FinderRight 已准备好为你服务"
                 : "Finder 扩展尚未启用，右键菜单暂不会出现。可点「上一步」返回启用"))
                .font(.system(size: 14))
                .foregroundColor(extensionEnabled ? FRTheme.mute : FRTheme.warnText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
                .padding(.top, 4)

            // 右键菜单预览
            VStack(spacing: 8) {
                Text("右键菜单预览")
                    .font(.system(size: 12))
                    .foregroundColor(FRTheme.mute)

                FRCard {
                    MenuPreviewItem(icon: "terminal", text: "在终端中打开")
                    FRDivider()
                    MenuPreviewItem(icon: "curlybraces", text: "在 VS Code 中打开")
                    FRDivider()
                    MenuPreviewItem(icon: "doc.on.doc", text: "复制路径")
                    FRDivider()
                    MenuPreviewItem(icon: "doc.badge.plus", text: "新建文件")
                }
                .frame(width: 240)
            }
            .padding(.top, 22)

            Spacer(minLength: 0)
        }
        .onAppear {
            showCheckmark = true
            extensionEnabled = FinderExtensionChecker.check()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            extensionEnabled = FinderExtensionChecker.check()
        }
    }
}

struct MenuPreviewItem: View {
    let icon: String
    let text: LocalizedStringKey

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 12))
                .foregroundColor(FRTheme.accentText)
                .frame(width: 16)
            Text(text)
                .font(.system(size: 13))
                .foregroundColor(FRTheme.text)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}
