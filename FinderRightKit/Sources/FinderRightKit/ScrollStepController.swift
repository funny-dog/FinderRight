import CoreGraphics
import Foundation

/// 带 macOS 连续滚轮手势相位的单个合成子脉冲，确保每步以 `began -> changed* -> ended(0)` 完整闭合。
public struct ScrollStepPulse: Equatable, Sendable {
    public let delta: Int
    public let phaseRawValue: UInt32

    public init(delta: Int, phaseRawValue: UInt32) {
        self.delta = delta
        self.phaseRawValue = phaseRawValue
    }
}

/// 单次步进脉冲发放指令（由应用层转为带专属标记的合成 `CGEvent` 滚轮事件）。
public struct ScrollStepCommand: Equatable, Sendable {
    public let direction: ScrollDirection
    /// 本步总发送像素点数（正值表示滚轮向上/正符号，负值表示滚轮向下/负符号）。
    public let totalWheelDeltaPixels: Int
    /// 将本步拆分为若干均匀短脉冲，既防高增益应用单帧跳超一屏，也兼容平滑滚动。
    public let subPulseCount: Int
    /// 子脉冲之间的发送间隔（秒）。
    public let subPulseIntervalSeconds: Double
    /// 合成滚轮事件在选区内的归一化打点位置（`0...1`，左上为 `(0, 0)`）。
    public let normalizedAnchorPoint: CGPoint
    /// 对应 `ScrollStepController.candidateAnchors` 的索引。
    public let anchorIndex: Int
    /// 本次指令是否属于无响应/脱困后的打点切换重试。
    public let isAnchorRetry: Bool

    public init(direction: ScrollDirection,
                totalWheelDeltaPixels: Int,
                subPulseCount: Int,
                subPulseIntervalSeconds: Double,
                normalizedAnchorPoint: CGPoint,
                anchorIndex: Int = 0,
                isAnchorRetry: Bool = false) {
        self.direction = direction
        self.totalWheelDeltaPixels = totalWheelDeltaPixels
        self.subPulseCount = subPulseCount
        self.subPulseIntervalSeconds = subPulseIntervalSeconds
        self.normalizedAnchorPoint = normalizedAnchorPoint
        self.anchorIndex = anchorIndex
        self.isAnchorRetry = isAnchorRetry
    }

    /// 将总发送量拆分为 `subPulseCount` 个总和严格相等的子脉冲值。
    public var subPulseDeltas: [Int] {
        let count = max(1, subPulseCount)
        let base = totalWheelDeltaPixels / count
        let remainder = totalWheelDeltaPixels - base * count
        var result = [Int](repeating: base, count: count)
        if remainder != 0 {
            let step = remainder > 0 ? 1 : -1
            for i in 0..<abs(remainder) {
                result[i % count] += step
            }
        }
        return result.filter { $0 != 0 }
    }

    /// 生成带标准 macOS 连续手势相位（`began` -> `changed*` -> 零位移 `ended`）的完整子脉冲序列，
    /// 避免 Chromium 500ms 滚轮锁存（Wheel Scroll Latching）阻塞后续备用锚点探测与快速连点。
    public var phasedPulses: [ScrollStepPulse] {
        let deltas = subPulseDeltas
        guard !deltas.isEmpty else { return [] }
        var result: [ScrollStepPulse] = []
        result.reserveCapacity(deltas.count + 1)
        for (idx, delta) in deltas.enumerated() {
            let phase: CGScrollPhase = (idx == 0) ? .began : .changed
            result.append(ScrollStepPulse(delta: delta, phaseRawValue: phase.rawValue))
        }
        result.append(ScrollStepPulse(delta: 0, phaseRawValue: CGScrollPhase.ended.rawValue))
        return result
    }
}

/// 单步收敛后的决策输出。
public enum ScrollStepCompletion: Equatable, Sendable {
    /// 已稳定完成本步；`shouldContinue` 为 true 时立即请求下一步。
    case completed(direction: ScrollDirection, actualDeltaY: Int, shouldContinue: Bool)
    /// 本次探测点无响应，自动切换选区内下一个候选滚动容器坐标重试一次。
    case retryWithNextAnchor(ScrollStepCommand)
    /// 确认已触达内容顶部或底部，停止继续步进。
    case reachedEdge(direction: ScrollDirection)
}

/// 闭环自适应步进长截图控制器（纯算法状态机，脱离 AppKit 以便单元测试）。
///
/// 核心机制：
/// 1. 每次点击（或长按连发）目标推进选区有效高度的 ~50%，保留丰厚重叠区间；
/// 2. 首步保守小探测 + 视觉实测位移闭环反推当前应用真实滚轮增益，自动校准后续步长；
/// 3. 自动兼容自然滚动/反向滚轮工具（若首次移动方向与预期相反自动翻转符号映射）；
/// 4. 支持多栏窗口打点探测（中心 -> 偏右主内容区 -> 偏左 -> 偏上避开底部输入框）；
/// 5. 点按走 1 步，长按连续步进，松手即停，触顶/触底自动停。
public final class ScrollStepController {
    /// 用于区分本应用合成滚轮事件与用户物理滚轮事件的专属标记（`"FRSCSTEP"`）。
    public static let syntheticEventUserData: Int64 = 0x4652_5343_5354_4550

    /// 选区内归一化打点探测序列（左上原点，覆盖中心、偏右主内容区、左右留白边缘与上下分区，避开左侧栏、底部输入框及全宽内嵌代码块/卡片）。
    public static let candidateAnchors: [CGPoint] = [
        CGPoint(x: 0.50, y: 0.50),
        CGPoint(x: 0.72, y: 0.50),
        CGPoint(x: 0.94, y: 0.50),
        CGPoint(x: 0.50, y: 0.28),
        CGPoint(x: 0.08, y: 0.50),
        CGPoint(x: 0.28, y: 0.68),
        CGPoint(x: 0.84, y: 0.20),
    ]

    public let selectionHeightPoints: Double
    public let selectionHeightPixels: Int
    public let targetOverlapFraction: Double
    public let lockedAnchorEdgeConfirmProbes: Int

    public private(set) var isStepInFlight = false
    public private(set) var activeDirection: ScrollDirection = .undecided
    public private(set) var isHoldingDirection: ScrollDirection = .undecided
    public private(set) var completedStepCount: Int = 0
    /// 已校准的滚轮增益（每发送 1 像素单位滚轮量，画面实际移动的物理像素数）。
    public private(set) var estimatedPixelsPerWheelUnit: Double
    /// 向下滚动（文档坐标增大）对应的滚轮符号：默认 `-1`，若系统/工具反转则自动自学习为 `+1`。
    public private(set) var wheelSignForDown: Int = -1
    public private(set) var lockedAnchorIndex: Int?
    public private(set) var currentAnchorIndex: Int = 0

    private var currentStepSentMagnitude: Int = 0
    private var currentStepStartedAt: Double = 0
    private var currentStepHasSeenMotion: Bool = false
    private var currentStepLastMotionAt: Double = 0
    private var currentStepAccumulatedSignedDeltaY: Int = 0
    private var currentStepWasRelocalized: Bool = false
    private var currentStepHasSeenVisualChange: Bool = false
    private var currentStepLastVisualChangeAt: Double = 0
    private var currentStepSawMismatch: Bool = false
    private var currentStepGapConfirmed: Bool = false
    private var currentStepIsGapRecovery: Bool = false
    private var currentStepIsAnchorRetry: Bool = false
    private var hasVerifiedSign: Bool = false
    private var hasCalibratedGain: Bool = false
    private var effectiveActiveHeightPixels: Double?
    private var cautiousNextStepScale: Double = 1.0
    private var visualActivityWithoutMatchStreak: Int = 0
    private var unmatchedAnchorProbeCount: Int = 0
    private var lastEdgeDirection: ScrollDirection = .undecided
    private var anchorProbeRemaining: Int = 0
    private var hasAutoProbedForCurrentEdge: Bool = false
    /// 收敛窗口内允许排队的最大快速连点次数（避免连点被吞，同时防止松手后积压过久失控）。
    public static let maxQueuedSingleSteps: Int = 3

    /// 当已有一步在途时用户再次快速点按并松手，保留有界待执行步进方向与次数，避免快速连点被收敛窗口吞掉。
    private var queuedStepDirection: ScrollDirection = .undecided
    private var queuedStepCount: Int = 0

    /// 每次步进期望推进的物理像素目标（默认约 50% 选区高度，兼顾效率与 ~50% 重叠稳定性）。
    public var targetPixelDelta: Int {
        let fraction = min(0.65, max(0.30, 1.0 - targetOverlapFraction))
        return max(40, Int(round(Double(selectionHeightPixels) * fraction)))
    }

    /// 扣除静态吸顶/吸底栏后的实际步进像素目标（不大于 `targetPixelDelta`）。
    private var effectiveTargetPixelDelta: Int {
        let effectiveH = effectiveActiveHeightPixels ?? Double(selectionHeightPixels)
        let fraction = min(0.65, max(0.30, 1.0 - targetOverlapFraction))
        let byActive = max(36, Int(round(effectiveH * fraction)))
        return min(targetPixelDelta, byActive)
    }

    public init(selectionHeightPoints: Double,
                selectionHeightPixels: Int,
                targetOverlapFraction: Double = 0.50,
                lockedAnchorEdgeConfirmProbes: Int = 0) {
        self.selectionHeightPoints = max(40, selectionHeightPoints)
        self.selectionHeightPixels = max(40, selectionHeightPixels)
        self.targetOverlapFraction = min(0.75, max(0.35, targetOverlapFraction))
        self.lockedAnchorEdgeConfirmProbes = min(max(0, Self.candidateAnchors.count - 1), max(0, lockedAnchorEdgeConfirmProbes))
        let scale = max(1.0, Double(selectionHeightPixels) / max(1.0, selectionHeightPoints))
        self.estimatedPixelsPerWheelUnit = scale
    }

    /// 用户按下「向上」或「向下」按钮（或对应方向键）：
    /// - 若当前空闲，立即返回首步步进指令；
    /// - 若当前已有一步正在收敛，记录按住状态，收敛后自动衔接下一步。
    public func beginHold(direction: ScrollDirection, at timestamp: Double) -> ScrollStepCommand? {
        startStep(direction: direction, hold: true, at: timestamp)
    }

    /// 用户松开按钮或方向键：本步走完并停稳后不再续发下一步。
    public func endHold(direction: ScrollDirection? = nil) {
        if let direction {
            if isHoldingDirection == direction {
                isHoldingDirection = .undecided
            }
        } else {
            isHoldingDirection = .undecided
        }
    }

    /// 单次离散点击（若希望独立于按住事件调用）。
    public func triggerSingleStep(direction: ScrollDirection, at timestamp: Double) -> ScrollStepCommand? {
        startStep(direction: direction, hold: false, at: timestamp)
    }

    private func startStep(direction: ScrollDirection, hold: Bool, at timestamp: Double) -> ScrollStepCommand? {
        guard direction == .up || direction == .down else { return nil }
        if hold {
            isHoldingDirection = direction
        }
        if isStepInFlight {
            // 防卡死自愈：若上一步已远超单步超时上限却仍未收敛，强制收尾并立即响应新操作
            if (timestamp - currentStepStartedAt) >= 0.65 {
                isStepInFlight = false
                anchorProbeRemaining = 0
                hasAutoProbedForCurrentEdge = false
            } else {
                if queuedStepDirection == direction {
                    queuedStepCount = min(Self.maxQueuedSingleSteps, queuedStepCount + 1)
                } else {
                    queuedStepDirection = direction
                    queuedStepCount = 1
                }
                return nil
            }
        }
        if direction != activeDirection {
            visualActivityWithoutMatchStreak = 0
            unmatchedAnchorProbeCount = 0
            anchorProbeRemaining = 0
            hasAutoProbedForCurrentEdge = false
        }
        if !hold {
            isHoldingDirection = .undecided
        }
        queuedStepDirection = .undecided
        queuedStepCount = 0
        let isReprobe = prepareAnchorForManualRetryIfNeeded(direction: direction)
        return issueStep(direction: direction, at: timestamp, isAnchorRetry: isReprobe)
    }

    /// 当运动追踪层观察到真实画面垂直位移时回调（`signedDeltaY > 0` 为向下，`< 0` 为向上）。
    public func observeVisualMotion(signedDeltaY: Int, at timestamp: Double) {
        guard isStepInFlight, abs(signedDeltaY) >= 2 else { return }
        currentStepHasSeenMotion = true
        currentStepLastMotionAt = timestamp
        currentStepAccumulatedSignedDeltaY += signedDeltaY
        currentStepHasSeenVisualChange = true
        currentStepLastVisualChangeAt = timestamp
    }

    /// 当运动追踪层通过历史关键帧重定位成功接回主坐标系时回调：
    /// 视作本步真实滚动成功（重置失配连击、不断开长按、不误换锚点），但跳过本次大跳变的增益与符号校准。
    public func observeRelocalizedMotion(at timestamp: Double) {
        guard isStepInFlight else { return }
        currentStepHasSeenMotion = true
        currentStepLastMotionAt = timestamp
        currentStepWasRelocalized = true
        currentStepHasSeenVisualChange = true
        currentStepLastVisualChangeAt = timestamp
    }

    /// 当画面确有像素变化但追踪器暂未解算出连续位移（例如短暂失配、脱节回滚途中或内嵌子容器变化）时回调：
    /// - 避免被误判为「画面完全没动/已触底」而强行掐断用户长按或覆盖脱节提示；
    /// - 若追踪器已确认脱节且当前正在朝建议的 `gapRecoveryDirection` 回滚，允许继续平滑步进直到接回前沿；
    ///   仅当沿远离缺口方向继续盲目步进（或恢复方向未知）时停止连发。
    public func observeVisualActivity(at timestamp: Double,
                                      isTrackerGapConfirmed: Bool = false,
                                      gapRecoveryDirection: ScrollDirection = .undecided) {
        guard isStepInFlight else { return }
        currentStepHasSeenVisualChange = true
        currentStepLastVisualChangeAt = timestamp
        currentStepSawMismatch = true
        if isTrackerGapConfirmed {
            if gapRecoveryDirection != .undecided && gapRecoveryDirection == activeDirection {
                currentStepIsGapRecovery = true
                currentStepGapConfirmed = false
            } else {
                currentStepGapConfirmed = true
            }
        }
    }

    /// 反馈扣除静态吸顶/吸底栏后的当前有效可滚内容区高度，避免有厚固定栏时按全选区步进导致重叠不足。
    public func observeEffectiveActiveHeight(_ activeHeightPixels: Int) {
        let minSafe = Double(max(80, selectionHeightPixels / 3))
        let clamped = min(Double(selectionHeightPixels), max(minSafe, Double(activeHeightPixels)))
        if let existing = effectiveActiveHeightPixels {
            effectiveActiveHeightPixels = 0.35 * clamped + 0.65 * existing
        } else {
            effectiveActiveHeightPixels = clamped
        }
    }

    /// 定期轮询（或收到静止帧时）检查当前步进是否已经停稳或超时。
    public func evaluateTick(at timestamp: Double) -> ScrollStepCompletion? {
        guard isStepInFlight else { return nil }
        let elapsed = max(0, timestamp - currentStepStartedAt)

        if currentStepHasSeenMotion {
            let quietElapsed = max(0, timestamp - currentStepLastMotionAt)
            // 已发生移动：等待连续静止 95ms（或总耗时达到 0.45s 上限）即确认本步完成
            guard quietElapsed >= 0.095 || elapsed >= 0.45 else { return nil }
            return finishCurrentStepWithMotion(at: timestamp)
        } else if currentStepHasSeenVisualChange {
            let visualQuiet = max(0, timestamp - currentStepLastVisualChangeAt)
            // 画面在变化但尚未匹配出位移（短暂失配/子容器变动）：等待变化稳定 120ms 或达到 0.45s 上限后平滑收尾，绝不误报触底
            guard visualQuiet >= 0.12 || elapsed >= 0.45 else { return nil }
            return finishCurrentStepWithUnmatchedActivity(at: timestamp)
        } else {
            // 尚未观察到任何变化：探测备用锚点时用更紧凑的 0.18s 超时，常规步等待 0.24s
            let timeout = (currentStepIsAnchorRetry && lockedAnchorIndex != nil) ? 0.18 : 0.24
            guard elapsed >= timeout else { return nil }
            return finishCurrentStepWithoutMotion(at: timestamp)
        }
    }

    /// 在收到 `.completed(..., shouldContinue: true)` 后立即获取下一步指令（优先延续长按，其次消费待执行的快速单点）。
    public func issueNextHeldStepIfNeeded(at timestamp: Double) -> ScrollStepCommand? {
        guard !isStepInFlight else { return nil }
        let dir: ScrollDirection
        if isHoldingDirection == .up || isHoldingDirection == .down {
            dir = isHoldingDirection
            queuedStepDirection = .undecided
            queuedStepCount = 0
        } else if queuedStepCount > 0, (queuedStepDirection == .up || queuedStepDirection == .down) {
            dir = queuedStepDirection
            queuedStepCount -= 1
            if queuedStepCount == 0 {
                queuedStepDirection = .undecided
            }
        } else {
            return nil
        }
        let isReprobe = prepareAnchorForManualRetryIfNeeded(direction: dir)
        return issueStep(direction: dir, at: timestamp, isAnchorRetry: isReprobe)
    }

    public func cancelAll() {
        isStepInFlight = false
        activeDirection = .undecided
        isHoldingDirection = .undecided
        queuedStepDirection = .undecided
        queuedStepCount = 0
        currentStepHasSeenMotion = false
        currentStepAccumulatedSignedDeltaY = 0
        currentStepWasRelocalized = false
        currentStepHasSeenVisualChange = false
        currentStepSawMismatch = false
        currentStepGapConfirmed = false
        currentStepIsGapRecovery = false
        currentStepIsAnchorRetry = false
        visualActivityWithoutMatchStreak = 0
        unmatchedAnchorProbeCount = 0
        anchorProbeRemaining = 0
        hasAutoProbedForCurrentEdge = false
    }

    // MARK: - 内部闭环校准与打点探测

    /// 若此前该方向刚报过触边且用户仍主动再次触发同方向（常见于居中内嵌代码块/卡片吃掉滚轮或懒加载刚结束），
    /// 自动从未探测过的候选打点起完整轮换全部候选打点（包含回绕复测原锁定锚点，避免懒加载恢复后永久跳过原有效锚点）。
    private func prepareAnchorForManualRetryIfNeeded(direction: ScrollDirection) -> Bool {
        guard lastEdgeDirection == direction, let lockedIdx = lockedAnchorIndex else {
            return false
        }
        let count = Self.candidateAnchors.count
        guard count > 1 else { return false }
        let skipOffset = 1 + min(lockedAnchorEdgeConfirmProbes, max(0, count - 2))
        var nextIdx = (lockedIdx + skipOffset) % count
        if nextIdx == lockedIdx {
            nextIdx = (lockedIdx + 1) % count
        }
        currentAnchorIndex = nextIdx
        // 完整覆盖全部 count 个候选锚点（当前发射 1 个 + 剩余 count - 1 次重试），
        // 既优先探测未测备用点绕开内嵌容器，也保证懒加载/短卡顿结束后必定复测原锁定锚点。
        anchorProbeRemaining = count - 1
        hasAutoProbedForCurrentEdge = true
        lastEdgeDirection = .undecided
        return true
    }

    private func issueStep(direction: ScrollDirection,
                           at timestamp: Double,
                           isAnchorRetry: Bool = false) -> ScrollStepCommand {
        let magnitude = computeStepWheelMagnitude()
        let sign = (direction == .down) ? wheelSignForDown : -wheelSignForDown
        let signedTotal = sign * magnitude

        isStepInFlight = true
        activeDirection = direction
        currentStepSentMagnitude = magnitude
        currentStepStartedAt = timestamp
        currentStepHasSeenMotion = false
        currentStepLastMotionAt = timestamp
        currentStepAccumulatedSignedDeltaY = 0
        currentStepWasRelocalized = false
        currentStepHasSeenVisualChange = false
        currentStepLastVisualChangeAt = timestamp
        currentStepSawMismatch = false
        currentStepGapConfirmed = false
        currentStepIsGapRecovery = false
        currentStepIsAnchorRetry = isAnchorRetry

        let anchorIdx: Int
        if isAnchorRetry || anchorProbeRemaining > 0 || lockedAnchorIndex == nil {
            anchorIdx = min(Self.candidateAnchors.count - 1, max(0, currentAnchorIndex))
        } else {
            anchorIdx = min(Self.candidateAnchors.count - 1, max(0, lockedAnchorIndex ?? currentAnchorIndex))
            currentAnchorIndex = anchorIdx
        }
        let anchor = Self.candidateAnchors[anchorIdx]
        // 较大步长拆成 4 段间隔 15ms 的短脉冲（跨度 45ms > 33.3ms 双帧间隔），
        // 即使遇到偶发掉帧或系统滚轮加速波动，仍能为连续追踪器提供充足中间重叠帧。
        let pulses = magnitude >= 32 ? 4 : (magnitude >= 16 ? 3 : 2)
        let subPulseInterval = pulses >= 4 ? 0.015 : 0.012

        return ScrollStepCommand(
            direction: direction,
            totalWheelDeltaPixels: signedTotal,
            subPulseCount: pulses,
            subPulseIntervalSeconds: subPulseInterval,
            normalizedAnchorPoint: anchor,
            anchorIndex: anchorIdx,
            isAnchorRetry: isAnchorRetry
        )
    }

    private func computeStepWheelMagnitude() -> Int {
        if !hasCalibratedGain {
            // 首步采用保守探测幅度（约 26% 选区点高，限幅 [20, 90]），
            // 即使遇到高增益应用也不会一步跳超一屏导致脱节。
            return min(90, max(20, Int(round(selectionHeightPoints * 0.26))))
        }
        let desiredPixels = Double(effectiveTargetPixelDelta) * cautiousNextStepScale
        let raw = desiredPixels / max(0.25, estimatedPixelsPerWheelUnit)
        return min(360, max(10, Int(round(raw))))
    }

    private func finishCurrentStepWithMotion(at timestamp: Double) -> ScrollStepCompletion {
        let dir = activeDirection
        let actualSigned = currentStepAccumulatedSignedDeltaY
        let actualAbs = abs(actualSigned)
        let sentMag = max(1, currentStepSentMagnitude)
        let sawMismatch = currentStepSawMismatch
        let wasRelocalized = currentStepWasRelocalized

        isStepInFlight = false
        completedStepCount += 1
        lastEdgeDirection = .undecided
        anchorProbeRemaining = 0
        hasAutoProbedForCurrentEdge = false
        visualActivityWithoutMatchStreak = 0
        unmatchedAnchorProbeCount = 0
        cautiousNextStepScale = 1.0

        // 锁定首次生效或换点脱困后生效的选区打点坐标
        lockedAnchorIndex = currentAnchorIndex

        // 1. 方向符号自学习：若首步实测方向与预期相反（例如自然滚动/反向工具导致），自动翻转符号
        if !wasRelocalized && !hasVerifiedSign && actualAbs >= 6 {
            let movedDown = actualSigned > 0
            let expectedDown = (dir == .down)
            if movedDown != expectedDown {
                wheelSignForDown = -wheelSignForDown
            }
            hasVerifiedSign = true
        }

        // 2. 非对称安全闭环增益校准：
        // - 实测增益高于估计（有超步脱节风险）时快速上调收敛，并在超 68% 有效高度时主动收缩；
        // - 实测增益低于估计时严防触边余量/短暂失配把增益瞬间拉低导致下一步暴走跳超一屏。
        if !wasRelocalized && actualAbs >= 6 {
            var observedGain = Double(actualAbs) / Double(sentMag)
            observedGain = min(20.0, max(0.25, observedGain))
            let effectiveH = effectiveActiveHeightPixels ?? Double(selectionHeightPixels)
            if actualAbs > Int(effectiveH * 0.68) {
                observedGain = min(20.0, observedGain * 1.35)
            }
            if !hasCalibratedGain {
                estimatedPixelsPerWheelUnit = observedGain
                hasCalibratedGain = true
            } else if observedGain >= estimatedPixelsPerWheelUnit {
                estimatedPixelsPerWheelUnit = 0.55 * observedGain + 0.45 * estimatedPixelsPerWheelUnit
            } else if !sawMismatch && actualAbs >= Int(Double(effectiveTargetPixelDelta) * 0.35) {
                let blended = 0.20 * observedGain + 0.80 * estimatedPixelsPerWheelUnit
                estimatedPixelsPerWheelUnit = max(estimatedPixelsPerWheelUnit * 0.85, blended)
            }
        }

        // 只要用户仍按着任一有效方向（含刚无缝切换的反方向）或在收敛期间有待执行的快速单点，停稳后立即衔接下一步
        let nextIntent = nextPendingDirection
        let shouldContinue = (nextIntent == .up || nextIntent == .down)
        return .completed(direction: dir, actualDeltaY: actualSigned, shouldContinue: shouldContinue)
    }

    private func finishCurrentStepWithUnmatchedActivity(at timestamp: Double) -> ScrollStepCompletion {
        let dir = activeDirection
        let gapConfirmed = currentStepGapConfirmed
        let isGapRecovery = currentStepIsGapRecovery
        isStepInFlight = false

        let nextIntent = nextPendingDirection
        // 若用户已经切换到反方向（例如按脱节提示立刻反向回滚或快速点按反方向），马上衔接新方向
        if nextIntent != .undecided && nextIntent != dir {
            visualActivityWithoutMatchStreak = 0
            unmatchedAnchorProbeCount = 0
            cautiousNextStepScale = 0.75
            return .completed(direction: dir, actualDeltaY: 0, shouldContinue: true)
        }

        // 正沿脱节提示方向回滚接回前沿：允许平滑继续连发（适度收缩步长），不中断用户长按，也不误换锚点
        if isGapRecovery {
            visualActivityWithoutMatchStreak = 0
            unmatchedAnchorProbeCount = 0
            cautiousNextStepScale = 0.72
            let shouldContinue = (nextIntent == .up || nextIntent == .down)
            return .completed(direction: dir, actualDeltaY: 0, shouldContinue: shouldContinue)
        }

        // 确凿脱节时停止沿远离方向盲目连发，但绝不误报 .reachedEdge 以免覆盖橙色脱节提示
        if gapConfirmed {
            if isHoldingDirection == dir {
                isHoldingDirection = .undecided
            }
            if queuedStepDirection == dir {
                queuedStepDirection = .undecided
                queuedStepCount = 0
            }
            visualActivityWithoutMatchStreak = 0
            unmatchedAnchorProbeCount = 0
            cautiousNextStepScale = 0.65
            return .completed(direction: dir, actualDeltaY: 0, shouldContinue: false)
        }

        visualActivityWithoutMatchStreak += 1
        cautiousNextStepScale = 0.65

        // 若连续 2 步画面有局部变化但主文档位移始终为 0（典型：滚轮打在内嵌可滚代码块/子卡片上），
        // 有界轮换候选锚点脱困；若全部候选点均无主文档位移（如页面真实到底部且存在持续动画/悬停），按触边收尾避免死循环。
        if visualActivityWithoutMatchStreak >= 2 && Self.candidateAnchors.count > 1 {
            visualActivityWithoutMatchStreak = 0
            if unmatchedAnchorProbeCount + 1 < Self.candidateAnchors.count {
                unmatchedAnchorProbeCount += 1
                currentAnchorIndex = (currentAnchorIndex + 1) % Self.candidateAnchors.count
                let retryCmd = issueStep(direction: dir, at: timestamp, isAnchorRetry: true)
                return .retryWithNextAnchor(retryCmd)
            }
            unmatchedAnchorProbeCount = 0
            if let lockedIdx = lockedAnchorIndex {
                currentAnchorIndex = lockedIdx
            } else {
                currentAnchorIndex = 0
            }
            lastEdgeDirection = dir
            if isHoldingDirection == dir {
                isHoldingDirection = .undecided
            }
            if queuedStepDirection == dir {
                queuedStepDirection = .undecided
                queuedStepCount = 0
            }
            return .reachedEdge(direction: dir)
        }

        let shouldContinue = (nextIntent == .up || nextIntent == .down)
        return .completed(direction: dir, actualDeltaY: 0, shouldContinue: shouldContinue)
    }

    private func finishCurrentStepWithoutMotion(at timestamp: Double) -> ScrollStepCompletion {
        let dir = activeDirection
        isStepInFlight = false

        let nextIntent = nextPendingDirection
        // 若在等待旧方向超时的过程中用户已经改按反方向，立即放弃旧方向探测并衔接新方向，绝不吞掉新按键
        if nextIntent != .undecided && nextIntent != dir {
            anchorProbeRemaining = 0
            hasAutoProbedForCurrentEdge = false
            return .completed(direction: dir, actualDeltaY: 0, shouldContinue: true)
        }

        // 1. 尚未锁定有效滚动容器坐标：顺序探测选区内其余候选点
        if lockedAnchorIndex == nil && currentAnchorIndex + 1 < Self.candidateAnchors.count {
            currentAnchorIndex += 1
            let retryCmd = issueStep(direction: dir, at: timestamp, isAnchorRetry: true)
            return .retryWithNextAnchor(retryCmd)
        }

        // 2. 已锁定锚点但突遇无位移（如滚到内嵌不可滚代码块或短暂渲染卡顿）：
        //    若启用了自动备用打点确认，先尝试指定数量的分散备用打点，避免误报触底打断长按。
        if lockedAnchorIndex != nil,
           anchorProbeRemaining == 0,
           !hasAutoProbedForCurrentEdge,
           lockedAnchorEdgeConfirmProbes > 0 {
            hasAutoProbedForCurrentEdge = true
            anchorProbeRemaining = lockedAnchorEdgeConfirmProbes
        }

        // 3. 脱困探测：按环形顺序轮询剩余候选点（手动重试时包含原锁定锚点以兼容懒加载恢复）
        if anchorProbeRemaining > 0 {
            anchorProbeRemaining -= 1
            currentAnchorIndex = (currentAnchorIndex + 1) % Self.candidateAnchors.count
            let retryCmd = issueStep(direction: dir, at: timestamp, isAnchorRetry: true)
            return .retryWithNextAnchor(retryCmd)
        }

        if let lockedIdx = lockedAnchorIndex {
            currentAnchorIndex = lockedIdx
        } else {
            currentAnchorIndex = 0
        }

        hasAutoProbedForCurrentEdge = false
        unmatchedAnchorProbeCount = 0
        lastEdgeDirection = dir

        // 触顶或触底：立即松开当前方向连发状态并清空同向排队单点，通知 UI 温和提示
        if isHoldingDirection == dir {
            isHoldingDirection = .undecided
        }
        if queuedStepDirection == dir {
            queuedStepDirection = .undecided
            queuedStepCount = 0
        }
        return .reachedEdge(direction: dir)
    }

    private var nextPendingDirection: ScrollDirection {
        if isHoldingDirection != .undecided {
            return isHoldingDirection
        }
        return queuedStepCount > 0 ? queuedStepDirection : .undecided
    }
}

/// 步进工具条 `↑`/`↓` 按钮的会话级事件拦截状态机（脱离 AppKit 以便单元测试）：
/// 在 `CGEventTap` 层吞掉落在 `↑`/`↓` 按钮内的左键按下/拖动/松手，
/// 按下即开始（短按单步 / 长按连续）、按住期间全程吞噬拖拽、松手即停，不向悬浮面板或目标网页投递点击。
public struct ScrollStepButtonClickTracker: Equatable, Sendable {
    public struct MouseDownResult: Equatable, Sendable {
        public let shouldSwallow: Bool
        public let pressStartDirection: ScrollDirection?
        public let pressedHighlight: ScrollDirection?

        public init(shouldSwallow: Bool, pressStartDirection: ScrollDirection?, pressedHighlight: ScrollDirection?) {
            self.shouldSwallow = shouldSwallow
            self.pressStartDirection = pressStartDirection
            self.pressedHighlight = pressedHighlight
        }
    }

    public struct MouseDragResult: Equatable, Sendable {
        public let shouldSwallow: Bool

        public init(shouldSwallow: Bool) {
            self.shouldSwallow = shouldSwallow
        }
    }

    public struct MouseUpResult: Equatable, Sendable {
        public let shouldSwallow: Bool
        public let pressEndDirection: ScrollDirection?
        public let pressedHighlight: ScrollDirection?

        public init(shouldSwallow: Bool, pressEndDirection: ScrollDirection?, pressedHighlight: ScrollDirection?) {
            self.shouldSwallow = shouldSwallow
            self.pressEndDirection = pressEndDirection
            self.pressedHighlight = pressedHighlight
        }
    }

    public struct CancelResult: Equatable, Sendable {
        public let pressEndDirection: ScrollDirection?
        public let pressedHighlight: ScrollDirection?

        public init(pressEndDirection: ScrollDirection?, pressedHighlight: ScrollDirection?) {
            self.pressEndDirection = pressEndDirection
            self.pressedHighlight = pressedHighlight
        }
    }

    public let upButtonRect: CGRect
    public let downButtonRect: CGRect
    public private(set) var isEnabled: Bool = true
    public private(set) var isPaused: Bool = false
    public var isSwallowingPress: Bool { isSwallowingSequence }

    private var activeDirection: ScrollDirection = .undecided
    private var isSwallowingSequence: Bool = false
    private var highlightedDirection: ScrollDirection = .undecided

    public init(upButtonRect: CGRect, downButtonRect: CGRect) {
        self.upButtonRect = upButtonRect
        self.downButtonRect = downButtonRect
    }

    public func containsStepButton(at location: CGPoint) -> Bool {
        hitDirection(at: location) != .undecided
    }

    public mutating func setEnabled(_ enabled: Bool) -> CancelResult {
        isEnabled = enabled
        return enabled ? CancelResult(pressEndDirection: nil, pressedHighlight: nil) : cancelActivePress(keepSwallowingUntilMouseUp: true)
    }

    public mutating func setPaused(_ paused: Bool) -> CancelResult {
        isPaused = paused
        return paused ? cancelActivePress(keepSwallowingUntilMouseUp: true) : CancelResult(pressEndDirection: nil, pressedHighlight: nil)
    }

    /// 事件 Tap 被系统超时或用户输入临时禁用时调用：彻底清空状态，不吞掉后续可能无配对的松手。
    public mutating func resetForTapDisabled() -> CancelResult {
        cancelActivePress(keepSwallowingUntilMouseUp: false)
    }

    public mutating func handleMouseDown(at location: CGPoint) -> MouseDownResult {
        guard isEnabled, !isPaused else {
            return MouseDownResult(shouldSwallow: false, pressStartDirection: nil, pressedHighlight: nil)
        }
        let dir = hitDirection(at: location)
        guard dir == .up || dir == .down else {
            return MouseDownResult(shouldSwallow: false, pressStartDirection: nil, pressedHighlight: nil)
        }
        activeDirection = dir
        isSwallowingSequence = true
        highlightedDirection = dir
        return MouseDownResult(shouldSwallow: true, pressStartDirection: dir, pressedHighlight: dir)
    }

    public mutating func handleMouseDragged(at location: CGPoint) -> MouseDragResult {
        MouseDragResult(shouldSwallow: isSwallowingSequence)
    }

    public mutating func handleMouseUp(at location: CGPoint) -> MouseUpResult {
        guard isSwallowingSequence else {
            return MouseUpResult(shouldSwallow: false, pressEndDirection: nil, pressedHighlight: nil)
        }
        let dir = activeDirection
        let hadHighlight = highlightedDirection != .undecided
        activeDirection = .undecided
        isSwallowingSequence = false
        highlightedDirection = .undecided
        let endDir: ScrollDirection? = (dir == .up || dir == .down) ? dir : nil
        return MouseUpResult(
            shouldSwallow: true,
            pressEndDirection: endDir,
            pressedHighlight: hadHighlight ? .undecided : nil
        )
    }

    private mutating func cancelActivePress(keepSwallowingUntilMouseUp: Bool) -> CancelResult {
        let dir = activeDirection
        activeDirection = .undecided
        if !keepSwallowingUntilMouseUp {
            isSwallowingSequence = false
        }
        let hadHighlight = highlightedDirection != .undecided
        highlightedDirection = .undecided
        return CancelResult(
            pressEndDirection: (dir == .up || dir == .down) ? dir : nil,
            pressedHighlight: hadHighlight ? .undecided : nil
        )
    }

    private func hitDirection(at location: CGPoint) -> ScrollDirection {
        if !upButtonRect.isEmpty && upButtonRect.contains(location) {
            return .up
        }
        if !downButtonRect.isEmpty && downButtonRect.contains(location) {
            return .down
        }
        return .undecided
    }
}
