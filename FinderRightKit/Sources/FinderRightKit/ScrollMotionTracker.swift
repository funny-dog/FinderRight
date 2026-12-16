import Accelerate
import Foundation

/// 两帧垂直运动对齐结果（`signedDeltaY > 0` 表示视口向下移动 / 文档坐标增加；`< 0` 表示向上移动）。
public struct ScrollMotionMatch: Equatable, Sendable {
    public let signedDeltaY: Int
    public let trimmedMAD: Float
    public let inlierRatio: Float
    public let inlierCount: Int
    public let bestRunCount: Int
    public let bestRunSpan: Int
    public let bestRunMAD: Float
    public let confidence: Float
    public let activeTop: Int
    public let activeBottom: Int
    public let movingCols: [Int]
}

/// 无状态的双帧垂直位移匹配器（仅内部复用临时 scratch 缓冲，无业务状态），
/// 同时服务于实时运动追踪层与异步高精度拼接层，避免重复实现。
final class ScrollFrameMatcher {
    struct MatchEvaluation {
        let trimmedMAD: Float
        let inlierRatio: Float
        let inlierCount: Int
        let bestRunCount: Int
        let bestRunSpan: Int
        let bestRunTexturedCount: Int
        let bestRunMeanRange: Float
        let bestRunMAD: Float
    }

    enum PairMatchResult {
        case unchanged(hasLocalChange: Bool)
        case unmatched
        case matched(ScrollMotionMatch)
    }

    private struct PairAnalysis {
        let prevFeat: ScrollFrameFeatures
        let currFeat: ScrollFrameFeatures
        let exactVoteShift: (signedDy: Int, eval: MatchEvaluation)?
        let voteCandidateDys: [Int]
        let movingCols: [Int]
        let movingPyrCols: [Int]
        let prevInfo: [Bool]
        let currInfo: [Bool]
        let prevPyrInfo: [Bool]
        let currPyrInfo: [Bool]
        let prevPyrShiftedInfo: [Bool]
        let currPyrShiftedInfo: [Bool]
        let topStatic: Int
        let bottomStatic: Int
        let activeTop: Int
        let activeBottom: Int
        let activeH: Int
        let maxDy: Int
        let changedRowCount: Int
        let canFallbackActiveBand: Bool
        let primaryCtx: (fineRowStep: Int, sparse: Bool, zeroMeanMAD: Float)
        let zeroShiftEval: MatchEvaluation?
    }

    private enum PairAnalysisResult {
        case unchanged(hasLocalChange: Bool)
        case unusableBand
        case ready(PairAnalysis)
    }

    private var diffScratch: [Float] = []
    private var absScratch: [Float] = []
    private var selectedRowsScratch: [Int] = []
    private var rowErrorsScratch: [Float] = []

    /// 极轻量粗指纹判静：若两帧 64 个均匀采样点几乎一致，快速提示无变化，再结合需要进一步核对。
    static func isNearlyIdenticalByFingerprint(_ a: ScrollFrameFeatures, _ b: ScrollFrameFeatures) -> Bool {
        guard a.width == b.width, a.height == b.height,
              a.quickFingerprint.count == b.quickFingerprint.count else { return false }
        var maxDiff: Float = 0
        var sumDiff: Float = 0
        for i in 0..<a.quickFingerprint.count {
            let d = abs(a.quickFingerprint[i] - b.quickFingerprint[i])
            if d > maxDiff { maxDiff = d }
            sumDiff += d
        }
        return maxDiff < 1.2 && (sumDiff / Float(a.quickFingerprint.count)) < 0.25
    }

    /// 轻量判静辅助：当两帧粗指纹已接近但存在闪烁光标/淡出滚动条/微悬停变动时，
    /// 用 `dy == 0` 对纹理行做修剪验证并核对 `±1..2px` 不更优，避免静止画面被误当失配反复全搜。
    func isStationaryWithLocalNoise(prev: ScrollFrameFeatures, curr: ScrollFrameFeatures) -> Bool {
        guard prev.width == curr.width, prev.height == curr.height else { return false }
        ensureScratchCapacity(sampleWidth: curr.sampleWidth, height: curr.height)
        let h = curr.height
        let sw = curr.sampleWidth
        let fullCols = Array(0..<sw)
        let step = h <= 900 ? 1 : 2
        guard let eval0 = evaluateFineShift(
            dy: 0,
            prev: prev,
            curr: curr,
            prevInfo: prev.isInformative,
            currInfo: curr.isInformative,
            columns: fullCols,
            yRange: 0..<h,
            rowStep: step,
            allowUniformFallback: true
        ) else { return false }
        guard eval0.trimmedMAD <= 0.8, eval0.inlierRatio >= 0.88, eval0.inlierCount >= 12 else {
            return false
        }
        guard isTexturedStationaryAtZero(
            prev: prev,
            curr: curr,
            columns: fullCols,
            yRange: 0..<h,
            rowStep: step,
            minInlierRatio: 0.85
        ) else {
            return false
        }
        return !hasBetterMicroShift(
            zeroEval: eval0,
            prev: prev,
            curr: curr,
            prevInfo: prev.isInformative,
            currInfo: curr.isInformative,
            columns: fullCols,
            bandTop: 0,
            bandBottom: h,
            rowStep: step,
            allowUniformFallback: true
        )
    }

    /// 仅对真实有横向纹理或垂直边界跳变的行校验 `dy == 0` 静止比例，
    /// 避免大面积纯色卡片/深色代码块因亮度偏离中位数占满 `isInformative` 而误将真实滚动吞成静止帧。
    private func isTexturedStationaryAtZero(prev: ScrollFrameFeatures,
                                            curr: ScrollFrameFeatures,
                                            columns: [Int],
                                            yRange: Range<Int>,
                                            rowStep: Int,
                                            minInlierRatio: Float = 0.88) -> Bool {
        let step = max(1, rowStep)
        let sw = curr.sampleWidth
        let h = curr.height
        var total = 0
        var inliers = 0
        prev.luma.withUnsafeBufferPointer { prevPtr in
            curr.luma.withUnsafeBufferPointer { currPtr in
                guard let pBase = prevPtr.baseAddress, let cBase = currPtr.baseAddress else { return }
                var y = yRange.lowerBound
                while y < yRange.upperBound {
                    let prevVEdge = (y > 0 && abs(prev.rowMean[y] - prev.rowMean[y - 1]) > 1.5)
                        || (y + 1 < h && abs(prev.rowMean[y] - prev.rowMean[y + 1]) > 1.5)
                    let currVEdge = (y > 0 && abs(curr.rowMean[y] - curr.rowMean[y - 1]) > 1.5)
                        || (y + 1 < h && abs(curr.rowMean[y] - curr.rowMean[y + 1]) > 1.5)
                    if prev.rowGrad[y] > 1.5 || curr.rowGrad[y] > 1.5 || prevVEdge || currVEdge {
                        total += 1
                        let off = y * sw
                        let mad = rowMeanAbsoluteDifference(
                            prevBase: pBase,
                            currBase: cBase,
                            prevOffset: off,
                            currOffset: off,
                            sampleWidth: sw,
                            columns: columns
                        )
                        if mad < 8.0 {
                            inliers += 1
                        }
                    }
                    y += step
                }
            }
        }
        guard total >= 4 else { return true }
        return (Float(inliers) / Float(total)) >= minInlierRatio
    }

    /// 双向未检出垂直滚动且列掩码已缩窄时的全幅静止复核：
    /// 1. 优先检查全幅行级 `dy == 0` 内点比例；
    /// 2. 若高对比局部动效拉高了部分行的整行均值，但变化列本身只占少数（<= 45%）且全幅二维采样点绝大部分（>= 78%）未变化、
    ///    静止列上有足够真实纹理内容保持静止，仍判定为主文档静止（局部原地动效）而非整页脱节。
    private func isLocalizedStaticAtZero(prev: ScrollFrameFeatures,
                                         curr: ScrollFrameFeatures,
                                         movingCols: [Int],
                                         minZeroInliers: Int) -> Bool {
        let sw = curr.sampleWidth
        let h = curr.height
        let fullCols = Array(0..<sw)
        let fullStep = h <= 900 ? 1 : 2
        if let fullEval0 = evaluateFineShift(
            dy: 0,
            prev: prev,
            curr: curr,
            prevInfo: prev.isInformative,
            currInfo: curr.isInformative,
            columns: fullCols,
            yRange: 0..<h,
            rowStep: fullStep,
            allowUniformFallback: true
        ),
           fullEval0.trimmedMAD <= 2.5,
           fullEval0.inlierRatio >= 0.78,
           fullEval0.inlierCount >= minZeroInliers,
           isTexturedStationaryAtZero(
               prev: prev,
               curr: curr,
               columns: fullCols,
               yRange: 0..<h,
               rowStep: fullStep,
               minInlierRatio: 0.78
           ) {
            return true
        }

        // 仅当变化列占少数（<= 45%，即至少 55% 宽度列完全静止）时，才按二维像素静止占比判定为局部原地动效，
        // 避免把「窄固定侧边栏 + 宽主内容区大跳脱节」误判为静止。
        guard Float(movingCols.count) / Float(max(1, sw)) <= 0.45 else { return false }

        var movingMask = [Bool](repeating: false, count: sw)
        for col in movingCols where col >= 0 && col < sw {
            movingMask[col] = true
        }
        let staticCols = (0..<sw).filter { !movingMask[$0] }
        guard !staticCols.isEmpty else { return false }

        let rowStep = max(1, h / 180)
        var totalSamples = 0
        var staticSamples = 0
        prev.luma.withUnsafeBufferPointer { prevPtr in
            curr.luma.withUnsafeBufferPointer { currPtr in
                guard let pBase = prevPtr.baseAddress, let cBase = currPtr.baseAddress else { return }
                var y = 0
                while y < h {
                    let off = y * sw
                    for s in 0..<sw {
                        totalSamples += 1
                        if abs(pBase[off + s] - cBase[off + s]) < 8.0 {
                            staticSamples += 1
                        }
                    }
                    y += rowStep
                }
            }
        }
        guard totalSamples > 0, Float(staticSamples) / Float(totalSamples) >= 0.78 else {
            return false
        }
        return isTexturedStationaryAtZero(
            prev: prev,
            curr: curr,
            columns: staticCols,
            yRange: 0..<h,
            rowStep: fullStep,
            minInlierRatio: 0.88
        )
    }

    private func hasBetterMicroShift(zeroEval: MatchEvaluation,
                                     prev: ScrollFrameFeatures,
                                     curr: ScrollFrameFeatures,
                                     prevInfo: [Bool],
                                     currInfo: [Bool],
                                     columns: [Int],
                                     bandTop: Int,
                                     bandBottom: Int,
                                     rowStep: Int,
                                     allowUniformFallback: Bool) -> Bool {
        let bandH = bandBottom - bandTop
        guard bandH >= 10 else { return false }
        for microDy in [1, 2] where microDy < bandH - 4 {
            if let dEval = evaluateFineShift(
                dy: microDy,
                prev: prev,
                curr: curr,
                prevInfo: prevInfo,
                currInfo: currInfo,
                columns: columns,
                yRange: bandTop..<(bandBottom - microDy),
                rowStep: rowStep,
                allowUniformFallback: allowUniformFallback
            ), dEval.inlierRatio > zeroEval.inlierRatio + 0.02
                || (dEval.inlierRatio >= zeroEval.inlierRatio && dEval.trimmedMAD + 0.15 < zeroEval.trimmedMAD) {
                return true
            }
            if let uEval = evaluateFineShift(
                dy: microDy,
                prev: curr,
                curr: prev,
                prevInfo: currInfo,
                currInfo: prevInfo,
                columns: columns,
                yRange: bandTop..<(bandBottom - microDy),
                rowStep: rowStep,
                allowUniformFallback: allowUniformFallback
            ), uEval.inlierRatio > zeroEval.inlierRatio + 0.02
                || (uEval.inlierRatio >= zeroEval.inlierRatio && uEval.trimmedMAD + 0.15 < zeroEval.trimmedMAD) {
                return true
            }
        }
        return false
    }

    /// 双向匹配两帧之间的垂直相对位移（不预设单一滚动方向）。
    func matchPair(prev: ScrollFrameFeatures,
                   curr: ScrollFrameFeatures,
                   preferredDirection: ScrollDirection = .undecided,
                   expectedMagnitude: Int? = nil,
                   velocitySignedDelta: Int? = nil) -> PairMatchResult {
        guard prev.width == curr.width, prev.height == curr.height else { return .unmatched }
        ensureScratchCapacity(sampleWidth: curr.sampleWidth, height: curr.height)

        switch analyzePair(prev: prev, curr: curr) {
        case .unchanged(let hasLocalChange):
            return .unchanged(hasLocalChange: hasLocalChange)
        case .unusableBand:
            return .unmatched
        case .ready(let pair):
            let downPrior: Int? = {
                if let expectedMagnitude, expectedMagnitude >= 2 { return expectedMagnitude }
                if let vel = velocitySignedDelta, vel >= 2 { return vel }
                return nil
            }()
            let upPrior: Int? = {
                if let expectedMagnitude, expectedMagnitude >= 2 { return expectedMagnitude }
                if let vel = velocitySignedDelta, vel <= -2 { return -vel }
                return nil
            }()

            let downHit = searchPairWithFallback(pair, isDown: true, priorDy: downPrior)
            let upHit = searchPairWithFallback(pair, isDown: false, priorDy: upPrior)

            switch (downHit, upHit) {
            case (nil, nil):
                // 兜底静止确认：双向均未检出真实滚动，且 dy == 0 在大部分纹理行上高度一致
                // （典型场景：悬停卡片/内嵌子容器滚动/滚动条淡出/光标闪烁），判为主文档静止而非失配，
                // 同时标记显著局部变化供步进控制器及时换点避开内嵌子容器。
                let minZeroInliers = pair.primaryCtx.sparse ? 4 : 10
                if let eval0 = pair.zeroShiftEval,
                   eval0.trimmedMAD <= 2.5,
                   eval0.inlierRatio >= 0.75,
                   eval0.inlierCount >= minZeroInliers {
                    let notableLocalChange = pair.changedRowCount >= max(12, pair.activeH / 16)
                    return .unchanged(hasLocalChange: notableLocalChange)
                }
                // 当列掩码仅框住局部动画列（例如闪烁光标、加载动画、局部状态条、悬停卡片），
                // 双向均未检出有效垂直滚动时，复核全幅零位移静止度，避免把局部原地动效误判为整页脱节。
                if pair.movingCols.count < curr.sampleWidth,
                   isLocalizedStaticAtZero(prev: prev, curr: curr, movingCols: pair.movingCols, minZeroInliers: minZeroInliers) {
                    let notableLocalChange = pair.changedRowCount >= max(12, pair.activeH / 16)
                    return .unchanged(hasLocalChange: notableLocalChange)
                }
                return .unmatched
            case (let d?, nil):
                return .matched(makeMatch(signedDy: d.match.dy, eval: d.match.eval, top: d.top, bottom: d.bottom, movingCols: pair.movingCols))
            case (nil, let u?):
                return .matched(makeMatch(signedDy: -u.match.dy, eval: u.match.eval, top: u.top, bottom: u.bottom, movingCols: pair.movingCols))
            case (let d?, let u?):
                let chooseUp: Bool
                if Self.oppositeBeatsForward(forward: d.match.eval, opposite: u.match.eval) {
                    chooseUp = true
                } else if Self.oppositeBeatsForward(forward: u.match.eval, opposite: d.match.eval) {
                    chooseUp = false
                } else {
                    // 极近误差平局：参考预测方向 / 速度先验
                    if preferredDirection == .up {
                        chooseUp = true
                    } else if preferredDirection == .down {
                        chooseUp = false
                    } else if let vel = velocitySignedDelta, vel != 0 {
                        chooseUp = (vel < 0)
                    } else {
                        chooseUp = (u.match.eval.trimmedMAD + 0.25 < d.match.eval.trimmedMAD)
                    }
                }
                if chooseUp {
                    return .matched(makeMatch(signedDy: -u.match.dy, eval: u.match.eval, top: u.top, bottom: u.bottom, movingCols: pair.movingCols))
                }
                return .matched(makeMatch(signedDy: d.match.dy, eval: d.match.eval, top: d.top, bottom: d.bottom, movingCols: pair.movingCols))
            }
        }
    }

    /// 在已知估算位移 `aroundSignedDy` 附近 `±radius` 内做高精度 1px 局部对齐验证。
    /// 用于多帧交叉验证纠偏、关键帧防漂移校准以及异步拼接边缘高精度验证。
    func verifyLocalShift(prev: ScrollFrameFeatures,
                          curr: ScrollFrameFeatures,
                          aroundSignedDy: Int,
                          radius: Int = 6) -> ScrollMotionMatch? {
        guard prev.width == curr.width, prev.height == curr.height else { return nil }
        ensureScratchCapacity(sampleWidth: curr.sampleWidth, height: curr.height)

        let H = curr.height
        let sw = curr.sampleWidth
        var movingCols = ScrollFrameFeatures.detectMovingColumns(prev: prev, curr: curr)
        if movingCols.count < max(4, sw / 12) {
            movingCols = Array(0..<sw)
        }
        let hasColMask = movingCols.count < sw
        let prevInfo = hasColMask ? ScrollFrameFeatures.computeColumnMaskedInformativeness(features: prev, columns: movingCols) : prev.isInformative
        let currInfo = hasColMask ? ScrollFrameFeatures.computeColumnMaskedInformativeness(features: curr, columns: movingCols) : curr.isInformative

        let rowDiff = computeRowDifferences(prev: prev, curr: curr, columns: movingCols)
        let maxStaticBand = Int(Double(H) * 0.50)
        var topStatic = 0
        while topStatic < maxStaticBand && rowDiff[topStatic] < 2.0 { topStatic += 1 }
        var bottomStatic = 0
        while bottomStatic < maxStaticBand && rowDiff[H - 1 - bottomStatic] < 2.0 { bottomStatic += 1 }
        if H - topStatic - bottomStatic < max(36, Int(Double(H) * 0.12)) {
            topStatic = 0
            bottomStatic = 0
        }

        let activeTop = topStatic
        let activeBottom = H - bottomStatic
        let activeH = activeBottom - activeTop
        let minOverlap = max(20, min(28, Int(Double(activeH) * 0.10)))
        let maxAbsDy = max(0, activeH - minOverlap)

        // 若估算位移被静态粗检裁得过窄，放宽至全图安全区间
        let (bandTop, bandBottom, bandMaxDy): (Int, Int, Int)
        if abs(aroundSignedDy) <= maxAbsDy {
            (bandTop, bandBottom, bandMaxDy) = (activeTop, activeBottom, maxAbsDy)
        } else {
            let fbTop = min(topStatic, Int(Double(H) * 0.15))
            let fbBottom = H - min(bottomStatic, Int(Double(H) * 0.20))
            let fbH = max(0, fbBottom - fbTop)
            let fbMax = max(0, fbH - max(20, min(28, Int(Double(fbH) * 0.08))))
            guard abs(aroundSignedDy) <= fbMax + radius else { return nil }
            (bandTop, bandBottom, bandMaxDy) = (fbTop, fbBottom, fbMax)
        }

        let ctx = evaluateBandContext(
            prev: prev,
            curr: curr,
            prevInfo: prevInfo,
            currInfo: currInfo,
            columns: movingCols,
            bandTop: bandTop,
            bandBottom: bandBottom
        )

        let low = max(-bandMaxDy, aroundSignedDy - radius)
        let high = min(bandMaxDy, aroundSignedDy + radius)
        guard low <= high else { return nil }

        var bestSignedDy = aroundSignedDy
        var bestEval: MatchEvaluation?

        for signedDy in low...high {
            let absDy = abs(signedDy)
            let eval: MatchEvaluation?
            if signedDy >= 0 {
                eval = evaluateFineShift(
                    dy: absDy,
                    prev: prev,
                    curr: curr,
                    prevInfo: prevInfo,
                    currInfo: currInfo,
                    columns: movingCols,
                    yRange: bandTop..<(bandBottom - absDy),
                    rowStep: 1,
                    allowUniformFallback: ctx.sparse
                )
            } else {
                eval = evaluateFineShift(
                    dy: absDy,
                    prev: curr,
                    curr: prev,
                    prevInfo: currInfo,
                    currInfo: prevInfo,
                    columns: movingCols,
                    yRange: bandTop..<(bandBottom - absDy),
                    rowStep: 1,
                    allowUniformFallback: ctx.sparse
                )
            }
            guard let eval else { continue }
            if let existing = bestEval {
                let betterMAD = eval.trimmedMAD + 0.05 < existing.trimmedMAD
                let tiedMAD = abs(eval.trimmedMAD - existing.trimmedMAD) <= 0.05
                let betterInlier = tiedMAD && eval.inlierRatio > existing.inlierRatio + 0.005
                let tiedBothCloser = tiedMAD
                    && abs(eval.inlierRatio - existing.inlierRatio) <= 0.005
                    && abs(signedDy - aroundSignedDy) < abs(bestSignedDy - aroundSignedDy)
                if betterMAD || betterInlier || tiedBothCloser {
                    bestSignedDy = signedDy
                    bestEval = eval
                }
            } else {
                bestSignedDy = signedDy
                bestEval = eval
            }
        }

        guard let eval = bestEval else { return nil }
        let overlap = (bandBottom - bandTop) - abs(bestSignedDy)
        // 对于零位移校验直接按低误差通过；非零位移需通过严格验证（含多分带校验）
        if bestSignedDy == 0 {
            guard eval.trimmedMAD <= 3.5 && eval.inlierRatio >= 0.80 else { return nil }
        } else {
            let valid = Self.isEvaluationValid(eval, zeroMeanMAD: ctx.zeroMeanMAD, overlapHeight: overlap, fineRowStep: 1)
                || evaluateMultiBandConsensus(
                    dy: abs(bestSignedDy),
                    prev: bestSignedDy > 0 ? prev : curr,
                    curr: bestSignedDy > 0 ? curr : prev,
                    columns: movingCols,
                    bandTop: bandTop,
                    bandBottom: bandBottom,
                    zeroMeanMAD: ctx.zeroMeanMAD
                )
            if !valid {
                // 粘性卡片可能占据大半重叠区。只采纳与预测相符且已逐行验证的唯一正文位移。
                guard let hit = rowShiftVote(prev: prev, curr: curr, prevInfo: prevInfo, currInfo: currInfo,
                                             columns: movingCols, band: bandTop..<bandBottom).exactHit,
                      (low...high).contains(hit.signedDy) else { return nil }
                return makeMatch(signedDy: hit.signedDy, eval: hit.eval, top: bandTop, bottom: bandBottom, movingCols: movingCols)
            }
        }
        return makeMatch(signedDy: bestSignedDy, eval: eval, top: bandTop, bottom: bandBottom, movingCols: movingCols)
    }

    /// 计算精确重叠区的逐行误差曲线，用于接缝避让固定/半透明吸顶吸底栏。
    func computeExactRowErrors(dy: Int,
                               prev: ScrollFrameFeatures,
                               curr: ScrollFrameFeatures,
                               columns: [Int],
                               overlapHeight: Int) -> [Float] {
        guard overlapHeight > 0 else { return [] }
        ensureScratchCapacity(sampleWidth: curr.sampleWidth, height: curr.height)
        let sw = curr.sampleWidth
        var errors = [Float](repeating: 0, count: overlapHeight)

        prev.luma.withUnsafeBufferPointer { prevPtr in
            curr.luma.withUnsafeBufferPointer { currPtr in
                guard let pBase = prevPtr.baseAddress, let cBase = currPtr.baseAddress else { return }
                for y in 0..<overlapHeight {
                    errors[y] = rowMeanAbsoluteDifference(
                        prevBase: pBase,
                        currBase: cBase,
                        prevOffset: (y + dy) * sw,
                        currOffset: y * sw,
                        sampleWidth: sw,
                        columns: columns
                    )
                }
            }
        }
        return errors
    }

    /// 基于 1D 行均值向量的 vDSP 极速关键帧预筛（单个关键帧仅微秒级），返回最佳 `(score, signedDy)`。
    func quickKeyframeRowMeanScore(anchor: ScrollFrameFeatures,
                                   curr: ScrollFrameFeatures) -> (mad: Float, signedDy: Int)? {
        guard anchor.pyrHeight == curr.pyrHeight,
              anchor.pyrScaleY == curr.pyrScaleY,
              anchor.pyrHeight >= 6 else { return nil }
        let n = anchor.pyrHeight
        let maxShift = max(2, (n * 2) / 5)
        let minLen = max(6, n / 3)
        let scale = anchor.pyrScaleY
        if diffScratch.count < n {
            diffScratch = [Float](repeating: 0, count: n)
            absScratch = [Float](repeating: 0, count: n)
        }

        var bestMAD: Float = 255
        var bestSignedDy = 0

        let scan1D = { (currMean: [Float], currLen: Int, phaseOffset: Int) in
            guard currLen >= minLen else { return }
            anchor.pyrRowMean.withUnsafeBufferPointer { aPtr in
                currMean.withUnsafeBufferPointer { cPtr in
                    guard let aBase = aPtr.baseAddress, let cBase = cPtr.baseAddress else { return }
                    for pDy in -maxShift...maxShift {
                        let aStart = max(0, -pDy)
                        let aEnd = min(n, currLen - pDy)
                        let count = aEnd - aStart
                        guard count >= minLen else { continue }
                        let len = vDSP_Length(count)
                        vDSP_vsub(cBase.advanced(by: aStart + pDy), 1, aBase.advanced(by: aStart), 1, &self.diffScratch, 1, len)
                        vDSP_vabs(self.diffScratch, 1, &self.absScratch, 1, len)
                        var mean: Float = 0
                        vDSP_meanv(self.absScratch, 1, &mean, len)
                        if mean < bestMAD {
                            bestMAD = mean
                            bestSignedDy = -(phaseOffset + pDy * scale)
                        }
                    }
                }
            }
        }

        scan1D(curr.pyrRowMean, curr.pyrHeight, 0)
        if curr.pyrShiftedHeight >= minLen {
            scan1D(curr.pyrShiftedRowMean, curr.pyrShiftedHeight, curr.pyrPhaseOffset)
        }
        return bestMAD < 255 ? (bestMAD, bestSignedDy) : nil
    }

    // MARK: - 内部核心分析与搜索

    private func makeMatch(signedDy: Int,
                           eval: MatchEvaluation,
                           top: Int,
                           bottom: Int,
                           movingCols: [Int]) -> ScrollMotionMatch {
        let madScore = max(0, min(1, 1.0 - eval.trimmedMAD / 12.0))
        let conf = max(0, min(1, 0.55 * madScore + 0.45 * eval.inlierRatio))
        return ScrollMotionMatch(
            signedDeltaY: signedDy,
            trimmedMAD: eval.trimmedMAD,
            inlierRatio: eval.inlierRatio,
            inlierCount: eval.inlierCount,
            bestRunCount: eval.bestRunCount,
            bestRunSpan: eval.bestRunSpan,
            bestRunMAD: eval.bestRunMAD,
            confidence: conf,
            activeTop: top,
            activeBottom: bottom,
            movingCols: movingCols
        )
    }

    private func analyzePair(prev prevFeat: ScrollFrameFeatures, curr currFeat: ScrollFrameFeatures) -> PairAnalysisResult {
        let H = currFeat.height
        let sw = currFeat.sampleWidth

        var movingCols = ScrollFrameFeatures.detectMovingColumns(prev: prevFeat, curr: currFeat)
        if movingCols.count < max(4, sw / 12) {
            let fullRowDiff = computeRowDifferences(prev: prevFeat, curr: currFeat, columns: nil)
            var fullMeanDiff: Float = 0
            vDSP_meanv(fullRowDiff, 1, &fullMeanDiff, vDSP_Length(H))
            let fullChangedRows = fullRowDiff.reduce(0) { $0 + ($1 > 2.5 ? 1 : 0) }
            if fullMeanDiff < 0.6 || fullChangedRows < max(6, H / 40) {
                return .unchanged(hasLocalChange: false)
            }
            movingCols = Array(0..<sw)
        }

        let rowDiff = computeRowDifferences(prev: prevFeat, curr: currFeat, columns: movingCols)

        var meanDiff: Float = 0
        vDSP_meanv(rowDiff, 1, &meanDiff, vDSP_Length(H))
        let changedRows = rowDiff.reduce(0) { $0 + ($1 > 2.5 ? 1 : 0) }
        if meanDiff < 0.6 && changedRows < max(4, H / 100) {
            return .unchanged(hasLocalChange: false)
        }

        let maxStaticBand = Int(Double(H) * 0.50)
        var topStatic = 0
        while topStatic < maxStaticBand && rowDiff[topStatic] < 2.0 {
            topStatic += 1
        }
        var bottomStatic = 0
        while bottomStatic < maxStaticBand && rowDiff[H - 1 - bottomStatic] < 2.0 {
            bottomStatic += 1
        }
        if H - topStatic - bottomStatic < max(36, Int(Double(H) * 0.12)) {
            topStatic = 0
            bottomStatic = 0
        }

        let activeTop = topStatic
        let activeBottom = H - bottomStatic
        let activeH = activeBottom - activeTop
        let minOverlap = max(22, min(28, Int(Double(activeH) * 0.10)))
        let maxDy = activeH - minOverlap
        let canFallbackActiveBand = (topStatic > 0 || bottomStatic > 0) && activeH < Int(Double(H) * 0.72)
        if maxDy < 2 && !canFallbackActiveBand {
            return .unusableBand
        }

        let hasColumnMask = movingCols.count < sw
        let prevInfo = hasColumnMask ? ScrollFrameFeatures.computeColumnMaskedInformativeness(features: prevFeat, columns: movingCols) : prevFeat.isInformative
        let currInfo = hasColumnMask ? ScrollFrameFeatures.computeColumnMaskedInformativeness(features: currFeat, columns: movingCols) : currFeat.isInformative

        let pyrScaleY = currFeat.pyrScaleY
        let pyrW = currFeat.pyrWidth
        let movingPyrCols = ScrollFrameFeatures.mapToPyramidColumns(movingCols, sampleWidth: sw, pyrWidth: pyrW)
        let prevPyrInfo = hasColumnMask
            ? ScrollFrameFeatures.buildPyramidInformativeness(from: prevInfo, pyrHeight: currFeat.pyrHeight, pyrScaleY: pyrScaleY, yOffset: 0)
            : prevFeat.pyrInformative
        let currPyrInfo = hasColumnMask
            ? ScrollFrameFeatures.buildPyramidInformativeness(from: currInfo, pyrHeight: currFeat.pyrHeight, pyrScaleY: pyrScaleY, yOffset: 0)
            : currFeat.pyrInformative
        let prevPyrShiftedInfo = hasColumnMask
            ? ScrollFrameFeatures.buildPyramidInformativeness(from: prevInfo, pyrHeight: prevFeat.pyrShiftedHeight, pyrScaleY: pyrScaleY, yOffset: prevFeat.pyrPhaseOffset)
            : prevFeat.pyrShiftedInformative
        let currPyrShiftedInfo = hasColumnMask
            ? ScrollFrameFeatures.buildPyramidInformativeness(from: currInfo, pyrHeight: currFeat.pyrShiftedHeight, pyrScaleY: pyrScaleY, yOffset: currFeat.pyrPhaseOffset)
            : currFeat.pyrShiftedInformative

        let primaryCtx = evaluateBandContext(
            prev: prevFeat,
            curr: currFeat,
            prevInfo: prevInfo,
            currInfo: currInfo,
            columns: movingCols,
            bandTop: activeTop,
            bandBottom: activeBottom
        )

        let voteResult = rowShiftVote(
            prev: prevFeat,
            curr: currFeat,
            prevInfo: prevInfo,
            currInfo: currInfo,
            columns: movingCols,
            band: activeTop..<activeBottom
        )

        // 快速零位移判静：在完整帧高度 0..<H 上评估（避免 topStatic/bottomStatic 剥离静止区后把局部悬停条占比人为放大），
        // 先确认无非零行位移投票，再要求修剪误差与真实纹理/边界行在 dy == 0 高度一致，
        // 既避免静止局部变动（光标/滚动条/悬停条）触发全搜索与误恢复，又绝不吞掉纯色卡片/代码块下的真实小幅滚动。
        let zeroShiftEval = evaluateFineShift(
            dy: 0,
            prev: prevFeat,
            curr: currFeat,
            prevInfo: prevInfo,
            currInfo: currInfo,
            columns: movingCols,
            yRange: 0..<H,
            rowStep: primaryCtx.fineRowStep,
            allowUniformFallback: primaryCtx.sparse
        )
        let minFastZeroInliers = primaryCtx.sparse ? 4 : 12
        if voteResult.exactHit == nil,
           voteResult.candidateSignedDys.isEmpty,
           let eval0 = zeroShiftEval,
           eval0.trimmedMAD <= 0.6,
           eval0.inlierRatio >= 0.88,
           eval0.inlierCount >= minFastZeroInliers,
           isTexturedStationaryAtZero(
               prev: prevFeat,
               curr: currFeat,
               columns: movingCols,
               yRange: 0..<H,
               rowStep: primaryCtx.fineRowStep,
               minInlierRatio: 0.85
           ),
           !hasBetterMicroShift(
               zeroEval: eval0,
               prev: prevFeat,
               curr: currFeat,
               prevInfo: prevInfo,
               currInfo: currInfo,
               columns: movingCols,
               bandTop: 0,
               bandBottom: H,
               rowStep: primaryCtx.fineRowStep,
               allowUniformFallback: primaryCtx.sparse
           ) {
            let notableLocalChange = changedRows >= max(12, H / 16)
            return .unchanged(hasLocalChange: notableLocalChange)
        }

        return .ready(PairAnalysis(
            prevFeat: prevFeat,
            currFeat: currFeat,
            exactVoteShift: voteResult.exactHit,
            voteCandidateDys: voteResult.candidateSignedDys,
            movingCols: movingCols,
            movingPyrCols: movingPyrCols,
            prevInfo: prevInfo,
            currInfo: currInfo,
            prevPyrInfo: prevPyrInfo,
            currPyrInfo: currPyrInfo,
            prevPyrShiftedInfo: prevPyrShiftedInfo,
            currPyrShiftedInfo: currPyrShiftedInfo,
            topStatic: topStatic,
            bottomStatic: bottomStatic,
            activeTop: activeTop,
            activeBottom: activeBottom,
            activeH: activeH,
            maxDy: maxDy,
            changedRowCount: changedRows,
            canFallbackActiveBand: canFallbackActiveBand,
            primaryCtx: primaryCtx,
            zeroShiftEval: zeroShiftEval
        ))
    }

    /// 优先按原始亮度和梯度区分相似文字行。存在渲染抖动时再用量化签名搜索。
    private func rowShiftVote(prev: ScrollFrameFeatures,
                              curr: ScrollFrameFeatures,
                              prevInfo: [Bool],
                              currInfo: [Bool],
                              columns: [Int],
                              band: Range<Int>,
                              quantized: Bool = false) -> (exactHit: (signedDy: Int, eval: MatchEvaluation)?, candidateSignedDys: [Int]) {
        func uniqueRows(_ frame: ScrollFrameFeatures) -> [UInt64: Int] {
            var rows = [UInt64: Int](minimumCapacity: band.count)
            for y in band where frame.rowGrad[y] > 1.5 {
                let key = quantized ? frame.rowQuantizedKey[y]
                    : (UInt64(frame.rowMean[y].bitPattern) << 32) | UInt64(frame.rowGrad[y].bitPattern)
                rows[key] = (rows[key] == nil) ? y : -1
            }
            return rows
        }

        let oldRows = uniqueRows(prev)
        var votes: [Int: (count: Int, first: Int, last: Int)] = [:]
        for (key, y) in uniqueRows(curr) where y >= 0 {
            guard let oldY = oldRows[key], oldY >= 0 else { continue }
            let dy = oldY - y
            guard dy != 0 else { continue }
            let row = min(oldY, y)
            let v = votes[dy] ?? (0, row, row)
            votes[dy] = (v.count + 1, min(v.first, row), max(v.last, row))
        }

        let sortedVotes = votes.sorted { $0.value.count > $1.value.count }
        let topCandidates = sortedVotes.prefix(3).filter { $0.value.count >= 4 }.map { $0.key }

        let minVotes = min(12, max(6, band.count / 24))
        guard let (dy, best) = sortedVotes.first, best.count >= minVotes,
              !sortedVotes.dropFirst().contains(where: { $0.value.count * 2 >= best.count }) else {
            if !quantized {
                return rowShiftVote(prev: prev, curr: curr, prevInfo: prevInfo, currInfo: currInfo,
                                    columns: columns, band: band, quantized: true)
            }
            return (nil, topCandidates)
        }

        let overlap = band.count - abs(dy)
        let minOverlapForVote = min(28, max(20, band.count / 6))
        let span = best.first..<(best.last + 1)
        guard overlap >= minOverlapForVote,
              span.count >= min(24, max(16, overlap / 2)),
              let eval = evaluateFineShift(
                  dy: abs(dy),
                  prev: dy > 0 ? prev : curr,
                  curr: dy > 0 ? curr : prev,
                  prevInfo: dy > 0 ? prevInfo : currInfo,
                  currInfo: dy > 0 ? currInfo : prevInfo,
                  columns: columns,
                  yRange: span,
                  rowStep: 1
              ),
              eval.trimmedMAD < 1.5,
              eval.inlierRatio >= 0.92 else {
            return (nil, topCandidates)
        }
        return ((dy, eval), topCandidates)
    }

    private func evaluateBandContext(prev prevFeat: ScrollFrameFeatures,
                                     curr currFeat: ScrollFrameFeatures,
                                     prevInfo: [Bool],
                                     currInfo: [Bool],
                                     columns: [Int],
                                     bandTop: Int,
                                     bandBottom: Int) -> (fineRowStep: Int, sparse: Bool, zeroMeanMAD: Float) {
        let bandH = max(0, bandBottom - bandTop)
        let infoCount = (bandTop..<bandBottom).reduce(0) { count, row in
            count + ((prevInfo[row] || currInfo[row]) ? 1 : 0)
        }
        let sparse = infoCount < 8
        let step = (infoCount <= 180 || bandH <= 900) ? 1 : 2
        let zMAD = evaluateZeroShiftMeanMAD(
            prev: prevFeat,
            curr: currFeat,
            prevInfo: prevInfo,
            currInfo: currInfo,
            columns: columns,
            yRange: bandTop..<bandBottom,
            rowStep: step,
            allowUniformFallback: sparse
        ) ?? 255
        return (step, sparse, zMAD)
    }

    private func searchPairWithFallback(_ pair: PairAnalysis,
                                        isDown: Bool,
                                        priorDy: Int?) -> (match: (dy: Int, eval: MatchEvaluation), top: Int, bottom: Int)? {
        if let hit = pair.exactVoteShift {
            guard isDown == (hit.signedDy > 0) else { return nil }
            return ((abs(hit.signedDy), hit.eval), pair.activeTop, pair.activeBottom)
        }
        let voteHints = pair.voteCandidateDys.compactMap { signed -> Int? in
            if isDown && signed > 0 { return signed }
            if !isDown && signed < 0 { return -signed }
            return nil
        }

        let runSearch = { (bandTop: Int, bandBottom: Int, bandMaxDy: Int, ctx: (fineRowStep: Int, sparse: Bool, zeroMeanMAD: Float)) -> (dy: Int, eval: MatchEvaluation)? in
            guard bandMaxDy >= 2 else { return nil }
            if isDown {
                return self.findBestShift(
                    prev: pair.prevFeat,
                    curr: pair.currFeat,
                    prevInfo: pair.prevInfo,
                    currInfo: pair.currInfo,
                    columns: pair.movingCols,
                    prevPyrInfo: pair.prevPyrInfo,
                    currPyrInfo: pair.currPyrInfo,
                    currPyrShiftedInfo: pair.currPyrShiftedInfo,
                    pyrColumns: pair.movingPyrCols,
                    activeTop: bandTop,
                    activeBottom: bandBottom,
                    maxDy: bandMaxDy,
                    fineRowStep: ctx.fineRowStep,
                    frameHasSparseTexture: ctx.sparse,
                    zeroMeanMAD: ctx.zeroMeanMAD,
                    expectedDeltaY: priorDy,
                    voteHints: voteHints
                )
            }
            return self.findBestShift(
                prev: pair.currFeat,
                curr: pair.prevFeat,
                prevInfo: pair.currInfo,
                currInfo: pair.prevInfo,
                columns: pair.movingCols,
                prevPyrInfo: pair.currPyrInfo,
                currPyrInfo: pair.prevPyrInfo,
                currPyrShiftedInfo: pair.prevPyrShiftedInfo,
                pyrColumns: pair.movingPyrCols,
                activeTop: bandTop,
                activeBottom: bandBottom,
                maxDy: bandMaxDy,
                fineRowStep: ctx.fineRowStep,
                frameHasSparseTexture: ctx.sparse,
                zeroMeanMAD: ctx.zeroMeanMAD,
                expectedDeltaY: priorDy,
                voteHints: voteHints
            )
        }

        if let hit = runSearch(pair.activeTop, pair.activeBottom, pair.maxDy, pair.primaryCtx) {
            return (hit, pair.activeTop, pair.activeBottom)
        }
        guard pair.canFallbackActiveBand else { return nil }
        let H = pair.currFeat.height
        let fbTop = min(pair.topStatic, Int(Double(H) * 0.20))
        let fbBottom = H - min(pair.bottomStatic, Int(Double(H) * 0.25))
        let fbActiveH = max(0, fbBottom - fbTop)
        let fbMaxDy = fbActiveH - max(22, min(28, Int(Double(fbActiveH) * 0.10)))
        guard fbMaxDy >= 2 else { return nil }
        let fbCtx = evaluateBandContext(
            prev: pair.prevFeat,
            curr: pair.currFeat,
            prevInfo: pair.prevInfo,
            currInfo: pair.currInfo,
            columns: pair.movingCols,
            bandTop: fbTop,
            bandBottom: fbBottom
        )
        if let hit = runSearch(fbTop, fbBottom, fbMaxDy, fbCtx) {
            return (hit, fbTop, fbBottom)
        }
        return nil
    }

    private func findBestShift(prev: ScrollFrameFeatures,
                               curr: ScrollFrameFeatures,
                               prevInfo: [Bool],
                               currInfo: [Bool],
                               columns: [Int],
                               prevPyrInfo: [Bool],
                               currPyrInfo: [Bool],
                               currPyrShiftedInfo: [Bool],
                               pyrColumns: [Int],
                               activeTop: Int,
                               activeBottom: Int,
                               maxDy: Int,
                               fineRowStep: Int,
                               frameHasSparseTexture: Bool,
                               zeroMeanMAD: Float,
                               expectedDeltaY: Int?,
                               voteHints: [Int]) -> (dy: Int, eval: MatchEvaluation)? {
        var coarseCandidates: [(dy: Int, score: Float)] = []
        coarseCandidates.reserveCapacity(maxDy / 2 + 16)

        let microLimit = min(maxDy, 16)
        var dy = 2
        while dy <= microLimit {
            if let eval = evaluateFineShift(
                dy: dy,
                prev: prev,
                curr: curr,
                prevInfo: prevInfo,
                currInfo: currInfo,
                columns: columns,
                yRange: activeTop..<(activeBottom - dy),
                rowStep: 2,
                allowUniformFallback: frameHasSparseTexture
            ) {
                coarseCandidates.append((dy, eval.trimmedMAD + (1.0 - eval.inlierRatio) * 4.0))
            }
            dy += 2
        }

        let pyrScaleY = curr.pyrScaleY
        let pyrPhase = curr.pyrPhaseOffset
        let pyrW = curr.pyrWidth
        if pyrScaleY > 1 && maxDy >= 8 {
            let pyrTop = (activeTop + pyrScaleY - 1) / pyrScaleY
            let pyrBottom = activeBottom / pyrScaleY
            let maxPyrDy = maxDy / pyrScaleY
            let pyrInformativeCount = (pyrTop..<pyrBottom).reduce(0) { count, pRow in
                count + ((prevPyrInfo[pRow] || currPyrInfo[pRow]) ? 1 : 0)
            }
            let pyrSparse = pyrInformativeCount < 4

            if pyrBottom - pyrTop > 2 && maxPyrDy >= 1 {
                for pDy in 1...maxPyrDy {
                    let mappedDy = pDy * pyrScaleY
                    guard mappedDy <= maxDy else { break }
                    if let score = evaluatePyramidShift(
                        pDy: pDy,
                        prevPyramid: prev.pyramidLuma,
                        currPyramid: curr.pyramidLuma,
                        prevPyrInfo: prevPyrInfo,
                        currPyrInfo: currPyrInfo,
                        pyrWidth: pyrW,
                        pyrColumns: pyrColumns,
                        yRange: pyrTop..<(pyrBottom - pDy),
                        allowUniformFallback: pyrSparse
                    ) {
                        coarseCandidates.append((mappedDy, score))
                    }
                }
            }

            let shiftedPyrBottom = min(curr.pyrShiftedHeight, max(0, (activeBottom - pyrPhase) / pyrScaleY))
            if curr.pyrShiftedHeight > 2 && shiftedPyrBottom > pyrTop + 1 {
                let maxShiftedPDy = (maxDy + pyrPhase) / pyrScaleY
                for pDy in 1...maxShiftedPDy {
                    let mappedDy = pDy * pyrScaleY - pyrPhase
                    guard mappedDy >= 2, mappedDy <= maxDy else { continue }
                    let upperCy = min(shiftedPyrBottom, pyrBottom - pDy)
                    guard pyrTop < upperCy else { continue }
                    if let score = evaluatePyramidShift(
                        pDy: pDy,
                        prevPyramid: prev.pyramidLuma,
                        currPyramid: curr.pyramidLumaShifted,
                        prevPyrInfo: prevPyrInfo,
                        currPyrInfo: currPyrShiftedInfo,
                        pyrWidth: pyrW,
                        pyrColumns: pyrColumns,
                        yRange: pyrTop..<upperCy,
                        allowUniformFallback: pyrSparse
                    ) {
                        coarseCandidates.append((mappedDy, score))
                    }
                }
            }
        } else {
            dy = 18
            while dy <= maxDy {
                if let eval = evaluateFineShift(
                    dy: dy,
                    prev: prev,
                    curr: curr,
                    prevInfo: prevInfo,
                    currInfo: currInfo,
                    columns: columns,
                    yRange: activeTop..<(activeBottom - dy),
                    rowStep: 2,
                    allowUniformFallback: frameHasSparseTexture
                ) {
                    coarseCandidates.append((dy, eval.trimmedMAD))
                }
                dy += 2
            }
        }

        coarseCandidates.sort { $0.score < $1.score }

        var centers: [Int] = []
        let minCenterSep = pyrScaleY <= 2 ? 6 : 8
        for candidate in coarseCandidates {
            if centers.allSatisfy({ abs($0 - candidate.dy) >= minCenterSep }) {
                centers.append(candidate.dy)
                if centers.count == 6 { break }
            }
        }
        for hint in voteHints where hint >= 2 && hint <= maxDy {
            if centers.allSatisfy({ abs($0 - hint) >= 4 }) {
                centers.append(hint)
            }
        }
        var priorCenter: Int?
        if let expected = expectedDeltaY,
           expected >= 2,
           expected <= maxDy,
           centers.allSatisfy({ abs($0 - expected) >= minCenterSep }) {
            centers.append(expected)
            priorCenter = expected
        }
        guard !centers.isEmpty else { return nil }

        var refined: [(dy: Int, eval: MatchEvaluation)] = []
        var evaluatedDys = Set<Int>()
        for center in centers {
            let halfWindow = (center == priorCenter) ? min(14, max(6, center / 5)) : (pyrScaleY <= 2 ? 4 : 5)
            let low = max(1, center - halfWindow)
            let high = min(maxDy, center + halfWindow)
            var bestLocalDy = center
            var bestLocalEval: MatchEvaluation?
            for candidateDy in low...high {
                if !evaluatedDys.insert(candidateDy).inserted { continue }
                guard let eval = evaluateFineShift(
                    dy: candidateDy,
                    prev: prev,
                    curr: curr,
                    prevInfo: prevInfo,
                    currInfo: currInfo,
                    columns: columns,
                    yRange: activeTop..<(activeBottom - candidateDy),
                    rowStep: fineRowStep,
                    allowUniformFallback: frameHasSparseTexture
                ) else { continue }
                if let currentBest = bestLocalEval {
                    if eval.trimmedMAD + 0.05 < currentBest.trimmedMAD
                        || (abs(eval.trimmedMAD - currentBest.trimmedMAD) <= 0.05 && eval.inlierRatio > currentBest.inlierRatio) {
                        bestLocalDy = candidateDy
                        bestLocalEval = eval
                    }
                } else {
                    bestLocalDy = candidateDy
                    bestLocalEval = eval
                }
            }
            if let bestLocalEval {
                refined.append((bestLocalDy, bestLocalEval))
            }
        }

        guard !refined.isEmpty else { return nil }
        refined.sort { $0.eval.trimmedMAD < $1.eval.trimmedMAD }

        let activeH = activeBottom - activeTop
        var validRefined = refined.filter {
            Self.isEvaluationValid($0.eval, zeroMeanMAD: zeroMeanMAD, overlapHeight: activeH - $0.dy, fineRowStep: fineRowStep)
        }

        // 若全局动态列被半屏动态遮挡/局部动画拉高 MAD，尝试多区域水平分带运动一致性投票
        if validRefined.isEmpty, columns.count >= 18 {
            for cand in refined.prefix(2) {
                if evaluateMultiBandConsensus(
                    dy: cand.dy,
                    prev: prev,
                    curr: curr,
                    columns: columns,
                    bandTop: activeTop,
                    bandBottom: activeBottom,
                    zeroMeanMAD: zeroMeanMAD
                ) {
                    validRefined.append(cand)
                    break
                }
            }
        }

        guard !validRefined.isEmpty else { return nil }

        let sorted = validRefined.sorted { lhs, rhs in
            let lhsStd = Self.isStandardPass(lhs.eval)
            let rhsStd = Self.isStandardPass(rhs.eval)
            if lhsStd != rhsStd { return lhsStd }
            let lhsMAD = lhsStd ? lhs.eval.trimmedMAD : lhs.eval.bestRunMAD
            let rhsMAD = rhsStd ? rhs.eval.trimmedMAD : rhs.eval.bestRunMAD
            if abs(lhsMAD - rhsMAD) > 0.15 {
                return lhsMAD < rhsMAD
            }
            return lhs.eval.inlierRatio > rhs.eval.inlierRatio
        }
        var chosen = sorted[0]
        for other in sorted.dropFirst() where abs(other.dy - chosen.dy) >= 16 {
            if chosen.eval.trimmedMAD < 1.8 && other.eval.trimmedMAD < 1.8
                && abs(other.eval.trimmedMAD - chosen.eval.trimmedMAD) < 0.35
                && other.eval.inlierRatio >= max(0.65, chosen.eval.inlierRatio - 0.05) {
                if let expected = expectedDeltaY, expected >= 2, expected <= maxDy {
                    if abs(other.dy - expected) < abs(chosen.dy - expected) {
                        chosen = other
                    }
                } else if other.dy < chosen.dy {
                    chosen = other
                }
            }
        }
        return chosen
    }

    /// 多区域水平分带一致性投票：
    /// 将动态列划分为 3 个水平区域（左/中/右），抑制局部动画、半屏固定卡片或悬停高亮干扰。
    private func evaluateMultiBandConsensus(dy: Int,
                                            prev: ScrollFrameFeatures,
                                            curr: ScrollFrameFeatures,
                                            columns: [Int],
                                            bandTop: Int,
                                            bandBottom: Int,
                                            zeroMeanMAD: Float) -> Bool {
        let colCount = columns.count
        guard colCount >= 18 else { return false }
        let third = colCount / 3
        let bands = [
            Array(columns[0..<third]),
            Array(columns[third..<(third * 2)]),
            Array(columns[(third * 2)..<colCount]),
        ]

        var passedBands = 0
        let yRange = bandTop..<(bandBottom - dy)
        guard yRange.count >= 24 else { return false }

        for subCols in bands where subCols.count >= 6 {
            let subPrevInfo = ScrollFrameFeatures.computeColumnMaskedInformativeness(features: prev, columns: subCols)
            let subCurrInfo = ScrollFrameFeatures.computeColumnMaskedInformativeness(features: curr, columns: subCols)
            let subZero = evaluateZeroShiftMeanMAD(
                prev: prev,
                curr: curr,
                prevInfo: subPrevInfo,
                currInfo: subCurrInfo,
                columns: subCols,
                yRange: bandTop..<bandBottom,
                rowStep: 2,
                allowUniformFallback: false
            ) ?? 0
            guard subZero >= 4.0 else { continue }
            if let eval = evaluateFineShift(
                dy: dy,
                prev: prev,
                curr: curr,
                prevInfo: subPrevInfo,
                currInfo: subCurrInfo,
                columns: subCols,
                yRange: yRange,
                rowStep: 1,
                allowUniformFallback: false
            ) {
                let minTextured = min(12, max(6, yRange.count / 10))
                if eval.trimmedMAD <= 3.5
                    && eval.inlierRatio >= 0.78
                    && eval.inlierCount >= max(16, minTextured)
                    && eval.bestRunTexturedCount >= minTextured
                    && eval.bestRunMeanRange >= 4.0
                    && eval.trimmedMAD < subZero * 0.55 {
                    passedBands += 1
                }
            }
        }
        return passedBands >= 2
    }

    static func isStandardPass(_ eval: MatchEvaluation) -> Bool {
        eval.trimmedMAD <= 8.5 && eval.inlierRatio >= 0.65
    }

    static func oppositeBeatsForward(forward: MatchEvaluation, opposite: MatchEvaluation) -> Bool {
        let fwdStd = isStandardPass(forward)
        let oppStd = isStandardPass(opposite)
        if oppStd != fwdStd {
            return oppStd
        }
        let fwdErr = fwdStd ? forward.trimmedMAD : forward.bestRunMAD
        let oppErr = oppStd ? opposite.trimmedMAD : opposite.bestRunMAD
        if oppErr + 0.15 < fwdErr {
            return true
        }
        if abs(oppErr - fwdErr) <= 0.45 && opposite.inlierRatio > forward.inlierRatio + 0.08 {
            return true
        }
        return false
    }

    static func isEvaluationValid(_ eval: MatchEvaluation,
                                  zeroMeanMAD: Float,
                                  overlapHeight: Int,
                                  fineRowStep: Int) -> Bool {
        let standardPass = isStandardPass(eval)
        // 自适应短选区遮挡放行门槛（解决 214px/360px 选区中粘性遮挡后重叠段不足 60px 的死锁）
        let minSpan = min(60, max(24, overlapHeight / 2))
        let minCount = min(24, max(12, minSpan / max(1, fineRowStep) / 2))
        let minTextured = min(16, max(8, (minCount * 2) / 3))
        let occludedPass = eval.bestRunCount >= minCount
            && eval.bestRunSpan >= minSpan
            && eval.bestRunTexturedCount >= minTextured
            && eval.bestRunMeanRange >= 3.0
            && eval.bestRunMAD <= 3.0
            && eval.inlierRatio >= 0.30
        guard standardPass || occludedPass else { return false }
        let effectiveMAD = standardPass ? eval.trimmedMAD : eval.bestRunMAD
        return effectiveMAD < zeroMeanMAD * 0.68
            || (zeroMeanMAD - effectiveMAD) >= 2.0
            || (effectiveMAD <= 3.5 && effectiveMAD < zeroMeanMAD * 0.80 && (zeroMeanMAD - effectiveMAD) >= 0.8)
    }

    // MARK: - 底层向量误差计算（复用 scratch，零循环堆分配）

    private func ensureScratchCapacity(sampleWidth: Int, height: Int) {
        if diffScratch.count < sampleWidth {
            diffScratch = [Float](repeating: 0, count: sampleWidth)
            absScratch = [Float](repeating: 0, count: sampleWidth)
        }
        if selectedRowsScratch.capacity < height {
            selectedRowsScratch.reserveCapacity(height)
            rowErrorsScratch.reserveCapacity(height)
        }
    }

    private func rowMeanAbsoluteDifference(prevBase: UnsafePointer<Float>,
                                           currBase: UnsafePointer<Float>,
                                           prevOffset: Int,
                                           currOffset: Int,
                                           sampleWidth: Int,
                                           columns: [Int]?) -> Float {
        if let columns, columns.count < sampleWidth {
            var sum: Float = 0
            for col in columns {
                sum += abs(prevBase[prevOffset + col] - currBase[currOffset + col])
            }
            return sum / Float(columns.count)
        }

        let len = vDSP_Length(sampleWidth)
        vDSP_vsub(currBase.advanced(by: currOffset), 1, prevBase.advanced(by: prevOffset), 1, &diffScratch, 1, len)
        vDSP_vabs(diffScratch, 1, &absScratch, 1, len)
        var mean: Float = 0
        vDSP_meanv(absScratch, 1, &mean, len)
        return mean
    }

    private func computeRowDifferences(prev: ScrollFrameFeatures,
                                       curr: ScrollFrameFeatures,
                                       columns: [Int]?) -> [Float] {
        let h = curr.height
        let sw = curr.sampleWidth
        var diff = [Float](repeating: 0, count: h)

        prev.luma.withUnsafeBufferPointer { prevPtr in
            curr.luma.withUnsafeBufferPointer { currPtr in
                guard let pBase = prevPtr.baseAddress, let cBase = currPtr.baseAddress else { return }
                for y in 0..<h {
                    let off = y * sw
                    diff[y] = rowMeanAbsoluteDifference(
                        prevBase: pBase,
                        currBase: cBase,
                        prevOffset: off,
                        currOffset: off,
                        sampleWidth: sw,
                        columns: columns
                    )
                }
            }
        }
        return diff
    }

    private func evaluatePyramidShift(pDy: Int,
                                      prevPyramid: [Float],
                                      currPyramid: [Float],
                                      prevPyrInfo: [Bool],
                                      currPyrInfo: [Bool],
                                      pyrWidth pw: Int,
                                      pyrColumns: [Int],
                                      yRange: Range<Int>,
                                      allowUniformFallback: Bool) -> Float? {
        guard yRange.lowerBound < yRange.upperBound else { return nil }
        let colCount = pyrColumns.count
        guard colCount > 0 else { return nil }
        let invCols = 1.0 / Float(colCount)

        selectedRowsScratch.removeAll(keepingCapacity: true)
        for py in yRange where prevPyrInfo[py + pDy] || currPyrInfo[py] {
            selectedRowsScratch.append(py)
        }

        if selectedRowsScratch.count < 3 {
            guard allowUniformFallback else { return nil }
            selectedRowsScratch.removeAll(keepingCapacity: true)
            for py in yRange {
                selectedRowsScratch.append(py)
            }
        }
        guard !selectedRowsScratch.isEmpty else { return nil }

        var clippedSum: Float = 0
        prevPyramid.withUnsafeBufferPointer { prevPtr in
            currPyramid.withUnsafeBufferPointer { currPtr in
                guard let pBase = prevPtr.baseAddress, let cBase = currPtr.baseAddress else { return }
                if colCount == pw {
                    for py in selectedRowsScratch {
                        let pOff = (py + pDy) * pw
                        let cOff = py * pw
                        var sum: Float = 0
                        for c in 0..<pw {
                            sum += abs(pBase[pOff + c] - cBase[cOff + c])
                        }
                        clippedSum += min(sum * invCols, 25.0)
                    }
                } else {
                    for py in selectedRowsScratch {
                        let pOff = (py + pDy) * pw
                        let cOff = py * pw
                        var sum: Float = 0
                        for c in pyrColumns {
                            sum += abs(pBase[pOff + c] - cBase[cOff + c])
                        }
                        clippedSum += min(sum * invCols, 25.0)
                    }
                }
            }
        }
        return clippedSum / Float(selectedRowsScratch.count)
    }

    private func collectInformativeRows(dy: Int,
                                        prevInfo: [Bool],
                                        currInfo: [Bool],
                                        yRange: Range<Int>,
                                        rowStep: Int,
                                        allowUniformFallback: Bool) -> Bool {
        selectedRowsScratch.removeAll(keepingCapacity: true)
        let step = max(1, rowStep)
        var y = yRange.lowerBound
        while y < yRange.upperBound {
            if prevInfo[y + dy] || currInfo[y] {
                selectedRowsScratch.append(y)
            }
            y += step
        }

        if selectedRowsScratch.count < 8 && step > 1 {
            selectedRowsScratch.removeAll(keepingCapacity: true)
            for row in yRange where prevInfo[row + dy] || currInfo[row] {
                selectedRowsScratch.append(row)
            }
        }

        if selectedRowsScratch.count < 6 {
            guard allowUniformFallback else { return false }
            selectedRowsScratch.removeAll(keepingCapacity: true)
            y = yRange.lowerBound
            while y < yRange.upperBound {
                selectedRowsScratch.append(y)
                y += step
            }
        }
        return !selectedRowsScratch.isEmpty
    }

    private func evaluateZeroShiftMeanMAD(prev: ScrollFrameFeatures,
                                          curr: ScrollFrameFeatures,
                                          prevInfo: [Bool],
                                          currInfo: [Bool],
                                          columns: [Int],
                                          yRange: Range<Int>,
                                          rowStep: Int,
                                          allowUniformFallback: Bool) -> Float? {
        guard yRange.lowerBound < yRange.upperBound,
              collectInformativeRows(
                  dy: 0,
                  prevInfo: prevInfo,
                  currInfo: currInfo,
                  yRange: yRange,
                  rowStep: rowStep,
                  allowUniformFallback: allowUniformFallback
              ) else {
            return nil
        }

        let sw = curr.sampleWidth
        var sum: Float = 0
        prev.luma.withUnsafeBufferPointer { prevPtr in
            curr.luma.withUnsafeBufferPointer { currPtr in
                guard let pBase = prevPtr.baseAddress, let cBase = currPtr.baseAddress else { return }
                for rowY in selectedRowsScratch {
                    let off = rowY * sw
                    sum += rowMeanAbsoluteDifference(
                        prevBase: pBase,
                        currBase: cBase,
                        prevOffset: off,
                        currOffset: off,
                        sampleWidth: sw,
                        columns: columns
                    )
                }
            }
        }
        return sum / Float(selectedRowsScratch.count)
    }

    private func evaluateFineShift(dy: Int,
                                   prev: ScrollFrameFeatures,
                                   curr: ScrollFrameFeatures,
                                   prevInfo: [Bool],
                                   currInfo: [Bool],
                                   columns: [Int],
                                   yRange: Range<Int>,
                                   rowStep: Int,
                                   allowUniformFallback: Bool = false) -> MatchEvaluation? {
        guard yRange.lowerBound < yRange.upperBound,
              collectInformativeRows(
                  dy: dy,
                  prevInfo: prevInfo,
                  currInfo: currInfo,
                  yRange: yRange,
                  rowStep: rowStep,
                  allowUniformFallback: allowUniformFallback
              ) else {
            return nil
        }

        let sw = curr.sampleWidth
        rowErrorsScratch.removeAll(keepingCapacity: true)
        rowErrorsScratch.reserveCapacity(selectedRowsScratch.count)
        var inliers = 0
        var curRunCount = 0
        var curRunStartY = 0
        var curRunEndY = 0
        var curRunMinMean: Float = 0
        var curRunMaxMean: Float = 0
        var curRunSumMAD: Float = 0
        var curRunTextured = 0
        var bestRunCount = 0
        var bestRunSpan = 0
        var bestRunTexturedCount = 0
        var bestRunMeanRange: Float = 0
        var bestRunMAD: Float = 255

        prev.luma.withUnsafeBufferPointer { prevPtr in
            curr.luma.withUnsafeBufferPointer { currPtr in
                guard let pBase = prevPtr.baseAddress, let cBase = currPtr.baseAddress else { return }
                for rowY in selectedRowsScratch {
                    let mad = rowMeanAbsoluteDifference(
                        prevBase: pBase,
                        currBase: cBase,
                        prevOffset: (rowY + dy) * sw,
                        currOffset: rowY * sw,
                        sampleWidth: sw,
                        columns: columns
                    )
                    rowErrorsScratch.append(mad)
                    if mad < 8.0 {
                        inliers += 1
                    }
                    if mad < 6.0 {
                        let rowM = prev.rowMean[rowY + dy]
                        if curRunCount == 0 {
                            curRunStartY = rowY
                            curRunMinMean = rowM
                            curRunMaxMean = rowM
                            curRunSumMAD = 0
                            curRunTextured = 0
                        } else {
                            if rowM < curRunMinMean { curRunMinMean = rowM }
                            if rowM > curRunMaxMean { curRunMaxMean = rowM }
                        }
                        curRunCount += 1
                        curRunEndY = rowY
                        curRunSumMAD += mad
                        if prev.rowGrad[rowY + dy] > 1.5 || curr.rowGrad[rowY] > 1.5 {
                            curRunTextured += 1
                        }
                        let curMAD = curRunSumMAD / Float(curRunCount)
                        if curRunCount > bestRunCount || (curRunCount == bestRunCount && curMAD < bestRunMAD) {
                            bestRunCount = curRunCount
                            bestRunSpan = curRunEndY - curRunStartY
                            bestRunTexturedCount = curRunTextured
                            bestRunMeanRange = curRunMaxMean - curRunMinMean
                            bestRunMAD = curMAD
                        }
                    } else {
                        curRunCount = 0
                    }
                }
            }
        }

        let count = rowErrorsScratch.count
        let inlierRatio = Float(inliers) / Float(count)

        rowErrorsScratch.sort()
        let trimCount = max(1, Int(ceil(Double(count) * 0.80)))
        var trimmedSum: Float = 0
        vDSP_sve(rowErrorsScratch, 1, &trimmedSum, vDSP_Length(trimCount))

        return MatchEvaluation(
            trimmedMAD: trimmedSum / Float(trimCount),
            inlierRatio: inlierRatio,
            inlierCount: inliers,
            bestRunCount: bestRunCount,
            bestRunSpan: bestRunSpan,
            bestRunTexturedCount: bestRunTexturedCount,
            bestRunMeanRange: bestRunMeanRange,
            bestRunMAD: bestRunMAD
        )
    }
}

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
    /// 本帧相对上一已追踪视口的有符号位移（`> 0` 向下，`< 0` 向上；失配时为 nil）。
    public let signedDeltaY: Int?
    /// 本次新确认绝对坐标的帧列表（多帧交叉验证恢复时可能一次产出多个按序帧）。
    public let resolvedFrames: [ScrollTrackedFrameOutput]
    public let usedMultiFrameRecovery: Bool
    public let usedKeyframeRelocalization: Bool
    public let confirmedNewGap: Bool
    public let consecutiveMismatchDurationMs: Double
    /// 扣除静态吸顶/吸底栏后的当前有效可滚内容区高度（像素，供步进控制器自适应步长）。
    public let activeBandHeight: Int?
    /// 主文档位移为 0 时是否检测到显著局部画面变化（例如内嵌可滚代码块/子容器滚动或悬停卡片弹出），供步进控制器脱困换点。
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
                consecutiveMismatchDurationMs: Double,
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
        self.consecutiveMismatchDurationMs = consecutiveMismatchDurationMs
        self.activeBandHeight = activeBandHeight
        self.hasLocalVisualChange = hasLocalVisualChange
    }
}

/// 独立的实时运动追踪与多帧交叉验证引擎。
///
/// 核心原则：
/// 1. 追踪以连续相邻帧（`F_{k-1} -> F_k`）为主体，彻底解除对“最终拼接成功”的强依赖；
/// 2. 单帧失配时优先跨最近历史帧（`B->D` / `A->C`）与历史关键帧重定位，并暂存待确认帧形成孤岛链，
///    待后续帧获得充分交叉证据后自动恢复并回填中间帧；
/// 3. 通过历史关键帧与边缘定期局部校准消除长距离累计漂移。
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
        /// 相对孤岛起始帧的位移（若无法连上孤岛前一帧则开启新孤岛并归零）。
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

    private var smoothedVelocityPxPerSec: Double = 0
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

    /// 被画布拒绝的位置不能继续当作绝对坐标。只修正仍在该侧的视口，
    /// 避免延迟到达的反馈把已回滚到历史区域的视口拉回边缘。
    public func applyEdgeFeedback(_ feedback: ScrollEdgeFeedback) {
        let edgeY = feedback.edgeY
        let features = feedback.features
        guard isInitialized, features.width == frameWidth, features.height == frameHeight else { return }
        func beyond(_ y: Int) -> Bool { feedback.direction == .up ? y < edgeY : y > edgeY }
        let rejected = feedback.rejectedJob != nil
        let needsCorrection = feedback.estimatedY != edgeY && viewportY == feedback.estimatedY
            && recentFrames.last?.features.luma == features.luma
        if rejected ? beyond(viewportY) : needsCorrection {
            // 保留最新被拒帧的像素。回滚出现桥接画面时，可以重新验证并补回这段。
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
            smoothedVelocityPxPerSec = 0
            state = rejected ? .temporarilyLost : .relocalized
        }
        recordKeyframeIfNeeded(y: edgeY, features: features, force: false)
    }

    /// 处理新到达的一帧（由追踪线程串行调用）。
    public func process(frameID: UInt64,
                        timestamp: Double,
                        features: ScrollFrameFeatures,
                        makePixels: () -> ScrollFramePixels?,
                        motionHint: ScrollMotionHint = ScrollMotionHint()) -> ScrollTrackStepResult {
        if !isInitialized {
            guard let initialPixels = makePixels() else {
                return ScrollTrackStepResult(
                    state: .idle,
                    viewportY: 0,
                    isInitializedFrame: false,
                    isUnchanged: false,
                    signedDeltaY: nil,
                    resolvedFrames: [],
                    usedMultiFrameRecovery: false,
                    usedKeyframeRelocalization: false,
                    confirmedNewGap: false,
                    consecutiveMismatchDurationMs: 0
                )
            }
            isInitialized = true
            frameWidth = features.width
            frameHeight = features.height
            viewportY = 0
            state = .tracking
            lastTrackedTimestamp = timestamp
            lastObservedFeatures = features

            let rootNode = TrackedNode(frameID: frameID, timestamp: timestamp, y: 0, features: features, confidence: 1.0)
            recentFrames = [rootNode]
            keyframes = [HistoricalKeyframe(y: 0, features: features)]

            let output = ScrollTrackedFrameOutput(
                frameID: frameID,
                timestamp: timestamp,
                estimatedY: 0,
                confidence: 1.0,
                features: features,
                pixels: initialPixels,
                wasRecovered: false
            )
            return ScrollTrackStepResult(
                state: .tracking,
                viewportY: 0,
                isInitializedFrame: true,
                isUnchanged: false,
                signedDeltaY: 0,
                resolvedFrames: [output],
                usedMultiFrameRecovery: false,
                usedKeyframeRelocalization: false,
                confirmedNewGap: false,
                consecutiveMismatchDurationMs: 0
            )
        }

        guard features.width == frameWidth, features.height == frameHeight else {
            return makeUnmatchedResult(timestamp: timestamp, motionHint: motionHint)
        }

        // 即使上一帧失配，静止画面（含仅闪烁光标/淡出滚动条的局部微噪）也无需重复遍历历史帧，保留暂存内容和当前状态。
        if let lastObs = lastObservedFeatures,
           ScrollFrameMatcher.isNearlyIdenticalByFingerprint(lastObs, features),
           (lastObs.luma == features.luma || matcher.isStationaryWithLocalNoise(prev: lastObs, curr: features)) {
            return ScrollTrackStepResult(
                state: state,
                viewportY: viewportY,
                isInitializedFrame: false,
                isUnchanged: true,
                signedDeltaY: 0,
                resolvedFrames: [],
                usedMultiFrameRecovery: false,
                usedKeyframeRelocalization: false,
                confirmedNewGap: false,
                consecutiveMismatchDurationMs: currentMismatchMs(at: timestamp)
            )
        }
        lastObservedFeatures = features

        let dt = max(0.004, min(0.25, timestamp - lastTrackedTimestamp))
        let predictedVelDelta: Int? = {
            guard abs(smoothedVelocityPxPerSec) >= 20, dt <= 0.12 else { return nil }
            let d = Int((smoothedVelocityPxPerSec * dt).rounded())
            return abs(d) >= 2 ? d : nil
        }()
        let expectedMag = motionHint.approximateMagnitudePixels
        let preferredDir = motionHint.predictedDirection != .undecided ? motionHint.predictedDirection : lastKnownMotionDirection

        // 1. 主路径：与最近一帧已定位画面做相邻运动追踪（F_{k-1} -> F_k）
        if let prevNode = recentFrames.last {
            switch matcher.matchPair(
                prev: prevNode.features,
                curr: features,
                preferredDirection: preferredDir,
                expectedMagnitude: expectedMag,
                velocitySignedDelta: predictedVelDelta
            ) {
            case .unchanged(let hasLocalChange):
                // 回到与上一追踪帧静止一致状态
                if !pendingFrames.isEmpty {
                    pendingFrames.removeAll(keepingCapacity: true)
                    resetMismatchState()
                    state = .relocalized
                }
                return ScrollTrackStepResult(
                    state: state,
                    viewportY: viewportY,
                    isInitializedFrame: false,
                    isUnchanged: true,
                    signedDeltaY: 0,
                    resolvedFrames: [],
                    usedMultiFrameRecovery: false,
                    usedKeyframeRelocalization: false,
                    confirmedNewGap: false,
                    consecutiveMismatchDurationMs: 0,
                    hasLocalVisualChange: hasLocalChange
                )

            case .matched(let match):
                let wasLost = !pendingFrames.isEmpty || consecutiveMismatchFrames > 0
                let calibratedY = calibratePosition(
                    rawY: prevNode.y + match.signedDeltaY,
                    currFeatures: features,
                    primaryMatch: match
                )
                return finalizeLocalizedFrame(
                    frameID: frameID,
                    timestamp: timestamp,
                    y: calibratedY,
                    confidence: match.confidence,
                    features: features,
                    makePixels: makePixels,
                    wasMultiFrameRecovery: wasLost,
                    wasKeyframeRelocalization: false,
                    activeBandHeight: match.activeBottom - match.activeTop
                )

            case .unmatched:
                break
            }
        }

        // 2. 跨帧抢救（Multi-Frame Rescue）：跳过刚才失败的最近帧，尝试与前 2..4 帧已定位画面连接（如 B->D、A->C），
        //    挑选置信度最高且通过严格质量门槛的连接，避免低置信度误连与过多全搜索开销。
        if recentFrames.count >= 2 {
            let candidates = recentFrames.dropLast().suffix(3).reversed()
            var bestRescue: (node: TrackedNode, match: ScrollMotionMatch?)?
            var bestScore: Float = -1
            for olderNode in candidates {
                switch matcher.matchPair(
                    prev: olderNode.features,
                    curr: features,
                    preferredDirection: preferredDir,
                    expectedMagnitude: expectedMag,
                    velocitySignedDelta: nil
                ) {
                case .unchanged(_):
                    bestRescue = (olderNode, nil)
                    bestScore = 2.0
                    break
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
                    let calibratedY = calibratePosition(
                        rawY: rescue.node.y + match.signedDeltaY,
                        currFeatures: features,
                        primaryMatch: match
                    )
                    return finalizeLocalizedFrame(
                        frameID: frameID,
                        timestamp: timestamp,
                        y: calibratedY,
                        confidence: match.confidence,
                        features: features,
                        makePixels: makePixels,
                        wasMultiFrameRecovery: true,
                        wasKeyframeRelocalization: false,
                        activeBandHeight: match.activeBottom - match.activeTop
                    )
                } else {
                    return finalizeLocalizedFrame(
                        frameID: frameID,
                        timestamp: timestamp,
                        y: rescue.node.y,
                        confidence: 0.98,
                        features: features,
                        makePixels: makePixels,
                        wasMultiFrameRecovery: true,
                        wasKeyframeRelocalization: false
                    )
                }
            }
        }

        // 3. 历史关键帧重定位（处理深度回滚多屏、拖滚动条或大跳回到已采集区域）
        if let relocalized = tryRelocalizeAgainstKeyframes(curr: features) {
            return finalizeLocalizedFrame(
                frameID: frameID,
                timestamp: timestamp,
                y: relocalized.y,
                confidence: relocalized.confidence,
                features: features,
                makePixels: makePixels,
                wasMultiFrameRecovery: false,
                wasKeyframeRelocalization: true
            )
        }

        // 4. 暂时无法锚定主坐标系：暂存待确认帧并维护未锚定孤岛链（C -> D -> E），等待后续交叉验证闭合
        recordPendingFrame(
            frameID: frameID,
            timestamp: timestamp,
            features: features,
            pixels: makePixels()
        )
        return makeUnmatchedResult(timestamp: timestamp, motionHint: motionHint)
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
        smoothedVelocityPxPerSec = 0
        lastTrackedTimestamp = 0
        lastObservedFeatures = nil
        resetMismatchState()
    }

    // MARK: - 坐标校准、多帧回填与孤岛管理

    /// 多帧交叉验证防漂移：同时用倒数第 2 帧与邻近历史关键帧校验，消除长距离累计漂移。
    private func calibratePosition(rawY: Int,
                                   currFeatures: ScrollFrameFeatures,
                                   primaryMatch: ScrollMotionMatch) -> Int {
        var bestY = rawY

        // A. 用最近有重叠的更早一帧（F_{k-2} / F_{k-3}）交叉验证，消除 1~2px 单步微漂
        if recentFrames.count >= 2 {
            let maxOverlapDist = max(24, frameHeight - max(36, frameHeight / 6))
            for earlier in recentFrames.dropLast().suffix(3).reversed() {
                let expectedSigned = bestY - earlier.y
                guard abs(expectedSigned) <= maxOverlapDist, abs(expectedSigned) >= 2 else { continue }
                if let crossMatch = matcher.verifyLocalShift(
                    prev: earlier.features,
                    curr: currFeatures,
                    aroundSignedDy: expectedSigned,
                    radius: 3
                ), crossMatch.trimmedMAD <= primaryMatch.trimmedMAD + 1.0 {
                    bestY = earlier.y + crossMatch.signedDeltaY
                }
                break
            }
        }

        // B. 若落入已有历史关键帧高重叠邻域，用关键帧做一次高精度局部零漂移锚定
        let maxKfDist = max(24, (frameHeight * 3) / 5)
        if let nearestKf = keyframes
            .filter({ abs(bestY - $0.y) <= maxKfDist })
            .min(by: { abs(bestY - $0.y) < abs(bestY - $1.y) }) {
            let expectedFromKf = bestY - nearestKf.y
            if let kfMatch = matcher.verifyLocalShift(
                prev: nearestKf.features,
                curr: currFeatures,
                aroundSignedDy: expectedFromKf,
                radius: 4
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
        let dt = timestamp - lastTrackedTimestamp
        if dt > 0.002 && dt < 0.35 && abs(signedDelta) >= 2 {
            let instantVel = Double(signedDelta) / dt
            smoothedVelocityPxPerSec = (smoothedVelocityPxPerSec == 0)
                ? instantVel
                : (0.65 * instantVel + 0.35 * smoothedVelocityPxPerSec)
            lastKnownMotionDirection = signedDelta > 0 ? .down : .up
        } else if abs(signedDelta) >= 2 {
            lastKnownMotionDirection = signedDelta > 0 ? .down : .up
        }

        // 若此前存在暂存的待确认帧（pendingFrames），尝试用当前刚定位的帧反向锚定整个孤岛链！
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

        let node = TrackedNode(frameID: frameID, timestamp: timestamp, y: y, features: features, confidence: confidence)
        recentFrames.append(node)
        if recentFrames.count > maxRecentFrames {
            recentFrames.removeFirst(recentFrames.count - maxRecentFrames)
        }
        recordKeyframeIfNeeded(y: y, features: features, force: false)

        var outputs = recoveredOutputs
        if let pixels = makePixels() {
            outputs.append(ScrollTrackedFrameOutput(
                frameID: frameID,
                timestamp: timestamp,
                estimatedY: y,
                confidence: confidence,
                features: features,
                pixels: pixels,
                wasRecovered: wasMultiFrameRecovery || wasKeyframeRelocalization
            ))
        }

        // 回滚时最新帧经常是连接画布与远端暂存帧的桥梁。先接近端，再逐张向外延伸。
        if recoveredFromPending {
            outputs.sort { abs($0.estimatedY - prevY) < abs($1.estimatedY - prevY) }
        }

        return ScrollTrackStepResult(
            state: newState,
            viewportY: y,
            isInitializedFrame: false,
            isUnchanged: false,
            signedDeltaY: signedDelta,
            resolvedFrames: outputs,
            usedMultiFrameRecovery: wasMultiFrameRecovery || recoveredFromPending,
            usedKeyframeRelocalization: wasKeyframeRelocalization,
            confirmedNewGap: false,
            consecutiveMismatchDurationMs: 0,
            activeBandHeight: activeBandHeight
        )
    }

    /// 当新帧 `curr` 重新锚定到绝对坐标 `atY` 时，反向尝试把 `pendingFrames` 中能与 `curr` 衔接的孤岛链全部恢复坐标。
    private func recoverPendingIsland(anchoredTo currFeatures: ScrollFrameFeatures, atY currY: Int) -> [ScrollTrackedFrameOutput] {
        guard let lastPending = pendingFrames.last else { return [] }
        // 回滚可能先碰到暂存段的另一端。只检查同一段的两个端点，避免逐帧全量搜索。
        let targetIslandID = lastPending.islandID
        let island = pendingFrames.filter { $0.islandID == targetIslandID }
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
                    frameID: node.frameID,
                    timestamp: node.timestamp,
                    estimatedY: absY,
                    confidence: bridge.confidence,
                    features: node.features,
                    pixels: pixels,
                    wasRecovered: true
                ))
            }
            recentFrames.append(TrackedNode(
                frameID: node.frameID,
                timestamp: node.timestamp,
                y: absY,
                features: node.features,
                confidence: bridge.confidence
            ))
            recordKeyframeIfNeeded(y: absY, features: node.features, force: false)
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
            case .unchanged(_):
                // 与上一个待确认帧静止相同，不重复压栈
                return
            case .matched(let m):
                islandID = prevPending.islandID
                offsetY = prevPending.islandOffsetY + m.signedDeltaY
            case .unmatched:
                nextIslandID += 1
                islandID = nextIslandID
                offsetY = 0
            }
        } else {
            nextIslandID += 1
            islandID = nextIslandID
        }

        pendingFrames.append(PendingNode(
            frameID: frameID,
            timestamp: timestamp,
            features: features,
            pixels: pixels,
            islandID: islandID,
            islandOffsetY: offsetY
        ))
        if pendingFrames.count > maxPendingFrames {
            pendingFrames.removeFirst(pendingFrames.count - maxPendingFrames)
        }
    }

    private func tryRelocalizeAgainstKeyframes(curr: ScrollFrameFeatures) -> (y: Int, confidence: Float)? {
        guard !keyframes.isEmpty else { return nil }

        // 第一阶段：使用 1D vDSP 行均值向量全量扫描全部关键帧（128 个关键帧总计仅 ~1ms），
        // 彻底避免 15000px+ 满载时的 2D 全量扫描卡顿，同时 100% 覆盖任意深度的历史回滚。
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

        // 第二阶段：仅对 1D 得分最佳的前 6 个候选关键帧执行 1px 局部精细验证
        let verifyRadius = max(4, curr.pyrScaleY + 2)
        for item in ranked.prefix(6) {
            if let verified = matcher.verifyLocalShift(
                prev: item.kf.features,
                curr: curr,
                aroundSignedDy: item.signedDy,
                radius: verifyRadius
            ), verified.trimmedMAD <= 4.5 && verified.inlierRatio >= 0.72 {
                return (item.kf.y + verified.signedDeltaY, verified.confidence)
            }
        }
        return nil
    }

    private func recordKeyframeIfNeeded(y: Int, features: ScrollFrameFeatures, force: Bool) {
        let spacing = max(80, frameHeight / 4)
        if !force, keyframes.contains(where: { abs($0.y - y) < spacing }) {
            return
        }
        keyframes.append(HistoricalKeyframe(y: y, features: features))
        if keyframes.count > maxKeyframes {
            // 始终保留最小 y 和最大 y 的两端关键帧，均匀淘汰中间较密的关键帧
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

    private func makeUnmatchedResult(timestamp: Double, motionHint: ScrollMotionHint) -> ScrollTrackStepResult {
        if mismatchStartTimestamp == nil {
            mismatchStartTimestamp = timestamp
        }
        consecutiveMismatchFrames += 1
        let elapsedSeconds = max(0, timestamp - (mismatchStartTimestamp ?? timestamp))
        let elapsedMs = elapsedSeconds * 1000.0

        var confirmedNewGap = false
        let newState: ScrollTrackingState
        if consecutiveMismatchFrames >= gapConfirmFrames && elapsedSeconds >= gapConfirmSeconds {
            let recoveryDir = inferRecoveryDirection(motionHint: motionHint)
            let estDist = estimateGapDistance()
            newState = .gapConfirmed(recoveryDirection: recoveryDir, estimatedDistance: estDist)
            if !hasReportedCurrentGap {
                hasReportedCurrentGap = true
                confirmedNewGap = true
            }
        } else if pendingFrames.count >= 2 {
            newState = .awaitingConfirmation
        } else {
            newState = .temporarilyLost
        }
        state = newState

        return ScrollTrackStepResult(
            state: newState,
            viewportY: viewportY,
            isInitializedFrame: false,
            isUnchanged: false,
            signedDeltaY: nil,
            resolvedFrames: [],
            usedMultiFrameRecovery: false,
            usedKeyframeRelocalization: false,
            confirmedNewGap: confirmedNewGap,
            consecutiveMismatchDurationMs: elapsedMs
        )
    }

    /// 基于孤岛链真实运动方向、失配前速度方向和输入弱先验推断准确的回滚恢复方向。
    private func inferRecoveryDirection(motionHint: ScrollMotionHint) -> ScrollDirection {
        // 1. 若孤岛链自身有清晰位移方向，用户正沿该方向远离断点，因此应朝反方向回滚接回
        if let last = pendingFrames.last,
           let first = pendingFrames.first(where: { $0.islandID == last.islandID }),
           abs(last.islandOffsetY - first.islandOffsetY) >= 12 {
            let islandMovedDown = (last.islandOffsetY - first.islandOffsetY) > 0
            return islandMovedDown ? .up : .down
        }
        // 2. 其次看失配前的已知滚动方向
        if lastKnownMotionDirection == .down {
            return .up
        }
        if lastKnownMotionDirection == .up {
            return .down
        }
        // 3. 再次参考输入层预测方向
        if motionHint.predictedDirection == .down {
            return .up
        }
        if motionHint.predictedDirection == .up {
            return .down
        }
        return .undecided
    }

    private func estimateGapDistance() -> Int? {
        guard let last = pendingFrames.last,
              let first = pendingFrames.first(where: { $0.islandID == last.islandID }) else { return nil }
        let dist = abs(last.islandOffsetY - first.islandOffsetY)
        return dist >= 16 ? dist : nil
    }

    private func currentMismatchMs(at timestamp: Double) -> Double {
        guard let start = mismatchStartTimestamp else { return 0 }
        return max(0, (timestamp - start) * 1000.0)
    }

    private func resetMismatchState() {
        consecutiveMismatchFrames = 0
        mismatchStartTimestamp = nil
        hasReportedCurrentGap = false
    }
}
