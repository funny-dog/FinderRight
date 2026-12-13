import Accelerate
import Foundation

/// 采集层产出的单帧封装：携带帧序号、真实时间戳、紧凑像素以及输入层弱先验。
public struct ScrollCapturedFrame {
    public let id: UInt64
    public let timestamp: Double
    public let pixels: ScrollFramePixels
    public let motionHint: ScrollMotionHint

    public init(id: UInt64,
                timestamp: Double,
                pixels: ScrollFramePixels,
                motionHint: ScrollMotionHint = ScrollMotionHint()) {
        self.id = id
        self.timestamp = timestamp
        self.pixels = pixels
        self.motionHint = motionHint
    }
}

/// 线程安全的有界连续帧缓冲区（连接独立采集层与实时运动追踪层）。
///
/// 当上游采集速度阶段性快于追踪或拼接时，缓冲区按内存预算动态限容，
/// 并优先保留能够衔接前后区域的头/尾及关键间隔帧（稀疏抽稀），而非粗暴只留最新一帧。
public final class ScrollFrameBuffer: @unchecked Sendable {
    public struct PushResult: Equatable, Sendable {
        public let enqueued: Bool
        public let evictedMiddleFrame: Bool
        public let currentCount: Int
        public let currentBytes: Int
    }

    private let lock = NSLock()
    private let maxMemoryBytes: Int
    private let minCapacity: Int
    private let maxCapacity: Int
    private let pixelPool: ScrollPixelPool?

    private var queue: [ScrollCapturedFrame] = []
    private var currentBytes: Int = 0
    private var peakCount: Int = 0
    private var peakBytes: Int = 0
    private var evictedMiddleCount: Int = 0
    private var rejectedFullCount: Int = 0

    public init(maxMemoryBytes: Int = 48 * 1024 * 1024,
                minCapacity: Int = 4,
                maxCapacity: Int = 24,
                pixelPool: ScrollPixelPool? = nil) {
        self.maxMemoryBytes = max(4 * 1024 * 1024, maxMemoryBytes)
        self.minCapacity = max(2, minCapacity)
        self.maxCapacity = max(self.minCapacity, maxCapacity)
        self.pixelPool = pixelPool
    }

    /// 依据单帧像素字节数动态计算当前允许的最大缓冲帧数。
    public func effectiveCapacity(forFrameBytes frameBytes: Int) -> Int {
        guard frameBytes > 0 else { return minCapacity }
        let byMemory = maxMemoryBytes / frameBytes
        return min(maxCapacity, max(minCapacity, byMemory))
    }

    /// 推入新采集帧。队列满时执行「保留首尾、抽稀最密集的中间冗余帧」策略以保住前后重叠链路。
    @discardableResult
    public func push(_ frame: ScrollCapturedFrame) -> PushResult {
        let frameBytes = frame.pixels.data.count
        let limit = effectiveCapacity(forFrameBytes: frameBytes)

        var evictedData: Data?
        var evictedMiddle = false

        lock.lock()
        while queue.count >= limit {
            if queue.count >= 3 {
                // 在中间帧 [1 ..< count-1] 中挑选与前后相邻帧时间跨度最小的那一帧淘汰，
                // 尽量保持相邻保留帧之间的时间/位移跨度均匀，避免前后断链。
                var victimIndex = 1
                var minSpan = Double.greatestFiniteMagnitude
                for idx in 1..<(queue.count - 1) {
                    let span = queue[idx + 1].timestamp - queue[idx - 1].timestamp
                    if span < minSpan {
                        minSpan = span
                        victimIndex = idx
                    }
                }
                let removed = queue.remove(at: victimIndex)
                currentBytes = max(0, currentBytes - removed.pixels.data.count)
                evictedData = removed.pixels.data
                evictedMiddle = true
                evictedMiddleCount += 1
            } else if !queue.isEmpty {
                // 极端小容量（limit == 2）时保留 queue[0]（最靠近已追踪前沿）并替换尾部，避免丢失衔接帧
                let removed = queue.removeLast()
                currentBytes = max(0, currentBytes - removed.pixels.data.count)
                evictedData = removed.pixels.data
                evictedMiddle = true
                evictedMiddleCount += 1
            } else {
                rejectedFullCount += 1
                let result = PushResult(enqueued: false, evictedMiddleFrame: false, currentCount: 0, currentBytes: 0)
                lock.unlock()
                return result
            }
        }

        queue.append(frame)
        currentBytes += frameBytes
        if queue.count > peakCount { peakCount = queue.count }
        if currentBytes > peakBytes { peakBytes = currentBytes }
        let snapshotCount = queue.count
        let snapshotBytes = currentBytes
        lock.unlock()

        if let evictedData {
            pixelPool?.recycle(evictedData)
        }
        return PushResult(
            enqueued: true,
            evictedMiddleFrame: evictedMiddle,
            currentCount: snapshotCount,
            currentBytes: snapshotBytes
        )
    }

    public func popNext() -> ScrollCapturedFrame? {
        lock.lock()
        defer { lock.unlock() }
        guard !queue.isEmpty else { return nil }
        let frame = queue.removeFirst()
        currentBytes = max(0, currentBytes - frame.pixels.data.count)
        return frame
    }

    public func drainAll() -> [ScrollCapturedFrame] {
        lock.lock()
        let items = queue
        queue.removeAll(keepingCapacity: false)
        currentBytes = 0
        lock.unlock()
        return items
    }

    public func clear() {
        let items = drainAll()
        if let pixelPool {
            for item in items {
                pixelPool.recycle(item.pixels.data)
            }
        }
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return queue.count
    }

    public var metricsSnapshot: (peakCount: Int, peakBytes: Int, evictedMiddle: Int, rejectedFull: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (peakCount, peakBytes, evictedMiddleCount, rejectedFullCount)
    }
}

/// 单帧轻量多尺度亮度与纹理特征（低内存占用，可供长期追踪窗口和历史关键帧复用）。
public struct ScrollFrameFeatures {
    public let width: Int
    public let height: Int
    public let sampleWidth: Int
    public let pyrWidth: Int
    public let pyrHeight: Int
    public let pyrShiftedHeight: Int
    public let pyrScaleY: Int
    public let pyrPhaseOffset: Int
    public let luma: [Float]
    public let pyramidLuma: [Float]
    public let pyramidLumaShifted: [Float]
    public let rowMean: [Float]
    public let rowGrad: [Float]
    public let isInformative: [Bool]
    public let pyrInformative: [Bool]
    public let pyrShiftedInformative: [Bool]
    /// 金字塔行均值 1D 向量，用于 128 关键帧全量微秒级 vDSP 粗筛。
    public let pyrRowMean: [Float]
    public let pyrShiftedRowMean: [Float]
    /// 每行三分区均值 + 梯度量化签名，用于抗轻微抖动的快速位移投票。
    public let rowQuantizedKey: [UInt64]
    /// 极轻量粗指纹（固定 64 个采样点），用于 0.02ms 内识别完全静止帧。
    public let quickFingerprint: [Float]

    /// 零拷贝从原始 `BGRA8` 内存提取多尺度抗混叠特征。
    public static func extract(baseAddress: UnsafeRawPointer,
                               width w: Int,
                               height h: Int,
                               bytesPerRow: Int) -> ScrollFrameFeatures? {
        guard w >= 16, h >= 16, bytesPerRow >= w * 4 else { return nil }

        // 仅略微裁去窗口最外缘与极窄滚动条，宽侧边栏由动态列掩码与多分带投票自动隔离
        let rawLeft = min(w / 20, max(0, Int(Double(w) * 0.02)))
        let rawRight = min(w / 10, max(20, Int(Double(w) * 0.03)))
        let leftMargin: Int
        let rightMargin: Int
        if w - rawLeft - rawRight < (w * 3) / 4 {
            let budget = w / 4
            leftMargin = budget / 3
            rightMargin = budget - leftMargin
        } else {
            leftMargin = rawLeft
            rightMargin = rawRight
        }

        let activeW = max(1, w - leftMargin - rightMargin)
        // 对宽选区（如 1388~1542px 聊天窗）提升水平采样密度至 96，避免细文字和气泡边界混叠
        let targetSampleW = w >= 900 ? 96 : 64
        let sampleW = min(activeW, targetSampleW)

        var binTapOffsets: [[Int]] = []
        binTapOffsets.reserveCapacity(sampleW)
        for s in 0..<sampleW {
            let binStart = leftMargin + (s * activeW) / sampleW
            let binEnd = max(binStart + 1, leftMargin + ((s + 1) * activeW) / sampleW)
            let binLen = binEnd - binStart
            let taps = min(4, binLen)
            var offsets: [Int] = []
            offsets.reserveCapacity(taps)
            for t in 0..<taps {
                let x = binStart + (t * binLen) / taps
                offsets.append(x * 4)
            }
            binTapOffsets.append(offsets)
        }

        var luma = [Float](repeating: 0, count: h * sampleW)
        var rowMean = [Float](repeating: 0, count: h)
        var rowGrad = [Float](repeating: 0, count: h)
        var rowQuantizedKey = [UInt64](repeating: 0, count: h)

        let base = baseAddress.assumingMemoryBound(to: UInt8.self)
        let invSampleW = 1.0 / Float(sampleW)
        let invGradCount = sampleW > 1 ? 1.0 / Float(sampleW - 1) : 0

        let third1 = max(1, sampleW / 3)
        let third2 = max(third1 + 1, (sampleW * 2) / 3)
        let invT1 = 1.0 / Float(third1)
        let invT2 = 1.0 / Float(max(1, third2 - third1))
        let invT3 = 1.0 / Float(max(1, sampleW - third2))

        for y in 0..<h {
            let rowPtr = base.advanced(by: y * bytesPerRow)
            let lumaRowOffset = y * sampleW
            var sum: Float = 0
            var gradSum: Float = 0
            var prevL: Float = 0
            var sum1: Float = 0
            var sum2: Float = 0
            var sum3: Float = 0

            for s in 0..<sampleW {
                let offsets = binTapOffsets[s]
                var tapSum: Float = 0
                for off in offsets {
                    let b = Float(rowPtr[off])
                    let g = Float(rowPtr[off + 1])
                    let r = Float(rowPtr[off + 2])
                    tapSum += 0.114 * b + 0.587 * g + 0.299 * r
                }
                let l = tapSum / Float(offsets.count)
                luma[lumaRowOffset + s] = l
                sum += l
                if s < third1 {
                    sum1 += l
                } else if s < third2 {
                    sum2 += l
                } else {
                    sum3 += l
                }
                if s > 0 {
                    gradSum += abs(l - prevL)
                }
                prevL = l
            }

            let mean = sum * invSampleW
            let grad = gradSum * invGradCount
            rowMean[y] = mean
            rowGrad[y] = grad

            // 量化到 ~2 灰度级（抗轻微渲染抖动），同时编码 3 段均值 + 全局梯度 + 全局均值
            let qMean = UInt64(min(127, max(0, Int((mean * 0.5).rounded()))))
            let qGrad = UInt64(min(127, max(0, Int((grad * 0.5).rounded()))))
            let q1 = UInt64(min(127, max(0, Int((sum1 * invT1 * 0.5).rounded()))))
            let q2 = UInt64(min(127, max(0, Int((sum2 * invT2 * 0.5).rounded()))))
            let q3 = UInt64(min(127, max(0, Int((sum3 * invT3 * 0.5).rounded()))))
            rowQuantizedKey[y] = (q1 << 28) | (q2 << 21) | (q3 << 14) | (qGrad << 7) | qMean
        }

        let sortedMeans = rowMean.sorted()
        let medianLuma = sortedMeans[h / 2]

        var isInformative = [Bool](repeating: false, count: h)
        for y in 0..<h {
            let diffPrev = y > 0 ? abs(rowMean[y] - rowMean[y - 1]) : 0
            let diffNext = (y + 1 < h) ? abs(rowMean[y] - rowMean[y + 1]) : 0
            if rowGrad[y] > 1.0
                || diffPrev > 1.0
                || diffNext > 1.0
                || abs(rowMean[y] - medianLuma) > 15.0 {
                isInformative[y] = true
            }
        }

        // 自适应抗混叠金字塔缩放：
        // - 高选区（>=480px）用 4x（相位 0 和 2）
        // - 矮选区（180..<480px，如 214px/360px/472px 聊天窗）用 2x（相位 0 和 1），保留细文字细节
        // - 极矮选区（<180px）用 1x
        let pyrScaleY: Int
        let pyrPhaseOffset: Int
        if h >= 480 {
            pyrScaleY = 4
            pyrPhaseOffset = 2
        } else if h >= 180 {
            pyrScaleY = 2
            pyrPhaseOffset = 1
        } else {
            pyrScaleY = 1
            pyrPhaseOffset = 0
        }

        let pyrH = max(1, h / pyrScaleY)
        let pyrShiftedH = pyrScaleY > 1 ? max(0, (h - pyrPhaseOffset) / pyrScaleY) : 0
        let pyrW = min(sampleW, 32)
        let colRanges = (0..<pyrW).map { c -> Range<Int> in
            let start = (c * sampleW) / pyrW
            let end = max(start + 1, ((c + 1) * sampleW) / pyrW)
            return start..<end
        }

        let pyramidLuma = buildBoxPyramid(
            luma: luma,
            sampleWidth: sampleW,
            pyrWidth: pyrW,
            pyrHeight: pyrH,
            pyrScaleY: pyrScaleY,
            yOffset: 0,
            colRanges: colRanges
        )
        let pyramidLumaShifted = pyrShiftedH > 0
            ? buildBoxPyramid(
                luma: luma,
                sampleWidth: sampleW,
                pyrWidth: pyrW,
                pyrHeight: pyrShiftedH,
                pyrScaleY: pyrScaleY,
                yOffset: pyrPhaseOffset,
                colRanges: colRanges
            )
            : []

        let pyrInformative = buildPyramidInformativeness(from: isInformative, pyrHeight: pyrH, pyrScaleY: pyrScaleY, yOffset: 0)
        let pyrShiftedInformative = pyrShiftedH > 0
            ? buildPyramidInformativeness(from: isInformative, pyrHeight: pyrShiftedH, pyrScaleY: pyrScaleY, yOffset: pyrPhaseOffset)
            : []
        let pyrRowMean = buildPyramidRowMean(from: rowMean, pyrHeight: pyrH, pyrScaleY: pyrScaleY, yOffset: 0)
        let pyrShiftedRowMean = pyrShiftedH > 0
            ? buildPyramidRowMean(from: rowMean, pyrHeight: pyrShiftedH, pyrScaleY: pyrScaleY, yOffset: pyrPhaseOffset)
            : []

        var fingerprint = [Float](repeating: 0, count: 64)
        for i in 0..<64 {
            let y = min(h - 1, ((i / 8) * 2 + 1) * h / 16)
            let s = min(sampleW - 1, ((i % 8) * 2 + 1) * sampleW / 16)
            fingerprint[i] = luma[y * sampleW + s]
        }

        return ScrollFrameFeatures(
            width: w,
            height: h,
            sampleWidth: sampleW,
            pyrWidth: pyrW,
            pyrHeight: pyrH,
            pyrShiftedHeight: pyrShiftedH,
            pyrScaleY: pyrScaleY,
            pyrPhaseOffset: pyrPhaseOffset,
            luma: luma,
            pyramidLuma: pyramidLuma,
            pyramidLumaShifted: pyramidLumaShifted,
            rowMean: rowMean,
            rowGrad: rowGrad,
            isInformative: isInformative,
            pyrInformative: pyrInformative,
            pyrShiftedInformative: pyrShiftedInformative,
            pyrRowMean: pyrRowMean,
            pyrShiftedRowMean: pyrShiftedRowMean,
            rowQuantizedKey: rowQuantizedKey,
            quickFingerprint: fingerprint
        )
    }

    public static func extract(from pixels: ScrollFramePixels) -> ScrollFrameFeatures? {
        pixels.data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return nil }
            return extract(
                baseAddress: base,
                width: pixels.width,
                height: pixels.height,
                bytesPerRow: pixels.bytesPerRow
            )
        }
    }

    static func buildBoxPyramid(luma: [Float],
                                sampleWidth: Int,
                                pyrWidth: Int,
                                pyrHeight: Int,
                                pyrScaleY: Int,
                                yOffset: Int,
                                colRanges: [Range<Int>]) -> [Float] {
        var pyramid = [Float](repeating: 0, count: pyrHeight * pyrWidth)
        for py in 0..<pyrHeight {
            let yStart = yOffset + py * pyrScaleY
            let yEnd = yStart + pyrScaleY
            let pyrRowOffset = py * pyrWidth
            for pc in 0..<pyrWidth {
                let cols = colRanges[pc]
                var blockSum: Float = 0
                for y in yStart..<yEnd {
                    let rowOff = y * sampleWidth
                    for s in cols {
                        blockSum += luma[rowOff + s]
                    }
                }
                pyramid[pyrRowOffset + pc] = blockSum / Float(pyrScaleY * cols.count)
            }
        }
        return pyramid
    }

    static func buildPyramidRowMean(from rowMean: [Float],
                                    pyrHeight: Int,
                                    pyrScaleY: Int,
                                    yOffset: Int) -> [Float] {
        var result = [Float](repeating: 0, count: pyrHeight)
        let inv = 1.0 / Float(max(1, pyrScaleY))
        for py in 0..<pyrHeight {
            let yStart = yOffset + py * pyrScaleY
            let yEnd = min(rowMean.count, yStart + pyrScaleY)
            var sum: Float = 0
            for y in yStart..<yEnd {
                sum += rowMean[y]
            }
            result[py] = sum * inv
        }
        return result
    }

    static func buildPyramidInformativeness(from rowInfo: [Bool],
                                            pyrHeight: Int,
                                            pyrScaleY: Int,
                                            yOffset: Int) -> [Bool] {
        var result = [Bool](repeating: false, count: pyrHeight)
        for py in 0..<pyrHeight {
            let yStart = yOffset + py * pyrScaleY
            let yEnd = min(rowInfo.count, yStart + pyrScaleY)
            for y in yStart..<yEnd where rowInfo[y] {
                result[py] = true
                break
            }
        }
        return result
    }

    static func mapToPyramidColumns(_ columns: [Int], sampleWidth: Int, pyrWidth: Int) -> [Int] {
        guard columns.count < sampleWidth else { return Array(0..<pyrWidth) }
        var seen = [Bool](repeating: false, count: pyrWidth)
        var mapped: [Int] = []
        mapped.reserveCapacity(pyrWidth)
        for col in columns {
            let pc = min(pyrWidth - 1, (col * pyrWidth) / sampleWidth)
            if !seen[pc] {
                seen[pc] = true
                mapped.append(pc)
            }
        }
        return mapped.isEmpty ? Array(0..<pyrWidth) : mapped
    }

    static func detectMovingColumns(prev: ScrollFrameFeatures, curr: ScrollFrameFeatures) -> [Int] {
        let h = curr.height
        let sw = curr.sampleWidth
        let step = h > 600 ? 2 : 1
        let sampledRows = (h + step - 1) / step
        let minChangedRows = max(4, sampledRows / 60)

        var colChanged = [Int](repeating: 0, count: sw)
        var colSumDiff = [Float](repeating: 0, count: sw)

        prev.luma.withUnsafeBufferPointer { prevPtr in
            curr.luma.withUnsafeBufferPointer { currPtr in
                guard let pBase = prevPtr.baseAddress, let cBase = currPtr.baseAddress else { return }
                var y = 0
                while y < h {
                    let off = y * sw
                    for s in 0..<sw {
                        let d = abs(pBase[off + s] - cBase[off + s])
                        colSumDiff[s] += d
                        if d > 5.0 {
                            colChanged[s] += 1
                        }
                    }
                    y += step
                }
            }
        }

        var moving: [Int] = []
        moving.reserveCapacity(sw)
        let invSampled = 1.0 / Float(max(1, sampledRows))
        for s in 0..<sw {
            if colChanged[s] >= minChangedRows || (colSumDiff[s] * invSampled) >= 1.5 {
                moving.append(s)
            }
        }
        return moving
    }

    static func computeColumnMaskedInformativeness(features: ScrollFrameFeatures, columns: [Int]) -> [Bool] {
        let h = features.height
        let sw = features.sampleWidth
        let colCount = columns.count
        guard colCount > 0 else { return features.isInformative }

        var means = [Float](repeating: 0, count: h)
        var grads = [Float](repeating: 0, count: h)
        let invCols = 1.0 / Float(colCount)
        let invGrads = colCount > 1 ? 1.0 / Float(colCount - 1) : 0

        features.luma.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            for y in 0..<h {
                let rowOff = y * sw
                var sum: Float = 0
                var gradSum: Float = 0
                var prevVal: Float = 0
                for (idx, col) in columns.enumerated() {
                    let v = base[rowOff + col]
                    sum += v
                    if idx > 0 {
                        gradSum += abs(v - prevVal)
                    }
                    prevVal = v
                }
                means[y] = sum * invCols
                grads[y] = gradSum * invGrads
            }
        }

        let sortedMeans = means.sorted()
        let medianLuma = sortedMeans[h / 2]
        var info = [Bool](repeating: false, count: h)
        for y in 0..<h {
            let diffPrev = y > 0 ? abs(means[y] - means[y - 1]) : 0
            let diffNext = (y + 1 < h) ? abs(means[y] - means[y + 1]) : 0
            if grads[y] > 1.0 || diffPrev > 1.0 || diffNext > 1.0 || abs(means[y] - medianLuma) > 15.0 {
                info[y] = true
            }
        }
        return info
    }
}
