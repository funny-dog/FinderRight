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

            // 6. 240..<640 与暂存的 580..<980 重叠 60 行，应同时补回整段，视口仍停在 240。
            try assertEqual(stitcher.ingest(makeFrame(240, false)), .appended(deltaY: 460, totalHeight: viewHeight + 580))
            try assertEqual(stitcher.viewportY, 240)
            let result = ScrollFramePixels(cgImage: stitcher.makeFinalImage()!)!
            try assertEqual(cropDocumentData(result.data, width: width, yRange: 520..<980),
                            cropDocumentData(doc, width: width, yRange: 520..<980))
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

        runTest("滚动长截图拼接：短选区快滚只剩 36 像素重叠时双向连续拼接") {
            let width = 480
            let height = 454
            let offsets = [0, 64, 482, 900, 1024]
            let doc = makeRichDocumentPixels(width: width, height: height + 1024)
            for positions in [offsets, Array(offsets.reversed())] {
                let stitcher = ScrollScreenshotStitcher()
                var previous = positions[0]
                for y in positions {
                    let slice = cropDocumentData(doc, width: width, yRange: y..<(y + height))
                    let outcome = slice.withUnsafeBytes { raw in
                        stitcher.ingest(baseAddress: raw.baseAddress!, width: width, height: height, bytesPerRow: width * 4)
                    }
                    let delta = abs(y - previous)
                    try assertEqual(outcome, delta == 0 ? .initialized(totalHeight: height)
                        : .appended(deltaY: delta, totalHeight: height + abs(y - positions[0])))
                    previous = y
                }
                try assertEqual(ScrollFramePixels(cgImage: stitcher.makeFinalImage()!)!.data, doc)
            }
        }

        runTest("滚动长截图拼接：短选区上滚时吸顶内容切换遮住半段重叠区") {
            let width = 480
            let height = 454
            let doc = makeRichDocumentPixels(width: width, height: height + 416)
            let stitcher = ScrollScreenshotStitcher()
            for y in [416, 352, 0] {
                var slice = cropDocumentData(doc, width: width, yRange: y..<(y + height))
                if y != 0 {
                    let header = makeSolidBanner(width: width, height: 50, r: 35, g: 38, b: 42, accentR: 80, accentG: 140, accentB: 235)
                    slice.replaceSubrange(0..<header.count, with: header)
                }
                let result = slice.withUnsafeBytes { raw in
                    stitcher.ingest(baseAddress: raw.baseAddress!, width: width, height: height, bytesPerRow: width * 4)
                }
                if y == 0 {
                    try assertEqual(result, .appended(deltaY: 352, totalHeight: height + 416))
                }
            }
            try assertEqual(ScrollFramePixels(cgImage: stitcher.makeFinalImage()!)!.data, doc)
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

            // 模拟多轮上下反复来回滚动，总高度必须纹丝不动且绝不重复拼接
            for backY in [320, 220, 120, 40, 140, 260, 360, 280, 180, 300, 400] {
                let res = stitcher.ingest(makeFrame(backY))
                if case .appended = res {
                    try assertTrue(false, "在已截区域 y=\(backY) 来回滚动绝不能误提交拼接，实际得到 \(res)")
                }
            }
            try assertEqual(stitcher.totalHeight, viewHeight + 420)

            // 真正越过原前沿 420 -> 540 -> 700 后无缝续拼
            try assertEqual(stitcher.ingest(makeFrame(540)), .appended(deltaY: 120, totalHeight: viewHeight + 540))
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

            // 向下回滚再反复上下晃动，总高度必须保持不变
            for backY in [700, 820, 880, 740, 640] {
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

        runTest("滚动长截图防重：深度回滚超 1.5 屏后视口重锁追踪并无缝续拼") {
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

            // 模拟直接拖滚动条深跳回 2 屏之前的已截区域（与 y=960 前沿完全无重叠），随后一路滚回前沿
            try assertEqual(stitcher.ingest(makeFrame(150)), .scrolledUp)
            for returnY in [300, 460, 620, 780, 920] {
                let res = stitcher.ingest(makeFrame(returnY))
                if case .appended = res {
                    try assertTrue(false, "回程尚未越过前沿 y=\(returnY) 不应重复拼接，实际得到 \(res)")
                }
            }
            try assertEqual(stitcher.totalHeight, frontierHeight)

            // 越过前沿 y=960 -> 1080 -> 1220，必须无缝接上且零重复
            try assertEqual(stitcher.ingest(makeFrame(1080)), .appended(deltaY: 120, totalHeight: viewHeight + 1080))
            try assertEqual(stitcher.ingest(makeFrame(1220)), .appended(deltaY: 140, totalHeight: viewHeight + 1220))

            let finalCG = stitcher.makeFinalImage()!
            try assertEqual(finalCG.height, viewHeight + 1220)
            let expectedSlice = cropDocumentData(doc, width: width, yRange: 0..<(viewHeight + 1220))
            try assertEqual(ScrollFramePixels(cgImage: finalCG)!.data, expectedSlice)
        }

        runTest("滚动长截图防重：带粘性顶底栏矮聊天窗回滚后再向上仍能刷新续拼不锁死") {
            let width = 640
            let viewHeight = 540
            let headerH = 130
            let footerH = 110
            let contentViewH = viewHeight - headerH - footerH // 300
            let docH = 1100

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
            try assertEqual(stitcher.ingest(makeStickyFrame(700, 101)), .initialized(totalHeight: viewHeight))
            try assertEqual(stitcher.ingest(makeStickyFrame(580, 203)), .appended(deltaY: 120, totalHeight: viewHeight + 120))
            try assertEqual(stitcher.ingest(makeStickyFrame(460, 307)), .appended(deltaY: 120, totalHeight: viewHeight + 240))
            try assertEqual(stitcher.direction, .up)

            // 先向下回滚再滚回，不重复拼接
            let back1 = stitcher.ingest(makeStickyFrame(560, 401))
            if case .appended = back1 { try assertTrue(false, "回滚阶段不应误拼接") }
            let back2 = stitcher.ingest(makeStickyFrame(500, 503))
            if case .appended = back2 { try assertTrue(false, "尚未越过前沿 460 时不应拼接") }
            try assertEqual(stitcher.totalHeight, viewHeight + 240)

            // 跨过前沿 460 -> 360 -> 240（即使顶部粘性卡片切换导致内点率仅 ~45%，也必须能继续刷新续拼）
            try assertEqual(stitcher.ingest(makeStickyFrame(360, 607)), .appended(deltaY: 100, totalHeight: viewHeight + 340))
            try assertEqual(stitcher.ingest(makeStickyFrame(240, 709)), .appended(deltaY: 120, totalHeight: viewHeight + 460))
        }

        // MARK: - 新架构核心回归测试（连续追踪、多帧交叉验证、双向统一坐标、宽矮选区、有界缓冲与异步解耦）

        runTest("滚动长截图新架构：宽而矮选区（1388×214、1542×360、1534×472）从下往上连续滚动逐像素一致") {
            let cases: [(width: Int, height: Int, headerH: Int, footerH: Int, steps: [Int])] = [
                // 高频 1388×214 宽矮窗口（无大吸顶吸底，纯窄内容区）
                (1388, 214, 0, 0, [680, 620, 540, 445, 340, 225, 110, 0]),
                // 1542×360 宽矮聊天窗口（带顶部栏与底部输入区）
                (1542, 360, 42, 54, [820, 740, 635, 510, 385, 250, 120, 0]),
                // 1534×472 宽矮对话页
                (1534, 472, 48, 60, [960, 860, 720, 560, 390, 210, 0]),
            ]

            for item in cases {
                let contentViewH = item.height - item.headerH - item.footerH
                let maxScroll = item.steps.first!
                let contentDocH = contentViewH + maxScroll
                let contentDoc = makeRichDocumentPixels(width: item.width, height: contentDocH)
                let header = item.headerH > 0
                    ? makeSolidBanner(width: item.width, height: item.headerH, r: 34, g: 36, b: 42, accentR: 90, accentG: 145, accentB: 235)
                    : Data()
                let footer = item.footerH > 0
                    ? makeSolidBanner(width: item.width, height: item.footerH, r: 30, g: 32, b: 36, accentR: 130, accentG: 140, accentB: 155)
                    : Data()

                let makeFrame: (Int) -> ScrollFramePixels = { scrollY in
                    var buf = Data(count: item.width * item.height * 4)
                    if item.headerH > 0 {
                        buf.replaceSubrange(0..<header.count, with: header)
                    }
                    let body = cropDocumentData(contentDoc, width: item.width, yRange: scrollY..<(scrollY + contentViewH))
                    let bodyStart = item.headerH * item.width * 4
                    buf.replaceSubrange(bodyStart..<(bodyStart + body.count), with: body)
                    if item.footerH > 0 {
                        let footStart = (item.headerH + contentViewH) * item.width * 4
                        buf.replaceSubrange(footStart..<(footStart + footer.count), with: footer)
                    }
                    return buf.withUnsafeBytes { raw in
                        ScrollFramePixels(baseAddress: raw.baseAddress!, width: item.width, height: item.height, bytesPerRow: item.width * 4)!
                    }
                }

                let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
                try assertEqual(stitcher.ingest(makeFrame(item.steps[0])), .initialized(totalHeight: item.height))
                for i in 1..<item.steps.count {
                    let expectedDelta = item.steps[i - 1] - item.steps[i]
                    let expectedHeight = item.height + (maxScroll - item.steps[i])
                    try assertEqual(
                        stitcher.ingest(makeFrame(item.steps[i])),
                        .appended(deltaY: expectedDelta, totalHeight: expectedHeight),
                        "宽矮选区 \(item.width)x\(item.height) 第 \(i) 步 upDelta=\(expectedDelta) 必须准确拼接"
                    )
                }

                let finalCG = stitcher.makeFinalImage()!
                try assertEqual(finalCG.width, item.width)
                try assertEqual(finalCG.height, item.height + maxScroll)
                let stitched = ScrollFramePixels(cgImage: finalCG)!
                let mismatches = countMismatchedRowsIgnoringRightEdge(
                    stitched: stitched,
                    stitchedYStart: item.headerH,
                    reference: contentDoc,
                    referenceStartY: 0,
                    referenceWidth: item.width,
                    rowCount: finalCG.height - item.headerH - item.footerH,
                    ignoreRightPixels: 0
                )
                try assertEqual(mismatches, 0, "宽矮选区 \(item.width)x\(item.height) 正文必须逐像素零错位")
            }
        }

        runTest("滚动长截图新架构：统一文档坐标双向自由扩展与正反向结果逐像素一致") {
            let width = 440
            let viewHeight = 400
            let docHeight = 1500
            let doc = makeRichDocumentPixels(width: width, height: docHeight)

            let makeFrame: (Int) -> ScrollFramePixels = { y in
                let slice = cropDocumentData(doc, width: width, yRange: y..<(y + viewHeight))
                return slice.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            // 1. 从中间 y=420 起步：先向下扩到 820 -> 回滚穿过已采集区 -> 向上突破原顶边扩到 120 -> 再滚回底部扩到 980
            let biStitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            try assertEqual(biStitcher.ingest(makeFrame(420)), .initialized(totalHeight: viewHeight))
            try assertEqual(biStitcher.confirmedRange, 0..<400)

            // 向下扩展 [0, 800)（对应源文档 [420, 1220)）
            for y in [540, 680, 820] {
                _ = biStitcher.ingest(makeFrame(y))
            }
            try assertEqual(biStitcher.confirmedRange, 0..<800)

            // 向上回滚穿过已确认区域 [420, 820]：绝不重复拼接，高度保持 800
            for y in [700, 560, 440] {
                let res = biStitcher.ingest(makeFrame(y))
                if case .appended = res {
                    try assertTrue(false, "已确认区域内部回滚 y=\(y) 不得重复拼接")
                }
            }
            try assertEqual(biStitcher.totalHeight, 800)

            // 突破原顶边 420 继续向上扩到 120（文档坐标变为 [-300, 800)，总高 1100）
            for y in [320, 210, 120] {
                let res = biStitcher.ingest(makeFrame(y))
                guard case .appended = res else {
                    try assertTrue(false, "向上突破初始顶边 y=\(y) 应自动扩展画布，实际得到 \(res)")
                    return
                }
            }
            try assertEqual(biStitcher.confirmedRange, -300..<800)
            try assertEqual(biStitcher.totalHeight, 1100)
            // 验证当前视口归一化坐标位于顶部
            let topNorm = biStitcher.coverage.normalizedViewportRange!
            try assertTrue(topNorm.lowerBound <= 0.01 && topNorm.upperBound < 0.45)

            // 一路向下滚回底边并再向下扩展到 980（文档坐标 [-300, 960)，总高 1260，对应源文档 [120, 1380)）
            for y in [260, 420, 600, 780, 900, 980] {
                _ = biStitcher.ingest(makeFrame(y))
            }
            try assertEqual(biStitcher.confirmedRange, -300..<960)
            try assertEqual(biStitcher.totalHeight, 1260)

            let biFinal = ScrollFramePixels(cgImage: biStitcher.makeFinalImage()!)!
            let expectedSlice = cropDocumentData(doc, width: width, yRange: 120..<1380)
            try assertEqual(biFinal.data, expectedSlice, "双向自由扩展成图必须与真实源文档逐像素完全一致")

            // 2. 对比纯向下与纯向上覆盖同一区间 [120, 1380)，结果必须逐像素完全相同
            let downOnly = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            let upOnly = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            let downOffsets = [120, 215, 360, 520, 675, 840, 980]
            for y in downOffsets { _ = downOnly.ingest(makeFrame(y)) }
            for y in downOffsets.reversed() { _ = upOnly.ingest(makeFrame(y)) }
            try assertEqual(
                ScrollFramePixels(cgImage: downOnly.makeFinalImage()!)!.data,
                ScrollFramePixels(cgImage: upOnly.makeFinalImage()!)!.data,
                "正向与反向滚动最终输出必须逐像素一致"
            )
            try assertEqual(ScrollFramePixels(cgImage: downOnly.makeFinalImage()!)!.data, expectedSlice)
        }

        runTest("滚动长截图新架构：变速、慢转快、快滚急停与触控板惯性减速零漂移") {
            let width = 460
            let viewHeight = 420
            let docHeight = 2000
            let doc = makeRichDocumentPixels(width: width, height: docHeight)

            let makeFrame: (Int) -> ScrollFramePixels = { y in
                let slice = cropDocumentData(doc, width: width, yRange: y..<(y + viewHeight))
                return slice.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            // 慢速起步(6,8,10) -> 突然加速(75,145,190) -> 快滚后急停(重复帧) -> 触控板惯性平滑减速(95,82,68,52,37,24,14,7,3,1,0)
            let deltas = [6, 8, 10, 75, 145, 190, 0, 0, 0, 95, 82, 68, 52, 37, 24, 14, 7, 3, 1, 0, 0]
            let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            var y = 0
            try assertEqual(stitcher.ingest(makeFrame(y)), .initialized(totalHeight: viewHeight))
            for d in deltas {
                y += d
                let res = stitcher.ingest(makeFrame(y))
                if d == 0 {
                    try assertEqual(res, .unchanged)
                }
            }

            let finalCG = stitcher.makeFinalImage()!
            // 末尾 3px + 1px = 4px 达到 minCommitDeltaY(4)，应完整收录到最后 1 像素无漂移
            try assertEqual(finalCG.height, viewHeight + y)
            let expected = cropDocumentData(doc, width: width, yRange: 0..<(viewHeight + y))
            try assertEqual(ScrollFramePixels(cgImage: finalCG)!.data, expected, "变速与惯性减速全程必须零漂移且不丢失尾段")
        }

        runTest("滚动长截图新架构：单帧干扰与连续短暂失配经多帧交叉验证自动恢复且不误报缺口") {
            let width = 440
            let viewHeight = 420
            let docHeight = 1400
            let doc = makeRichDocumentPixels(width: width, height: docHeight)

            let makeFrame: (Int) -> ScrollFramePixels = { y in
                let slice = cropDocumentData(doc, width: width, yRange: y..<(y + viewHeight))
                return slice.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            // 构造全屏干扰坏帧（模拟渲染闪烁/弹窗一闪而过/切屏噪声）
            let makeCorruptFrame: (UInt8) -> ScrollFramePixels = { seed in
                var noise = Data(count: width * viewHeight * 4)
                noise.withUnsafeMutableBytes { raw in
                    let base = raw.bindMemory(to: UInt8.self).baseAddress!
                    for y in 0..<viewHeight {
                        let v = UInt8((Int(seed) * 31 + y * 17) % 255)
                        for x in 0..<width {
                            let off = (y * width + x) * 4
                            base[off] = v
                            base[off + 1] = UInt8((Int(v) + x * 7) % 255)
                            base[off + 2] = UInt8((Int(v) + x * 13) % 255)
                            base[off + 3] = 255
                        }
                    }
                }
                return noise.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            try assertEqual(stitcher.ingest(makeFrame(0), timestamp: 1.00), .initialized(totalHeight: viewHeight))
            try assertEqual(stitcher.ingest(makeFrame(90), timestamp: 1.02), .appended(deltaY: 90, totalHeight: viewHeight + 90))
            try assertEqual(stitcher.ingest(makeFrame(180), timestamp: 1.04), .appended(deltaY: 90, totalHeight: viewHeight + 180))

            // 1. 中间插入单帧坏帧 C：进入暂时失配，不提交脏内容，不确认缺口
            try assertEqual(stitcher.ingest(makeCorruptFrame(1), timestamp: 1.06), .unmatched)
            try assertEqual(stitcher.trackingState, .temporarilyLost)
            try assertEqual(stitcher.totalHeight, viewHeight + 180)
            try assertEqual(stitcher.diagnostics.confirmedGapCount, 0)

            // 下一正常帧 D(270) 与 B(180) 自动跨帧交叉验证恢复！
            try assertEqual(stitcher.ingest(makeFrame(270), timestamp: 1.08), .appended(deltaY: 90, totalHeight: viewHeight + 270))
            try assertEqual(stitcher.trackingState, .relocalized)
            try assertTrue(stitcher.diagnostics.multiFrameRecoveryCount >= 1)
            try assertEqual(stitcher.diagnostics.confirmedGapCount, 0)

            // 2. 连续 3 帧干扰（短暂失配 -> 等待确认），随后正常帧恢复
            try assertEqual(stitcher.ingest(makeCorruptFrame(2), timestamp: 1.10), .unmatched)
            try assertEqual(stitcher.ingest(makeCorruptFrame(3), timestamp: 1.12), .unmatched)
            try assertEqual(stitcher.ingest(makeCorruptFrame(4), timestamp: 1.14), .unmatched)
            try assertEqual(stitcher.trackingState, .temporarilyLost)
            try assertEqual(stitcher.diagnostics.confirmedGapCount, 0)

            try assertEqual(stitcher.ingest(makeFrame(380), timestamp: 1.16), .appended(deltaY: 110, totalHeight: viewHeight + 380))
            try assertEqual(stitcher.ingest(makeFrame(500), timestamp: 1.18), .appended(deltaY: 120, totalHeight: viewHeight + 500))
            try assertEqual(stitcher.diagnostics.confirmedGapCount, 0)

            let finalCG = stitcher.makeFinalImage()!
            try assertEqual(finalCG.height, viewHeight + 500)
            try assertEqual(
                ScrollFramePixels(cgImage: finalCG)!.data,
                cropDocumentData(doc, width: width, yRange: 0..<(viewHeight + 500)),
                "经历单帧与多帧短暂干扰后恢复的成图必须逐像素无损"
            )
        }

        runTest("滚动长截图预览续接：预计坐标越过局部搜索范围仍能对齐真实边缘") {
            let width = 1406
            let height = 270
            let doc = makeRichDocumentPixels(width: width, height: 1280)
            let frame: (Int) -> ScrollFramePixels = { y in
                let data = cropDocumentData(doc, width: width, yRange: y..<(y + height))
                return data.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: height, bytesPerRow: width * 4)!
                }
            }
            for sign in [-1, 1] {
                let canvas = ScrollCanvasStitcher()
                let start = sign > 0 ? 0 : 1010
                let first = frame(start)
                _ = canvas.initialize(with: first, features: ScrollFrameFeatures.extract(from: first)!)
                for offset in [60, 127, 196, 259] {
                    let current = frame(start + sign * offset)
                    let estimate = sign * (offset + (offset == 60 ? 0 : 36))
                    let result = canvas.submit(frame: current, features: ScrollFrameFeatures.extract(from: current)!, estimatedY: estimate)
                    guard case .extended(_, _, let edge, _) = result else {
                        try assertTrue(false, "已知重叠区未能恢复")
                        return
                    }
                    try assertEqual(edge, sign * offset)
                    try assertEqual(canvas.makePreviewSnapshot()?.totalDocumentRange.count, height + offset)
                }
                let far = frame(start + sign * 880)
                try assertEqual(canvas.submit(frame: far, features: ScrollFrameFeatures.extract(from: far)!,
                                              estimatedY: sign * 880), .rejected)
                let lo = min(start, start + sign * 259)
                try assertEqual(ScrollFramePixels(cgImage: canvas.makeFinalImage()!)!.data,
                                cropDocumentData(doc, width: width, yRange: lo..<(lo + height + 259)))
            }
        }

        runTest("滚动长截图预览续接：拼接拒绝后从确认边缘回接并补回暂存画面") {
            let width = 480
            let height = 270
            let doc = makeRichDocumentPixels(width: width, height: 900)
            let tracker = ScrollMotionTracker()
            let canvas = ScrollCanvasStitcher()
            var sawRejection = false
            // 用跳过两个拼接任务模拟追踪仍在向上移动、画布却停在原地。
            for (idx, offset) in [0, 100, 200, 320, 180, 400, 190, 480].enumerated() {
                let start = 480 - offset
                let pixels = cropDocumentData(doc, width: width, yRange: start..<(start + height))
                let frame = pixels.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: height, bytesPerRow: width * 4)!
                }
                let step = tracker.process(frameID: UInt64(idx + 1), timestamp: Double(idx) / 60,
                                           features: ScrollFrameFeatures.extract(from: frame)!, makePixels: { frame })
                if idx == 1 || idx == 2 { continue }
                for output in step.resolvedFrames {
                    let job = ScrollStitchJob(frameID: output.frameID, timestamp: output.timestamp,
                                              estimatedY: output.estimatedY, features: output.features, pixels: output.pixels)
                    let result = canvas.submit(frame: job.pixels, features: job.features, estimatedY: job.estimatedY)
                    if let feedback = canvas.edgeFeedback(for: result, job: job) {
                        if result == .rejected { sawRejection = true }
                        tracker.applyEdgeFeedback(feedback)
                    }
                }
                if idx == 3 {
                    try assertEqual(canvas.totalHeight, height)
                    try assertEqual(tracker.viewportY, 0)
                    try assertEqual(tracker.state, .temporarilyLost)
                } else if idx == 4 {
                    try assertEqual(canvas.totalHeight, height + 320)
                    try assertEqual(tracker.viewportY, -180)
                } else if idx == 6 {
                    try assertEqual(canvas.totalHeight, height + 400)
                    try assertEqual(tracker.viewportY, -190)
                }
            }
            try assertTrue(sawRejection)
            try assertEqual(canvas.makePreviewSnapshot()?.totalDocumentRange, -480..<height)
            try assertEqual(ScrollFramePixels(cgImage: canvas.makeFinalImage()!)!.data,
                            cropDocumentData(doc, width: width, yRange: 0..<(480 + height)))
        }

        runTest("滚动长截图对话窗口：宽矮选区上滚跨过变化的顶部卡片并续接") {
            let width = 1498
            let height = 382
            let doc = makeRichDocumentPixels(width: width, height: height + 244)
            let stitcher = ScrollScreenshotStitcher()
            for y in [244, 180, 0] {
                var data = cropDocumentData(doc, width: width, yRange: y..<(y + height))
                if y > 0 {
                    let card = makeSolidBanner(width: width, height: 150, r: 29, g: 31, b: 33, accentR: 72, accentG: 92, accentB: 120)
                    data.replaceSubrange(0..<card.count, with: card)
                }
                let frame = data.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: height, bytesPerRow: width * 4)!
                }
                _ = stitcher.ingest(frame)
                try assertEqual(stitcher.viewportY, y - 244)
                try assertEqual(stitcher.totalHeight, height + 244 - y)
            }
            try assertEqual(ScrollFramePixels(cgImage: stitcher.makeFinalImage()!)!.data, doc)
        }

        runTest("滚动长截图回接：回滚桥接到较早暂存帧时按位置补全双向长图") {
            let width = 480
            let height = 360
            let doc = makeRichDocumentPixels(width: width, height: 700 + height)
            for up in [false, true] {
                let stitcher = ScrollScreenshotStitcher()
                for (idx, offset) in [0, 100, 500, 700, 300].enumerated() {
                    let y = up ? 700 - offset : offset
                    let data = cropDocumentData(doc, width: width, yRange: y..<(y + height))
                    let frame = data.withUnsafeBytes { raw in
                        ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: height, bytesPerRow: width * 4)!
                    }
                    _ = stitcher.ingest(frame, timestamp: Double(idx) / 60)
                    if offset == 700 { try assertEqual(stitcher.totalHeight, height + 100) }
                }
                try assertEqual(stitcher.totalHeight, height + 700)
                try assertEqual(ScrollFramePixels(cgImage: stitcher.makeFinalImage()!)!.data, doc)
            }
        }

        runTest("滚动长截图回接：停在失配画面时重复帧不反复搜索或累计缺口") {
            let width = 440
            let height = 360
            let doc = makeRichDocumentPixels(width: width, height: 1000)
            let stitcher = ScrollScreenshotStitcher()
            for (idx, y) in ([0, 80] + Array(repeating: 560, count: 15) + [180]).enumerated() {
                let data = cropDocumentData(doc, width: width, yRange: y..<(y + height))
                let frame = data.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: height, bytesPerRow: width * 4)!
                }
                _ = stitcher.ingest(frame, timestamp: Double(idx) / 60)
            }
            try assertEqual(stitcher.diagnostics.transientMismatchCount, 1)
            try assertEqual(stitcher.diagnostics.confirmedGapCount, 0)
            try assertEqual(stitcher.totalHeight, height + 180)
        }

        runTest("滚动长截图新架构：孤岛链多帧回填、确凿缺口方向指引、禁止误拼与重连清除警告") {
            let width = 440
            let viewHeight = 360
            let docHeight = 2000
            let doc = makeRichDocumentPixels(width: width, height: docHeight)

            let makeFrame: (Int) -> ScrollFramePixels = { y in
                let slice = cropDocumentData(doc, width: width, yRange: y..<(y + viewHeight))
                return slice.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            try assertEqual(stitcher.ingest(makeFrame(0), timestamp: 1.00), .initialized(totalHeight: viewHeight))
            try assertEqual(stitcher.ingest(makeFrame(100), timestamp: 1.02), .appended(deltaY: 100, totalHeight: viewHeight + 100))

            // 远端内容与回滚后的 220..<580 均无重叠，禁止误接。
            let pending1 = stitcher.ingest(makeFrame(600), timestamp: 1.04)
            try assertEqual(pending1, .unmatched)
            let pending2 = stitcher.ingest(makeFrame(680), timestamp: 1.06)
            try assertEqual(pending2, .unmatched)
            try assertEqual(stitcher.totalHeight, viewHeight + 100, "完全无重叠时禁止通过猜测或空白扩展画布")

            // 持续在远离前沿的孤岛区域继续向下滚动超过缺口确认门槛 -> 必须确认缺口并提示向上回滚（.up）
            for (idx, farY) in [760, 840, 920, 1000, 1080, 1160].enumerated() {
                let res = stitcher.ingest(makeFrame(farY), timestamp: 1.15 + Double(idx) * 0.12)
                try assertEqual(res, .unmatched)
            }
            try assertEqual(stitcher.totalHeight, viewHeight + 100)
            try assertTrue(stitcher.diagnostics.confirmedGapCount >= 1)
            if case .gapConfirmed(let recoveryDir) = stitcher.trackingState {
                try assertEqual(recoveryDir, .up, "向下跳脱后应明确指引用户向上回滚接上")
            } else {
                try assertTrue(false, "持续无重叠滚动应进入 gapConfirmed 状态，实际为 \(stitcher.trackingState)")
            }

            // 按指引向上回滚回到前沿附近 y=220 -> 立即 relocalized 并无缝续拼
            try assertEqual(stitcher.ingest(makeFrame(220), timestamp: 2.20), .appended(deltaY: 120, totalHeight: viewHeight + 220))
            try assertEqual(stitcher.trackingState, .relocalized)
            try assertEqual(stitcher.ingest(makeFrame(340), timestamp: 2.22), .appended(deltaY: 120, totalHeight: viewHeight + 340))
            try assertEqual(stitcher.trackingState, .tracking)

            let finalCG = stitcher.makeFinalImage()!
            try assertEqual(finalCG.height, viewHeight + 340)
            try assertEqual(
                ScrollFramePixels(cgImage: finalCG)!.data,
                cropDocumentData(doc, width: width, yRange: 0..<(viewHeight + 340))
            )
        }

        runTest("滚动长截图新架构：深度回滚超 3 屏后通过历史关键帧重定位且零漂移续拼") {
            let width = 420
            let viewHeight = 360
            let docHeight = 2200
            let doc = makeRichDocumentPixels(width: width, height: docHeight)

            let makeFrame: (Int) -> ScrollFramePixels = { y in
                let slice = cropDocumentData(doc, width: width, yRange: y..<(y + viewHeight))
                return slice.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            try assertEqual(stitcher.ingest(makeFrame(0)), .initialized(totalHeight: viewHeight))
            // 连续向下采集超过 4 屏（0 -> 1440）
            var y = 0
            while y < 1440 {
                y += 90
                try assertEqual(stitcher.ingest(makeFrame(y)), .appended(deltaY: 90, totalHeight: viewHeight + y))
            }
            let frontierH = stitcher.totalHeight // 1800

            // 直接深跳回 3.5 屏前的 y=140（超出近期追踪窗口，走历史关键帧重定位）
            try assertEqual(stitcher.ingest(makeFrame(140)), .scrolledUp)
            try assertTrue(stitcher.diagnostics.keyframeRelocalizationCount >= 1)
            try assertEqual(stitcher.totalHeight, frontierH)

            // 从 y=140 一路滚回前沿 1440 并继续向下扩到 1680
            for pos in stride(from: 260, through: 1380, by: 140) {
                let res = stitcher.ingest(makeFrame(pos))
                if case .appended = res {
                    try assertTrue(false, "回程尚未越过前沿 y=\(pos) 不应重复拼接")
                }
            }
            try assertEqual(stitcher.totalHeight, frontierH)

            try assertEqual(stitcher.ingest(makeFrame(1540)), .appended(deltaY: 100, totalHeight: viewHeight + 1540))
            try assertEqual(stitcher.ingest(makeFrame(1680)), .appended(deltaY: 140, totalHeight: viewHeight + 1680))

            let finalCG = stitcher.makeFinalImage()!
            try assertEqual(finalCG.height, viewHeight + 1680)
            try assertEqual(
                ScrollFramePixels(cgImage: finalCG)!.data,
                cropDocumentData(doc, width: width, yRange: 0..<(viewHeight + 1680))
            )
        }

        runTest("滚动长截图新架构：有界帧缓冲区积压抽稀、采集快于拼接、尾帧排空与资源释放") {
            let width = 400
            let viewHeight = 360
            let docHeight = 1400
            let doc = makeRichDocumentPixels(width: width, height: docHeight)

            let pool = ScrollPixelPool(maxCachedBytes: 8 * 1024 * 1024)
            let frameBytes = width * viewHeight * 4
            // 内存预算仅够装 5 帧，验证动态容量、满载保留头尾抽稀中间冗余帧
            let buffer = ScrollFrameBuffer(
                maxMemoryBytes: frameBytes * 5,
                minCapacity: 4,
                maxCapacity: 5,
                pixelPool: pool
            )

            let makeCaptured: (UInt64, Double, Int) -> ScrollCapturedFrame = { id, ts, offsetY in
                let slice = cropDocumentData(doc, width: width, yRange: offsetY..<(offsetY + viewHeight))
                let pixels = slice.withUnsafeBytes { raw in
                    ScrollFramePixels(
                        baseAddress: raw.baseAddress!,
                        width: width,
                        height: viewHeight,
                        bytesPerRow: width * 4,
                        pool: pool
                    )!
                }
                return ScrollCapturedFrame(id: id, timestamp: ts, pixels: pixels)
            }

            // 模拟采集远快于拼接：一口气高频推入 12 帧（每步 60px，远超容量 5）
            let offsets = (0..<12).map { $0 * 60 } // 0, 60, 120, ..., 660
            for (idx, offsetY) in offsets.enumerated() {
                buffer.push(makeCaptured(UInt64(idx + 1), 1.0 + Double(idx) * 0.016, offsetY))
            }
            try assertEqual(buffer.peakCount, 5, "有界缓冲区不得超过上限容量")
            try assertEqual(buffer.evictedMiddleCount, 7, "超出容量时应执行中间帧稀疏抽稀")

            // 排空后首帧必须是 id=1（衔接最初状态），尾帧必须是 id=12（不丢最后几帧！）
            var drained: [ScrollCapturedFrame] = []
            while let item = buffer.popNext() {
                drained.append(item)
            }
            try assertEqual(drained.count, 5)
            try assertEqual(drained.first?.id, 1)
            try assertEqual(drained.last?.id, 12)

            // 模拟异步管线（独立 tracker + 独立 canvas）按序消费抽稀后的关键帧并排空尾帧，验证逐像素无损成图
            let tracker = ScrollMotionTracker()
            let canvas = ScrollCanvasStitcher(minCommitDeltaY: 4)
            var pendingJobs: [ScrollStitchJob] = []

            for item in drained {
                let feat = ScrollFrameFeatures.extract(from: item.pixels)!
                let step = tracker.process(
                    frameID: item.id,
                    timestamp: item.timestamp,
                    features: feat,
                    makePixels: { item.pixels }
                )
                for resolved in step.resolvedFrames {
                    pendingJobs.append(ScrollStitchJob(
                        frameID: resolved.frameID,
                        timestamp: resolved.timestamp,
                        estimatedY: resolved.estimatedY,
                        features: resolved.features,
                        pixels: resolved.pixels
                    ))
                }
            }

            // 用户滚动结束立刻点击保存：排空 pendingJobs，确认最后一帧 y=660 完整拼接
            for job in pendingJobs {
                if !canvas.hasContent {
                    _ = canvas.initialize(with: job.pixels, features: job.features)
                } else {
                    _ = canvas.submit(frame: job.pixels, features: job.features, estimatedY: job.estimatedY)
                }
            }
            let finalCG = canvas.makeFinalImage()!
            try assertEqual(finalCG.height, viewHeight + 660)
            try assertEqual(
                ScrollFramePixels(cgImage: finalCG)!.data,
                cropDocumentData(doc, width: width, yRange: 0..<(viewHeight + 660)),
                "采集积压抽稀后剩余的关键衔接帧必须仍能逐像素无损拼出完整文档"
            )

            // 验证会话取消与资源完全释放
            buffer.clear()
            tracker.reset()
            canvas.reset()
            pool.clear()
            try assertEqual(buffer.count, 0)
            try assertEqual(tracker.isInitialized, false)
            try assertEqual(canvas.hasContent, false)
            try assertEqual(canvas.totalHeight, 0)
            try assertEqual(canvas.storedStripBytes, 0)
        }

        runTest("滚动长截图步进控制：闭环自适应增益、高增益收缩、符号自学习与长按松手即停") {
            let ctrl = ScrollStepController(selectionHeightPoints: 240, selectionHeightPixels: 480)
            try assertEqual(ctrl.targetPixelDelta, 240)
            try assertEqual(ctrl.wheelSignForDown, -1)

            // 1. 首步保守探测（240 * 0.26 = 62），拆分子脉冲之和必须严格等于总量
            let cmd1 = ctrl.beginHold(direction: .down, at: 1.00)!
            try assertEqual(cmd1.direction, .down)
            try assertEqual(cmd1.totalWheelDeltaPixels, -62)
            try assertEqual(cmd1.subPulseDeltas.reduce(0, +), cmd1.totalWheelDeltaPixels)
            try assertEqual(ctrl.isStepInFlight, true)

            // 模拟某应用开启了反向滚轮且增益高达 4.0 px/unit：收到 -62 反而向上走了 -248px
            ctrl.observeVisualMotion(signedDeltaY: -120, at: 1.02)
            ctrl.observeVisualMotion(signedDeltaY: -128, at: 1.04)
            // 尚未静止满 95ms 不提前收敛
            try assertNil(ctrl.evaluateTick(at: 1.10))
            // 静止满 95ms 后收敛：自动翻转 wheelSignForDown 为 +1，并把增益校准到 ~4.0
            let done1 = ctrl.evaluateTick(at: 1.15)
            try assertEqual(done1, .completed(direction: .down, actualDeltaY: -248, shouldContinue: true))
            try assertEqual(ctrl.wheelSignForDown, 1, "方向与预期相反时必须自动翻转滚轮符号映射")
            try assertTrue(ctrl.estimatedPixelsPerWheelUnit >= 3.8 && ctrl.estimatedPixelsPerWheelUnit <= 4.2)

            // 2. 长按自动衔接下一步：符号已修正为正值，且发送量按新增益 4.0 自动校准为 ~60
            let cmd2 = ctrl.issueNextHeldStepIfNeeded(at: 1.15)!
            try assertTrue(cmd2.totalWheelDeltaPixels > 0 && abs(cmd2.totalWheelDeltaPixels - 60) <= 2)

            // 模拟本步意外滚大超过 72% 选区高度（380px > 345px），增益应主动上调收缩下一步幅度
            ctrl.observeVisualMotion(signedDeltaY: 380, at: 1.19)
            ctrl.endHold(direction: .down) // 松手：本步停稳后必须立即停止连发
            let done2 = ctrl.evaluateTick(at: 1.30)
            try assertEqual(done2, .completed(direction: .down, actualDeltaY: 380, shouldContinue: false))
            try assertNil(ctrl.issueNextHeldStepIfNeeded(at: 1.31))

            // 再次单步按下：步长应明显小于 60，保证重叠安全
            let cmd3 = ctrl.triggerSingleStep(direction: .down, at: 1.40)!
            try assertTrue(abs(cmd3.totalWheelDeltaPixels) < 52)
        }

        runTest("滚动长截图步进控制：多栏打点自动探测锁定与触顶触底自动停止") {
            let ctrl = ScrollStepController(selectionHeightPoints: 200, selectionHeightPixels: 400)
            let cmd1 = ctrl.beginHold(direction: .up, at: 2.00)!
            try assertEqual(cmd1.normalizedAnchorPoint, ScrollStepController.candidateAnchors[0])

            // 中心点正好落在固定分栏分割线上无响应 -> 240ms 后自动换第二个探测点（偏右主内容区）重试
            let retry1 = ctrl.evaluateTick(at: 2.26)
            guard case .retryWithNextAnchor(let retryCmd) = retry1 else {
                try assertTrue(false, "首次无响应应自动切换下一候选打点，实际得到 \(String(describing: retry1))")
                return
            }
            try assertEqual(retryCmd.normalizedAnchorPoint, ScrollStepController.candidateAnchors[1])

            // 第二个打点成功滚动 -> 锁定该打点
            ctrl.observeVisualMotion(signedDeltaY: -180, at: 2.30)
            let ok = ctrl.evaluateTick(at: 2.42)
            try assertEqual(ok, .completed(direction: .up, actualDeltaY: -180, shouldContinue: true))
            try assertEqual(ctrl.lockedAnchorIndex, 1)

            // 后续继续向上但页面已到顶（240ms 无移动）-> 直接判定触顶并自动松开连发
            let cmdNext = ctrl.issueNextHeldStepIfNeeded(at: 2.42)!
            try assertEqual(cmdNext.normalizedAnchorPoint, ScrollStepController.candidateAnchors[1])
            let edge = ctrl.evaluateTick(at: 2.70)
            try assertEqual(edge, .reachedEdge(direction: .up))
            try assertEqual(ctrl.isHoldingDirection, .undecided)
        }

        runTest("滚动长截图步进控制：宽矮选区（1388×214）步进闭环驱动双向拼接逐像素一致") {
            let width = 1388
            let viewHeight = 214
            let docHeight = 1100
            let doc = makeRichDocumentPixels(width: width, height: docHeight)

            let makeFrame: (Int) -> ScrollFramePixels = { y in
                let slice = cropDocumentData(doc, width: width, yRange: y..<(y + viewHeight))
                return slice.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            let ctrl = ScrollStepController(selectionHeightPoints: 107, selectionHeightPixels: viewHeight)
            let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            // 模拟某个 3x 高增益应用，从底端 800 开始向上步进直到触顶 0
            let appGain = 3.0
            var pageY = 800
            var t = 1.0
            try assertEqual(stitcher.ingest(makeFrame(pageY), timestamp: t), .initialized(totalHeight: viewHeight))

            var cmd: ScrollStepCommand? = ctrl.beginHold(direction: .up, at: t)
            var guardSteps = 0
            while let activeCmd = cmd, guardSteps < 20 {
                guardSteps += 1
                // 按子脉冲依次模拟页面滚动 + 60 FPS 帧送入追踪拼接引擎
                for pulse in activeCmd.subPulseDeltas {
                    t += activeCmd.subPulseIntervalSeconds
                    // wheelSignForDown == -1，所以正脉冲向上（pageY 减小）
                    let rawDelta = Int(round(Double(-pulse) * appGain))
                    let nextY = max(0, min(docHeight - viewHeight, pageY + rawDelta))
                    let actualStep = nextY - pageY
                    pageY = nextY
                    let prevVP = stitcher.viewportY
                    _ = stitcher.ingest(makeFrame(pageY), timestamp: t)
                    let observedDelta = stitcher.viewportY - prevVP
                    if actualStep != 0 && observedDelta != 0 {
                        ctrl.observeVisualMotion(signedDeltaY: observedDelta, at: t)
                    }
                }
                // 模拟等待画面停稳
                t += 0.26
                _ = stitcher.ingest(makeFrame(pageY), timestamp: t)
                if let completion = ctrl.evaluateTick(at: t) {
                    switch completion {
                    case .completed(_, _, let shouldContinue):
                        cmd = shouldContinue ? ctrl.issueNextHeldStepIfNeeded(at: t) : nil
                    case .retryWithNextAnchor(let retryCmd):
                        cmd = retryCmd
                    case .reachedEdge:
                        cmd = nil
                    }
                } else {
                    cmd = nil
                }
            }

            try assertEqual(pageY, 0, "向上连续步进应稳定抵达文档顶部")
            let finalCG = stitcher.makeFinalImage()!
            try assertEqual(finalCG.height, viewHeight + 800)
            try assertEqual(
                ScrollFramePixels(cgImage: finalCG)!.data,
                cropDocumentData(doc, width: width, yRange: 0..<(viewHeight + 800)),
                "214px 宽矮选区在高增益应用下经闭环步进控制拼接必须逐像素零错位"
            )
        }

        runTest("滚动长截图步进控制：超时自愈不锁死与满载关键帧失配耗时有界") {
            let ctrl = ScrollStepController(selectionHeightPoints: 200, selectionHeightPixels: 400)
            let first = ctrl.beginHold(direction: .down, at: 10.0)
            try assertTrue(first != nil && ctrl.isStepInFlight)
            // 异常情况下即使长时间未收到 tick，0.65s 后再次按键仍必须自愈并立即下发新步进，绝不永久锁死
            let recovered = ctrl.beginHold(direction: .up, at: 10.70)
            try assertTrue(recovered != nil && recovered!.direction == .up)

            // 构造满载 128 关键帧（模拟 15000px+ 长图）的追踪器，校验失配扫描受预算约束不卡死
            let width = 320
            let viewHeight = 240
            let stepPx = 100
            let steps = 135 // 覆盖 13500px+，确保攒满 128 个关键帧
            let docHeight = viewHeight + steps * stepPx
            let doc = makeRichDocumentPixels(width: width, height: docHeight)
            let tracker = ScrollMotionTracker(maxKeyframes: 128)
            for idx in 0...steps {
                let y = idx * stepPx
                let slice = cropDocumentData(doc, width: width, yRange: y..<(y + viewHeight))
                let pixels = slice.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
                let feat = ScrollFrameFeatures.extract(from: pixels)!
                _ = tracker.process(
                    frameID: UInt64(idx + 1),
                    timestamp: 1.0 + Double(idx) * 0.05,
                    features: feat,
                    makePixels: { pixels }
                )
            }
            // 喂入一张全噪声失配帧，验证在 128 个关键帧满载下依然快速返回（不阻塞队列）
            var noise = Data(count: width * viewHeight * 4)
            noise.withUnsafeMutableBytes { raw in
                let base = raw.bindMemory(to: UInt8.self).baseAddress!
                for i in 0..<(width * viewHeight) {
                    base[i * 4] = UInt8((i * 37) % 255)
                    base[i * 4 + 1] = UInt8((i * 73) % 255)
                    base[i * 4 + 2] = UInt8((i * 109) % 255)
                    base[i * 4 + 3] = 255
                }
            }
            let noisePixels = noise.withUnsafeBytes { raw in
                ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
            }
            let noiseFeat = ScrollFrameFeatures.extract(from: noisePixels)!
            let t0 = ProcessInfo.processInfo.systemUptime
            let res = tracker.process(frameID: 999, timestamp: 12.0, features: noiseFeat, makePixels: { noisePixels })
            let elapsedMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000.0
            try assertNil(res.signedDeltaY)
            #if DEBUG
            let budgetMs = 1500.0
            #else
            let budgetMs = 40.0
            #endif
            try assertTrue(elapsedMs < budgetMs, "128 关键帧满载下失配重定位耗时必须有界，实际 \(String(format: "%.1f", elapsedMs))ms")
        }

        runTest("滚动长截图防误失配：静止帧悬停高亮、滚动条淡出与光标闪烁不触发跨帧恢复和关键帧重定位") {
            let width = 640
            let viewHeight = 480
            let docHeight = 1400
            let doc = makeRichDocumentPixels(width: width, height: docHeight)

            let makeFrame: (Int, Int?, Bool) -> ScrollFramePixels = { scrollY, hoverBandY, blinkOn in
                var slice = cropDocumentData(doc, width: width, yRange: scrollY..<(scrollY + viewHeight))
                if let hy = hoverBandY {
                    // 模拟鼠标移入/移出选区触发的 36px 宽悬停高亮条（占视口 ~7.5%）
                    paintSolidBox(into: &slice, width: width, rect: CGRect(x: 40, y: hy, width: width - 90, height: 36), r: 65, g: 120, b: 220)
                }
                if blinkOn {
                    paintSolidBox(into: &slice, width: width, rect: CGRect(x: 120, y: 310, width: 4, height: 22), r: 20, g: 20, b: 20)
                    paintScrollbar(into: &slice, width: width, height: viewHeight, thumbY: 140)
                }
                return slice.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            try assertEqual(stitcher.ingest(makeFrame(0, nil, false), timestamp: 1.00), .initialized(totalHeight: viewHeight))
            try assertEqual(stitcher.ingest(makeFrame(120, nil, false), timestamp: 1.05), .appended(deltaY: 120, totalHeight: viewHeight + 120))
            try assertEqual(stitcher.ingest(makeFrame(240, nil, false), timestamp: 1.10), .appended(deltaY: 120, totalHeight: viewHeight + 240))

            // 视口静止在 y=240，但连续出现悬停高亮条切换、滚动条淡入淡出与闪烁光标：必须全部判为 unchanged
            for i in 0..<8 {
                let hoverY: Int? = (i % 2 == 0) ? 160 : nil
                let blink = (i % 3 == 0)
                let res = stitcher.ingest(makeFrame(240, hoverY, blink), timestamp: 1.12 + Double(i) * 0.02)
                try assertEqual(res, .unchanged, "静止帧局部悬停/滚动条/光标变动第 \(i) 帧必须判为 unchanged")
            }
            try assertEqual(stitcher.diagnostics.multiFrameRecoveryCount, 0, "静止局部变动不应误触发跨帧恢复")
            try assertEqual(stitcher.diagnostics.keyframeRelocalizationCount, 0, "静止局部变动不应误触发关键帧重定位")
            try assertEqual(stitcher.diagnostics.transientMismatchCount, 0, "静止局部变动不应误报失配")

            // 随后真实微滚 3px 与正常滚动 120px 依然精准匹配，不被零位移判静误吞
            try assertEqual(stitcher.ingest(makeFrame(243, nil, false), timestamp: 1.32), .unchanged)
            try assertEqual(stitcher.viewportY, 243)
            try assertEqual(stitcher.ingest(makeFrame(360, nil, false), timestamp: 1.36), .appended(deltaY: 120, totalHeight: viewHeight + 360))

            // 停在远端失配画面时，仅光标闪烁的静止帧也不累计失配与缺口
            let mismatchBefore = stitcher.diagnostics.transientMismatchCount
            try assertEqual(stitcher.ingest(makeFrame(900, nil, false), timestamp: 1.40), .unmatched)
            for i in 1...10 {
                let res = stitcher.ingest(makeFrame(900, nil, i % 2 == 0), timestamp: 1.40 + Double(i) * 0.03)
                try assertEqual(res, .unchanged)
            }
            try assertEqual(stitcher.diagnostics.transientMismatchCount, mismatchBefore + 1)
            try assertEqual(stitcher.diagnostics.confirmedGapCount, 0)
        }

        runTest("滚动长截图步进控制：短暂失配不误报触底、脱节不覆盖警告且子容器变动自动换点脱困") {
            let ctrl = ScrollStepController(selectionHeightPoints: 240, selectionHeightPixels: 480)
            // 先完成一步正常滚动锁定增益与默认锚点 0
            _ = ctrl.beginHold(direction: .down, at: 1.00)!
            ctrl.observeVisualMotion(signedDeltaY: 186, at: 1.04) // gain = 186 / 62 = 3.0
            let done1 = ctrl.evaluateTick(at: 1.16)
            try assertEqual(done1, .completed(direction: .down, actualDeltaY: 186, shouldContinue: true))
            try assertEqual(ctrl.lockedAnchorIndex, 0)

            // 第 2 步：画面确有像素变化但追踪短暂失配（未收到 observeVisualMotion）-> 绝不误报 .reachedEdge，长按不断
            let cmd2 = ctrl.issueNextHeldStepIfNeeded(at: 1.16)!
            let normalMag = abs(cmd2.totalWheelDeltaPixels)
            ctrl.observeVisualActivity(at: 1.20, isTrackerGapConfirmed: false)
            let done2 = ctrl.evaluateTick(at: 1.35)
            try assertEqual(done2, .completed(direction: .down, actualDeltaY: 0, shouldContinue: true),
                            "短暂失配但有视觉活动时不得误报触底并掐断长按")
            try assertEqual(ctrl.isHoldingDirection, .down)

            // 第 3 步：步长应自动谨慎收缩（~65%），若再次只有局部视觉变化无主文档位移（内嵌子容器滚动）-> 自动换锚点重试
            let cmd3 = ctrl.issueNextHeldStepIfNeeded(at: 1.35)!
            try assertTrue(abs(cmd3.totalWheelDeltaPixels) < normalMag, "失配后下一步应自动收缩步长增大重叠")
            ctrl.observeVisualActivity(at: 1.39, isTrackerGapConfirmed: false)
            let retry = ctrl.evaluateTick(at: 1.54)
            guard case .retryWithNextAnchor(let retryCmd) = retry else {
                try assertTrue(false, "连续 2 步仅有局部变化无主文档位移应自动换锚点脱困，实际得到 \(String(describing: retry))")
                return
            }
            try assertEqual(retryCmd.anchorIndex, 1)
            try assertEqual(retryCmd.isAnchorRetry, true)

            // 若追踪器确凿脱节（gapConfirmed）：停止同方向连发，但不返回 .reachedEdge（保留橙色脱节提示）
            ctrl.observeVisualActivity(at: 1.58, isTrackerGapConfirmed: true)
            let paused = ctrl.evaluateTick(at: 1.72)
            try assertEqual(paused, .completed(direction: .down, actualDeltaY: 0, shouldContinue: false))
            try assertEqual(ctrl.isHoldingDirection, .undecided)
        }

        runTest("滚动长截图步进控制：锁定锚点遇阻重试轮换全部备用点脱困与无缝切换反方向不吞键") {
            let ctrl = ScrollStepController(selectionHeightPoints: 240, selectionHeightPixels: 480)
            // 1. 锁定锚点 0 后，模拟滚进居中内嵌代码块无画面变化 -> 首次报触底
            _ = ctrl.beginHold(direction: .down, at: 1.00)!
            ctrl.observeVisualMotion(signedDeltaY: 200, at: 1.04)
            _ = ctrl.evaluateTick(at: 1.16)
            try assertEqual(ctrl.lockedAnchorIndex, 0)

            _ = ctrl.issueNextHeldStepIfNeeded(at: 1.16)!
            let firstEdge = ctrl.evaluateTick(at: 1.42)
            try assertEqual(firstEdge, .reachedEdge(direction: .down))

            // 2. 用户明知未到底部再次按下 ↓：必须自动轮换备用锚点 1 -> 2 并最终锁定新有效锚点 2
            let reprobe1 = ctrl.beginHold(direction: .down, at: 1.50)!
            try assertEqual(reprobe1.anchorIndex, 1)
            try assertEqual(reprobe1.isAnchorRetry, true)
            let reprobe2Completion = ctrl.evaluateTick(at: 1.70)
            guard case .retryWithNextAnchor(let reprobe2) = reprobe2Completion else {
                try assertTrue(false, "脱困重试应继续探测下一个分散锚点，实际得到 \(String(describing: reprobe2Completion))")
                return
            }
            try assertEqual(reprobe2.anchorIndex, 2)
            ctrl.observeVisualMotion(signedDeltaY: 180, at: 1.74)
            let escaped = ctrl.evaluateTick(at: 1.86)
            try assertEqual(escaped, .completed(direction: .down, actualDeltaY: 180, shouldContinue: true))
            try assertEqual(ctrl.lockedAnchorIndex, 2, "换点脱困成功后应立即锁定新有效锚点")

            // 3. 在 ↓ 步进收敛期间（有位移路径）用户无缝切按 ↑：绝不能吞键，停稳后立刻衔接 ↑
            _ = ctrl.issueNextHeldStepIfNeeded(at: 1.86)!
            ctrl.observeVisualMotion(signedDeltaY: 120, at: 1.90)
            let queuedWhileInFlight = ctrl.beginHold(direction: .up, at: 1.92)
            try assertNil(queuedWhileInFlight)
            let settledDown = ctrl.evaluateTick(at: 2.02)
            try assertEqual(settledDown, .completed(direction: .down, actualDeltaY: 120, shouldContinue: true))
            let switchedUp = ctrl.issueNextHeldStepIfNeeded(at: 2.02)
            try assertTrue(switchedUp != nil && switchedUp!.direction == .up, "收敛期切反方向必须无缝续发新方向")

            // 4. 在 ↑ 步进无位移等待超时期间用户改按 ↓：超时后必须放弃旧方向触边并立即切到 ↓
            let queuedDown = ctrl.beginHold(direction: .down, at: 2.10)
            try assertNil(queuedDown)
            let abandonedUp = ctrl.evaluateTick(at: 2.30)
            try assertEqual(abandonedUp, .completed(direction: .up, actualDeltaY: 0, shouldContinue: true))
            let switchedDown = ctrl.issueNextHeldStepIfNeeded(at: 2.30)
            try assertTrue(switchedDown != nil && switchedDown!.direction == .down, "无位移超时期间切反方向绝不能被旧触边吞掉")
        }

        runTest("滚动长截图步进控制：非对称增益防暴走与有效活动高度自适应收缩") {
            let ctrl = ScrollStepController(selectionHeightPoints: 270, selectionHeightPixels: 540, targetOverlapFraction: 0.56)
            // 首步建立稳定增益 4.0（发送 70 单位 -> 移动 280px）
            let cmd1 = ctrl.beginHold(direction: .down, at: 1.00)!
            try assertEqual(abs(cmd1.totalWheelDeltaPixels), 70)
            ctrl.observeVisualMotion(signedDeltaY: 280, at: 1.04)
            _ = ctrl.evaluateTick(at: 1.16)
            try assertTrue(abs(ctrl.estimatedPixelsPerWheelUnit - 4.0) < 0.05)

            // 模拟某步接近边缘仅移动了 36px 余量（< 35% 目标步长）：增益不得被腰斩，防止下一步暴走跳超一屏
            let cmd2 = ctrl.issueNextHeldStepIfNeeded(at: 1.16)!
            let magBeforeClip = abs(cmd2.totalWheelDeltaPixels)
            ctrl.observeVisualMotion(signedDeltaY: 36, at: 1.20)
            _ = ctrl.evaluateTick(at: 1.32)
            try assertTrue(ctrl.estimatedPixelsPerWheelUnit >= 3.8,
                           "触边短位移余量不得拉低增益导致下一步超步脱节，实际增益=\(ctrl.estimatedPixelsPerWheelUnit)")
            let cmd3 = ctrl.issueNextHeldStepIfNeeded(at: 1.32)!
            try assertTrue(abs(cmd3.totalWheelDeltaPixels) <= magBeforeClip + 2)

            // 反馈扣除厚吸顶/吸底栏后的有效内容区高度（300px < 540px）：后续步进应自动按有效高度收缩
            ctrl.observeEffectiveActiveHeight(300)
            ctrl.observeVisualMotion(signedDeltaY: 220, at: 1.36)
            _ = ctrl.evaluateTick(at: 1.48)
            let cmd4 = ctrl.issueNextHeldStepIfNeeded(at: 1.48)!
            try assertTrue(abs(cmd4.totalWheelDeltaPixels) < magBeforeClip,
                           "检测到吸顶/吸底固定栏缩窄有效滚动区后，步进幅值应自动收缩保护重叠区")
        }

        runTest("滚动长截图防误判静：大块深色纯色代码块小幅滚动不被吞为静止，内嵌子容器滚动标记局部变动") {
            let width = 640
            let viewHeight = 480
            let docHeight = 1100
            // 白底文档内嵌 320px 高深色代码块（亮度远偏离中位数导致纯色内部行全被标为 informative），仅含 2 条细代码行
            var doc = Data(repeating: 250, count: width * docHeight * 4)
            paintSolidBox(into: &doc, width: width, rect: CGRect(x: 24, y: 80, width: width - 48, height: 320), r: 36, g: 40, b: 48)
            paintTextBar(into: &doc, width: width, y: 150, height: 6, barWidth: 260, seed: 31)
            paintTextBar(into: &doc, width: width, y: 260, height: 6, barWidth: 210, seed: 67)
            paintTextBar(into: &doc, width: width, y: 520, height: 10, barWidth: 320, seed: 103)

            let makeFrame: (Int) -> ScrollFramePixels = { scrollY in
                let slice = cropDocumentData(doc, width: width, yRange: scrollY..<(scrollY + viewHeight))
                return slice.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            let tracker = ScrollMotionTracker()
            let f0 = makeFrame(0)
            let r0 = tracker.process(frameID: 1, timestamp: 1.00, features: ScrollFrameFeatures.extract(from: f0)!, makePixels: { f0 })
            try assertEqual(r0.isInitializedFrame, true)

            // 小幅滚动 16px、再滚 24px：纯色代码块内部行虽在 dy == 0 占比近 90%，绝不能被快速判静吞掉！
            let f1 = makeFrame(16)
            let r1 = tracker.process(frameID: 2, timestamp: 1.05, features: ScrollFrameFeatures.extract(from: f1)!, makePixels: { f1 })
            try assertEqual(r1.isUnchanged, false, "大块深色代码块下的真实 16px 滚动绝不能被误判为 unchanged")
            try assertEqual(r1.signedDeltaY, 16)

            let f2 = makeFrame(40)
            let r2 = tracker.process(frameID: 3, timestamp: 1.10, features: ScrollFrameFeatures.extract(from: f2)!, makePixels: { f2 })
            try assertEqual(r2.isUnchanged, false, "大块深色代码块下的真实 24px 滚动绝不能被误判为 unchanged")
            try assertEqual(r2.signedDeltaY, 24)

            // 内嵌子容器局部滚动（占视口约 18% 高度变化、外层 82% 主文档完全静止）：
            // 主追踪保持 unchanged（不触发失配/缺口），同时透出 hasLocalVisualChange == true 通知步进控制器换点脱困
            let richDoc = makeRichDocumentPixels(width: width, height: 900)
            let tracker2 = ScrollMotionTracker()
            let baseSlice = cropDocumentData(richDoc, width: width, yRange: 0..<viewHeight)
            let baseFrame = baseSlice.withUnsafeBytes { raw in
                ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
            }
            _ = tracker2.process(frameID: 1, timestamp: 2.00, features: ScrollFrameFeatures.extract(from: baseFrame)!, makePixels: { baseFrame })

            var subScrolled = baseSlice
            // 替换中部 84px（17.5%）子容器内容，模拟滚轮打在内嵌代码块内部滚动
            paintSolidBox(into: &subScrolled, width: width, rect: CGRect(x: 40, y: 190, width: width - 80, height: 84), r: 42, g: 46, b: 54)
            paintTextBar(into: &subScrolled, width: width, y: 210, height: 10, barWidth: 280, seed: 501)
            paintTextBar(into: &subScrolled, width: width, y: 242, height: 10, barWidth: 240, seed: 607)
            let subFrame = subScrolled.withUnsafeBytes { raw in
                ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
            }
            let rSub = tracker2.process(frameID: 2, timestamp: 2.05, features: ScrollFrameFeatures.extract(from: subFrame)!, makePixels: { subFrame })
            try assertEqual(rSub.isUnchanged, true, "外层主文档静止时内嵌子容器滚动不应触发主追踪失配")
            try assertEqual(rSub.hasLocalVisualChange, true, "内嵌子容器滚动必须透出 hasLocalVisualChange 供步进控制器自动换点")

            // 悬停高亮条正好覆盖粗指纹采样行 y=150（绕过 isNearlyIdenticalByFingerprint 短路）时，
            // analyzePair 在完整帧高度 0..<H 上判静仍必须返回 unchanged，不触发失配或跨帧恢复
            var hoverSlice = baseSlice
            paintSolidBox(into: &hoverSlice, width: width, rect: CGRect(x: 32, y: 140, width: width - 64, height: 36), r: 65, g: 120, b: 220)
            let hoverFrame = hoverSlice.withUnsafeBytes { raw in
                ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
            }
            let rHover = tracker2.process(frameID: 3, timestamp: 2.10, features: ScrollFrameFeatures.extract(from: hoverFrame)!, makePixels: { hoverFrame })
            try assertEqual(rHover.isUnchanged, true, "跨过粗指纹采样行的局部悬停高亮条仍必须判为 unchanged")
            try assertEqual(rHover.usedMultiFrameRecovery, false)
            try assertEqual(rHover.usedKeyframeRelocalization, false)
        }

        runTest("滚动长截图步进控制：脱节沿恢复方向长按不中断、远离方向止损且重定位成功不污染增益和锚点") {
            let ctrl = ScrollStepController(selectionHeightPoints: 240, selectionHeightPixels: 480)
            _ = ctrl.beginHold(direction: .down, at: 1.00)!
            ctrl.observeVisualMotion(signedDeltaY: 186, at: 1.04) // gain = 3.0
            _ = ctrl.evaluateTick(at: 1.16)
            try assertEqual(ctrl.lockedAnchorIndex, 0)
            let calibratedGain = ctrl.estimatedPixelsPerWheelUnit

            // 1. 追踪器确认缺口（建议向上恢复 .up），此时继续向下（远离前沿）必须止损停发且不报触底
            _ = ctrl.issueNextHeldStepIfNeeded(at: 1.16)!
            ctrl.observeVisualActivity(at: 1.20, isTrackerGapConfirmed: true, gapRecoveryDirection: .up)
            let stopAway = ctrl.evaluateTick(at: 1.35)
            try assertEqual(stopAway, .completed(direction: .down, actualDeltaY: 0, shouldContinue: false))
            try assertEqual(ctrl.isHoldingDirection, .undecided)

            // 2. 用户按提示长按 ↑（正好是恢复方向 .up）：即使回滚途中仍在缺口内，绝不能被误掐断长按，也不得误换锚点
            var t = 1.40
            let recover1 = ctrl.beginHold(direction: .up, at: t)!
            try assertEqual(recover1.direction, .up)
            try assertEqual(recover1.anchorIndex, 0)
            for _ in 0..<3 {
                ctrl.observeVisualActivity(at: t + 0.04, isTrackerGapConfirmed: true, gapRecoveryDirection: .up)
                t += 0.18
                let stepDone = ctrl.evaluateTick(at: t)
                try assertEqual(stepDone, .completed(direction: .up, actualDeltaY: 0, shouldContinue: true),
                                "沿脱节建议方向回滚时必须保持连续步进不断开")
                try assertEqual(ctrl.isHoldingDirection, .up)
                let nextUp = ctrl.issueNextHeldStepIfNeeded(at: t)!
                try assertEqual(nextUp.anchorIndex, 0, "脱节回滚途中不应误触发锚点切换")
            }

            // 3. 回滚终于通过关键帧重定位接回主坐标系（observeRelocalizedMotion）：
            //    必须顺利完成本步并继续长按，且不污染增益和滚轮符号
            ctrl.observeRelocalizedMotion(at: t + 0.04)
            t += 0.16
            let relocDone = ctrl.evaluateTick(at: t)
            try assertEqual(relocDone, .completed(direction: .up, actualDeltaY: 0, shouldContinue: true))
            try assertTrue(abs(ctrl.estimatedPixelsPerWheelUnit - calibratedGain) < 0.01,
                           "关键帧重定位跳变不得污染已校准增益")
            try assertEqual(ctrl.lockedAnchorIndex, 0)
        }

        runTest("滚动长截图步进控制：持续局部动画有界收敛不死循环、中段自动备用锚点脱困与四段防抖子脉冲") {
            // 1. 验证局部动画/悬停持续触发 observeVisualActivity 时，有界探测全部候选点后必须收敛为 .reachedEdge，绝不死循环
            let animCtrl = ScrollStepController(selectionHeightPoints: 240, selectionHeightPixels: 480)
            var t = 1.0
            let firstCmd = animCtrl.beginHold(direction: .down, at: t)!
            // 校验大步幅自动拆分为 4 段间隔 15ms（总跨度 45ms > 33.3ms 双帧间隔）
            try assertEqual(firstCmd.subPulseCount, 4)
            try assertTrue(firstCmd.subPulseIntervalSeconds >= 0.015)
            try assertEqual(firstCmd.subPulseDeltas.reduce(0, +), firstCmd.totalWheelDeltaPixels)

            animCtrl.observeVisualMotion(signedDeltaY: 186, at: t + 0.04)
            t += 0.16
            _ = animCtrl.evaluateTick(at: t)
            _ = animCtrl.issueNextHeldStepIfNeeded(at: t)!

            var reachedEdge = false
            var retryCount = 0
            for _ in 0..<24 {
                animCtrl.observeVisualActivity(at: t + 0.04, isTrackerGapConfirmed: false)
                t += 0.18
                guard let comp = animCtrl.evaluateTick(at: t) else { continue }
                switch comp {
                case .completed(_, _, let cont):
                    if cont { _ = animCtrl.issueNextHeldStepIfNeeded(at: t) }
                case .retryWithNextAnchor:
                    retryCount += 1
                case .reachedEdge(let dir):
                    try assertEqual(dir, .down)
                    reachedEdge = true
                }
                if reachedEdge { break }
            }
            try assertTrue(reachedEdge, "全部候选点持续仅见局部动画无主文档位移时必须收敛为 .reachedEdge，绝不可无限循环")
            try assertEqual(retryCount, ScrollStepController.candidateAnchors.count - 1)
            try assertEqual(animCtrl.isHoldingDirection, .undecided)

            // 2. 验证 lockedAnchorEdgeConfirmProbes == 2：
            //    已锁定锚点 0 中途撞上不可滚代码块时自动探测备用点 1 -> 2 脱困，长按全程不中断；
            //    若真正到底部（0/1/2 均无移动），自动确认 2 个备用点后收敛为 .reachedEdge。
            let escapeCtrl = ScrollStepController(
                selectionHeightPoints: 240,
                selectionHeightPixels: 480,
                targetOverlapFraction: 0.56,
                lockedAnchorEdgeConfirmProbes: 2
            )
            t = 10.0
            _ = escapeCtrl.beginHold(direction: .down, at: t)!
            escapeCtrl.observeVisualMotion(signedDeltaY: 180, at: t + 0.04)
            t += 0.16
            _ = escapeCtrl.evaluateTick(at: t)
            try assertEqual(escapeCtrl.lockedAnchorIndex, 0)

            // 模拟锚点 0 与 1 均被全宽代码块挡住无移动，备用锚点 2 成功滚动脱困
            _ = escapeCtrl.issueNextHeldStepIfNeeded(at: t)!
            t += 0.26
            guard case .retryWithNextAnchor(let probe1) = escapeCtrl.evaluateTick(at: t) else {
                try assertTrue(false, "开启自动备用确认后，锚点 0 突遇无位移应自动探测备用点 1 而不立即报触底")
                return
            }
            try assertEqual(probe1.anchorIndex, 1)
            try assertEqual(escapeCtrl.isHoldingDirection, .down)

            t += 0.20
            guard case .retryWithNextAnchor(let probe2) = escapeCtrl.evaluateTick(at: t) else {
                try assertTrue(false, "备用点 1 仍无位移应继续探测备用点 2")
                return
            }
            try assertEqual(probe2.anchorIndex, 2)
            escapeCtrl.observeVisualMotion(signedDeltaY: 160, at: t + 0.04)
            t += 0.16
            let escaped = escapeCtrl.evaluateTick(at: t)
            try assertEqual(escaped, .completed(direction: .down, actualDeltaY: 160, shouldContinue: true))
            try assertEqual(escapeCtrl.lockedAnchorIndex, 2, "中段自动脱困成功后必须直接锁定新有效锚点且长按不断")

            // 随后到达真正底部：锚点 2 + 2 次备用确认（3、4）均无移动 -> 干净报 .reachedEdge(.down) 并停发
            _ = escapeCtrl.issueNextHeldStepIfNeeded(at: t)!
            t += 0.26
            guard case .retryWithNextAnchor(let edgeProbe1) = escapeCtrl.evaluateTick(at: t) else {
                try assertTrue(false, "真实到底部前应先探测备用点 3")
                return
            }
            try assertEqual(edgeProbe1.anchorIndex, 3)
            t += 0.20
            guard case .retryWithNextAnchor(let edgeProbe2) = escapeCtrl.evaluateTick(at: t) else {
                try assertTrue(false, "真实到底部前应探测备用点 4")
                return
            }
            try assertEqual(edgeProbe2.anchorIndex, 4)
            t += 0.20
            let trueEdge = escapeCtrl.evaluateTick(at: t)
            try assertEqual(trueEdge, .reachedEdge(direction: .down))
            try assertEqual(escapeCtrl.isHoldingDirection, .undecided)
        }

        runTest("滚动长截图步进控制：收敛窗口内快速连点不吞键、反方向单点秒切与边缘清空同向排队") {
            let ctrl = ScrollStepController(selectionHeightPoints: 240, selectionHeightPixels: 480)
            // 1. 第 1 下短按（按下并很快松手）：在 95ms 收敛静默期内又快速点按第 2 下并松手 -> 绝不能吞掉第 2 下
            let cmd1 = ctrl.beginHold(direction: .up, at: 1.00)!
            try assertEqual(cmd1.direction, .up)
            ctrl.endHold(direction: .up)
            ctrl.observeVisualMotion(signedDeltaY: -180, at: 1.04)

            // 仍在 95ms 静默等待期（1.08 < 1.135）时用户完成第 2 下短按 + 松手
            try assertNil(ctrl.beginHold(direction: .up, at: 1.08))
            ctrl.endHold(direction: .up)

            let done1 = ctrl.evaluateTick(at: 1.15)
            try assertEqual(done1, .completed(direction: .up, actualDeltaY: -180, shouldContinue: true),
                            "收敛窗口内发生的快速短按松手必须排队衔接，绝不能被吞掉")
            let cmd2 = ctrl.issueNextHeldStepIfNeeded(at: 1.15)
            try assertTrue(cmd2 != nil && cmd2!.direction == .up)
            try assertEqual(ctrl.isHoldingDirection, .undecided)

            // 第 2 步完成且无新点击时必须干净停住，绝不无限连发
            ctrl.observeVisualMotion(signedDeltaY: -180, at: 1.19)
            let done2 = ctrl.evaluateTick(at: 1.30)
            try assertEqual(done2, .completed(direction: .up, actualDeltaY: -180, shouldContinue: false))
            try assertNil(ctrl.issueNextHeldStepIfNeeded(at: 1.31))

            // 2. 在无位移等待超时期间快速单点反方向（按下后立刻松手）：超时后应立刻放弃旧方向触边并执行 1 步反方向
            _ = ctrl.triggerSingleStep(direction: .up, at: 2.00)!
            try assertNil(ctrl.triggerSingleStep(direction: .down, at: 2.08))
            let abandoned = ctrl.evaluateTick(at: 2.26)
            try assertEqual(abandoned, .completed(direction: .up, actualDeltaY: 0, shouldContinue: true))
            let switchedDown = ctrl.issueNextHeldStepIfNeeded(at: 2.26)
            try assertTrue(switchedDown != nil && switchedDown!.direction == .down)
            ctrl.observeVisualMotion(signedDeltaY: 180, at: 2.30)
            let doneDown = ctrl.evaluateTick(at: 2.41)
            try assertEqual(doneDown, .completed(direction: .down, actualDeltaY: 180, shouldContinue: false))

            // 3. 已触边时在等待期间同向连点：报触边后应清空同向排队，避免撞墙死循环
            _ = ctrl.triggerSingleStep(direction: .up, at: 3.00)!
            try assertNil(ctrl.triggerSingleStep(direction: .up, at: 3.10))
            let hitEdge = ctrl.evaluateTick(at: 3.26)
            try assertEqual(hitEdge, .reachedEdge(direction: .up))
            try assertNil(ctrl.issueNextHeldStepIfNeeded(at: 3.27))
        }

        runTest("滚动长截图步进控制：左右边缘锚点避开全宽内嵌容器且手动重试优先未测点并完整覆盖") {
            let anchors = ScrollStepController.candidateAnchors
            try assertTrue(anchors.contains(where: { $0.x >= 0.90 }), "候选锚点必须包含右侧外留白点以绕开全宽内嵌代码块/卡片")
            try assertTrue(anchors.contains(where: { $0.x <= 0.10 }), "候选锚点必须包含左侧外留白点以绕开居中内嵌容器")

            // 开启 lockedAnchorEdgeConfirmProbes == 2，锁定锚点 0 后模拟撞上全宽内嵌容器
            let ctrl = ScrollStepController(
                selectionHeightPoints: 215,
                selectionHeightPixels: 430,
                targetOverlapFraction: 0.56,
                lockedAnchorEdgeConfirmProbes: 2
            )
            var t = 1.0
            _ = ctrl.beginHold(direction: .up, at: t)!
            ctrl.observeVisualMotion(signedDeltaY: -180, at: t + 0.04)
            t += 0.16
            _ = ctrl.evaluateTick(at: t)
            try assertEqual(ctrl.lockedAnchorIndex, 0)

            // 自动边缘确认应依次探测锚点 1 (0.72, 0.50) 与锚点 2 (0.94, 0.50)，在不断开长按的前提下直接覆盖右侧外留白
            _ = ctrl.issueNextHeldStepIfNeeded(at: t)!
            t += 0.26
            guard case .retryWithNextAnchor(let auto1) = ctrl.evaluateTick(at: t) else {
                try assertTrue(false, "自动确认第 1 步应探测锚点 1")
                return
            }
            try assertEqual(auto1.anchorIndex, 1)

            t += 0.20
            guard case .retryWithNextAnchor(let auto2) = ctrl.evaluateTick(at: t) else {
                try assertTrue(false, "自动确认第 2 步应探测锚点 2")
                return
            }
            try assertEqual(auto2.anchorIndex, 2)
            try assertTrue(auto2.normalizedAnchorPoint.x >= 0.90, "第 2 个自动备用锚点应落在右侧外留白区域")

            // 若自动 2 点仍未动 -> 报 .reachedEdge(.up)
            t += 0.20
            try assertEqual(ctrl.evaluateTick(at: t), .reachedEdge(direction: .up))

            // 用户再次手动点按 ↑：必须从未测过的锚点 3 开始，完整遍历全部候选锚点（含回绕复测原锁定点 0，再覆盖 1、2），绝不永久锁死原锁定点
            t += 0.10
            let manualFirst = ctrl.beginHold(direction: .up, at: t)!
            try assertEqual(manualFirst.anchorIndex, 3, "手动重试应优先从未测过的锚点 3 起步，而非立刻重复刚失败的 1、2")
            var probedIndices = [manualFirst.anchorIndex]
            var sawManualEdge = false
            for _ in 0..<(anchors.count + 1) {
                t += 0.20
                guard let comp = ctrl.evaluateTick(at: t) else { continue }
                switch comp {
                case .retryWithNextAnchor(let cmd):
                    probedIndices.append(cmd.anchorIndex)
                case .reachedEdge(let dir):
                    try assertEqual(dir, .up)
                    sawManualEdge = true
                case .completed:
                    try assertTrue(false, "全无位移时不应返回 completed")
                }
                if sawManualEdge { break }
            }
            try assertTrue(sawManualEdge, "全部候选锚点均无位移时应干净收敛为 .reachedEdge")
            let expectedAll = Set(0..<anchors.count)
            try assertEqual(Set(probedIndices), expectedAll, "手动重试必须完整覆盖全部候选锚点（包含原锁定点 0），实际 \(probedIndices)")
            try assertEqual(probedIndices.count, anchors.count, "手动重试不得重复或遗漏任何候选锚点，实际 \(probedIndices)")
            try assertEqual(probedIndices, [3, 4, 5, 6, 0, 1, 2])
        }

        runTest("滚动长截图步进控制：懒加载恢复后手动重试必定复测锁定锚点不永久锁死，在途切向不破坏自动探测次数") {
            let anchors = ScrollStepController.candidateAnchors
            let ctrl = ScrollStepController(
                selectionHeightPoints: 215,
                selectionHeightPixels: 430,
                targetOverlapFraction: 0.56,
                lockedAnchorEdgeConfirmProbes: 2
            )
            // 1. 窄居中栏场景：仅锚点 0 在可滚列内；正常步进锁定 0 后遇 600ms+ 懒加载停顿 -> 自动确认 1、2 -> 报 .reachedEdge(.up)
            var t = 1.0
            _ = ctrl.beginHold(direction: .up, at: t)!
            ctrl.observeVisualMotion(signedDeltaY: -180, at: t + 0.04)
            t += 0.16
            _ = ctrl.evaluateTick(at: t)
            try assertEqual(ctrl.lockedAnchorIndex, 0)

            _ = ctrl.issueNextHeldStepIfNeeded(at: t)!
            t += 0.26
            guard case .retryWithNextAnchor = ctrl.evaluateTick(at: t) else {
                try assertTrue(false, "应进入第 1 次自动边缘确认")
                return
            }
            // 在自动边缘确认在途期间快速点一下反方向 ↓ 又切回 ↑：不得破坏 hasAutoProbedForCurrentEdge 导致重复多轮自动确认
            try assertNil(ctrl.triggerSingleStep(direction: .down, at: t + 0.02))
            try assertNil(ctrl.triggerSingleStep(direction: .up, at: t + 0.04))

            t += 0.20
            guard case .retryWithNextAnchor = ctrl.evaluateTick(at: t) else {
                try assertTrue(false, "应进入第 2 次自动边缘确认")
                return
            }
            t += 0.20
            try assertEqual(ctrl.evaluateTick(at: t), .reachedEdge(direction: .up),
                            "在途短暂切向又切回不得导致自动确认超出 lockedAnchorEdgeConfirmProbes 轮次")

            // 2. 随后目标页面历史消息懒加载完成，仅锚点 0 可滚：用户再次点击 ↑，手动重试必须能回绕复测锚点 0 并立即恢复滚动
            t += 0.50
            let retryStart = ctrl.beginHold(direction: .up, at: t)!
            var recoveredOnLockedAnchor = false
            var currentAnchor = retryStart.anchorIndex
            for _ in 0..<anchors.count {
                if currentAnchor == 0 {
                    ctrl.observeVisualMotion(signedDeltaY: -160, at: t + 0.04)
                    t += 0.16
                    let done = ctrl.evaluateTick(at: t)
                    try assertEqual(done, .completed(direction: .up, actualDeltaY: -160, shouldContinue: true))
                    try assertEqual(ctrl.lockedAnchorIndex, 0)
                    recoveredOnLockedAnchor = true
                    break
                }
                t += 0.20
                guard case .retryWithNextAnchor(let nextCmd) = ctrl.evaluateTick(at: t) else {
                    try assertTrue(false, "尚未复测原锁定锚点 0 前不应提前放弃，当前锚点=\(currentAnchor)")
                    return
                }
                currentAnchor = nextCmd.anchorIndex
            }
            try assertTrue(recoveredOnLockedAnchor, "懒加载恢复后手动重试必须成功复测原锁定锚点 0 并续滚")
        }

        runTest("滚动长截图防误脱节：宽矮静态窗内局部持续动效（跨列掩码）绝不误报已脱节且随后可正常拼接") {
            let width = 1000
            let viewHeight = 360
            let docHeight = 1400
            let doc = makeRichDocumentPixels(width: width, height: docHeight)

            let makeFrame: (Int, Int?) -> ScrollFramePixels = { y, animPhase in
                var slice = cropDocumentData(doc, width: width, yRange: y..<(y + viewHeight))
                if let animPhase {
                    // 在右侧空白/边缘列（宽度占 ~15%，跨越 >8 采样列，会触发 detectMovingColumns 收缩列掩码）
                    // 持续绘制高频变化动效（模拟加载指示器/呼吸动画/悬停卡片）
                    let shade = UInt8(30 + (animPhase * 43) % 200)
                    paintSolidBox(
                        into: &slice,
                        width: width,
                        rect: CGRect(x: 780, y: 120, width: 150, height: 120),
                        r: shade,
                        g: UInt8(255 - shade),
                        b: UInt8((shade &+ 80) % 255)
                    )
                }
                return slice.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            try assertEqual(stitcher.ingest(makeFrame(0, 0), timestamp: 1.00), .initialized(totalHeight: viewHeight))

            // 连续 15 帧（持续 1.5s）画面未滚动，仅局部动效逐帧大幅变化
            for i in 1...15 {
                let res = stitcher.ingest(makeFrame(0, i), timestamp: 1.00 + Double(i) * 0.10)
                try assertEqual(res, .unchanged, "局部原地动效不应误判为失配或脱节（第 \(i) 帧）")
            }
            try assertEqual(stitcher.diagnostics.confirmedGapCount, 0)
            if case .gapConfirmed = stitcher.trackingState {
                try assertTrue(false, "静止页面局部动效不应进入 gapConfirmed 状态")
            }

            // 随后正常向下滚动仍应无缝拼接
            try assertEqual(stitcher.ingest(makeFrame(120, nil), timestamp: 2.60), .appended(deltaY: 120, totalHeight: viewHeight + 120))
            try assertEqual(stitcher.ingest(makeFrame(240, nil), timestamp: 2.70), .appended(deltaY: 120, totalHeight: viewHeight + 240))
        }

        runTest("滚动长截图防误脱节：高帧率下短于确认时长的连续失配不提前触发脱节") {
            let width = 440
            let viewHeight = 360
            let docHeight = 2000
            let doc = makeRichDocumentPixels(width: width, height: docHeight)

            let makeFrame: (Int) -> ScrollFramePixels = { y in
                let slice = cropDocumentData(doc, width: width, yRange: y..<(y + viewHeight))
                return slice.withUnsafeBytes { raw in
                    ScrollFramePixels(baseAddress: raw.baseAddress!, width: width, height: viewHeight, bytesPerRow: width * 4)!
                }
            }

            let stitcher = ScrollScreenshotStitcher(minCommitDeltaY: 4)
            try assertEqual(stitcher.ingest(makeFrame(0), timestamp: 1.00), .initialized(totalHeight: viewHeight))

            // 60fps 下 10 帧仅 150ms（远短于 550ms 确认时长）：即使连续失配也不应提前误报 gapConfirmed
            for i in 0..<10 {
                let res = stitcher.ingest(makeFrame(600 + i * 70), timestamp: 1.02 + Double(i) * 0.016)
                try assertEqual(res, .unmatched)
            }
            try assertEqual(stitcher.diagnostics.confirmedGapCount, 0, "短于 0.55s 的高频帧失配不应过早确认脱节")
            if case .gapConfirmed = stitcher.trackingState {
                try assertTrue(false, "150ms 内不应提前进入 gapConfirmed 状态")
            }
        }

        runTest("滚动长截图步进控制：首次未锁定锚点全探测失败后自动归零，再次触发重新从中心锚点起测") {
            let anchors = ScrollStepController.candidateAnchors
            let ctrl = ScrollStepController(
                selectionHeightPoints: 300,
                selectionHeightPixels: 600,
                targetOverlapFraction: 0.56,
                lockedAnchorEdgeConfirmProbes: 2
            )
            var t = 1.0
            let first = ctrl.beginHold(direction: .down, at: t)!
            try assertEqual(first.anchorIndex, 0)

            var probed = [first.anchorIndex]
            var sawEdge = false
            for _ in 0..<(anchors.count + 1) {
                t += 0.26
                guard let comp = ctrl.evaluateTick(at: t) else { continue }
                switch comp {
                case .retryWithNextAnchor(let cmd):
                    probed.append(cmd.anchorIndex)
                case .reachedEdge(let dir):
                    try assertEqual(dir, .down)
                    sawEdge = true
                case .completed:
                    try assertTrue(false, "全程无位移不应返回 completed")
                }
                if sawEdge { break }
            }
            try assertTrue(sawEdge)
            try assertEqual(probed, Array(0..<anchors.count))
            try assertNil(ctrl.lockedAnchorIndex)
            try assertEqual(ctrl.currentAnchorIndex, 0, "未锁定锚点全探测失败后必须归零，避免卡死在最后一个角落点")

            // 再次点击应重新从中心锚点 0 起测并能正常锁定
            t += 0.20
            let second = ctrl.beginHold(direction: .down, at: t)!
            try assertEqual(second.anchorIndex, 0)
            ctrl.observeVisualMotion(signedDeltaY: 160, at: t + 0.04)
            t += 0.16
            let done = ctrl.evaluateTick(at: t)
            try assertEqual(done, .completed(direction: .down, actualDeltaY: 160, shouldContinue: true))
            try assertEqual(ctrl.lockedAnchorIndex, 0)
        }

        runTest("滚动长截图步进控制：快速连点有界排队（最多 3 步）、反方向立刻覆盖与触边清空") {
            let ctrl = ScrollStepController(selectionHeightPoints: 240, selectionHeightPixels: 480)
            var t = 1.0
            let first = ctrl.beginHold(direction: .down, at: t)!
            ctrl.endHold(direction: .down)
            try assertEqual(first.direction, .down)

            // 在第 1 步在途期间连续快速短按 5 次（beginHold + endHold，应封顶排队 maxQueuedSingleSteps == 3 次，总计执行 1 + 3 = 4 步）
            for i in 1...5 {
                let ts = t + Double(i) * 0.015
                try assertNil(ctrl.beginHold(direction: .down, at: ts))
                ctrl.endHold(direction: .down)
            }

            var executedCount = 1
            for _ in 0..<6 {
                ctrl.observeVisualMotion(signedDeltaY: 160, at: t + 0.04)
                t += 0.16
                guard case .completed(let dir, _, let shouldContinue) = ctrl.evaluateTick(at: t) else {
                    try assertTrue(false, "步进应正常完成")
                    return
                }
                try assertEqual(dir, .down)
                if shouldContinue {
                    let next = ctrl.issueNextHeldStepIfNeeded(at: t)
                    try assertTrue(next != nil && next!.direction == .down)
                    executedCount += 1
                } else {
                    try assertNil(ctrl.issueNextHeldStepIfNeeded(at: t + 0.01))
                    break
                }
            }
            try assertEqual(executedCount, 1 + ScrollStepController.maxQueuedSingleSteps,
                            "连点排队必须有界封顶，避免积压失控")

            // 排队多次向下期间反方向点击一次向上：应立刻替换为 1 步向上，执行后干净停止
            t += 0.20
            _ = ctrl.triggerSingleStep(direction: .down, at: t)!
            try assertNil(ctrl.triggerSingleStep(direction: .down, at: t + 0.02))
            try assertNil(ctrl.triggerSingleStep(direction: .down, at: t + 0.04))
            try assertNil(ctrl.triggerSingleStep(direction: .up, at: t + 0.06))
            ctrl.observeVisualMotion(signedDeltaY: 160, at: t + 0.07)
            t += 0.18
            try assertEqual(ctrl.evaluateTick(at: t), .completed(direction: .down, actualDeltaY: 160, shouldContinue: true))
            let reversed = ctrl.issueNextHeldStepIfNeeded(at: t)
            try assertTrue(reversed != nil && reversed!.direction == .up)
            ctrl.observeVisualMotion(signedDeltaY: -160, at: t + 0.04)
            t += 0.16
            try assertEqual(ctrl.evaluateTick(at: t), .completed(direction: .up, actualDeltaY: -160, shouldContinue: false))
            try assertNil(ctrl.issueNextHeldStepIfNeeded(at: t + 0.01))
        }

        runTest("滚动长截图工具条按钮事件拦截：按下即开始、全程吞噬拖拽、松手即停、区外放行与异常释放") {
            let upRect = CGRect(x: 100, y: 500, width: 30, height: 26)
            let downRect = CGRect(x: 134, y: 500, width: 30, height: 26)
            var tracker = ScrollStepButtonClickTracker(upButtonRect: upRect, downButtonRect: downRect)

            // 1. 点击按钮外（如“长截图”退出按钮或页面区域）绝不吞噬
            try assertTrue(!tracker.containsStepButton(at: CGPoint(x: 200, y: 512)))
            try assertTrue(tracker.containsStepButton(at: CGPoint(x: 112, y: 512)))
            try assertTrue(tracker.containsStepButton(at: CGPoint(x: 148, y: 512)))
            try assertTrue(!tracker.isSwallowingPress)
            let outsideDown = tracker.handleMouseDown(at: CGPoint(x: 200, y: 512))
            try assertEqual(outsideDown, .init(shouldSwallow: false, pressStartDirection: nil, pressedHighlight: nil))
            try assertTrue(!tracker.isSwallowingPress)
            let outsideUp = tracker.handleMouseUp(at: CGPoint(x: 200, y: 512))
            try assertEqual(outsideUp, .init(shouldSwallow: false, pressEndDirection: nil, pressedHighlight: nil))

            // 2. 按下向下按钮立即触发 pressStart，松手触发 pressEnd
            let downPress = tracker.handleMouseDown(at: CGPoint(x: 148, y: 512))
            try assertEqual(downPress, .init(shouldSwallow: true, pressStartDirection: .down, pressedHighlight: .down))
            try assertTrue(tracker.isSwallowingPress)
            let downRelease = tracker.handleMouseUp(at: CGPoint(x: 148, y: 512))
            try assertEqual(downRelease, .init(shouldSwallow: true, pressEndDirection: .down, pressedHighlight: .undecided))
            try assertTrue(!tracker.isSwallowingPress)

            // 3. 按住向上按钮期间拖出再松手：全程吞噬拖拽不中断长按，松手时触发 pressEnd 停止
            let upPress = tracker.handleMouseDown(at: CGPoint(x: 112, y: 512))
            try assertEqual(upPress, .init(shouldSwallow: true, pressStartDirection: .up, pressedHighlight: .up))
            let dragOut = tracker.handleMouseDragged(at: CGPoint(x: 50, y: 512))
            try assertEqual(dragOut, .init(shouldSwallow: true))
            let releaseOut = tracker.handleMouseUp(at: CGPoint(x: 50, y: 512))
            try assertEqual(releaseOut, .init(shouldSwallow: true, pressEndDirection: .up, pressedHighlight: .undecided))

            // 4. 按住途中弹出菜单暂停：立即释放按住态与高亮，仍吞掉配对 mouseUp，之后新点击放行给菜单
            _ = tracker.handleMouseDown(at: CGPoint(x: 148, y: 512))
            try assertEqual(tracker.setPaused(true), .init(pressEndDirection: .down, pressedHighlight: .undecided))
            let pausedUp = tracker.handleMouseUp(at: CGPoint(x: 148, y: 512))
            try assertEqual(pausedUp, .init(shouldSwallow: true, pressEndDirection: nil, pressedHighlight: nil))
            let whilePausedDown = tracker.handleMouseDown(at: CGPoint(x: 148, y: 512))
            try assertEqual(whilePausedDown, .init(shouldSwallow: false, pressStartDirection: nil, pressedHighlight: nil))
            try assertEqual(tracker.setPaused(false), .init(pressEndDirection: nil, pressedHighlight: nil))

            // 5. 按住途中 Tap 超时重置：释放按住态与高亮，不吞噬孤立 mouseUp
            _ = tracker.handleMouseDown(at: CGPoint(x: 148, y: 512))
            try assertEqual(tracker.resetForTapDisabled(), .init(pressEndDirection: .down, pressedHighlight: .undecided))
            let strayUp = tracker.handleMouseUp(at: CGPoint(x: 148, y: 512))
            try assertEqual(strayUp, .init(shouldSwallow: false, pressEndDirection: nil, pressedHighlight: nil))

            // 6. 禁用按钮途中释放按住态；禁用后不再吞噬新点击
            _ = tracker.handleMouseDown(at: CGPoint(x: 112, y: 512))
            try assertEqual(tracker.setEnabled(false), .init(pressEndDirection: .up, pressedHighlight: .undecided))
            try assertEqual(tracker.handleMouseUp(at: CGPoint(x: 112, y: 512)), .init(shouldSwallow: true, pressEndDirection: nil, pressedHighlight: nil))
            try assertEqual(tracker.handleMouseDown(at: CGPoint(x: 148, y: 512)), .init(shouldSwallow: false, pressStartDirection: nil, pressedHighlight: nil))
        }

        runTest("滚动长截图步进指令：连续手势相位序列完整闭合且位移总和守恒") {
            let multi = ScrollStepCommand(
                direction: .down,
                totalWheelDeltaPixels: -90,
                subPulseCount: 4,
                subPulseIntervalSeconds: 0.015,
                normalizedAnchorPoint: CGPoint(x: 0.5, y: 0.5)
            )
            let multiPulses = multi.phasedPulses
            try assertEqual(multiPulses.count, 5, "4 段子脉冲后应追加 1 个零位移 ended 闭合事件")
            try assertEqual(multiPulses.first?.phaseRawValue, CGScrollPhase.began.rawValue)
            try assertEqual(multiPulses[1].phaseRawValue, CGScrollPhase.changed.rawValue)
            try assertEqual(multiPulses[2].phaseRawValue, CGScrollPhase.changed.rawValue)
            try assertEqual(multiPulses[3].phaseRawValue, CGScrollPhase.changed.rawValue)
            try assertEqual(multiPulses.last, ScrollStepPulse(delta: 0, phaseRawValue: CGScrollPhase.ended.rawValue))
            try assertEqual(multiPulses.map(\.delta).reduce(0, +), -90)

            let single = ScrollStepCommand(
                direction: .up,
                totalWheelDeltaPixels: 12,
                subPulseCount: 1,
                subPulseIntervalSeconds: 0.012,
                normalizedAnchorPoint: CGPoint(x: 0.5, y: 0.5)
            )
            try assertEqual(single.phasedPulses, [
                ScrollStepPulse(delta: 12, phaseRawValue: CGScrollPhase.began.rawValue),
                ScrollStepPulse(delta: 0, phaseRawValue: CGScrollPhase.ended.rawValue),
            ])

            let empty = ScrollStepCommand(
                direction: .down,
                totalWheelDeltaPixels: 0,
                subPulseCount: 4,
                subPulseIntervalSeconds: 0.015,
                normalizedAnchorPoint: CGPoint(x: 0.5, y: 0.5)
            )
            try assertEqual(empty.phasedPulses, [])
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
