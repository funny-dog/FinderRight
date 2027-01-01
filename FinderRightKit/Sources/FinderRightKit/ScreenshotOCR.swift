import CoreGraphics
import Foundation

/// 识别出的单块文字及其 Vision 归一化坐标（左下角为原点，范围 0...1）。
public struct ScreenshotOCRTextBlock: Equatable, Sendable {
    public let text: String
    public let boundingBox: CGRect

    public init(text: String, boundingBox: CGRect) {
        self.text = text
        self.boundingBox = boundingBox
    }
}

/// 将 Vision 识别出的分散文本块按视觉阅读顺序（从上到下、同行从左到右）拼接为整洁的多行文本。
public enum ScreenshotOCRTextLayout {
    public static func joinLines(_ blocks: [ScreenshotOCRTextBlock]) -> String {
        let valid = blocks.compactMap { block -> ScreenshotOCRTextBlock? in
            let trimmed = block.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return ScreenshotOCRTextBlock(text: trimmed, boundingBox: block.boundingBox)
        }
        guard !valid.isEmpty else { return "" }

        // Vision 坐标系 Y 轴向上：midY 越大越靠上
        let sortedByTop = valid.sorted { a, b in
            if abs(a.boundingBox.midY - b.boundingBox.midY) > 0.0001 {
                return a.boundingBox.midY > b.boundingBox.midY
            }
            return a.boundingBox.minX < b.boundingBox.minX
        }

        struct LineGroup {
            var blocks: [ScreenshotOCRTextBlock]
            var minY: CGFloat
            var maxY: CGFloat
            var midY: CGFloat { (minY + maxY) * 0.5 }
            var height: CGFloat { max(0.001, maxY - minY) }
        }

        var lines: [LineGroup] = []
        for block in sortedByTop {
            let box = block.boundingBox
            var matchedIndex: Int?
            var bestDistance = CGFloat.greatestFiniteMagnitude

            for (index, line) in lines.enumerated() {
                let overlap = min(line.maxY, box.maxY) - max(line.minY, box.minY)
                let minHeight = max(0.001, min(line.height, box.height))
                let centerDistance = abs(line.midY - box.midY)
                let sameLine = (overlap / minHeight) >= 0.45 || centerDistance <= minHeight * 0.5
                if sameLine && centerDistance < bestDistance {
                    bestDistance = centerDistance
                    matchedIndex = index
                }
            }

            if let idx = matchedIndex {
                lines[idx].blocks.append(block)
                lines[idx].minY = min(lines[idx].minY, box.minY)
                lines[idx].maxY = max(lines[idx].maxY, box.maxY)
            } else {
                lines.append(LineGroup(blocks: [block], minY: box.minY, maxY: box.maxY))
            }
        }

        let orderedLines = lines.sorted { $0.midY > $1.midY }
        return orderedLines.map { line in
            line.blocks
                .sorted { $0.boundingBox.minX < $1.boundingBox.minX }
                .map(\.text)
                .joined(separator: " ")
        }.joined(separator: "\n")
    }
}
