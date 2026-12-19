import Accelerate
import Foundation

/// 两帧垂直运动对齐结果（`signedDeltaY > 0` 表示视口向下移动 / 文档坐标增加；`< 0` 表示向上移动）。
struct ScrollMotionMatch: Equatable, Sendable {
    let signedDeltaY: Int
    let trimmedMAD: Float
    let inlierRatio: Float
    let inlierCount: Int
    let bestRunCount: Int
    let bestRunSpan: Int
    let bestRunMAD: Float
    let confidence: Float
    let activeTop: Int
    let activeBottom: Int
    let movingCols: [Int]
}

/// 无状态的双帧垂直位移匹配器（仅内部复用临时 scratch 缓冲，无业务状态），
/// 同时服务于实时运动追踪层与异步高精度拼接层。
final class ScrollFrameMatcher {
    struct MatchEvaluation {
        let trimmedMAD: Float
        let meanMAD: Float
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

    private struct ActiveBandPrep {
        let movingCols: [Int]
        let prevInfo: [Bool]
        let currInfo: [Bool]
        let rowDiff: [Float]
        let topStatic: Int
        let bottomStatic: Int
        let activeTop: Int
        let activeBottom: Int
        let activeH: Int
        let hasColumnMask: Bool
    }

    private struct PairAnalysis {
        let prevFeat: ScrollFrameFeatures
        let currFeat: ScrollFrameFeatures
        let exactVoteShift: (signedDy: Int, eval: MatchEvaluation)?
        let voteCandidateDys: [Int]
        let band: ActiveBandPrep
        let movingPyrCols: [Int]
        let prevPyrInfo: [Bool]
        let currPyrInfo: [Bool]
        let currPyrShiftedInfo: [Bool]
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

    /// 极轻量粗指纹判静：若两帧 64 个均匀采样点几乎一致，快速提示无变化。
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

    /// 轻量判静：当粗指纹接近但存在闪烁光标/淡出滚动条/微悬停变动时，验证 `dy == 0` 且 `±1..2px` 不更优。
    func isStationaryWithLocalNoise(prev: ScrollFrameFeatures, curr: ScrollFrameFeatures) -> Bool {
        guard prev.width == curr.width, prev.height == curr.height else { return false }
        ensureScratchCapacity(sampleWidth: curr.sampleWidth, height: curr.height)
        let cols = Array(0..<curr.sampleWidth)
        let step = curr.height <= 900 ? 1 : 2
        return matchesZeroStationary(
            prev: prev,
            curr: curr,
            columns: cols,
            rowStep: step,
            maxTrimmedMAD: 0.8,
            minInlierRatio: 0.88,
            minInlierCount: 12,
            minTexturedRatio: 0.85,
            checkMicroShift: true
        )
    }

    private func passesStationaryGuard(eval0: MatchEvaluation,
                                       prev: ScrollFrameFeatures,
                                       curr: ScrollFrameFeatures,
                                       prevInfo: [Bool],
                                       currInfo: [Bool],
                                       columns: [Int],
                                       rowStep: Int,
                                       allowUniformFallback: Bool,
                                       maxTrimmedMAD: Float,
                                       minInlierRatio: Float,
                                       minInlierCount: Int,
                                       minTexturedRatio: Float,
                                       checkMicroShift: Bool) -> Bool {
        guard eval0.trimmedMAD <= maxTrimmedMAD,
              eval0.inlierRatio >= minInlierRatio,
              eval0.inlierCount >= minInlierCount,
              isTexturedStationaryAtZero(
                  prev: prev,
                  curr: curr,
                  columns: columns,
                  yRange: 0..<curr.height,
                  rowStep: rowStep,
                  minInlierRatio: minTexturedRatio
              ) else {
            return false
        }
        guard checkMicroShift else { return true }
        return !hasBetterMicroShift(
            zeroEval: eval0,
            prev: prev,
            curr: curr,
            prevInfo: prevInfo,
            currInfo: currInfo,
            columns: columns,
            bandTop: 0,
            bandBottom: curr.height,
            rowStep: rowStep,
            allowUniformFallback: allowUniformFallback
        )
    }

    private func matchesZeroStationary(prev: ScrollFrameFeatures,
                                       curr: ScrollFrameFeatures,
                                       columns: [Int],
                                       rowStep: Int,
                                       maxTrimmedMAD: Float,
                                       minInlierRatio: Float,
                                       minInlierCount: Int,
                                       minTexturedRatio: Float,
                                       checkMicroShift: Bool) -> Bool {
        guard let eval0 = evaluateFineShift(
            dy: 0,
            prev: prev,
            curr: curr,
            prevInfo: prev.isInformative,
            currInfo: curr.isInformative,
            columns: columns,
            yRange: 0..<curr.height,
            rowStep: rowStep,
            allowUniformFallback: true
        ) else { return false }
        return passesStationaryGuard(
            eval0: eval0,
            prev: prev,
            curr: curr,
            prevInfo: prev.isInformative,
            currInfo: curr.isInformative,
            columns: columns,
            rowStep: rowStep,
            allowUniformFallback: true,
            maxTrimmedMAD: maxTrimmedMAD,
            minInlierRatio: minInlierRatio,
            minInlierCount: minInlierCount,
            minTexturedRatio: minTexturedRatio,
            checkMicroShift: checkMicroShift
        )
    }

    /// 仅对真实有横向纹理或垂直边界跳变的行校验 `dy == 0` 静止比例，避免纯色卡片/深色代码块误吞真实小滚。
    private func isTexturedStationaryAtZero(prev: ScrollFrameFeatures,
                                            curr: ScrollFrameFeatures,
                                            columns: [Int],
                                            yRange: Range<Int>,
                                            rowStep: Int,
                                            minInlierRatio: Float) -> Bool {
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
                        if mad < 8.0 { inliers += 1 }
                    }
                    y += step
                }
            }
        }
        guard total >= 4 else { return true }
        return (Float(inliers) / Float(total)) >= minInlierRatio
    }

    /// 双向未检出垂直滚动且列掩码已缩窄时的全幅静止复核。
    private func isLocalizedStaticAtZero(prev: ScrollFrameFeatures,
                                         curr: ScrollFrameFeatures,
                                         movingCols: [Int],
                                         minZeroInliers: Int) -> Bool {
        let sw = curr.sampleWidth
        let h = curr.height
        let fullCols = Array(0..<sw)
        let fullStep = h <= 900 ? 1 : 2
        if matchesZeroStationary(
            prev: prev,
            curr: curr,
            columns: fullCols,
            rowStep: fullStep,
            maxTrimmedMAD: 2.5,
            minInlierRatio: 0.78,
            minInlierCount: minZeroInliers,
            minTexturedRatio: 0.78,
            checkMicroShift: false
        ) {
            return true
        }

        // 仅当变化列占少数（<= 45%）时按二维像素静止占比判定为局部原地动效。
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
                        if abs(pBase[off + s] - cBase[off + s]) < 8.0 { staticSamples += 1 }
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
        func isBetter(_ eval: MatchEvaluation?) -> Bool {
            guard let eval else { return false }
            return eval.inlierRatio > zeroEval.inlierRatio + 0.02
                || (eval.inlierRatio >= zeroEval.inlierRatio && eval.trimmedMAD + 0.15 < zeroEval.trimmedMAD)
        }
        for microDy in [1, 2] where microDy < bandH - 4 {
            let yRange = bandTop..<(bandBottom - microDy)
            if isBetter(evaluateFineShift(dy: microDy, prev: prev, curr: curr, prevInfo: prevInfo, currInfo: currInfo,
                                          columns: columns, yRange: yRange, rowStep: rowStep, allowUniformFallback: allowUniformFallback))
                || isBetter(evaluateFineShift(dy: microDy, prev: curr, curr: prev, prevInfo: currInfo, currInfo: prevInfo,
                                              columns: columns, yRange: yRange, rowStep: rowStep, allowUniformFallback: allowUniformFallback)) {
                return true
            }
        }
        return false
    }

    /// 双向匹配两帧之间的垂直相对位移（不预设单一滚动方向）。
    func matchPair(prev: ScrollFrameFeatures,
                   curr: ScrollFrameFeatures,
                   preferredDirection: ScrollDirection = .undecided) -> PairMatchResult {
        guard prev.width == curr.width, prev.height == curr.height else { return .unmatched }
        ensureScratchCapacity(sampleWidth: curr.sampleWidth, height: curr.height)

        switch analyzePair(prev: prev, curr: curr) {
        case .unchanged(let hasLocalChange):
            return .unchanged(hasLocalChange: hasLocalChange)
        case .unusableBand:
            return .unmatched
        case .ready(let pair):
            let downHit = searchPairWithFallback(pair, isDown: true)
            let upHit = searchPairWithFallback(pair, isDown: false)

            switch (downHit, upHit) {
            case (nil, nil):
                let minZeroInliers = pair.primaryCtx.sparse ? 4 : 10
                let notableLocalChange = pair.changedRowCount >= max(12, pair.band.activeH / 16)
                if let eval0 = pair.zeroShiftEval,
                   eval0.trimmedMAD <= 2.5,
                   eval0.inlierRatio >= 0.75,
                   eval0.inlierCount >= minZeroInliers {
                    return .unchanged(hasLocalChange: notableLocalChange)
                }
                if pair.band.movingCols.count < curr.sampleWidth,
                   isLocalizedStaticAtZero(prev: prev, curr: curr, movingCols: pair.band.movingCols, minZeroInliers: minZeroInliers) {
                    return .unchanged(hasLocalChange: notableLocalChange)
                }
                return .unmatched
            case (let d?, nil):
                return .matched(makeMatch(signedDy: d.match.dy, eval: d.match.eval, top: d.top, bottom: d.bottom, movingCols: pair.band.movingCols))
            case (nil, let u?):
                return .matched(makeMatch(signedDy: -u.match.dy, eval: u.match.eval, top: u.top, bottom: u.bottom, movingCols: pair.band.movingCols))
            case (let d?, let u?):
                let chooseUp: Bool
                if Self.oppositeBeatsForward(forward: d.match.eval, opposite: u.match.eval) {
                    chooseUp = true
                } else if Self.oppositeBeatsForward(forward: u.match.eval, opposite: d.match.eval) {
                    chooseUp = false
                } else if preferredDirection == .up {
                    chooseUp = true
                } else if preferredDirection == .down {
                    chooseUp = false
                } else {
                    chooseUp = (u.match.eval.trimmedMAD + 0.25 < d.match.eval.trimmedMAD)
                }
                if chooseUp {
                    return .matched(makeMatch(signedDy: -u.match.dy, eval: u.match.eval, top: u.top, bottom: u.bottom, movingCols: pair.band.movingCols))
                }
                return .matched(makeMatch(signedDy: d.match.dy, eval: d.match.eval, top: d.top, bottom: d.bottom, movingCols: pair.band.movingCols))
            }
        }
    }

    /// 在已知估算位移 `aroundSignedDy` 附近 `±radius` 内做高精度 1px 局部对齐验证。
    func verifyLocalShift(prev: ScrollFrameFeatures,
                          curr: ScrollFrameFeatures,
                          aroundSignedDy: Int,
                          radius: Int = 6) -> ScrollMotionMatch? {
        guard prev.width == curr.width, prev.height == curr.height else { return nil }
        ensureScratchCapacity(sampleWidth: curr.sampleWidth, height: curr.height)

        let H = curr.height
        let prep = prepareActiveBand(prev: prev, curr: curr)
        let minOverlap = max(20, min(28, Int(Double(prep.activeH) * 0.10)))
        let maxAbsDy = max(0, prep.activeH - minOverlap)

        let (bandTop, bandBottom, bandMaxDy): (Int, Int, Int)
        if abs(aroundSignedDy) <= maxAbsDy {
            (bandTop, bandBottom, bandMaxDy) = (prep.activeTop, prep.activeBottom, maxAbsDy)
        } else {
            let fbTop = min(prep.topStatic, Int(Double(H) * 0.15))
            let fbBottom = H - min(prep.bottomStatic, Int(Double(H) * 0.20))
            let fbH = max(0, fbBottom - fbTop)
            let fbMax = max(0, fbH - max(20, min(28, Int(Double(fbH) * 0.08))))
            guard abs(aroundSignedDy) <= fbMax + radius else { return nil }
            (bandTop, bandBottom, bandMaxDy) = (fbTop, fbBottom, fbMax)
        }

        let ctx = evaluateBandContext(
            prev: prev,
            curr: curr,
            prevInfo: prep.prevInfo,
            currInfo: prep.currInfo,
            columns: prep.movingCols,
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
            let isForward = signedDy >= 0
            guard let eval = evaluateFineShift(
                dy: absDy,
                prev: isForward ? prev : curr,
                curr: isForward ? curr : prev,
                prevInfo: isForward ? prep.prevInfo : prep.currInfo,
                currInfo: isForward ? prep.currInfo : prep.prevInfo,
                columns: prep.movingCols,
                yRange: bandTop..<(bandBottom - absDy),
                rowStep: 1,
                allowUniformFallback: ctx.sparse
            ) else { continue }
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
        if bestSignedDy == 0 {
            guard eval.trimmedMAD <= 3.5 && eval.inlierRatio >= 0.80 else { return nil }
        } else {
            let valid = Self.isEvaluationValid(eval, zeroMeanMAD: ctx.zeroMeanMAD, overlapHeight: overlap, fineRowStep: 1)
                || evaluateMultiBandConsensus(
                    dy: abs(bestSignedDy),
                    prev: bestSignedDy > 0 ? prev : curr,
                    curr: bestSignedDy > 0 ? curr : prev,
                    columns: prep.movingCols,
                    bandTop: bandTop,
                    bandBottom: bandBottom
                )
            if !valid {
                guard let hit = rowShiftVote(prev: prev, curr: curr, prevInfo: prep.prevInfo, currInfo: prep.currInfo,
                                             columns: prep.movingCols, band: bandTop..<bandBottom).exactHit,
                      (low...high).contains(hit.signedDy) else { return nil }
                return makeMatch(signedDy: hit.signedDy, eval: hit.eval, top: bandTop, bottom: bandBottom, movingCols: prep.movingCols)
            }
        }
        return makeMatch(signedDy: bestSignedDy, eval: eval, top: bandTop, bottom: bandBottom, movingCols: prep.movingCols)
    }

    /// 计算逐行误差曲线（`dy == 0, overlapHeight == nil` 用于静态上下栏检测，非零用于接缝避让）。
    func computeRowDifferences(prev: ScrollFrameFeatures,
                               curr: ScrollFrameFeatures,
                               columns: [Int]?,
                               dy: Int = 0,
                               overlapHeight: Int? = nil) -> [Float] {
        let count = overlapHeight ?? curr.height
        guard count > 0 else { return [] }
        ensureScratchCapacity(sampleWidth: curr.sampleWidth, height: curr.height)
        let sw = curr.sampleWidth
        var diff = [Float](repeating: 0, count: count)
        prev.luma.withUnsafeBufferPointer { prevPtr in
            curr.luma.withUnsafeBufferPointer { currPtr in
                guard let pBase = prevPtr.baseAddress, let cBase = currPtr.baseAddress else { return }
                for y in 0..<count {
                    diff[y] = rowMeanAbsoluteDifference(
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
        return diff
    }

    /// 基于 1D 行均值向量的 vDSP 极速关键帧预筛，返回最佳 `(mad, signedDy)`。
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
        anchor.pyrRowMean.withUnsafeBufferPointer { aPtr in
            curr.pyrRowMean.withUnsafeBufferPointer { cPtr in
                guard let aBase = aPtr.baseAddress, let cBase = cPtr.baseAddress else { return }
                for pDy in -maxShift...maxShift {
                    let aStart = max(0, -pDy)
                    let aEnd = min(n, n - pDy)
                    let count = aEnd - aStart
                    guard count >= minLen else { continue }
                    let len = vDSP_Length(count)
                    vDSP_vsub(cBase.advanced(by: aStart + pDy), 1, aBase.advanced(by: aStart), 1, &diffScratch, 1, len)
                    vDSP_vabs(diffScratch, 1, &absScratch, 1, len)
                    var mean: Float = 0
                    vDSP_meanv(absScratch, 1, &mean, len)
                    if mean < bestMAD {
                        bestMAD = mean
                        bestSignedDy = -(pDy * scale)
                    }
                }
            }
        }
        return bestMAD < 255 ? (bestMAD, bestSignedDy) : nil
    }

    // MARK: - 内部核心分析与搜索

    private func prepareActiveBand(prev: ScrollFrameFeatures,
                                   curr: ScrollFrameFeatures,
                                   earlyExitIfStatic: Bool = false) -> ActiveBandPrep {
        let H = curr.height
        let sw = curr.sampleWidth
        var movingCols = ScrollFrameFeatures.detectMovingColumns(prev: prev, curr: curr)
        if movingCols.count < max(4, sw / 12) {
            if earlyExitIfStatic {
                let fullRowDiff = computeRowDifferences(prev: prev, curr: curr, columns: nil)
                var fullMeanDiff: Float = 0
                vDSP_meanv(fullRowDiff, 1, &fullMeanDiff, vDSP_Length(H))
                let fullChangedRows = fullRowDiff.reduce(0) { $0 + ($1 > 2.5 ? 1 : 0) }
                if fullMeanDiff < 0.6 || fullChangedRows < max(6, H / 40) {
                    return ActiveBandPrep(movingCols: [], prevInfo: [], currInfo: [], rowDiff: fullRowDiff,
                                          topStatic: 0, bottomStatic: 0, activeTop: 0, activeBottom: 0, activeH: 0, hasColumnMask: false)
                }
            }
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
        return ActiveBandPrep(
            movingCols: movingCols,
            prevInfo: prevInfo,
            currInfo: currInfo,
            rowDiff: rowDiff,
            topStatic: topStatic,
            bottomStatic: bottomStatic,
            activeTop: topStatic,
            activeBottom: H - bottomStatic,
            activeH: H - topStatic - bottomStatic,
            hasColumnMask: hasColMask
        )
    }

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
        let prep = prepareActiveBand(prev: prevFeat, curr: currFeat, earlyExitIfStatic: true)
        guard !prep.movingCols.isEmpty else {
            return .unchanged(hasLocalChange: false)
        }

        var meanDiff: Float = 0
        vDSP_meanv(prep.rowDiff, 1, &meanDiff, vDSP_Length(H))
        let changedRows = prep.rowDiff.reduce(0) { $0 + ($1 > 2.5 ? 1 : 0) }
        if meanDiff < 0.6 && changedRows < max(4, H / 100) {
            return .unchanged(hasLocalChange: false)
        }

        let minOverlap = max(22, min(28, Int(Double(prep.activeH) * 0.10)))
        let maxDy = prep.activeH - minOverlap
        let canFallbackActiveBand = (prep.topStatic > 0 || prep.bottomStatic > 0) && prep.activeH < Int(Double(H) * 0.72)
        if maxDy < 2 && !canFallbackActiveBand {
            return .unusableBand
        }

        let pyrScaleY = currFeat.pyrScaleY
        let movingPyrCols = ScrollFrameFeatures.mapToPyramidColumns(prep.movingCols, sampleWidth: sw, pyrWidth: currFeat.pyrWidth)
        let prevPyrInfo = prep.hasColumnMask
            ? ScrollFrameFeatures.buildPyramidInformativeness(from: prep.prevInfo, pyrHeight: currFeat.pyrHeight, pyrScaleY: pyrScaleY, yOffset: 0)
            : prevFeat.pyrInformative
        let currPyrInfo = prep.hasColumnMask
            ? ScrollFrameFeatures.buildPyramidInformativeness(from: prep.currInfo, pyrHeight: currFeat.pyrHeight, pyrScaleY: pyrScaleY, yOffset: 0)
            : currFeat.pyrInformative
        let currPyrShiftedInfo = prep.hasColumnMask
            ? ScrollFrameFeatures.buildPyramidInformativeness(from: prep.currInfo, pyrHeight: currFeat.pyrShiftedHeight, pyrScaleY: pyrScaleY, yOffset: currFeat.pyrPhaseOffset)
            : currFeat.pyrShiftedInformative

        let primaryCtx = evaluateBandContext(
            prev: prevFeat,
            curr: currFeat,
            prevInfo: prep.prevInfo,
            currInfo: prep.currInfo,
            columns: prep.movingCols,
            bandTop: prep.activeTop,
            bandBottom: prep.activeBottom
        )

        let voteResult = rowShiftVote(
            prev: prevFeat,
            curr: currFeat,
            prevInfo: prep.prevInfo,
            currInfo: prep.currInfo,
            columns: prep.movingCols,
            band: prep.activeTop..<prep.activeBottom
        )

        let zeroShiftEval = evaluateFineShift(
            dy: 0,
            prev: prevFeat,
            curr: currFeat,
            prevInfo: prep.prevInfo,
            currInfo: prep.currInfo,
            columns: prep.movingCols,
            yRange: 0..<H,
            rowStep: primaryCtx.fineRowStep,
            allowUniformFallback: primaryCtx.sparse
        )
        let minFastZeroInliers = primaryCtx.sparse ? 4 : 12
        if voteResult.exactHit == nil,
           voteResult.candidateSignedDys.isEmpty,
           let eval0 = zeroShiftEval,
           passesStationaryGuard(
               eval0: eval0,
               prev: prevFeat,
               curr: currFeat,
               prevInfo: prep.prevInfo,
               currInfo: prep.currInfo,
               columns: prep.movingCols,
               rowStep: primaryCtx.fineRowStep,
               allowUniformFallback: primaryCtx.sparse,
               maxTrimmedMAD: 0.6,
               minInlierRatio: 0.88,
               minInlierCount: minFastZeroInliers,
               minTexturedRatio: 0.85,
               checkMicroShift: true
           ) {
            return .unchanged(hasLocalChange: changedRows >= max(12, H / 16))
        }

        return .ready(PairAnalysis(
            prevFeat: prevFeat,
            currFeat: currFeat,
            exactVoteShift: voteResult.exactHit,
            voteCandidateDys: voteResult.candidateSignedDys,
            band: prep,
            movingPyrCols: movingPyrCols,
            prevPyrInfo: prevPyrInfo,
            currPyrInfo: currPyrInfo,
            currPyrShiftedInfo: currPyrShiftedInfo,
            maxDy: maxDy,
            changedRowCount: changedRows,
            canFallbackActiveBand: canFallbackActiveBand,
            primaryCtx: primaryCtx,
            zeroShiftEval: zeroShiftEval
        ))
    }

    /// 优先按原始亮度和梯度区分相似文字行；存在渲染抖动时再用量化签名搜索。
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
        let zMAD = evaluateFineShift(
            dy: 0,
            prev: prevFeat,
            curr: currFeat,
            prevInfo: prevInfo,
            currInfo: currInfo,
            columns: columns,
            yRange: bandTop..<bandBottom,
            rowStep: step,
            allowUniformFallback: sparse
        )?.meanMAD ?? 255
        return (step, sparse, zMAD)
    }

    private func searchPairWithFallback(_ pair: PairAnalysis,
                                        isDown: Bool) -> (match: (dy: Int, eval: MatchEvaluation), top: Int, bottom: Int)? {
        if let hit = pair.exactVoteShift {
            guard isDown == (hit.signedDy > 0) else { return nil }
            return ((abs(hit.signedDy), hit.eval), pair.band.activeTop, pair.band.activeBottom)
        }
        let voteHints = pair.voteCandidateDys.compactMap { signed -> Int? in
            if isDown && signed > 0 { return signed }
            if !isDown && signed < 0 { return -signed }
            return nil
        }

        let runSearch = { (bandTop: Int, bandBottom: Int, bandMaxDy: Int, ctx: (fineRowStep: Int, sparse: Bool, zeroMeanMAD: Float)) -> (dy: Int, eval: MatchEvaluation)? in
            guard bandMaxDy >= 2 else { return nil }
            return self.findBestShift(
                prev: isDown ? pair.prevFeat : pair.currFeat,
                curr: isDown ? pair.currFeat : pair.prevFeat,
                prevInfo: isDown ? pair.band.prevInfo : pair.band.currInfo,
                currInfo: isDown ? pair.band.currInfo : pair.band.prevInfo,
                columns: pair.band.movingCols,
                prevPyrInfo: isDown ? pair.prevPyrInfo : pair.currPyrInfo,
                currPyrInfo: isDown ? pair.currPyrInfo : pair.prevPyrInfo,
                currPyrShiftedInfo: pair.currPyrShiftedInfo,
                pyrColumns: pair.movingPyrCols,
                activeTop: bandTop,
                activeBottom: bandBottom,
                maxDy: bandMaxDy,
                fineRowStep: ctx.fineRowStep,
                frameHasSparseTexture: ctx.sparse,
                zeroMeanMAD: ctx.zeroMeanMAD,
                voteHints: voteHints
            )
        }

        if let hit = runSearch(pair.band.activeTop, pair.band.activeBottom, pair.maxDy, pair.primaryCtx) {
            return (hit, pair.band.activeTop, pair.band.activeBottom)
        }
        guard pair.canFallbackActiveBand else { return nil }
        let H = pair.currFeat.height
        let fbTop = min(pair.band.topStatic, Int(Double(H) * 0.20))
        let fbBottom = H - min(pair.band.bottomStatic, Int(Double(H) * 0.25))
        let fbActiveH = max(0, fbBottom - fbTop)
        let fbMaxDy = fbActiveH - max(22, min(28, Int(Double(fbActiveH) * 0.10)))
        guard fbMaxDy >= 2 else { return nil }
        let fbCtx = evaluateBandContext(
            prev: pair.prevFeat,
            curr: pair.currFeat,
            prevInfo: pair.band.prevInfo,
            currInfo: pair.band.currInfo,
            columns: pair.band.movingCols,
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
                               voteHints: [Int]) -> (dy: Int, eval: MatchEvaluation)? {
        var coarseCandidates: [(dy: Int, score: Float)] = []
        coarseCandidates.reserveCapacity(maxDy / 2 + 16)

        let microLimit = min(maxDy, 16)
        var dy = 2
        while dy <= microLimit {
            if let eval = evaluateFineShift(
                dy: dy, prev: prev, curr: curr, prevInfo: prevInfo, currInfo: currInfo,
                columns: columns, yRange: activeTop..<(activeBottom - dy), rowStep: 2,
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
                        pDy: pDy, prevPyramid: prev.pyramidLuma, currPyramid: curr.pyramidLuma,
                        prevPyrInfo: prevPyrInfo, currPyrInfo: currPyrInfo,
                        pyrWidth: pyrW, pyrColumns: pyrColumns, yRange: pyrTop..<(pyrBottom - pDy),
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
                        pDy: pDy, prevPyramid: prev.pyramidLuma, currPyramid: curr.pyramidLumaShifted,
                        prevPyrInfo: prevPyrInfo, currPyrInfo: currPyrShiftedInfo,
                        pyrWidth: pyrW, pyrColumns: pyrColumns, yRange: pyrTop..<upperCy,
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
                    dy: dy, prev: prev, curr: curr, prevInfo: prevInfo, currInfo: currInfo,
                    columns: columns, yRange: activeTop..<(activeBottom - dy), rowStep: 2,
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
        guard !centers.isEmpty else { return nil }

        let halfWindow = pyrScaleY <= 2 ? 4 : 5
        var refined: [(dy: Int, eval: MatchEvaluation)] = []
        var evaluatedDys = Set<Int>()
        for center in centers {
            let low = max(1, center - halfWindow)
            let high = min(maxDy, center + halfWindow)
            var bestLocalDy = center
            var bestLocalEval: MatchEvaluation?
            for candidateDy in low...high {
                if !evaluatedDys.insert(candidateDy).inserted { continue }
                guard let eval = evaluateFineShift(
                    dy: candidateDy, prev: prev, curr: curr, prevInfo: prevInfo, currInfo: currInfo,
                    columns: columns, yRange: activeTop..<(activeBottom - candidateDy),
                    rowStep: fineRowStep, allowUniformFallback: frameHasSparseTexture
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

        if validRefined.isEmpty, columns.count >= 18 {
            for cand in refined.prefix(2) {
                if evaluateMultiBandConsensus(dy: cand.dy, prev: prev, curr: curr, columns: columns,
                                              bandTop: activeTop, bandBottom: activeBottom) {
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
            if abs(lhsMAD - rhsMAD) > 0.15 { return lhsMAD < rhsMAD }
            return lhs.eval.inlierRatio > rhs.eval.inlierRatio
        }
        var chosen = sorted[0]
        for other in sorted.dropFirst() where abs(other.dy - chosen.dy) >= 16 {
            if chosen.eval.trimmedMAD < 1.8 && other.eval.trimmedMAD < 1.8
                && abs(other.eval.trimmedMAD - chosen.eval.trimmedMAD) < 0.35
                && other.eval.inlierRatio >= max(0.65, chosen.eval.inlierRatio - 0.05)
                && other.dy < chosen.dy {
                chosen = other
            }
        }
        return chosen
    }

    /// 多区域水平分带一致性投票（左/中/右），抑制局部动画、半屏固定卡片或悬停高亮干扰。
    private func evaluateMultiBandConsensus(dy: Int,
                                            prev: ScrollFrameFeatures,
                                            curr: ScrollFrameFeatures,
                                            columns: [Int],
                                            bandTop: Int,
                                            bandBottom: Int) -> Bool {
        let colCount = columns.count
        guard colCount >= 18 else { return false }
        let third = colCount / 3
        let bands = [
            Array(columns[0..<third]),
            Array(columns[third..<(third * 2)]),
            Array(columns[(third * 2)..<colCount]),
        ]
        let yRange = bandTop..<(bandBottom - dy)
        guard yRange.count >= 24 else { return false }

        var passedBands = 0
        for subCols in bands where subCols.count >= 6 {
            let subPrevInfo = ScrollFrameFeatures.computeColumnMaskedInformativeness(features: prev, columns: subCols)
            let subCurrInfo = ScrollFrameFeatures.computeColumnMaskedInformativeness(features: curr, columns: subCols)
            let subZero = evaluateFineShift(
                dy: 0, prev: prev, curr: curr, prevInfo: subPrevInfo, currInfo: subCurrInfo,
                columns: subCols, yRange: bandTop..<bandBottom, rowStep: 2, allowUniformFallback: false
            )?.meanMAD ?? 0
            guard subZero >= 4.0 else { continue }
            if let eval = evaluateFineShift(
                dy: dy, prev: prev, curr: curr, prevInfo: subPrevInfo, currInfo: subCurrInfo,
                columns: subCols, yRange: yRange, rowStep: 1, allowUniformFallback: false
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
        if oppStd != fwdStd { return oppStd }
        let fwdErr = fwdStd ? forward.trimmedMAD : forward.bestRunMAD
        let oppErr = oppStd ? opposite.trimmedMAD : opposite.bestRunMAD
        return (oppErr + 0.15 < fwdErr)
            || (abs(oppErr - fwdErr) <= 0.45 && opposite.inlierRatio > forward.inlierRatio + 0.08)
    }

    static func isEvaluationValid(_ eval: MatchEvaluation,
                                  zeroMeanMAD: Float,
                                  overlapHeight: Int,
                                  fineRowStep: Int) -> Bool {
        let standardPass = isStandardPass(eval)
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

    private func evaluatePyramidShift(pDy: Int,
                                      prevPyramid: [Float],
                                      currPyramid: [Float],
                                      prevPyrInfo: [Bool],
                                      currPyrInfo: [Bool],
                                      pyrWidth pw: Int,
                                      pyrColumns: [Int],
                                      yRange: Range<Int>,
                                      allowUniformFallback: Bool) -> Float? {
        guard yRange.lowerBound < yRange.upperBound, !pyrColumns.isEmpty else { return nil }
        let invCols = 1.0 / Float(pyrColumns.count)

        selectedRowsScratch.removeAll(keepingCapacity: true)
        for py in yRange where prevPyrInfo[py + pDy] || currPyrInfo[py] {
            selectedRowsScratch.append(py)
        }
        if selectedRowsScratch.count < 3 {
            guard allowUniformFallback else { return nil }
            selectedRowsScratch.removeAll(keepingCapacity: true)
            selectedRowsScratch.append(contentsOf: yRange)
        }
        guard !selectedRowsScratch.isEmpty else { return nil }

        var clippedSum: Float = 0
        prevPyramid.withUnsafeBufferPointer { prevPtr in
            currPyramid.withUnsafeBufferPointer { currPtr in
                guard let pBase = prevPtr.baseAddress, let cBase = currPtr.baseAddress else { return }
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
            if prevInfo[y + dy] || currInfo[y] { selectedRowsScratch.append(y) }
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
                  dy: dy, prevInfo: prevInfo, currInfo: currInfo,
                  yRange: yRange, rowStep: rowStep, allowUniformFallback: allowUniformFallback
              ) else {
            return nil
        }

        let sw = curr.sampleWidth
        rowErrorsScratch.removeAll(keepingCapacity: true)
        rowErrorsScratch.reserveCapacity(selectedRowsScratch.count)
        var totalSum: Float = 0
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
                        prevBase: pBase, currBase: cBase,
                        prevOffset: (rowY + dy) * sw, currOffset: rowY * sw,
                        sampleWidth: sw, columns: columns
                    )
                    rowErrorsScratch.append(mad)
                    totalSum += mad
                    if mad < 8.0 { inliers += 1 }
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
        let meanMAD = totalSum / Float(count)

        rowErrorsScratch.sort()
        let trimCount = max(1, Int(ceil(Double(count) * 0.80)))
        var trimmedSum: Float = 0
        vDSP_sve(rowErrorsScratch, 1, &trimmedSum, vDSP_Length(trimCount))

        return MatchEvaluation(
            trimmedMAD: trimmedSum / Float(trimCount),
            meanMAD: meanMAD,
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
