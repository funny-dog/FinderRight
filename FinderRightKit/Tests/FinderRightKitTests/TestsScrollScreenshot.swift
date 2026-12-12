import AppKit
import CoreGraphics
import FinderRightKit
import Foundation

enum ScrollScreenshotTests {
    static func run() {
        runTest("滚动长截图几何换算：多屏坐标、取整裁剪、最小尺寸与预览条停靠") {
            let mainScreen = CGRect(x: 0, y: 0, width: 1440, height: 900)
            let leftScreen = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
            let topOffsetScreen = CGRect(x: 1440, y: -180, width: 1728, height: 1117)

            // 主屏小数坐标取整与裁剪
            let mainSelection = ScrollCaptureGeometry.normalizedSelectionInScreen(
                CGRect(x: 100.4, y: 200.6, width: 500.3, height: 600.2),
                screenFrame: mainScreen
            )
            try assertEqual(mainSelection, CGRect(x: 100, y: 201, width: 501, height: 600))

            // 左侧副屏（负 X 坐标）与越界裁剪
            let leftSelection = ScrollCaptureGeometry.normalizedSelectionInScreen(
                CGRect(x: -10, y: 100, width: 410, height: 700),
                screenFrame: leftScreen
            )
            try assertEqual(leftSelection, CGRect(x: -1920, y: 100, width: 400, height: 700))

            // 纵向偏移副屏的 displaySourceRect（AppKit 左下原点 -> ScreenCaptureKit 左上原点）
            let offsetSelection = ScrollCaptureGeometry.normalizedSelectionInScreen(
                CGRect(x: 200, y: 150, width: 600, height: 500),
                screenFrame: topOffsetScreen
            )!
            try assertEqual(offsetSelection, CGRect(x: 1640, y: -30, width: 600, height: 500))
            let sourceRect = ScrollCaptureGeometry.displaySourceRect(
                selectionInScreen: offsetSelection,
                screenFrame: topOffsetScreen
            )
            try assertEqual(sourceRect, CGRect(x: 200, y: 467, width: 600, height: 500))

            // 过小选区拒绝
            try assertNil(
                ScrollCaptureGeometry.normalizedSelectionInScreen(
                    CGRect(x: 100, y: 100, width: 59, height: 200),
                    screenFrame: mainScreen
                )
            )
            try assertNil(
                ScrollCaptureGeometry.normalizedSelectionInScreen(
                    CGRect(x: 100, y: 100, width: 200, height: 59),
                    screenFrame: mainScreen
                )
            )

            // 侧边预览条：优先右侧，右侧不够放左侧，两侧都不够返回 nil
            let visible = CGRect(x: 0, y: 40, width: 1440, height: 835)
            let rightFit = ScrollCaptureGeometry.previewPanelFrame(
                selectionInScreen: CGRect(x: 200, y: 150, width: 600, height: 500),
                screenVisibleFrame: visible,
                contentAspectRatio: 0.5
            )
            try assertTrue(rightFit != nil && rightFit!.minX == 812 && rightFit!.width == 112)

            let leftFallback = ScrollCaptureGeometry.previewPanelFrame(
                selectionInScreen: CGRect(x: 780, y: 150, width: 600, height: 500),
                screenVisibleFrame: visible,
                contentAspectRatio: 0.5
            )
            try assertTrue(leftFallback != nil && leftFallback!.maxX == 768 && leftFallback!.width == 112)

            let noSpace = ScrollCaptureGeometry.previewPanelFrame(
                selectionInScreen: CGRect(x: 80, y: 150, width: 1280, height: 500),
                screenVisibleFrame: visible,
                contentAspectRatio: 0.5
            )
            try assertNil(noSpace)
        }

        runTest("滚动长截图拼接：带行填充拷贝与变步长滚动逐像素一致") {
            let width = 320
            let viewHeight = 400
            let docHeight = 1120
            let doc = makeRichDocumentPixels(width: width, height: docHeight)

            // 使用带 64 字节行尾 padding 的缓冲区验证逐行拷贝逻辑
            let paddedViewport: (Int) -> ScrollFramePixels = { offsetY in
                let rawTight = cropDocumentData(doc, width: width, yRange: offsetY..<(offsetY + viewHeight))
                let paddedRowBytes = width * 4 + 64
                var padded = Data(repeating: 0xAB, count: paddedRowBytes * viewHeight)
                rawTight.withUnsafeBytes { src in
                    padded.withUnsafeMutableBytes { dst in
                        for y in 0..<viewHeight {
                            memcpy(
                                dst.baseAddress!.advanced(by: y * paddedRowBytes),
                                src.baseAddress!.advanced(by: y * width * 4),
                                width * 4
                            )
                        }
                    }
                }
                return padded.withUnsafeBytes { raw in
                    ScrollFramePixels(
                        baseAddress: raw.baseAddress!,
                        width: width,
                        height: viewHeight,
                        bytesPerRow: paddedRowBytes
                    )!
                }
            }

            let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            let offsets = [0, 75, 190, 317, 480, 620, 720]
            try assertEqual(stitcher.ingest(paddedViewport(offsets[0])), .initialized(totalHeight: viewHeight))

            for idx in 1..<offsets.count {
                let delta = offsets[idx] - offsets[idx - 1]
                let expectedHeight = viewHeight + offsets[idx]
                try assertEqual(
                    stitcher.ingest(paddedViewport(offsets[idx])),
                    .appended(deltaY: delta, totalHeight: expectedHeight)
                )
            }

            let finalCG = stitcher.makeFinalImage()!
            try assertEqual(finalCG.width, width)
            try assertEqual(finalCG.height, docHeight)
            let stitchedPixels = ScrollFramePixels(cgImage: finalCG)!
            try assertEqual(stitchedPixels.data, doc, "变步长拼接结果必须与原始文档逐像素完全一致")
        }

        runTest("滚动长截图拼接：固定吸顶栏、固定吸底栏与变化滚动条下无重影断层") {
            let width = 360
            let viewHeight = 460
            let headerH = 56
            let footerH = 44
            let contentViewH = viewHeight - headerH - footerH
            let contentDocH = 980
            let contentDoc = makeRichDocumentPixels(width: width, height: contentDocH)

            let makeViewport: (Int, Int) -> ScrollFramePixels = { scrollY, barPos in
                var frameData = Data(count: width * viewHeight * 4)
                // 顶部固定吸顶栏
                let headerSlice = makeSolidBanner(width: width, height: headerH, r: 235, g: 240, b: 246, accentR: 40, accentG: 90, accentB: 180)
                // 中间滚动内容
                let bodySlice = cropDocumentData(contentDoc, width: width, yRange: scrollY..<(scrollY + contentViewH))
                // 底部固定吸底栏
                let footerSlice = makeSolidBanner(width: width, height: footerH, r: 242, g: 242, b: 245, accentR: 120, accentG: 120, accentB: 130)

                frameData.replaceSubrange(0..<(headerH * width * 4), with: headerSlice)
                frameData.replaceSubrange((headerH * width * 4)..<((headerH + contentViewH) * width * 4), with: bodySlice)
                frameData.replaceSubrange(((headerH + contentViewH) * width * 4)..<(viewHeight * width * 4), with: footerSlice)

                // 在右侧 12px 区域绘制随滚动位置变化的滚动条，测试水平剔除抗干扰
                paintScrollbar(into: &frameData, width: width, height: viewHeight, thumbY: barPos)

                return frameData.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            let steps = [0, 110, 250, 410, 620]
            try assertEqual(stitcher.ingest(makeViewport(steps[0], 65)), .initialized(totalHeight: viewHeight))
            for i in 1..<steps.count {
                let delta = steps[i] - steps[i - 1]
                try assertEqual(
                    stitcher.ingest(makeViewport(steps[i], 65 + i * 55)),
                    .appended(deltaY: delta, totalHeight: viewHeight + steps[i])
                )
            }

            let finalCG = stitcher.makeFinalImage()!
            try assertEqual(finalCG.height, viewHeight + steps.last!)

            // 检查拼接中间主体区域与原始文档内容（去掉右侧 14px 滚动条）逐像素一致，吸顶/吸底栏仅在首尾各出现一次
            let stitched = ScrollFramePixels(cgImage: finalCG)!
            let expectedMiddleRange = headerH..<(finalCG.height - footerH)
            let expectedBodyHeight = expectedMiddleRange.count
            try assertEqual(expectedBodyHeight, contentViewH + steps.last!)

            let mismatchRows = countMismatchedRowsIgnoringRightEdge(
                stitched: stitched,
                stitchedYStart: headerH,
                reference: contentDoc,
                referenceWidth: width,
                rowCount: expectedBodyHeight,
                ignoreRightPixels: 16
            )
            try assertEqual(mismatchRows, 0, "固定吸顶栏/吸底栏与滚动条不得造成任何正文行错位或重影")
        }

        runTest("滚动长截图拼接：半透明毛玻璃吸顶栏下二阶段接缝定位不重影") {
            let width = 360
            let viewHeight = 460
            let headerH = 56
            let docHeight = 1100
            let doc = makeRichDocumentPixels(width: width, height: docHeight)

            let makeFrostedFrame: (Int) -> ScrollFramePixels = { scrollY in
                var frame = cropDocumentData(doc, width: width, yRange: scrollY..<(scrollY + viewHeight))
                // 前 56 行叠加 75% 不透明深色毛玻璃顶栏（带文字色带与底部分割线）
                frame.withUnsafeMutableBytes { raw in
                    guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                    for y in 0..<headerH {
                        let row = base.advanced(by: y * width * 4)
                        let isHeaderText = (y >= 18 && y <= 34)
                        let isBorder = (y >= headerH - 2)
                        for x in 0..<width {
                            let off = x * 4
                            let hr: Double = isBorder ? 180 : (isHeaderText && x >= 40 && x <= 200 ? 245 : 34)
                            let hg: Double = isBorder ? 185 : (isHeaderText && x >= 40 && x <= 200 ? 245 : 38)
                            let hb: Double = isBorder ? 195 : (isHeaderText && x >= 40 && x <= 200 ? 245 : 46)
                            let alpha = 0.78
                            row[off] = UInt8(min(255, max(0, Int(hb * alpha + Double(row[off]) * (1 - alpha)))))
                            row[off + 1] = UInt8(min(255, max(0, Int(hg * alpha + Double(row[off + 1]) * (1 - alpha)))))
                            row[off + 2] = UInt8(min(255, max(0, Int(hr * alpha + Double(row[off + 2]) * (1 - alpha)))))
                        }
                    }
                }
                return frame.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            let steps = [0, 90, 210, 340]
            try assertEqual(stitcher.ingest(makeFrostedFrame(steps[0])), .initialized(totalHeight: viewHeight))
            for i in 1..<steps.count {
                let delta = steps[i] - steps[i - 1]
                try assertEqual(
                    stitcher.ingest(makeFrostedFrame(steps[i])),
                    .appended(deltaY: delta, totalHeight: viewHeight + steps[i])
                )
            }

            let finalCG = stitcher.makeFinalImage()!
            let stitched = ScrollFramePixels(cgImage: finalCG)!
            // 接缝避开半透明顶栏，顶栏下方全部正文应与真实文档精确对齐
            let mismatchRows = countMismatchedRowsIgnoringRightEdge(
                stitched: stitched,
                stitchedYStart: headerH,
                reference: doc,
                referenceStartY: headerH,
                referenceWidth: width,
                rowCount: finalCG.height - headerH,
                ignoreRightPixels: 0
            )
            try assertEqual(mismatchRows, 0, "半透明顶栏下方拼接行必须零错位")
        }

        runTest("滚动长截图拼接：大面积留白加稀疏文本行仍精准对齐") {
            let width = 340
            let viewHeight = 480
            let docHeight = 1200
            var doc = Data(repeating: 255, count: width * docHeight * 4)
            // 仅在稀疏行绘制深色文本条，其余超过 90% 为纯白背景
            for lineY in [110, 270, 410, 560, 720, 880, 1040] {
                paintTextBar(into: &doc, width: width, y: lineY, height: 14, barWidth: 160 + (lineY % 70), seed: lineY)
            }

            let makeFrame: (Int) -> ScrollFramePixels = { y in
                let slice = cropDocumentData(doc, width: width, yRange: y..<(y + viewHeight))
                return slice.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            try assertEqual(stitcher.ingest(makeFrame(0)), .initialized(totalHeight: viewHeight))
            try assertEqual(stitcher.ingest(makeFrame(120)), .appended(deltaY: 120, totalHeight: viewHeight + 120))
            try assertEqual(stitcher.ingest(makeFrame(285)), .appended(deltaY: 165, totalHeight: viewHeight + 285))
            try assertEqual(stitcher.ingest(makeFrame(470)), .appended(deltaY: 185, totalHeight: viewHeight + 470))

            let finalCG = stitcher.makeFinalImage()!
            try assertEqual(ScrollFramePixels(cgImage: finalCG)!.data, cropDocumentData(doc, width: width, yRange: 0..<(viewHeight + 470)))
        }

        runTest("滚动长截图拼接：静止帧、微滚、回滚、失配与局部动态干扰处理") {
            let width = 320
            let viewHeight = 400
            let docHeight = 1000
            let doc = makeRichDocumentPixels(width: width, height: docHeight)

            let makeFrame: (Int, Bool) -> ScrollFramePixels = { scrollY, withBlinkingCursor in
                var slice = cropDocumentData(doc, width: width, yRange: scrollY..<(scrollY + viewHeight))
                if withBlinkingCursor {
                    // 在内容区局部加一个 22x18 的高对比闪烁块（占比远低于 20% 修剪比例）
                    paintSolidBox(into: &slice, width: width, rect: CGRect(x: 90, y: 210, width: 22, height: 18), r: 255, g: 30, b: 30)
                }
                return slice.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 8)
            try assertEqual(stitcher.ingest(makeFrame(0, false)), .initialized(totalHeight: viewHeight))

            // 1. 静止重复帧 -> unchanged
            try assertEqual(stitcher.ingest(makeFrame(0, false)), .unchanged)

            // 2. 极小微滚（3px < 8px）-> unchanged，且累计到 12px 后一次性正常提交
            try assertEqual(stitcher.ingest(makeFrame(3, false)), .unchanged)
            try assertEqual(stitcher.ingest(makeFrame(12, false)), .appended(deltaY: 12, totalHeight: viewHeight + 12))

            // 3. 向下滚动叠加局部闪烁块干扰 -> 仍正常匹配提交
            try assertEqual(stitcher.ingest(makeFrame(120, true)), .appended(deltaY: 108, totalHeight: viewHeight + 120))

            // 4. 向上回滚 -> scrolledUp，不破坏已拼接画布
            try assertEqual(stitcher.ingest(makeFrame(40, false)), .scrolledUp)
            try assertEqual(stitcher.totalHeight, viewHeight + 120)

            // 5. 滚太快无重叠 -> unmatched，保留现有内容
            try assertEqual(stitcher.ingest(makeFrame(580, false)), .unmatched)
            try assertEqual(stitcher.totalHeight, viewHeight + 120)

            // 6. 回到重叠区间继续向下滚动 -> 无缝续接
            try assertEqual(stitcher.ingest(makeFrame(240, false)), .appended(deltaY: 120, totalHeight: viewHeight + 240))
        }

        runTest("滚动长截图拼接：达到最大高度上限后保护并支持预览与成图") {
            let width = 300
            let viewHeight = 300
            let doc = makeRichDocumentPixels(width: width, height: 1000)

            let makeFrame: (Int) -> ScrollFramePixels = { y in
                let slice = cropDocumentData(doc, width: width, yRange: y..<(y + viewHeight))
                return slice.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            let stitcher = ScrollScreenshotStitcher(maxOutputHeight: 500, previewMaxWidth: 112, minCommitDeltaY: 4)
            try assertEqual(stitcher.ingest(makeFrame(0)), .initialized(totalHeight: 300))
            try assertEqual(stitcher.ingest(makeFrame(150)), .appended(deltaY: 150, totalHeight: 450))
            // 下一步将达到 580 > 500，应被截停并返回 reachedMaxHeight
            try assertEqual(stitcher.ingest(makeFrame(280)), .reachedMaxHeight(totalHeight: 450))

            let preview = stitcher.makePreviewImage(maxHeightPixels: 1600)
            let expectedScaledHeight = Int(round(450.0 * 112.0 / 300.0))
            try assertTrue(preview != nil && preview!.width == 112 && abs(preview!.height - expectedScaledHeight) <= 2)
            let truncatedPreview = stitcher.makePreviewImage(maxHeightPixels: 100)
            try assertTrue(truncatedPreview != nil && truncatedPreview!.width == 112 && truncatedPreview!.height == 100)
            try assertTrue(stitcher.capacityProgress >= 0.89 && stitcher.capacityProgress <= 0.91)

            let finalCG = stitcher.makeFinalImage()
            try assertTrue(finalCG != nil && finalCG!.width == 300 && finalCG!.height == 450)
        }

        runTest("滚动长截图几何换算：四周遮罩、工具条与尺寸徽标位置") {
            let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
            let selection = CGRect(x: 200, y: 150, width: 600, height: 500)
            let masks = ScrollCaptureGeometry.dimMaskFrames(selectionInScreen: selection, screenFrame: screen)
            try assertEqual(masks.count, 4)
            for mask in masks {
                try assertTrue(mask.intersection(selection).isNull || mask.intersection(selection).isEmpty)
            }
            let totalArea = masks.reduce(CGFloat(0)) { $0 + $1.width * $1.height } + selection.width * selection.height
            try assertEqual(totalArea, screen.width * screen.height)

            // 贴左上角与底边时，不生成 0 宽或 0 高矩形
            let edgeSelection = CGRect(x: 0, y: 0, width: 400, height: 900)
            let edgeMasks = ScrollCaptureGeometry.dimMaskFrames(selectionInScreen: edgeSelection, screenFrame: screen)
            try assertEqual(edgeMasks.count, 1)
            try assertEqual(edgeMasks[0], CGRect(x: 400, y: 0, width: 1040, height: 900))

            let bars = ScrollCaptureGeometry.toolbarFrames(
                selection: selection,
                containerBounds: screen,
                leftSize: CGSize(width: 140, height: 34),
                rightSize: CGSize(width: 210, height: 34)
            )
            try assertEqual(bars.left.minY, bars.right.minY)
            try assertTrue(bars.left.maxX <= bars.right.minX - 12)
            try assertTrue(bars.right.maxY <= selection.minY - 8)

            let badge = ScrollCaptureGeometry.sizeBadgeFrame(
                selection: selection,
                containerBounds: screen,
                badgeSize: CGSize(width: 110, height: 22)
            )
            try assertEqual(badge.minX, selection.minX)
            try assertEqual(badge.minY, selection.maxY + 6)
        }

        runTest("滚动长截图拼接：LZ4 条带压缩与默认超长图上限") {
            let defaultStitcher = ScrollScreenshotStitcher()
            try assertEqual(defaultStitcher.maxOutputHeight, 32_768)
            try assertEqual(defaultStitcher.maxRawBytes, 512 * 1024 * 1024)
            try assertEqual(defaultStitcher.maxCompressedBytes, 128 * 1024 * 1024)

            let width = 480
            let viewHeight = 400
            let docHeight = 1600
            let doc = makeRichDocumentPixels(width: width, height: docHeight)

            let makeFrame: (Int) -> ScrollFramePixels = { y in
                let slice = cropDocumentData(doc, width: width, yRange: y..<(y + viewHeight))
                return slice.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            try assertEqual(stitcher.ingest(makeFrame(0)), .initialized(totalHeight: viewHeight))
            var offset = 0
            while offset + 180 <= docHeight - viewHeight {
                offset += 180
                let outcome = stitcher.ingest(makeFrame(offset))
                try assertEqual(outcome, .appended(deltaY: 180, totalHeight: viewHeight + offset))
            }
            offset = docHeight - viewHeight
            try assertEqual(stitcher.ingest(makeFrame(offset)), .appended(deltaY: offset - 1080, totalHeight: docHeight))

            let committedRawBytes = (docHeight - viewHeight) * width * 4
            try assertTrue(stitcher.storedStripBytes > 0 && stitcher.storedStripBytes < committedRawBytes / 3,
                           "LZ4 压缩后占用应显著小于原始条带字节")

            let finalCG = stitcher.makeFinalImage()!
            try assertEqual(ScrollFramePixels(cgImage: finalCG)!.data, doc)
        }

        runTest("滚动长截图拼接：零拷贝入口与快滑大步长（低至 11% 重叠）") {
            let width = 360
            let viewHeight = 500
            let docHeight = 1800
            let doc = makeRichDocumentPixels(width: width, height: docHeight)

            let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            let ingestDirect: (Int) -> ScrollStitchOutcome = { y in
                let slice = cropDocumentData(doc, width: width, yRange: y..<(y + viewHeight))
                return slice.withUnsafeBytes { raw in
                    stitcher.ingest(
                        baseAddress: raw.baseAddress!,
                        width: width,
                        height: viewHeight,
                        bytesPerRow: width * 4
                    )
                }
            }

            try assertEqual(ingestDirect(0), .initialized(totalHeight: viewHeight))
            // 静止帧零拷贝快速返回 unchanged
            try assertEqual(ingestDirect(0), .unchanged)
            // 单帧跳跃 430px（86% 视口，仅留 14% 重叠）
            try assertEqual(ingestDirect(430), .appended(deltaY: 430, totalHeight: viewHeight + 430))
            // 单帧跳跃 445px（89% 视口，仅留 11% 重叠）
            try assertEqual(ingestDirect(875), .appended(deltaY: 445, totalHeight: viewHeight + 875))
            // 正常步长收尾
            try assertEqual(ingestDirect(1250), .appended(deltaY: 375, totalHeight: viewHeight + 1250))

            let finalCG = stitcher.makeFinalImage()!
            try assertEqual(finalCG.height, viewHeight + 1250)
            try assertEqual(ScrollFramePixels(cgImage: finalCG)!.data, cropDocumentData(doc, width: width, yRange: 0..<(viewHeight + 1250)))
        }

        runTest("滚动长截图拼接：细笔画 Retina 文本、非 4 倍数位移与亚像素抖动") {
            let width = 720
            let viewHeight = 640
            let docHeight = 2000
            var doc = Data(repeating: 252, count: width * docHeight * 4)
            // 每隔 22px 绘制仅 2px 粗的细笔画横线与短字符块，模拟高分屏细字体
            for lineY in stride(from: 10, to: docHeight - 10, by: 22) {
                paintTextBar(into: &doc, width: width, y: lineY, height: 2, barWidth: 260 + (lineY * 19) % 300, seed: lineY)
                paintTextBar(into: &doc, width: width, y: lineY + 4, height: 2, barWidth: 180 + (lineY * 11) % 240, seed: lineY + 7)
            }

            let makeJitteredFrame: (Int, Int) -> ScrollFramePixels = { offsetY, jitter in
                var slice = cropDocumentData(doc, width: width, yRange: offsetY..<(offsetY + viewHeight))
                if jitter != 0 {
                    slice.withUnsafeMutableBytes { raw in
                        guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                        let count = width * viewHeight * 4
                        var i = 0
                        while i < count {
                            base[i] = UInt8(min(255, max(0, Int(base[i]) + jitter)))
                            base[i + 1] = UInt8(min(255, max(0, Int(base[i + 1]) + jitter)))
                            base[i + 2] = UInt8(min(255, max(0, Int(base[i + 2]) + jitter)))
                            i += 4
                        }
                    }
                }
                return slice.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            let offsets = [0, 23, 60, 118, 197, 310, 497, 839] // 步长分别为 23, 37, 58, 79, 113, 187, 342
            try assertEqual(stitcher.ingest(makeJitteredFrame(offsets[0], 0)), .initialized(totalHeight: viewHeight))
            for i in 1..<offsets.count {
                let delta = offsets[i] - offsets[i - 1]
                let jitter = (i % 2 == 0) ? 2 : -2
                try assertEqual(
                    stitcher.ingest(makeJitteredFrame(offsets[i], jitter)),
                    .appended(deltaY: delta, totalHeight: viewHeight + offsets[i]),
                    "细笔画非 4 倍数位移 dy=\(delta) 必须稳定匹配"
                )
            }
            let finalCG = stitcher.makeFinalImage()!
            try assertEqual(finalCG.height, viewHeight + offsets.last!)
        }

        runTest("滚动长截图拼接：多栏固定侧边栏与右侧固定面板隔离") {
            let width = 800
            let viewHeight = 520
            let leftBarW = 280   // 左 35% 固定侧栏
            let rightBarW = 160  // 右 20% 固定面板
            let middleStart = leftBarW
            let middleW = width - leftBarW - rightBarW // 仅中间 45% 滚动

            let staticSidebar = makeRichDocumentPixels(width: leftBarW, height: viewHeight)
            let staticInspector = makeRichDocumentPixels(width: rightBarW, height: viewHeight)
            let middleDocH = 1400
            let middleDoc = makeRichDocumentPixels(width: middleW, height: middleDocH)

            let makeMultiPaneFrame: (Int) -> ScrollFramePixels = { scrollY in
                var frame = Data(count: width * viewHeight * 4)
                frame.withUnsafeMutableBytes { dstRaw in
                    staticSidebar.withUnsafeBytes { leftRaw in
                        middleDoc.withUnsafeBytes { midRaw in
                            staticInspector.withUnsafeBytes { rightRaw in
                                let dst = dstRaw.bindMemory(to: UInt8.self).baseAddress!
                                let left = leftRaw.bindMemory(to: UInt8.self).baseAddress!
                                let mid = midRaw.bindMemory(to: UInt8.self).baseAddress!
                                let right = rightRaw.bindMemory(to: UInt8.self).baseAddress!
                                for y in 0..<viewHeight {
                                    let dstRow = dst.advanced(by: y * width * 4)
                                    memcpy(dstRow, left.advanced(by: y * leftBarW * 4), leftBarW * 4)
                                    memcpy(dstRow.advanced(by: middleStart * 4), mid.advanced(by: (scrollY + y) * middleW * 4), middleW * 4)
                                    memcpy(dstRow.advanced(by: (middleStart + middleW) * 4), right.advanced(by: y * rightBarW * 4), rightBarW * 4)
                                }
                            }
                        }
                    }
                }
                return frame.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            let offsets = [0, 95, 230, 390, 580]
            try assertEqual(stitcher.ingest(makeMultiPaneFrame(offsets[0])), .initialized(totalHeight: viewHeight))
            for i in 1..<offsets.count {
                let delta = offsets[i] - offsets[i - 1]
                try assertEqual(
                    stitcher.ingest(makeMultiPaneFrame(offsets[i])),
                    .appended(deltaY: delta, totalHeight: viewHeight + offsets[i]),
                    "多栏固定侧栏界面下必须仅依据动态中间栏完成拼接"
                )
            }

            let finalCG = stitcher.makeFinalImage()!
            let stitched = ScrollFramePixels(cgImage: finalCG)!
            try assertEqual(finalCG.height, viewHeight + offsets.last!)

            // 校验中间滚动区域像素与源文档完全一致
            var midMismatches = 0
            stitched.data.withUnsafeBytes { sRaw in
                middleDoc.withUnsafeBytes { mRaw in
                    let sBase = sRaw.bindMemory(to: UInt8.self).baseAddress!
                    let mBase = mRaw.bindMemory(to: UInt8.self).baseAddress!
                    for y in 0..<finalCG.height {
                        let sMid = sBase.advanced(by: y * stitched.bytesPerRow + (middleStart + 16) * 4)
                        let mRow = mBase.advanced(by: y * middleW * 4 + 16 * 4)
                        if memcmp(sMid, mRow, (middleW - 32) * 4) != 0 {
                            midMismatches += 1
                        }
                    }
                }
            }
            try assertEqual(midMismatches, 0, "多栏中间滚动内容必须零错位")
        }

        runTest("滚动长截图拼接：暗色模式短行与悬停高亮条") {
            let width = 440
            let viewHeight = 480
            let docHeight = 1400
            // #1C1C1E 暗色背景 (R=28, G=28, B=30)
            var doc = Data(count: width * docHeight * 4)
            doc.withUnsafeMutableBytes { raw in
                let base = raw.bindMemory(to: UInt8.self).baseAddress!
                for i in stride(from: 0, to: width * docHeight * 4, by: 4) {
                    base[i] = 30
                    base[i + 1] = 28
                    base[i + 2] = 28
                    base[i + 3] = 255
                }
            }
            // 仅占约 20% 宽度的短文本条（各行长度与色调不同，模拟真实聊天/终端行）
            for lineY in stride(from: 24, to: docHeight - 24, by: 36) {
                let barW = 55 + (lineY * 13) % 85
                let r = UInt8(160 + (lineY * 17) % 80)
                let g = UInt8(180 + (lineY * 29) % 65)
                let b = UInt8(190 + (lineY * 41) % 60)
                paintSolidBox(into: &doc, width: width, rect: CGRect(x: 42, y: lineY, width: barW, height: 10), r: r, g: g, b: b)
            }

            let makeDarkFrame: (Int) -> ScrollFramePixels = { scrollY in
                var slice = cropDocumentData(doc, width: width, yRange: scrollY..<(scrollY + viewHeight))
                // 模拟鼠标在 y=180..<212 处的固定悬停高亮条（提亮 10 灰度）
                slice.withUnsafeMutableBytes { raw in
                    let base = raw.bindMemory(to: UInt8.self).baseAddress!
                    for y in 180..<212 {
                        let row = base.advanced(by: y * width * 4)
                        for x in 20..<(width - 20) {
                            let off = x * 4
                            row[off] = UInt8(min(255, Int(row[off]) + 10))
                            row[off + 1] = UInt8(min(255, Int(row[off + 1]) + 10))
                            row[off + 2] = UInt8(min(255, Int(row[off + 2]) + 10))
                        }
                    }
                }
                return slice.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            let steps = [0, 74, 185, 340, 520]
            try assertEqual(stitcher.ingest(makeDarkFrame(steps[0])), .initialized(totalHeight: viewHeight))
            for i in 1..<steps.count {
                let delta = steps[i] - steps[i - 1]
                try assertEqual(
                    stitcher.ingest(makeDarkFrame(steps[i])),
                    .appended(deltaY: delta, totalHeight: viewHeight + steps[i]),
                    "暗色短行+悬停高亮场景 dy=\(delta) 必须正常拼接"
                )
            }
        }

        runTest("滚动长截图拼接：大尺寸 Retina（1280×1000）零拷贝快速连续滚动") {
            let width = 1280
            let viewHeight = 1000
            let docHeight = 3200
            let doc = makeRichDocumentPixels(width: width, height: docHeight)

            let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            let ingestDirect: (Int) -> ScrollStitchOutcome = { y in
                let slice = cropDocumentData(doc, width: width, yRange: y..<(y + viewHeight))
                return slice.withUnsafeBytes { raw in
                    stitcher.ingest(
                        baseAddress: raw.baseAddress!,
                        width: width,
                        height: viewHeight,
                        bytesPerRow: width * 4
                    )
                }
            }

            let steps = [0, 310, 790, 1310, 1750, 2200]
            try assertEqual(ingestDirect(steps[0]), .initialized(totalHeight: viewHeight))
            for i in 1..<steps.count {
                let delta = steps[i] - steps[i - 1]
                try assertEqual(
                    ingestDirect(steps[i]),
                    .appended(deltaY: delta, totalHeight: viewHeight + steps[i])
                )
            }

            let finalCG = stitcher.makeFinalImage()!
            try assertEqual(finalCG.width, width)
            try assertEqual(finalCG.height, docHeight)
            try assertEqual(ScrollFramePixels(cgImage: finalCG)!.data, doc)
        }

        runTest("滚动长截图拼接：从下往上滚动普通文档变步长逐像素一致") {
            let width = 360
            let viewHeight = 440
            let docHeight = 1280
            let doc = makeRichDocumentPixels(width: width, height: docHeight)

            let makeFrame: (Int) -> ScrollFramePixels = { y in
                let slice = cropDocumentData(doc, width: width, yRange: y..<(y + viewHeight))
                return slice.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            let scrollYs = [840, 793, 701, 560, 388, 175, 0]
            try assertEqual(stitcher.ingest(makeFrame(scrollYs[0])), .initialized(totalHeight: viewHeight))
            try assertEqual(stitcher.direction, .undecided)

            for i in 1..<scrollYs.count {
                let upDelta = scrollYs[i - 1] - scrollYs[i]
                let expectedHeight = viewHeight + (scrollYs[0] - scrollYs[i])
                try assertEqual(
                    stitcher.ingest(makeFrame(scrollYs[i])),
                    .appended(deltaY: upDelta, totalHeight: expectedHeight)
                )
                try assertEqual(stitcher.direction, .up)
            }

            let finalCG = stitcher.makeFinalImage()!
            try assertEqual(finalCG.height, docHeight)
            try assertEqual(ScrollFramePixels(cgImage: finalCG)!.data, doc, "从下往上拼接结果必须从上到下逐像素一致")
        }

        runTest("滚动长截图拼接：聊天与多栏窗口从下往上滚动、回弹校验与顶部预览") {
            let width = 640
            let viewHeight = 540
            let leftBarW = 160
            let headerH = 48
            let footerH = 110
            let contentViewH = viewHeight - headerH - footerH // 382
            let contentW = width - leftBarW // 480
            let contentDocH = 1200

            // 暗色背景静态左侧栏、顶部标题栏与底部较厚输入框
            let sidebar = makeSolidBanner(width: leftBarW, height: viewHeight, r: 30, g: 32, b: 38, accentR: 72, accentG: 118, accentB: 210)
            let header = makeSolidBanner(width: contentW, height: headerH, r: 36, g: 38, b: 44, accentR: 210, accentG: 215, accentB: 225)
            let footer = makeSolidBanner(width: contentW, height: footerH, r: 34, g: 36, b: 42, accentR: 90, accentG: 145, accentB: 235)

            var contentDoc = Data(count: contentW * contentDocH * 4)
            contentDoc.withUnsafeMutableBytes { raw in
                let base = raw.bindMemory(to: UInt8.self).baseAddress!
                for i in stride(from: 0, to: contentW * contentDocH * 4, by: 4) {
                    base[i] = 32; base[i + 1] = 28; base[i + 2] = 28; base[i + 3] = 255
                }
            }
            for blockY in stride(from: 8, to: contentDocH - 18, by: 24) {
                paintTextBar(into: &contentDoc, width: contentW, y: blockY, height: 12, barWidth: 150 + (blockY * 13) % 240, seed: blockY)
            }

            let makeChatFrame: (Int, Int) -> ScrollFramePixels = { scrollY, barY in
                var frame = Data(count: width * viewHeight * 4)
                frame.withUnsafeMutableBytes { dstRaw in
                    sidebar.withUnsafeBytes { leftRaw in
                        header.withUnsafeBytes { headRaw in
                            contentDoc.withUnsafeBytes { bodyRaw in
                                footer.withUnsafeBytes { footRaw in
                                    let dst = dstRaw.bindMemory(to: UInt8.self).baseAddress!
                                    let left = leftRaw.bindMemory(to: UInt8.self).baseAddress!
                                    let head = headRaw.bindMemory(to: UInt8.self).baseAddress!
                                    let body = bodyRaw.bindMemory(to: UInt8.self).baseAddress!
                                    let foot = footRaw.bindMemory(to: UInt8.self).baseAddress!

                                    for y in 0..<viewHeight {
                                        let dstRow = dst.advanced(by: y * width * 4)
                                        memcpy(dstRow, left.advanced(by: y * leftBarW * 4), leftBarW * 4)
                                        let rightDst = dstRow.advanced(by: leftBarW * 4)
                                        if y < headerH {
                                            memcpy(rightDst, head.advanced(by: y * contentW * 4), contentW * 4)
                                        } else if y < headerH + contentViewH {
                                            let bodyY = scrollY + (y - headerH)
                                            memcpy(rightDst, body.advanced(by: bodyY * contentW * 4), contentW * 4)
                                        } else {
                                            let footY = y - (headerH + contentViewH)
                                            memcpy(rightDst, foot.advanced(by: footY * contentW * 4), contentW * 4)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                paintScrollbar(into: &frame, width: width, height: viewHeight, thumbY: barY)
                return frame.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            // 从最底部 818 开始向上按非 4 倍数步长滚动（43, 87, 134），然后测试向下回弹，再继续向上（215, 290）
            try assertEqual(stitcher.ingest(makeChatFrame(818, 380)), .initialized(totalHeight: viewHeight))
            try assertEqual(stitcher.ingest(makeChatFrame(775, 360)), .appended(deltaY: 43, totalHeight: viewHeight + 43))
            try assertEqual(stitcher.direction, .up)
            try assertEqual(stitcher.ingest(makeChatFrame(688, 320)), .appended(deltaY: 87, totalHeight: viewHeight + 130))
            try assertEqual(stitcher.ingest(makeChatFrame(554, 265)), .appended(deltaY: 134, totalHeight: viewHeight + 264))

            // 向下回弹应返回 scrolledDown 且不破坏已拼接高度
            try assertEqual(stitcher.ingest(makeChatFrame(620, 295)), .scrolledDown)
            try assertEqual(stitcher.totalHeight, viewHeight + 264)

            // 继续向上滚动无缝续接
            try assertEqual(stitcher.ingest(makeChatFrame(339, 175)), .appended(deltaY: 215, totalHeight: viewHeight + 479))
            try assertEqual(stitcher.ingest(makeChatFrame(49, 60)), .appended(deltaY: 290, totalHeight: viewHeight + 769))

            let expectedUpPreviewH = Int(round(Double(viewHeight + 769) * 224.0 / Double(width)))
            let preview = stitcher.makePreviewImage(maxHeightPixels: 1600)
            try assertTrue(preview != nil && preview!.width == 224 && abs(preview!.height - expectedUpPreviewH) <= 2)
            let truncatedUpPreview = stitcher.makePreviewImage(maxHeightPixels: 180)
            try assertTrue(truncatedUpPreview != nil && truncatedUpPreview!.width == 224 && truncatedUpPreview!.height == 180)

            let finalCG = stitcher.makeFinalImage()!
            let stitched = ScrollFramePixels(cgImage: finalCG)!
            try assertEqual(finalCG.height, viewHeight + 769)

            // 校验聊天正文区 [headerH ..< finalH - footerH]（右侧栏区域且去掉最右 16px 滚动条）与 contentDoc[49..<1200] 完全一致
            var mismatches = 0
            stitched.data.withUnsafeBytes { sRaw in
                contentDoc.withUnsafeBytes { cRaw in
                    let sBase = sRaw.bindMemory(to: UInt8.self).baseAddress!
                    let cBase = cRaw.bindMemory(to: UInt8.self).baseAddress!
                    let rowCount = finalCG.height - headerH - footerH
                    let compareBytes = (contentW - 16) * 4
                    for offset in 0..<rowCount {
                        let sPtr = sBase.advanced(by: (headerH + offset) * stitched.bytesPerRow + leftBarW * 4)
                        let cPtr = cBase.advanced(by: (49 + offset) * contentW * 4)
                        if memcmp(sPtr, cPtr, compareBytes) != 0 {
                            mismatches += 1
                        }
                    }
                }
            }
            try assertEqual(mismatches, 0, "向上滚动拼接的聊天正文区必须从上到下零错位且首尾仅保留一次")
        }

        runTest("滚动长截图拼接：大段纯色空白导致静态粗检过宽时回退搜索仍精准对齐") {
            let width = 480
            let viewHeight = 800
            let docHeight = 1400
            // 构造顶部 300px 与底部 280px 为大段纯暗色留白、仅中间带有独特文本的文档，使常规 topStatic/bottomStatic 误裁超 70%
            var doc = Data(count: width * docHeight * 4)
            doc.withUnsafeMutableBytes { raw in
                let base = raw.bindMemory(to: UInt8.self).baseAddress!
                for i in stride(from: 0, to: width * docHeight * 4, by: 4) {
                    base[i] = 28; base[i + 1] = 26; base[i + 2] = 26; base[i + 3] = 255
                }
            }
            for blockY in stride(from: 310, to: docHeight - 310, by: 18) {
                paintTextBar(into: &doc, width: width, y: blockY, height: 10, barWidth: 160 + (blockY * 11) % 200, seed: blockY)
            }

            let makeFrame: (Int) -> ScrollFramePixels = { y in
                let slice = cropDocumentData(doc, width: width, yRange: y..<(y + viewHeight))
                // 刻意让两帧顶部 300px 与底部 280px 视觉上近乎纯色（模拟大段代码空白/页尾留白）
                return slice.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            try assertEqual(stitcher.ingest(makeFrame(420)), .initialized(totalHeight: viewHeight))
            // 向上滚动 220px：若 activeH 仅 220px，maxDy 只有 192px 将直接超界脱节；回退放宽后应稳定接住
            try assertEqual(stitcher.ingest(makeFrame(200)), .appended(deltaY: 220, totalHeight: viewHeight + 220))
            try assertEqual(stitcher.direction, .up)
            try assertEqual(stitcher.ingest(makeFrame(0)), .appended(deltaY: 200, totalHeight: viewHeight + 420))

            let finalCG = stitcher.makeFinalImage()!
            try assertEqual(finalCG.height, viewHeight + 420)
            let expectedSlice = cropDocumentData(doc, width: width, yRange: 0..<(viewHeight + 420))
            try assertEqual(ScrollFramePixels(cgImage: finalCG)!.data, expectedSlice)
        }

        runTest("滚动长截图拼接：聊天跨轮次顶部粘性标题切换加底部输入栏遮挡不脱节") {
            let width = 640
            let viewHeight = 540
            let headerH = 130
            let footerH = 110
            let contentViewH = viewHeight - headerH - footerH // 300
            let docH = 980

            let footer = makeSolidBanner(width: width, height: footerH, r: 34, g: 36, b: 42, accentR: 95, accentG: 145, accentB: 235)
            var doc = Data(count: width * docH * 4)
            doc.withUnsafeMutableBytes { raw in
                let base = raw.bindMemory(to: UInt8.self).baseAddress!
                for i in stride(from: 0, to: width * docH * 4, by: 4) {
                    base[i] = 30; base[i + 1] = 28; base[i + 2] = 28; base[i + 3] = 255
                }
            }
            for blockY in stride(from: 6, to: docH - 14, by: 16) {
                paintTextBar(into: &doc, width: width, y: blockY, height: 9, barWidth: 220 + (blockY * 17) % 260, seed: blockY)
            }

            let makeStickyFrame: (Int, Int) -> ScrollFramePixels = { scrollY, headerSeed in
                // 每轮次顶部 130px 粘性提问卡片完全变化，使 topStatic 无法剥离，重叠区内近 40% 显著行不随正文移动
                var stickyHeader = Data(count: width * headerH * 4)
                stickyHeader.withUnsafeMutableBytes { raw in
                    let base = raw.bindMemory(to: UInt8.self).baseAddress!
                    for i in stride(from: 0, to: width * headerH * 4, by: 4) {
                        base[i] = 44; base[i + 1] = 40; base[i + 2] = 40; base[i + 3] = 255
                    }
                }
                for hy in stride(from: 10, to: headerH - 16, by: 18) {
                    paintTextBar(into: &stickyHeader, width: width, y: hy, height: 10, barWidth: 180 + ((hy + headerSeed) % 220), seed: hy + headerSeed)
                }

                var frame = Data(count: width * viewHeight * 4)
                frame.withUnsafeMutableBytes { dstRaw in
                    stickyHeader.withUnsafeBytes { hRaw in
                        doc.withUnsafeBytes { dRaw in
                            footer.withUnsafeBytes { fRaw in
                                let dst = dstRaw.bindMemory(to: UInt8.self).baseAddress!
                                let head = hRaw.bindMemory(to: UInt8.self).baseAddress!
                                let body = dRaw.bindMemory(to: UInt8.self).baseAddress!
                                let foot = fRaw.bindMemory(to: UInt8.self).baseAddress!
                                memcpy(dst, head, headerH * width * 4)
                                memcpy(dst.advanced(by: headerH * width * 4), body.advanced(by: scrollY * width * 4), contentViewH * width * 4)
                                memcpy(dst.advanced(by: (headerH + contentViewH) * width * 4), foot, footerH * width * 4)
                            }
                        }
                    }
                }
                return frame.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            try assertEqual(stitcher.ingest(makeStickyFrame(620, 101)), .initialized(totalHeight: viewHeight))
            try assertEqual(stitcher.ingest(makeStickyFrame(500, 307)), .appended(deltaY: 120, totalHeight: viewHeight + 120))
            try assertEqual(stitcher.direction, .up)
            try assertEqual(stitcher.ingest(makeStickyFrame(370, 509)), .appended(deltaY: 130, totalHeight: viewHeight + 250))
            try assertEqual(stitcher.ingest(makeStickyFrame(210, 719)), .appended(deltaY: 160, totalHeight: viewHeight + 410))
            try assertEqual(stitcher.ingest(makeStickyFrame(40, 911)), .appended(deltaY: 170, totalHeight: viewHeight + 580))

            let finalCG = stitcher.makeFinalImage()!
            try assertEqual(finalCG.height, viewHeight + 580)
            let stitched = ScrollFramePixels(cgImage: finalCG)!
            let mismatches = countMismatchedRowsIgnoringRightEdge(
                stitched: stitched,
                stitchedYStart: headerH,
                reference: doc,
                referenceStartY: 40,
                referenceWidth: width,
                rowCount: finalCG.height - headerH - footerH,
                ignoreRightPixels: 0
            )
            try assertEqual(mismatches, 0)
        }

        runTest("滚动长截图几何换算：AppKit 与 Quartz 全局多屏坐标转换") {
            let primaryHeight: CGFloat = 900
            let mainRect = CGRect(x: 120, y: 200, width: 600, height: 400)
            let quartzMain = ScrollCaptureGeometry.quartzRect(fromAppKitRect: mainRect, primaryScreenHeight: primaryHeight)
            try assertEqual(quartzMain, CGRect(x: 120, y: 300, width: 600, height: 400))

            // 副屏在主屏左侧且底边低于主屏（负 y 坐标）
            let secondaryRect = CGRect(x: -1280, y: -120, width: 800, height: 500)
            let quartzSecondary = ScrollCaptureGeometry.quartzRect(fromAppKitRect: secondaryRect, primaryScreenHeight: primaryHeight)
            try assertEqual(quartzSecondary, CGRect(x: -1280, y: 520, width: 800, height: 500))
        }

        runTest("滚动长截图输入控制：正负号自学习、闭环背压限速、惯性抑制与触顶单向锁滚") {
            // 1. 闭环在途预算（42% 选区高度，400pt 对应 maxInFlightPoints = 168pt）
            var ctrl = ScrollInputController(selectionHeightPoints: 400)
            try assertEqual(ctrl.maxInFlightPoints, 168.0)
            try assertEqual(ctrl.isWithinActivityWindow(at: 10.0), false)

            // 正常滚动透传 + noteStitchCommitted 及时回充预算
            try assertEqual(ctrl.handleScrollWheel(deltaPoints: 50, at: 10.00), .passThrough)
            try assertTrue(abs(ctrl.inFlightEstimatedPoints - 55.0) < 0.01)
            try assertEqual(ctrl.isWithinActivityWindow(at: 10.20), true)
            ctrl.noteStitchCommitted(deltaPoints: 55.0, at: 10.02)
            try assertEqual(ctrl.inFlightEstimatedPoints, 0.0)
            try assertEqual(ctrl.lockedScrollSign, 1)

            // 静止超过 0.60s 后退出活动窗口（触发静止免误报跳过动画）
            try assertEqual(ctrl.isWithinActivityWindow(at: 10.70), false)

            // 目标应用未提交确认前连续快甩：先 .passThrough 吃进半程，再 .scale 截尾，再 .block 拦截
            try assertEqual(ctrl.handleScrollWheel(deltaPoints: 100, at: 11.00), .passThrough)
            let secondFling = ctrl.handleScrollWheel(deltaPoints: 100, at: 11.01)
            switch secondFling {
            case .scale(let factor):
                try assertTrue(factor > 0.05 && factor < 1.0)
            default:
                try assertTrue(false, "逼近在途上限应返回 .scale 截尾，实际得到 \(secondFling)")
            }
            // 在途耗尽后继续前冲直接拦截
            try assertEqual(ctrl.handleScrollWheel(deltaPoints: 40, at: 11.02), .block)

            // 一旦拼接器消化掉一帧位移，马上恢复放行
            ctrl.noteStitchCommitted(deltaPoints: 120.0, at: 11.04)
            try assertEqual(ctrl.handleScrollWheel(deltaPoints: 40, at: 11.05), .passThrough)

            // 惯性阶段收紧至 70%（117.6pt）并在脱节时立刻刹车
            ctrl.noteStitchCommitted(deltaPoints: 200.0, at: 11.06)
            try assertEqual(ctrl.handleScrollWheel(deltaPoints: 90, isContinuous: true, isMomentum: true, at: 11.10), .passThrough)
            let momentumClamp = ctrl.handleScrollWheel(deltaPoints: 40, isContinuous: true, isMomentum: true, at: 11.11)
            switch momentumClamp {
            case .scale, .block:
                break
            case .passThrough:
                try assertTrue(false, "惯性阶段应受更紧的 70% 上限约束")
            }
            ctrl.noteStitchUnmatched(at: 11.12)
            try assertEqual(ctrl.handleScrollWheel(deltaPoints: 20, isContinuous: true, isMomentum: true, at: 11.13), .block)

            // 反方向回滚（负号）即使刚触发阻尼/刹车也直接放行并清零在途预算
            try assertEqual(ctrl.handleScrollWheel(deltaPoints: -180, at: 11.14), .passThrough)
            try assertEqual(ctrl.inFlightEstimatedPoints, 0.0)

            // 触顶后：只拦前进正方向（+1），彻底放行反向回滚（-1）
            ctrl.setLimitReached(true)
            try assertEqual(ctrl.handleScrollWheel(deltaPoints: 15, at: 11.20), .block)
            try assertEqual(ctrl.handleScrollWheel(deltaPoints: -25, at: 11.22), .passThrough)

            // 2. 非自然滚动（传统滚轮负值前进）同样对称自学习为 -1
            var negCtrl = ScrollInputController(selectionHeightPoints: 500)
            try assertEqual(negCtrl.handleScrollWheel(deltaPoints: -40, at: 20.00), .passThrough)
            negCtrl.noteStitchCommitted(deltaPoints: 44.0, at: 20.02)
            try assertEqual(negCtrl.lockedScrollSign, -1)
            negCtrl.setLimitReached(true)
            try assertEqual(negCtrl.handleScrollWheel(deltaPoints: -20, at: 20.10), .block)
            try assertEqual(negCtrl.handleScrollWheel(deltaPoints: 20, at: 20.12), .passThrough)
        }

        runTest("滚动长截图输入控制：阶梯滚轮、窗口倍率自学习与防死锁时间泄压") {
            // 1. 阶梯鼠标滚轮：单格逐格放行至上限后拦截，多格加速事件按整数格缩放
            var wheelCtrl = ScrollInputController(selectionHeightPoints: 300) // maxInFlight = 126pt, 初始 discreteGain = 2.5
            try assertEqual(wheelCtrl.handleScrollWheel(deltaPoints: 20, isContinuous: false, discreteLineCount: 2, at: 1.00), .passThrough) // +50
            try assertEqual(wheelCtrl.handleScrollWheel(deltaPoints: 20, isContinuous: false, discreteLineCount: 2, at: 1.02), .passThrough) // +50 => 100
            // 剩余 26pt（10.4pt 输入），对 6 格（60pt -> 150pt）事件应截断缩放为 1 格
            let multiTick = wheelCtrl.handleScrollWheel(deltaPoints: 60, isContinuous: false, discreteLineCount: 6, at: 1.04)
            switch multiTick {
            case .scale(let factor):
                try assertTrue(abs(factor - (1.0 / 6.0)) < 0.02, "应按整数格截为 1/6，实际 \(factor)")
            default:
                try assertTrue(false, "多格滚轮逼近上限应按整数格 .scale，实际得到 \(multiTick)")
            }
            // 在途 125pt 已耗尽，后续单格直接拦截；停手 450ms 后归零恢复
            try assertEqual(wheelCtrl.handleScrollWheel(deltaPoints: 10, isContinuous: false, discreteLineCount: 1, at: 1.06), .block)
            try assertEqual(wheelCtrl.handleScrollWheel(deltaPoints: 10, isContinuous: false, discreteLineCount: 1, at: 1.55), .passThrough)

            // 2. 防死锁时间泄压：140ms 宽限期内坚决不泄压，超过 140ms 后温和泄压避免真触底卡死
            var decayCtrl = ScrollInputController(selectionHeightPoints: 300) // maxInFlight = 126
            let burstClamp = decayCtrl.handleScrollWheel(deltaPoints: 120, isContinuous: true, at: 5.00) // 132pt -> .scale 填满 126pt
            if case .scale = burstClamp {
            } else {
                try assertTrue(false, "首次超额 120pt 应触发 .scale 截尾")
            }
            // 宽限期内（100ms）仍保持闭环背压拦截
            try assertEqual(decayCtrl.handleScrollWheel(deltaPoints: 20, isContinuous: true, at: 5.10), .block)
            // 超过 140ms（到达 5.26s，超出宽限 120ms）已泄压约 43pt，恢复放行
            try assertEqual(decayCtrl.handleScrollWheel(deltaPoints: 10, isContinuous: true, at: 5.26), .passThrough)

            // 3. 倍率自学习：目标窗口 3 倍高速滚动时自动校准 continuousGain 接近 3.0
            var calCtrl = ScrollInputController(selectionHeightPoints: 600)
            try assertEqual(calCtrl.handleScrollWheel(deltaPoints: 30, isContinuous: true, at: 8.00), .passThrough)
            calCtrl.noteStitchCommitted(deltaPoints: 90, at: 8.02)
            try assertTrue(calCtrl.continuousGain > 2.5 && calCtrl.continuousGain <= 3.1, "continuousGain 应收敛到 3.0 附近，实际 \(calCtrl.continuousGain)")
        }

        runTest("滚动长截图拼接：滚轮先验在周期性重复纹理中优先命中真实大位移") {
            let width = 480
            let viewHeight = 460
            let period = 92 // 同时为 4 与 23 的整数倍，使相邻周期像素纹理严格对齐
            var doc = Data(repeating: 248, count: width * 660 * 4)
            for rowGroup in 0..<(560 / period + 1) {
                let baseY = rowGroup * period
                paintTextBar(into: &doc, width: width, y: baseY + 8, height: 14, barWidth: 260, seed: 42)
                paintTextBar(into: &doc, width: width, y: baseY + 36, height: 12, barWidth: 190, seed: 99)
                paintTextBar(into: &doc, width: width, y: baseY + 62, height: 10, barWidth: 310, seed: 123)
            }
            // 仅在 doc[560..<644]（对应 frame1 最底部 84px）放置独特新内容，保证两帧有差异但 dy=92 与 dy=184 重叠区误差均为 0
            for extraY in stride(from: 564, to: 636, by: 20) {
                paintTextBar(into: &doc, width: width, y: extraY, height: 12, barWidth: 340, seed: extraY)
            }

            let makeFrame: (Int) -> ScrollFramePixels = { y in
                let slice = cropDocumentData(doc, width: width, yRange: y..<(y + viewHeight))
                return slice.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            // 不传先验时，dy=92 与 dy=184 在重叠区误差均为 0，平局消歧保守取较小位移 92px
            let withoutPrior = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            try assertEqual(withoutPrior.ingest(makeFrame(0)), .initialized(totalHeight: viewHeight))
            let outcomeWithout = withoutPrior.ingest(makeFrame(184))
            try assertEqual(outcomeWithout, .appended(deltaY: 92, totalHeight: viewHeight + 92))

            // 传入真实滚轮估算先验 186px 后，消歧应精准命中真实大位移 184px
            let withPrior = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            try assertEqual(withPrior.ingest(makeFrame(0)), .initialized(totalHeight: viewHeight))
            let outcomeWith = withPrior.ingest(makeFrame(184), expectedDeltaY: 186)
            try assertEqual(outcomeWith, .appended(deltaY: 184, totalHeight: viewHeight + 184))
        }

        runTest("滚动长截图防重：向下模式上下反复滚动（含相似重复模板）绝不重复拼接") {
            let width = 480
            let viewHeight = 440
            let docHeight = 1600
            // 构造前半段带相似卡片结构但各行有区别的文档，模拟聊天/列表容易误匹配的场景
            var doc = makeRichDocumentPixels(width: width, height: docHeight)
            for y in stride(from: 20, to: docHeight - 30, by: 88) {
                paintTextBar(into: &doc, width: width, y: y, height: 14, barWidth: 280, seed: 77)
            }
            let makeFrame: (Int) -> ScrollFramePixels = { y in
                let slice = cropDocumentData(doc, width: width, yRange: y..<(y + viewHeight))
                return slice.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            try assertEqual(stitcher.ingest(makeFrame(0)), .initialized(totalHeight: viewHeight))
            try assertEqual(stitcher.ingest(makeFrame(120)), .appended(deltaY: 120, totalHeight: viewHeight + 120))
            try assertEqual(stitcher.ingest(makeFrame(260)), .appended(deltaY: 140, totalHeight: viewHeight + 260))
            try assertEqual(stitcher.ingest(makeFrame(420)), .appended(deltaY: 160, totalHeight: viewHeight + 420))
            try assertEqual(stitcher.direction, .down)

            // 模拟反复向上回滚，再向下滚回原前沿（带和不带输入提示都必须零重复）
            for backY in [320, 220, 140, 220, 320, 400] {
                let res = stitcher.ingest(makeFrame(backY))
                if case .appended = res {
                    try assertTrue(false, "在已截区域 y=\(backY) 来回滚动绝不能误提交拼接，实际得到 \(res)")
                }
            }
            try assertEqual(stitcher.totalHeight, viewHeight + 420)

            // 再次带上输入层反向提示来回晃动也绝不能改变总高度
            try assertEqual(stitcher.ingest(makeFrame(300), inputMotionHint: .reversing), .scrolledUp)
            let retRes = stitcher.ingest(makeFrame(360), inputMotionHint: .returningToFrontier)
            if case .appended = retRes {
                try assertTrue(false, "回程尚未越过前沿时绝不能拼接")
            }
            try assertEqual(stitcher.totalHeight, viewHeight + 420)

            // 真正越过原前沿 420 -> 540 -> 700 后无缝续拼
            try assertEqual(stitcher.ingest(makeFrame(540), inputMotionHint: .returningToFrontier), .appended(deltaY: 120, totalHeight: viewHeight + 540))
            try assertEqual(stitcher.ingest(makeFrame(700)), .appended(deltaY: 160, totalHeight: viewHeight + 700))

            let finalCG = stitcher.makeFinalImage()!
            try assertEqual(finalCG.height, viewHeight + 700)
            let expectedSlice = cropDocumentData(doc, width: width, yRange: 0..<(viewHeight + 700))
            try assertEqual(ScrollFramePixels(cgImage: finalCG)!.data, expectedSlice)
        }

        runTest("滚动长截图防重：向上模式上下反复滚动绝不重复拼接") {
            let width = 480
            let viewHeight = 440
            let docHeight = 1500
            let doc = makeRichDocumentPixels(width: width, height: docHeight)
            let makeFrame: (Int) -> ScrollFramePixels = { y in
                let slice = cropDocumentData(doc, width: width, yRange: y..<(y + viewHeight))
                return slice.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            try assertEqual(stitcher.ingest(makeFrame(900)), .initialized(totalHeight: viewHeight))
            try assertEqual(stitcher.ingest(makeFrame(760)), .appended(deltaY: 140, totalHeight: viewHeight + 140))
            try assertEqual(stitcher.ingest(makeFrame(600)), .appended(deltaY: 160, totalHeight: viewHeight + 300))
            try assertEqual(stitcher.direction, .up)

            // 向下回滚再滚回已截区间，总高度必须保持不变
            for backY in [700, 820, 740, 640] {
                let res = stitcher.ingest(makeFrame(backY))
                if case .appended = res {
                    try assertTrue(false, "向上模式下回滚到 y=\(backY) 绝不能误提交拼接，实际得到 \(res)")
                }
            }
            try assertEqual(stitcher.totalHeight, viewHeight + 300)

            // 越过前沿 600 -> 460 -> 300 后精准续拼
            try assertEqual(stitcher.ingest(makeFrame(460)), .appended(deltaY: 140, totalHeight: viewHeight + 440))
            try assertEqual(stitcher.ingest(makeFrame(300)), .appended(deltaY: 160, totalHeight: viewHeight + 600))

            let finalCG = stitcher.makeFinalImage()!
            try assertEqual(finalCG.height, viewHeight + 600)
            let expectedSlice = cropDocumentData(doc, width: width, yRange: 300..<(900 + viewHeight))
            try assertEqual(ScrollFramePixels(cgImage: finalCG)!.data, expectedSlice)
        }

        runTest("滚动长截图防重：深度回滚超 1.5 屏后历史锚点识别已截区域并防止重复拼接") {
            let width = 480
            let viewHeight = 400
            let docHeight = 1900
            let doc = makeRichDocumentPixels(width: width, height: docHeight)
            let makeFrame: (Int) -> ScrollFramePixels = { y in
                let slice = cropDocumentData(doc, width: width, yRange: y..<(y + viewHeight))
                return slice.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            try assertEqual(stitcher.ingest(makeFrame(0)), .initialized(totalHeight: viewHeight))
            for y in stride(from: 120, through: 960, by: 120) {
                try assertEqual(stitcher.ingest(makeFrame(y)), .appended(deltaY: 120, totalHeight: viewHeight + y))
            }
            let frontierHeight = stitcher.totalHeight // 1360

            // 模拟直接拖滚动条深跳回 2 屏之前的已截区域（与 y=960 前沿完全无重叠）
            try assertEqual(stitcher.ingest(makeFrame(150)), .scrolledUp)
            try assertEqual(stitcher.ingest(makeFrame(360)), .scrolledUp)
            try assertEqual(stitcher.ingest(makeFrame(600)), .scrolledUp)
            try assertEqual(stitcher.totalHeight, frontierHeight)

            // 滚回前沿 y=960 并继续向下推进到 1080 -> 1220，必须无缝接上且零重复
            try assertEqual(stitcher.ingest(makeFrame(1080)), .appended(deltaY: 120, totalHeight: viewHeight + 1080))
            try assertEqual(stitcher.ingest(makeFrame(1220)), .appended(deltaY: 140, totalHeight: viewHeight + 1220))

            let finalCG = stitcher.makeFinalImage()!
            try assertEqual(finalCG.height, viewHeight + 1220)
            let expectedSlice = cropDocumentData(doc, width: width, yRange: 0..<(viewHeight + 1220))
            try assertEqual(ScrollFramePixels(cgImage: finalCG)!.data, expectedSlice)
        }

        runTest("滚动长截图输入控制：反向回滚门控、回退深度追踪与锁定前换向重置") {
            // 1. 锁定前先反方向试滚、再立刻换向，锁定符号应取真正产生拼接的最新方向
            var preLock = ScrollInputController(selectionHeightPoints: 400)
            try assertEqual(preLock.handleScrollWheel(deltaPoints: -60, at: 1.00), .passThrough)
            try assertEqual(preLock.handleScrollWheel(deltaPoints: 30, at: 1.05), .passThrough)
            preLock.noteStitchCommitted(deltaPoints: 33, at: 1.07)
            try assertEqual(preLock.lockedScrollSign, 1)

            // 2. 反向回滚应累计 backtrackPoints、返回 .reversing 并抑制 expectedPendingDeltaPoints
            try assertEqual(preLock.handleScrollWheel(deltaPoints: -200, at: 2.00), .passThrough)
            try assertTrue(preLock.backtrackPoints > 200.0)
            try assertEqual(preLock.currentMotionHint(at: 2.10), .reversing)
            try assertEqual(preLock.expectedPendingDeltaPoints, 0.0)

            // 3. 重新正方向追赶前沿时切换为 .returningToFrontier，远离前沿时不限速且仍抑制先验
            try assertEqual(preLock.handleScrollWheel(deltaPoints: 50, at: 2.15), .passThrough)
            try assertEqual(preLock.currentMotionHint(at: 2.16), .returningToFrontier)
            try assertEqual(preLock.expectedPendingDeltaPoints, 0.0)

            // 4. 一旦真实前沿成功拼接，立即清零回退债务并恢复 .normal
            preLock.noteStitchCommitted(deltaPoints: 40, at: 2.20)
            try assertEqual(preLock.backtrackPoints, 0.0)
            try assertEqual(preLock.currentMotionHint(at: 2.21), .normal)
        }
    }

    // MARK: - 合成测试图像辅助

    private static func makeRichDocumentPixels(width: Int, height: Int) -> Data {
        var data = Data(repeating: 250, count: width * height * 4)
        for blockY in stride(from: 6, to: height - 20, by: 22) {
            paintTextBar(into: &data, width: width, y: blockY, height: 12, barWidth: 110 + (blockY * 13) % (width - 140), seed: blockY)
        }
        return data
    }

    private static func paintTextBar(into data: inout Data, width: Int, y: Int, height: Int, barWidth: Int, seed: Int) {
        let startX = 20 + (seed * 7) % 45
        let clampedEnd = min(width - 20, startX + barWidth)
        let r = UInt8(30 + (seed * 37) % 160)
        let g = UInt8(30 + (seed * 59) % 160)
        let b = UInt8(30 + (seed * 83) % 160)

        let totalRows = data.count / (width * 4)
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for row in y..<min(totalRows, y + height) {
                let ptr = base.advanced(by: row * width * 4)
                for x in startX..<clampedEnd {
                    // 按行与列混合产生非周期纹理，模拟文字笔画
                    let glyphGap = ((x + seed) % 17 == 0) || ((x + row * 3) % 23 == 0)
                    let off = x * 4
                    ptr[off] = glyphGap ? 245 : b
                    ptr[off + 1] = glyphGap ? 245 : g
                    ptr[off + 2] = glyphGap ? 245 : r
                    ptr[off + 3] = 255
                }
            }
        }
    }

    private static func makeSolidBanner(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8, accentR: UInt8, accentG: UInt8, accentB: UInt8) -> Data {
        var data = Data(count: width * height * 4)
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for y in 0..<height {
                let ptr = base.advanced(by: y * width * 4)
                let isBar = (y >= height / 3 && y <= (height * 2) / 3)
                for x in 0..<width {
                    let off = x * 4
                    let useAccent = isBar && x >= 32 && x <= 180
                    ptr[off] = useAccent ? accentB : b
                    ptr[off + 1] = useAccent ? accentG : g
                    ptr[off + 2] = useAccent ? accentR : r
                    ptr[off + 3] = 255
                }
            }
        }
        return data
    }

    private static func paintScrollbar(into data: inout Data, width: Int, height: Int, thumbY: Int) {
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for y in 0..<height {
                let ptr = base.advanced(by: y * width * 4)
                let inThumb = (y >= thumbY && y < thumbY + 48)
                for x in max(0, width - 12)..<width {
                    let off = x * 4
                    ptr[off] = inThumb ? 130 : 230
                    ptr[off + 1] = inThumb ? 130 : 230
                    ptr[off + 2] = inThumb ? 130 : 230
                    ptr[off + 3] = 255
                }
            }
        }
    }

    private static func paintSolidBox(into data: inout Data, width: Int, rect: CGRect, r: UInt8, g: UInt8, b: UInt8) {
        let totalRows = data.count / (width * 4)
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for y in max(0, Int(rect.minY))..<min(totalRows, Int(rect.maxY)) {
                let ptr = base.advanced(by: y * width * 4)
                for x in max(0, Int(rect.minX))..<min(width, Int(rect.maxX)) {
                    let off = x * 4
                    ptr[off] = b
                    ptr[off + 1] = g
                    ptr[off + 2] = r
                    ptr[off + 3] = 255
                }
            }
        }
    }

    private static func cropDocumentData(_ doc: Data, width: Int, yRange: Range<Int>) -> Data {
        let rowBytes = width * 4
        return doc.subdata(in: (yRange.lowerBound * rowBytes)..<(yRange.upperBound * rowBytes))
    }

    private static func countMismatchedRowsIgnoringRightEdge(stitched: ScrollFramePixels,
                                                            stitchedYStart: Int,
                                                            reference: Data,
                                                            referenceStartY: Int = 0,
                                                            referenceWidth: Int,
                                                            rowCount: Int,
                                                            ignoreRightPixels: Int) -> Int {
        let compareBytes = (referenceWidth - ignoreRightPixels) * 4
        var mismatches = 0
        stitched.data.withUnsafeBytes { sRaw in
            reference.withUnsafeBytes { rRaw in
                guard let sBase = sRaw.bindMemory(to: UInt8.self).baseAddress,
                      let rBase = rRaw.bindMemory(to: UInt8.self).baseAddress else { return }
                for offset in 0..<rowCount {
                    let sPtr = sBase.advanced(by: (stitchedYStart + offset) * stitched.bytesPerRow)
                    let rPtr = rBase.advanced(by: (referenceStartY + offset) * referenceWidth * 4)
                    if memcmp(sPtr, rPtr, compareBytes) != 0 {
                        mismatches += 1
                    }
                }
            }
        }
        return mismatches
    }
}
