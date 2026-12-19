import Foundation

/// 经实时运动追踪定位完成的单帧输出（可直接送入异步拼接队列）。
public struct ScrollTrackedFrameOutput {
    public let frameID: UInt64
    public let timestamp: Double
    public let estimatedY: Int
    public let confidence: Float
    public let features: ScrollFrameFeatures
    public let pixels: ScrollFramePixels
    public let wasRecovered: Bool
}

/// 单步实时运动追踪结果（完全独立于最终高清拼接状态）。
public struct ScrollTrackStepResult {
    public let state: ScrollTrackingState
    public let viewportY: Int
    public let isInitializedFrame: Bool
    public let isUnchanged: Bool
    public let signedDeltaY: Int?
    public let resolvedFrames: [ScrollTrackedFrameOutput]
    public let usedMultiFrameRecovery: Bool
    public let usedKeyframeRelocalization: Bool
    public let confirmedNewGap: Bool
    public let activeBandHeight: Int?
    public let hasLocalVisualChange: Bool

    public init(state: ScrollTrackingState,
                viewportY: Int,
                isInitializedFrame: Bool,
                isUnchanged: Bool,
                signedDeltaY: Int?,
                resolvedFrames: [ScrollTrackedFrameOutput],
                usedMultiFrameRecovery: Bool,
                usedKeyframeRelocalization: Bool,
                confirmedNewGap: Bool,
                activeBandHeight: Int? = nil,
                hasLocalVisualChange: Bool = false) {
        self.state = state
        self.viewportY = viewportY
        self.isInitializedFrame = isInitializedFrame
        self.isUnchanged = isUnchanged
        self.signedDeltaY = signedDeltaY
        self.resolvedFrames = resolvedFrames
        self.usedMultiFrameRecovery = usedMultiFrameRecovery
        self.usedKeyframeRelocalization = usedKeyframeRelocalization
        self.confirmedNewGap = confirmedNewGap
        self.activeBandHeight = activeBandHeight
        self.hasLocalVisualChange = hasLocalVisualChange
    }
}

/// 独立的实时运动追踪与多帧交叉验证引擎。
public final class ScrollMotionTracker {
    private struct TrackedNode {
        let frameID: UInt64
        let timestamp: Double
        let y: Int
        let features: ScrollFrameFeatures
        let confidence: Float
    }

    private struct PendingNode {
        let frameID: UInt64
        let timestamp: Double
        let features: ScrollFrameFeatures
        let pixels: ScrollFramePixels?
        let islandID: UInt64
        let islandOffsetY: Int
    }

    private struct HistoricalKeyframe {
        let y: Int
        let features: ScrollFrameFeatures
    }

    private let matcher = ScrollFrameMatcher()
    private let maxRecentFrames: Int
    private let maxPendingFrames: Int
    private let maxKeyframes: Int
    private let gapConfirmSeconds: Double
    private let gapConfirmFrames: Int

    public private(set) var isInitialized = false
    public private(set) var frameWidth = 0
    public private(set) var frameHeight = 0
    public private(set) var viewportY = 0
    public private(set) var state: ScrollTrackingState = .idle
    public private(set) var lastKnownMotionDirection: ScrollDirection = .undecided

    private var recentFrames: [TrackedNode] = []
    private var pendingFrames: [PendingNode] = []
    private var keyframes: [HistoricalKeyframe] = []

    private var lastTrackedTimestamp: Double = 0
    private var lastObservedFeatures: ScrollFrameFeatures?

    private var consecutiveMismatchFrames: Int = 0
    private var mismatchStartTimestamp: Double?
    private var hasReportedCurrentGap: Bool = false
    private var nextIslandID: UInt64 = 1

    public init(maxRecentFrames: Int = 16,
                maxPendingFrames: Int = 10,
                maxKeyframes: Int = 128,
                gapConfirmSeconds: Double = 0.55,
                gapConfirmFrames: Int = 8) {
        self.maxRecentFrames = max(4, maxRecentFrames)
        self.maxPendingFrames = max(3, maxPendingFrames)
        self.maxKeyframes = max(16, maxKeyframes)
        self.gapConfirmSeconds = max(0.15, gapConfirmSeconds)
        self.gapConfirmFrames = max(3, gapConfirmFrames)
    }

    /// 被画布拒绝的位置不能继续当作绝对坐标。只修正仍在该侧的视口，避免延迟反馈拉回已回滚视口。
    public func applyEdgeFeedback(_ feedback: ScrollEdgeFeedback) {
        let edgeY = feedback.edgeY
        let features = feedback.features
        guard isInitialized, features.width == frameWidth, features.height == frameHeight else { return }
        func beyond(_ y: Int) -> Bool { feedback.direction == .up ? y < edgeY : y > edgeY }
        let rejected = feedback.rejectedJob != nil
        let needsCorrection = feedback.estimatedY != edgeY && viewportY == feedback.estimatedY
            && recentFrames.last?.features.luma == features.luma
        if rejected ? beyond(viewportY) : needsCorrection {
            if let job = feedback.rejectedJob, recentFrames.last?.frameID == job.frameID, pendingFrames.isEmpty {
                recordPendingFrame(frameID: job.frameID, timestamp: job.timestamp,
                                   features: job.features, pixels: job.pixels)
            }
            recentFrames.removeAll { beyond($0.y) || $0.y == feedback.estimatedY }
            keyframes.removeAll { beyond($0.y) || $0.y == feedback.estimatedY }
            recentFrames.append(TrackedNode(frameID: 0, timestamp: lastTrackedTimestamp,
                                            y: edgeY, features: features, confidence: 1))
            viewportY = edgeY
            lastObservedFeatures = features
            state = rejected ? .temporarilyLost : .relocalized
        }
        recordKeyframeIfNeeded(y: edgeY, features: features)
    }

    /// 处理新到达的一帧（由追踪线程串行调用）。
    public func process(frameID: UInt64,
                        timestamp: Double,
                        features: ScrollFrameFeatures,
                        makePixels: () -> ScrollFramePixels?,
                        preferredDirection: ScrollDirection = .undecided) -> ScrollTrackStepResult {
        if !isInitialized {
            guard let initialPixels = makePixels() else {
                return ScrollTrackStepResult(
                    state: .idle, viewportY: 0, isInitializedFrame: false, isUnchanged: false,
                    signedDeltaY: nil, resolvedFrames: [], usedMultiFrameRecovery: false,
                    usedKeyframeRelocalization: false, confirmedNewGap: false
                )
            }
            isInitialized = true
            frameWidth = features.width
            frameHeight = features.height
            viewportY = 0
            state = .tracking
            lastTrackedTimestamp = timestamp
            lastObservedFeatures = features
            recentFrames = [TrackedNode(frameID: frameID, timestamp: timestamp, y: 0, features: features, confidence: 1.0)]
            keyframes = [HistoricalKeyframe(y: 0, features: features)]

            let output = ScrollTrackedFrameOutput(
                frameID: frameID, timestamp: timestamp, estimatedY: 0, confidence: 1.0,
                features: features, pixels: initialPixels, wasRecovered: false
            )
            return ScrollTrackStepResult(
                state: .tracking, viewportY: 0, isInitializedFrame: true, isUnchanged: false,
                signedDeltaY: 0, resolvedFrames: [output], usedMultiFrameRecovery: false,
                usedKeyframeRelocalization: false, confirmedNewGap: false
            )
        }

        guard features.width == frameWidth, features.height == frameHeight else {
            return makeUnmatchedResult(timestamp: timestamp, preferredDirection: preferredDirection)
        }

        if let lastObs = lastObservedFeatures,
           ScrollFrameMatcher.isNearlyIdenticalByFingerprint(lastObs, features),
           (lastObs.luma == features.luma || matcher.isStationaryWithLocalNoise(prev: lastObs, curr: features)) {
            return ScrollTrackStepResult(
                state: state, viewportY: viewportY, isInitializedFrame: false, isUnchanged: true,
                signedDeltaY: 0, resolvedFrames: [], usedMultiFrameRecovery: false,
                usedKeyframeRelocalization: false, confirmedNewGap: false
            )
        }
        lastObservedFeatures = features

        let preferredDir = preferredDirection != .undecided ? preferredDirection : lastKnownMotionDirection

        // 1. 主路径：相邻帧运动追踪
        if let prevNode = recentFrames.last {
            switch matcher.matchPair(prev: prevNode.features, curr: features, preferredDirection: preferredDir) {
            case .unchanged(let hasLocalChange):
                if !pendingFrames.isEmpty {
                    pendingFrames.removeAll(keepingCapacity: true)
                    resetMismatchState()
                    state = .relocalized
                }
                return ScrollTrackStepResult(
                    state: state, viewportY: viewportY, isInitializedFrame: false, isUnchanged: true,
                    signedDeltaY: 0, resolvedFrames: [], usedMultiFrameRecovery: false,
                    usedKeyframeRelocalization: false, confirmedNewGap: false,
                    hasLocalVisualChange: hasLocalChange
                )
            case .matched(let match):
                let wasLost = !pendingFrames.isEmpty || consecutiveMismatchFrames > 0
                let calibratedY = calibratePosition(rawY: prevNode.y + match.signedDeltaY, currFeatures: features, primaryMatch: match)
                return finalizeLocalizedFrame(
                    frameID: frameID, timestamp: timestamp, y: calibratedY, confidence: match.confidence,
                    features: features, makePixels: makePixels, wasMultiFrameRecovery: wasLost,
                    wasKeyframeRelocalization: false, activeBandHeight: match.activeBottom - match.activeTop
                )
            case .unmatched:
                break
            }
        }

        // 2. 跨帧抢救：跳过失败的最近帧，尝试连接前 2..4 帧
        if recentFrames.count >= 2 {
            let candidates = recentFrames.dropLast().suffix(3).reversed()
            var bestRescue: (node: TrackedNode, match: ScrollMotionMatch?)?
            var bestScore: Float = -1
            for olderNode in candidates {
                switch matcher.matchPair(prev: olderNode.features, curr: features, preferredDirection: preferredDir) {
                case .unchanged:
                    bestRescue = (olderNode, nil)
                    bestScore = 2.0
                case .matched(let match):
                    guard match.trimmedMAD <= 5.0 && match.inlierRatio >= 0.68 else { continue }
                    if match.confidence > bestScore {
                        bestScore = match.confidence
                        bestRescue = (olderNode, match)
                    }
                case .unmatched:
                    continue
                }
                if bestScore >= 0.92 { break }
            }
            if let rescue = bestRescue {
                if let match = rescue.match {
                    let calibratedY = calibratePosition(rawY: rescue.node.y + match.signedDeltaY, currFeatures: features, primaryMatch: match)
                    return finalizeLocalizedFrame(
                        frameID: frameID, timestamp: timestamp, y: calibratedY, confidence: match.confidence,
                        features: features, makePixels: makePixels, wasMultiFrameRecovery: true,
                        wasKeyframeRelocalization: false, activeBandHeight: match.activeBottom - match.activeTop
                    )
                }
                return finalizeLocalizedFrame(
                    frameID: frameID, timestamp: timestamp, y: rescue.node.y, confidence: 0.98,
                    features: features, makePixels: makePixels, wasMultiFrameRecovery: true,
                    wasKeyframeRelocalization: false
                )
            }
        }

        // 3. 历史关键帧重定位
        if let relocalized = tryRelocalizeAgainstKeyframes(curr: features) {
            return finalizeLocalizedFrame(
                frameID: frameID, timestamp: timestamp, y: relocalized.y, confidence: relocalized.confidence,
                features: features, makePixels: makePixels, wasMultiFrameRecovery: false,
                wasKeyframeRelocalization: true
            )
        }

        // 4. 暂存待确认帧并维护孤岛链
        recordPendingFrame(frameID: frameID, timestamp: timestamp, features: features, pixels: makePixels())
        return makeUnmatchedResult(timestamp: timestamp, preferredDirection: preferredDirection)
    }

    public func reset() {
        isInitialized = false
        frameWidth = 0
        frameHeight = 0
        viewportY = 0
        state = .idle
        lastKnownMotionDirection = .undecided
        recentFrames.removeAll(keepingCapacity: false)
        pendingFrames.removeAll(keepingCapacity: false)
        keyframes.removeAll(keepingCapacity: false)
        lastTrackedTimestamp = 0
        lastObservedFeatures = nil
        resetMismatchState()
    }

    // MARK: - 坐标校准、多帧回填与孤岛管理

    private func calibratePosition(rawY: Int,
                                   currFeatures: ScrollFrameFeatures,
                                   primaryMatch: ScrollMotionMatch) -> Int {
        var bestY = rawY
        if recentFrames.count >= 2 {
            let maxOverlapDist = max(24, frameHeight - max(36, frameHeight / 6))
            for earlier in recentFrames.dropLast().suffix(3).reversed() {
                let expectedSigned = bestY - earlier.y
                guard abs(expectedSigned) <= maxOverlapDist, abs(expectedSigned) >= 2 else { continue }
                if let crossMatch = matcher.verifyLocalShift(
                    prev: earlier.features, curr: currFeatures, aroundSignedDy: expectedSigned, radius: 3
                ), crossMatch.trimmedMAD <= primaryMatch.trimmedMAD + 1.0 {
                    bestY = earlier.y + crossMatch.signedDeltaY
                }
                break
            }
        }

        let maxKfDist = max(24, (frameHeight * 3) / 5)
        if let nearestKf = keyframes
            .filter({ abs(bestY - $0.y) <= maxKfDist })
            .min(by: { abs(bestY - $0.y) < abs(bestY - $1.y) }) {
            let expectedFromKf = bestY - nearestKf.y
            if let kfMatch = matcher.verifyLocalShift(
                prev: nearestKf.features, curr: currFeatures, aroundSignedDy: expectedFromKf, radius: 4
            ), kfMatch.trimmedMAD <= 3.5 && kfMatch.inlierRatio >= 0.78 {
                bestY = nearestKf.y + kfMatch.signedDeltaY
            }
        }
        return bestY
    }

    private func finalizeLocalizedFrame(frameID: UInt64,
                                        timestamp: Double,
                                        y: Int,
                                        confidence: Float,
                                        features: ScrollFrameFeatures,
                                        makePixels: () -> ScrollFramePixels?,
                                        wasMultiFrameRecovery: Bool,
                                        wasKeyframeRelocalization: Bool,
                                        activeBandHeight: Int? = nil) -> ScrollTrackStepResult {
        let prevY = viewportY
        let signedDelta = y - prevY
        if abs(signedDelta) >= 2 {
            lastKnownMotionDirection = signedDelta > 0 ? .down : .up
        }

        var recoveredOutputs: [ScrollTrackedFrameOutput] = []
        var recoveredFromPending = false
        if !pendingFrames.isEmpty {
            recoveredOutputs = recoverPendingIsland(anchoredTo: features, atY: y)
            recoveredFromPending = !recoveredOutputs.isEmpty
            pendingFrames.removeAll(keepingCapacity: true)
        }

        let hadMismatch = consecutiveMismatchFrames > 0
        resetMismatchState()

        viewportY = y
        lastTrackedTimestamp = timestamp
        let newState: ScrollTrackingState = (wasMultiFrameRecovery || wasKeyframeRelocalization || hadMismatch)
            ? .relocalized
            : .tracking
        state = newState

        recentFrames.append(TrackedNode(frameID: frameID, timestamp: timestamp, y: y, features: features, confidence: confidence))
        if recentFrames.count > maxRecentFrames {
            recentFrames.removeFirst(recentFrames.count - maxRecentFrames)
        }
        recordKeyframeIfNeeded(y: y, features: features)

        var outputs = recoveredOutputs
        if let pixels = makePixels() {
            outputs.append(ScrollTrackedFrameOutput(
                frameID: frameID, timestamp: timestamp, estimatedY: y, confidence: confidence,
                features: features, pixels: pixels,
                wasRecovered: wasMultiFrameRecovery || wasKeyframeRelocalization
            ))
        }
        if recoveredFromPending {
            outputs.sort { abs($0.estimatedY - prevY) < abs($1.estimatedY - prevY) }
        }

        return ScrollTrackStepResult(
            state: newState, viewportY: y, isInitializedFrame: false, isUnchanged: false,
            signedDeltaY: signedDelta, resolvedFrames: outputs,
            usedMultiFrameRecovery: wasMultiFrameRecovery || recoveredFromPending,
            usedKeyframeRelocalization: wasKeyframeRelocalization,
            confirmedNewGap: false, activeBandHeight: activeBandHeight
        )
    }

    private func recoverPendingIsland(anchoredTo currFeatures: ScrollFrameFeatures, atY currY: Int) -> [ScrollTrackedFrameOutput] {
        guard let lastPending = pendingFrames.last else { return [] }
        let island = pendingFrames.filter { $0.islandID == lastPending.islandID }
        var endpoints = [lastPending]
        if let first = island.first, first.frameID != lastPending.frameID {
            endpoints.append(first)
        }
        var bridge: (rootY: Int, confidence: Float)?
        for node in endpoints {
            if case .matched(let match) = matcher.matchPair(prev: node.features, curr: currFeatures),
               match.confidence >= 0.55 {
                bridge = (currY - match.signedDeltaY - node.islandOffsetY, match.confidence)
                break
            }
        }
        guard let bridge else { return [] }

        var recovered: [ScrollTrackedFrameOutput] = []
        for node in island {
            let absY = bridge.rootY + node.islandOffsetY
            if let pixels = node.pixels {
                recovered.append(ScrollTrackedFrameOutput(
                    frameID: node.frameID, timestamp: node.timestamp, estimatedY: absY,
                    confidence: bridge.confidence, features: node.features, pixels: pixels, wasRecovered: true
                ))
            }
            recentFrames.append(TrackedNode(
                frameID: node.frameID, timestamp: node.timestamp, y: absY,
                features: node.features, confidence: bridge.confidence
            ))
            recordKeyframeIfNeeded(y: absY, features: node.features)
        }
        if recentFrames.count > maxRecentFrames {
            recentFrames.removeFirst(recentFrames.count - maxRecentFrames)
        }
        return recovered
    }

    private func recordPendingFrame(frameID: UInt64,
                                    timestamp: Double,
                                    features: ScrollFrameFeatures,
                                    pixels: ScrollFramePixels?) {
        var islandID = nextIslandID
        var offsetY = 0
        if let prevPending = pendingFrames.last {
            switch matcher.matchPair(prev: prevPending.features, curr: features) {
            case .unchanged:
                return
            case .matched(let m):
                islandID = prevPending.islandID
                offsetY = prevPending.islandOffsetY + m.signedDeltaY
            case .unmatched:
                nextIslandID += 1
                islandID = nextIslandID
            }
        } else {
            nextIslandID += 1
            islandID = nextIslandID
        }

        pendingFrames.append(PendingNode(
            frameID: frameID, timestamp: timestamp, features: features,
            pixels: pixels, islandID: islandID, islandOffsetY: offsetY
        ))
        if pendingFrames.count > maxPendingFrames {
            pendingFrames.removeFirst(pendingFrames.count - maxPendingFrames)
        }
    }

    private func tryRelocalizeAgainstKeyframes(curr: ScrollFrameFeatures) -> (y: Int, confidence: Float)? {
        guard !keyframes.isEmpty else { return nil }
        var ranked: [(kf: HistoricalKeyframe, mad: Float, signedDy: Int)] = []
        ranked.reserveCapacity(keyframes.count)
        for kf in keyframes {
            if let score = matcher.quickKeyframeRowMeanScore(anchor: kf.features, curr: curr),
               score.mad < 18.0 {
                ranked.append((kf, score.mad, score.signedDy))
            }
        }
        guard !ranked.isEmpty else { return nil }
        ranked.sort { $0.mad < $1.mad }

        let verifyRadius = max(4, curr.pyrScaleY + 2)
        for item in ranked.prefix(6) {
            if let verified = matcher.verifyLocalShift(
                prev: item.kf.features, curr: curr, aroundSignedDy: item.signedDy, radius: verifyRadius
            ), verified.trimmedMAD <= 4.5 && verified.inlierRatio >= 0.72 {
                return (item.kf.y + verified.signedDeltaY, verified.confidence)
            }
        }
        return nil
    }

    private func recordKeyframeIfNeeded(y: Int, features: ScrollFrameFeatures) {
        let spacing = max(80, frameHeight / 4)
        if keyframes.contains(where: { abs($0.y - y) < spacing }) {
            return
        }
        keyframes.append(HistoricalKeyframe(y: y, features: features))
        if keyframes.count > maxKeyframes {
            keyframes.sort { $0.y < $1.y }
            var victimIndex = 1
            var minGap = Int.max
            for i in 1..<(keyframes.count - 1) {
                let gap = keyframes[i + 1].y - keyframes[i - 1].y
                if gap < minGap {
                    minGap = gap
                    victimIndex = i
                }
            }
            keyframes.remove(at: victimIndex)
        }
    }

    private func makeUnmatchedResult(timestamp: Double, preferredDirection: ScrollDirection) -> ScrollTrackStepResult {
        if mismatchStartTimestamp == nil {
            mismatchStartTimestamp = timestamp
        }
        consecutiveMismatchFrames += 1
        let elapsedSeconds = max(0, timestamp - (mismatchStartTimestamp ?? timestamp))

        var confirmedNewGap = false
        let newState: ScrollTrackingState
        if consecutiveMismatchFrames >= gapConfirmFrames && elapsedSeconds >= gapConfirmSeconds {
            newState = .gapConfirmed(recoveryDirection: inferRecoveryDirection(preferredDirection: preferredDirection))
            if !hasReportedCurrentGap {
                hasReportedCurrentGap = true
                confirmedNewGap = true
            }
        } else {
            newState = .temporarilyLost
        }
        state = newState

        return ScrollTrackStepResult(
            state: newState, viewportY: viewportY, isInitializedFrame: false, isUnchanged: false,
            signedDeltaY: nil, resolvedFrames: [], usedMultiFrameRecovery: false,
            usedKeyframeRelocalization: false, confirmedNewGap: confirmedNewGap
        )
    }

    private func inferRecoveryDirection(preferredDirection: ScrollDirection) -> ScrollDirection {
        if let last = pendingFrames.last,
           let first = pendingFrames.first(where: { $0.islandID == last.islandID }),
           abs(last.islandOffsetY - first.islandOffsetY) >= 12 {
            return (last.islandOffsetY - first.islandOffsetY) > 0 ? .up : .down
        }
        if lastKnownMotionDirection == .down { return .up }
        if lastKnownMotionDirection == .up { return .down }
        if preferredDirection == .down { return .up }
        if preferredDirection == .up { return .down }
        return .undecided
    }

    private func resetMismatchState() {
        consecutiveMismatchFrames = 0
        mismatchStartTimestamp = nil
        hasReportedCurrentGap = false
    }
}
