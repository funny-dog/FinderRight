import CoreGraphics
import Foundation

// MARK: - 权限类型与来源

public enum PermissionKind: String, CaseIterable, Equatable, Hashable {
    case finderExtension
    case fullDiskAccess
    case accessibility

    /// 只有「完全磁盘访问」与「辅助功能」支持拖入 FinderRight.app 授权；访达扩展保持独立启用路径。
    public var supportsAppDrag: Bool {
        self != .finderExtension
    }

    /// 首次引导五步流程中的对应步骤索引（欢迎 0、扩展 1、完全磁盘访问 2、辅助功能 3、完成 4）。
    public var onboardingStepIndex: Int {
        switch self {
        case .finderExtension: return 1
        case .fullDiskAccess: return 2
        case .accessibility: return 3
        }
    }
}

public enum PermissionGuideSource: Equatable, Hashable {
    case onboarding(step: Int)
    case settings

    public var isOnboarding: Bool {
        if case .onboarding = self { return true }
        return false
    }

    /// 区分同时打开的首次引导窗口与设置窗口的 AX 标识前缀。
    public func accessibilityScope(for kind: PermissionKind) -> String {
        switch self {
        case .onboarding:
            return "onboarding.\(kind.rawValue)"
        case .settings:
            return "settings.permissions.\(kind.rawValue)"
        }
    }
}

// MARK: - 引导会话与纯状态机

public enum PermissionGuidePhase: Equatable {
    case idle
    case awaitingAuthorization
    case openSettingsFailed
    case timedOut
    case granted
}

public struct PermissionGuideSession: Equatable {
    public let id: UInt64
    public let kind: PermissionKind
    public let source: PermissionGuideSource
    public let startedGranted: Bool
    public var phase: PermissionGuidePhase
    public var didTriggerAdvance: Bool
    public var startedAt: Date

    public init(
        id: UInt64,
        kind: PermissionKind,
        source: PermissionGuideSource,
        startedGranted: Bool,
        phase: PermissionGuidePhase,
        didTriggerAdvance: Bool = false,
        startedAt: Date
    ) {
        self.id = id
        self.kind = kind
        self.source = source
        self.startedGranted = startedGranted
        self.phase = phase
        self.didTriggerAdvance = didTriggerAdvance
        self.startedAt = startedAt
    }

    public var showsFloatingCard: Bool {
        kind.supportsAppDrag && !startedGranted
    }
}

public struct PermissionGuideStartOutcome: Equatable {
    public let session: PermissionGuideSession
    public let reusedExisting: Bool
    public let shouldStartPolling: Bool
    public let showsFloatingCard: Bool
}

public enum PermissionGuideCheckOutcome: Equatable {
    case ignored
    case stillPending
    case granted(shouldAdvanceOnboarding: Bool, shouldStopPolling: Bool)
}

/// 权限授权引导的短期状态机：全 App 同一时刻最多维护一份活动会话。
/// 仅在「本次主动开启、从未生效变为已生效、来源仍在同一步」时发出单次推进决策。
public struct PermissionGuideStateMachine: Equatable {
    public private(set) var activeSession: PermissionGuideSession?
    private var nextSessionId: UInt64 = 0

    public init() {}

    @discardableResult
    public mutating func start(
        kind: PermissionKind,
        source: PermissionGuideSource,
        initiallyGranted: Bool,
        openSucceeded: Bool,
        now: Date = Date()
    ) -> PermissionGuideStartOutcome {
        // 重复点击同一权限与同一来源且仍在引导中：复用当前会话，避免重复创建浮窗
        if var existing = activeSession,
           existing.kind == kind,
           existing.source == source,
           !initiallyGranted,
           existing.phase == .awaitingAuthorization || existing.phase == .timedOut || existing.phase == .openSettingsFailed {
            existing.phase = openSucceeded ? .awaitingAuthorization : .openSettingsFailed
            existing.startedAt = now
            activeSession = existing
            return PermissionGuideStartOutcome(
                session: existing,
                reusedExisting: true,
                shouldStartPolling: openSucceeded,
                showsFloatingCard: existing.showsFloatingCard
            )
        }

        nextSessionId &+= 1
        let phase: PermissionGuidePhase
        if initiallyGranted {
            phase = .granted
        } else {
            phase = openSucceeded ? .awaitingAuthorization : .openSettingsFailed
        }
        let session = PermissionGuideSession(
            id: nextSessionId,
            kind: kind,
            source: source,
            startedGranted: initiallyGranted,
            phase: phase,
            didTriggerAdvance: false,
            startedAt: now
        )
        // 初始已授权不占用长期活动轮询会话
        activeSession = initiallyGranted ? nil : session
        return PermissionGuideStartOutcome(
            session: session,
            reusedExisting: false,
            shouldStartPolling: !initiallyGranted && openSucceeded,
            showsFloatingCard: session.showsFloatingCard
        )
    }

    /// 接收一次后台真实权限探测结果。迟到或非当前会话的结果一律忽略。
    public mutating func receiveCheckResult(
        sessionId: UInt64,
        granted: Bool,
        currentOnboardingStep: Int?
    ) -> PermissionGuideCheckOutcome {
        guard var session = activeSession, session.id == sessionId else {
            return .ignored
        }
        if session.phase == .granted {
            if !granted {
                activeSession = nil
            }
            return .ignored
        }
        guard granted else {
            return .stillPending
        }

        session.phase = .granted
        var shouldAdvance = false
        if !session.startedGranted,
           !session.didTriggerAdvance,
           case .onboarding(let expectedStep) = session.source,
           expectedStep == session.kind.onboardingStepIndex,
           currentOnboardingStep == expectedStep {
            session.didTriggerAdvance = true
            shouldAdvance = true
        }
        activeSession = session
        return .granted(shouldAdvanceOnboarding: shouldAdvance, shouldStopPolling: true)
    }

    /// 短期检测超时：停止轮询并保留会话供用户手动重试。
    @discardableResult
    public mutating func handleTimeout(sessionId: UInt64) -> Bool {
        guard var session = activeSession,
              session.id == sessionId,
              session.phase == .awaitingAuthorization else {
            return false
        }
        session.phase = .timedOut
        activeSession = session
        return true
    }

    /// 超时或打开失败后手动重试：重新进入等待授权态并开启短期检测。
    @discardableResult
    public mutating func retry(sessionId: UInt64, openSucceeded: Bool = true, now: Date = Date()) -> Bool {
        guard var session = activeSession,
              session.id == sessionId,
              session.phase == .timedOut || session.phase == .openSettingsFailed || session.phase == .awaitingAuthorization else {
            return false
        }
        session.phase = openSucceeded ? .awaitingAuthorization : .openSettingsFailed
        session.startedAt = now
        activeSession = session
        return openSucceeded
    }

    /// 首次引导切步（用户点击上一步、下一步或跳过）时取消旧步骤会话，防止迟到回调误跳步。
    @discardableResult
    public mutating func handleOnboardingStepChanged(to newStep: Int) -> Bool {
        guard let session = activeSession,
              case .onboarding(let expectedStep) = session.source,
              expectedStep != newStep else {
            return false
        }
        activeSession = nil
        return true
    }

    /// 离开来源页或关闭来源窗口时，仅取消属于该来源的会话。
    @discardableResult
    public mutating func cancel(matchingSource isOnboarding: Bool) -> Bool {
        guard let session = activeSession, session.source.isOnboarding == isOnboarding else {
            return false
        }
        activeSession = nil
        return true
    }

    /// 取消当前任意活动会话（点关闭、退出或切换）。
    @discardableResult
    public mutating func cancel() -> Bool {
        guard activeSession != nil else { return false }
        activeSession = nil
        return true
    }
}

// MARK: - 真实 App 拖拽源校验

public enum AppBundleDragTarget {
    public enum Validation: Equatable {
        case ready(url: URL, displayName: String)
        case translocated(url: URL)
        case invalid(reasonKey: String)

        public var draggableURL: URL? {
            if case .ready(let url, _) = self { return url }
            return nil
        }

        public var isReady: Bool {
            draggableURL != nil
        }
    }

    /// 校验当前运行的 App 包 URL。仅接受真实存在的本地 `.app` 目录且不处于 App Translocation 临时副本。
    /// 绝不硬编码 `/Applications` 或按名称猜测其他副本，完整保留合法非默认路径、中文与空格路径。
    public static func validate(bundleURL: URL, fileManager: FileManager = .default) -> Validation {
        guard bundleURL.isFileURL else {
            return .invalid(reasonKey: "当前应用路径不可用，请在访达中手动选择 FinderRight.app")
        }
        let standardized = bundleURL.standardizedFileURL
        if standardized.path.contains("/AppTranslocation/") {
            return .translocated(url: standardized)
        }
        guard standardized.pathExtension.lowercased() == "app" else {
            return .invalid(reasonKey: "未检测到有效的 .app 应用包，请在访达中手动选择 FinderRight.app")
        }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: standardized.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return .invalid(reasonKey: "当前应用包已移动或不存在，请重新打开 FinderRight 后重试")
        }
        let name = standardized.deletingPathExtension().lastPathComponent
        let displayName = name.isEmpty ? "FinderRight" : name
        return .ready(url: standardized, displayName: displayName)
    }
}

// MARK: - 非激活引导浮窗贴边定位

public enum PermissionGuidePlacement {
    /// 计算引导浮窗的初始 frame：贴在来源窗口所在屏幕右侧可见区域，避开屏幕中央权限列表；
    /// 严格约束在 `visibleFrame` 内，适配小屏、多屏与分辨率变化。
    public static func initialFrame(
        panelSize: CGSize,
        hostWindowFrame: CGRect?,
        visibleFrame: CGRect,
        margin: CGFloat = 20
    ) -> CGRect {
        let width = min(panelSize.width, max(240, visibleFrame.width - margin * 2))
        let height = min(panelSize.height, max(180, visibleFrame.height - margin * 2))

        // 默认靠右上方贴边，避开居中打开的系统设置窗口与列表中央
        var originX = visibleFrame.maxX - width - margin
        let originY = visibleFrame.maxY - height - margin - 24

        // 若来源窗口偏右导致完全重叠，优先摆在可见区右侧（不遮挡中央）；小屏下由 clamp 兜底
        if let host = hostWindowFrame, host.midX > visibleFrame.midX + visibleFrame.width * 0.18 {
            let leftCandidate = visibleFrame.minX + margin
            if leftCandidate + width <= visibleFrame.maxX - margin {
                originX = leftCandidate
            }
        }

        return clamp(
            frame: CGRect(x: originX, y: originY, width: width, height: height),
            to: visibleFrame,
            margin: 12
        )
    }

    public static func clamp(frame: CGRect, to visibleFrame: CGRect, margin: CGFloat = 12) -> CGRect {
        let width = min(frame.width, max(240, visibleFrame.width - margin * 2))
        let height = min(frame.height, max(180, visibleFrame.height - margin * 2))
        let minX = visibleFrame.minX + margin
        let maxX = max(minX, visibleFrame.maxX - width - margin)
        let minY = visibleFrame.minY + margin
        let maxY = max(minY, visibleFrame.maxY - height - margin)
        let clampedX = min(max(frame.origin.x, minX), maxX)
        let clampedY = min(max(frame.origin.y, minY), maxY)
        return CGRect(x: clampedX, y: clampedY, width: width, height: height)
    }
}
