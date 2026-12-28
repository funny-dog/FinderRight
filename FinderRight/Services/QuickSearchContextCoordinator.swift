import AppKit
import Foundation
import FinderRightKit

/// 协调快速搜索的所有呼出入口（访达快捷键、全局热键、系统服务、菜单栏），
/// 保证「一次呼出只有一个确定目标」，迟到的服务回调不重复开窗、不抢焦点、不覆盖已展示的目标。
final class QuickSearchContextCoordinator {

    private let coordinator: QuickSearchLaunchCoordinator
    private var pendingShortcutRound: UInt64?
    private let workQueue: DispatchQueue
    private let serviceTimeout: TimeInterval
    private let now: () -> Date
    private let providerBundleId: String?
    private let isFinderFrontmost: () -> Bool
    private let isAccessibilityTrusted: () -> Bool
    private let pressFinderGoToDirectoryService: () -> Bool
    private let readFinderFrontDirectory: () -> URL?
    private let textMaxBytes: () -> Int64
    private let isSourcePathAllowed: (String) -> Bool
    private let onPresent: (UInt64, QuickSearchActionContext) -> Void
    private let onUpdateContext: (UInt64, QuickSearchActionContext) -> Void

    init(
        coordinator: QuickSearchLaunchCoordinator = QuickSearchLaunchCoordinator(),
        workQueue: DispatchQueue = DispatchQueue(label: "com.finderright.app.quickSearch.context", qos: .userInteractive),
        serviceTimeout: TimeInterval = 0.28,
        now: @escaping () -> Date = Date.init,
        providerBundleId: String? = Bundle.main.bundleIdentifier,
        isFinderFrontmost: @escaping () -> Bool = {
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder"
        },
        isAccessibilityTrusted: @escaping () -> Bool = {
            FinderShortcutInterceptor.isAccessibilityTrustedSilently()
        },
        pressFinderGoToDirectoryService: @escaping () -> Bool = {
            FinderShortcutInterceptor.shared.pressGoToDirectoryService()
        },
        readFinderFrontDirectory: @escaping () -> URL? = {
            FinderShortcutInterceptor.shared.readFrontFinderDirectory()
        },
        textMaxBytes: @escaping () -> Int64 = {
            SharedConfig.shared.copyFileContentMaxBytes
        },
        isSourcePathAllowed: @escaping (String) -> Bool = { path in
            let home = IPCBridge.realUserHomeDirectory.path
            return PathAccessPolicy.isAllowed(path, role: .source, home: home, temporaryDirectory: NSTemporaryDirectory())
        },
        onPresent: @escaping (UInt64, QuickSearchActionContext) -> Void,
        onUpdateContext: @escaping (UInt64, QuickSearchActionContext) -> Void
    ) {
        self.coordinator = coordinator
        self.workQueue = workQueue
        self.serviceTimeout = serviceTimeout
        self.now = now
        self.providerBundleId = providerBundleId
        self.isFinderFrontmost = isFinderFrontmost
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.pressFinderGoToDirectoryService = pressFinderGoToDirectoryService
        self.readFinderFrontDirectory = readFinderFrontDirectory
        self.textMaxBytes = textMaxBytes
        self.isSourcePathAllowed = isSourcePathAllowed
        self.onPresent = onPresent
        self.onUpdateContext = onUpdateContext
    }

    /// 快捷键呼出（访达拦截器或全局热键共用）：
    /// 访达在前台且已有 AX 权限时，若无未结清的旧在途服务，则在浮窗抢焦前尝试点访达「服务」菜单获取完整选区；
    /// 若已有旧在途服务、服务不可用、按下失败或限时内无回调，则安全回退到访达最前窗口的 AXDocument 或无目标。
    func invokeFromShortcut() {
        // 连按时选区可能还在读取。使旧轮次失效，同时吸收已发出的迟到服务回调。
        if pendingShortcutRound == coordinator.currentRound {
            pendingShortcutRound = nil
            _ = coordinator.beginLaunch(wantsService: false, now: now())
            return
        }
        let finderFront = isFinderFrontmost()
        let axTrusted = isAccessibilityTrusted()
        let launch = coordinator.beginLaunch(wantsService: finderFront && axTrusted, now: now())
        pendingShortcutRound = launch.round
        switch launch {
        case .waitForService(let round):
            workQueue.async { [weak self] in
                guard let self else { return }
                // 仅当本轮仍是唯一活跃等待轮次时才按访达服务菜单，避免被新一轮取代后发出多余请求
                guard self.coordinator.claimServiceTrigger(round: round) else { return }
                let pressed = self.pressFinderGoToDirectoryService()
                if pressed {
                    self.workQueue.asyncAfter(deadline: .now() + self.serviceTimeout) { [weak self] in
                        self?.handleFallback(round: round, serviceMayStillFire: true)
                    }
                } else {
                    self.handleFallback(round: round, serviceMayStillFire: false)
                }
            }
        case .fallbackToDirectory(let round, let ambiguous):
            if ambiguous {
                ServicesProvider.trace("quickSearch: 存在未结清的在途服务回调，本轮跳过重复触发服务并回退到目录容器")
            }
            presentDirectoryFallback(round: round, axTrusted: axTrusted)
        }
    }

    /// 菜单栏或显式代码呼出：不尝试触发访达服务，仅在已有 AX 信任时尝试读取访达当前窗口目录。
    func invokeFromMenuBar() {
        let round = coordinator.beginLaunch(wantsService: false, now: now()).round
        presentDirectoryFallback(round: round, axTrusted: isAccessibilityTrusted())
    }

    /// ServicesProvider.goToDirectory 在返回前同步读取 pasteboard 后立即投递到这里。
    func deliverService(urls: [URL], callerBundleId: String?) {
        switch coordinator.deliverService(now: now()) {
        case .ignoreLate:
            ServicesProvider.trace("quickSearch: 忽略迟到的服务回调 items=\(urls.count)")
            return
        case .present(let round):
            let interactiveCaller = ServiceInvocationPolicy.acceptsInteractiveService(
                frontmostBundleId: callerBundleId,
                providerBundleId: providerBundleId
            )
            // 无文件入参：允许按 AX 回退到访达当前目录
            if urls.isEmpty {
                let axTrusted = isAccessibilityTrusted()
                presentDirectoryFallback(round: round, axTrusted: axTrusted)
                return
            }

            // 数量超限或含无效目标：直接拒绝，禁止偷换成访达目录或其他对象
            guard urls.count <= QuickSearchActionContext.maxItems else {
                ServicesProvider.trace("quickSearch: 拒绝超限服务输入 items=\(urls.count)")
                dispatchPresent(round: round, context: .none)
                return
            }

            let candidateURLs: [URL]
            if interactiveCaller {
                candidateURLs = urls.filter(\.isFileURL)
            } else {
                // 外部应用可调用 Services：只允许作为待确认候选目标，拒绝越界或非文件 URL，不偷换目录
                candidateURLs = urls.filter { $0.isFileURL && isSourcePathAllowed($0.standardizedFileURL.path) }
            }
            guard !candidateURLs.isEmpty else {
                ServicesProvider.trace("quickSearch: 拒绝不可信或无效服务目标 caller=\(callerBundleId ?? "nil")")
                dispatchPresent(round: round, context: .none)
                return
            }

            let maxBytes = textMaxBytes()
            if candidateURLs.count <= 20 {
                workQueue.async { [weak self] in
                    guard let self else { return }
                    let context = QuickSearchActionContext.selection(
                        candidateURLs,
                        source: .finderSelection,
                        textMaxBytes: maxBytes
                    )
                    guard self.coordinator.currentRound == round else { return }
                    self.dispatchPresent(round: round, context: context)
                }
            } else {
                // 大量选中项先展示浮窗与解析态，解析期间不提交文件动作，完成后仅当轮次未变时更新
                dispatchPresent(round: round, context: .resolving)
                workQueue.async { [weak self] in
                    guard let self else { return }
                    let context = QuickSearchActionContext.selection(
                        candidateURLs,
                        source: .finderSelection,
                        textMaxBytes: maxBytes
                    )
                    guard self.coordinator.currentRound == round else { return }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.coordinator.currentRound == round else { return }
                        self.onUpdateContext(round, context)
                    }
                }
            }
        }
    }

    // MARK: - 内部回退与派发

    private func handleFallback(round: UInt64, serviceMayStillFire: Bool) {
        guard coordinator.fallback(round: round, serviceMayStillFire: serviceMayStillFire, now: now()) else {
            return
        }
        let context = resolveDirectoryContext(axTrusted: isAccessibilityTrusted())
        guard coordinator.currentRound == round else { return }
        dispatchPresent(round: round, context: context)
    }

    private func presentDirectoryFallback(round: UInt64, axTrusted: Bool) {
        guard axTrusted else {
            dispatchPresent(round: round, context: .none)
            return
        }
        workQueue.async { [weak self] in
            guard let self else { return }
            let context = self.resolveDirectoryContext(axTrusted: true)
            guard self.coordinator.currentRound == round else { return }
            self.dispatchPresent(round: round, context: context)
        }
    }

    private func resolveDirectoryContext(axTrusted: Bool) -> QuickSearchActionContext {
        guard axTrusted, let dir = readFinderFrontDirectory() else {
            return .none
        }
        return .directory(dir)
    }

    private func dispatchPresent(round: UInt64, context: QuickSearchActionContext) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.coordinator.currentRound == round else { return }
            self.pendingShortcutRound = nil
            self.onPresent(round, context)
        }
    }
}
