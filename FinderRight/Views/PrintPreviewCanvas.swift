import SwiftUI
import AppKit
import FinderRightKit

private func L(_ key: String) -> String { NSLocalizedString(key, comment: "print preview canvas") }

/// 打印设置弹窗左侧预览工作台：实时展示纸张比例、页边距虚线、黑白效果、拖拽定位与滚轮缩放。
struct PrintPreviewCanvas: View {
    @ObservedObject var model: PrintDialogModel

    @FRState private var dragBaseOffset: (x: Double, y: Double)? = nil
    @FRState private var showCenterGuideX: Bool = false
    @FRState private var showCenterGuideY: Bool = false
    @FRState private var pinchStartScale: Double? = nil

    private var canManipulateCanvas: Bool {
        model.activeDocumentSupportsVisualTransform && model.renderedPage != nil && !model.isLoadingPreview
    }

    private var activeFileName: String {
        guard model.files.indices.contains(model.activeFileIndex) else { return "" }
        return model.files[model.activeFileIndex].lastPathComponent
    }

    private var effectiveGeometry: PrintLayoutGeometry {
        model.effectiveGeometry
    }

    private var paperSpecLabel: String {
        let paperTitle = model.paperSize == .auto && model.capabilities.defaultPaperSize == nil
            ? L(PrintPaperSize.auto.titleKey) : model.paperSizeTitle(for: model.effectivePaperSize)
        let orientationTitle = L(effectiveGeometry.resolvedOrientation.titleKey)
        return "\(paperTitle) · \(orientationTitle)"
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            FRDivider()
            workspaceArea
            FRDivider()
            bottomToolbar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(FRTheme.sidebar)
    }

    // MARK: - 顶部文件切换与纸张信息

    private var topBar: some View {
        HStack(spacing: 8) {
            if model.files.count > 1 {
                HStack(spacing: 2) {
                    FRIconButton(systemName: "chevron.left", help: "上一个文件") {
                        model.selectPreviousFile()
                    }
                    .disabled(model.activeFileIndex <= 0)

                    Text(verbatim: "\(model.activeFileIndex + 1) / \(model.files.count)")
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                        .foregroundColor(FRTheme.mute)
                        .frame(minWidth: 36)

                    FRIconButton(systemName: "chevron.right", help: "下一个文件") {
                        model.selectNextFile()
                    }
                    .disabled(model.activeFileIndex >= model.files.count - 1)
                }
            } else {
                Image(systemName: "doc.viewfinder")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(FRTheme.accentText)
            }

            Text(verbatim: activeFileName)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundColor(FRTheme.text)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 6)

            if !model.activeDocumentIsDefaultApp {
                FRChip(text: Text(verbatim: paperSpecLabel), kind: .neutral)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(FRTheme.card.opacity(0.6))
    }

    // MARK: - 中间纸张画布区

    private var workspaceArea: some View {
        GeometryReader { proxy in
            let outerSize = proxy.size
            ZStack {
                if model.isLoadingPreview {
                    FRWorkingText(Text("正在生成预览…"))
                        .font(.system(size: 12, weight: .medium))
                } else if model.activeDocumentIsDefaultApp, let rendered = model.renderedPage {
                    defaultAppPreview(image: rendered.image)
                } else if let rendered = model.renderedPage {
                    let geometry = effectiveGeometry
                    let sheetSize = fittedPaperDisplaySize(pageSize: geometry.pageSize, in: outerSize)
                    paperSheet(rendered: rendered, geometry: geometry, displaySize: sheetSize)
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "eye.slash")
                            .font(.system(size: 22))
                            .foregroundColor(FRTheme.mute)
                        Text("暂无可预览内容")
                            .font(.system(size: 12))
                            .foregroundColor(FRTheme.mute)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                if canManipulateCanvas {
                    PrintCanvasScrollZoomOverlay { deltaY in
                        model.adjustScaleByWheel(deltaY: deltaY, currentEffectivePercent: effectiveGeometry.effectiveScalePercent)
                    }
                }
            }
        }
        .clipped()
    }

    private func defaultAppPreview(image: NSImage) -> some View {
        VStack(spacing: 12) {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: 180, maxHeight: 180)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .shadow(color: .black.opacity(0.12), radius: 8, y: 3)

            VStack(spacing: 4) {
                Text("交由默认应用排版打印")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(FRTheme.text)
                Text("此专有或富文档格式不使用右侧缩放与位置参数")
                    .font(.system(size: 11.5))
                    .foregroundColor(FRTheme.mute)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 20)
        }
    }

    private func scaledRect(_ rect: CGRect, by ratio: CGFloat) -> CGRect {
        CGRect(x: rect.minX * ratio, y: rect.minY * ratio, width: rect.width * ratio, height: rect.height * ratio)
    }

    @ViewBuilder
    private func paperSheet(rendered: PrintRenderedPage, geometry: PrintLayoutGeometry, displaySize: CGSize) -> some View {
        let ratio = displaySize.width / max(geometry.pageSize.width, 1)
        let drawRect = scaledRect(geometry.drawRectTopOrigin, by: ratio)
        let clipRect = scaledRect(geometry.clipRectTopOrigin, by: ratio)
        let marginRect = scaledRect(geometry.contentBoundsTopOrigin, by: ratio)

        ZStack(alignment: .topLeading) {
            // 纯白纸底
            Rectangle()
                .fill(Color.white)

            if rendered.isPrelaidOutPage {
                // 纯文本已按纸张、边距与字号渲染为完整单页图像
                Image(nsImage: rendered.image)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: displaySize.width, height: displaySize.height)
                    .saturation(model.isGrayscalePreview ? 0 : 1)
            } else {
                // 图片 / PDF：严格按与 PDF 合成同源的 drawRect 与 clipRect 摆放
                ZStack(alignment: .topLeading) {
                    Image(nsImage: rendered.image)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: max(drawRect.width, 1), height: max(drawRect.height, 1))
                        .position(x: drawRect.midX, y: drawRect.midY)
                        .saturation(model.isGrayscalePreview ? 0 : 1)
                }
                .frame(width: displaySize.width, height: displaySize.height, alignment: .topLeading)
                .mask(
                    Rectangle()
                        .frame(width: clipRect.width, height: clipRect.height)
                        .position(x: clipRect.midX, y: clipRect.midY)
                )
            }

            // 标出用户边距与打印机实际可打印范围的交集。
            if geometry.contentBoundsTopOrigin != CGRect(origin: .zero, size: geometry.pageSize) {
                Rectangle()
                    .strokeBorder(
                        Color.black.opacity(0.18),
                        style: StrokeStyle(lineWidth: 0.75, dash: [4, 3])
                    )
                    .frame(width: marginRect.width, height: marginRect.height)
                    .position(x: marginRect.midX, y: marginRect.midY)
                    .allowsHitTesting(false)
            }

            // 拖拽吸附居中时的参考辅助线
            if showCenterGuideX {
                Rectangle()
                    .fill(FRTheme.accent.opacity(0.75))
                    .frame(width: 1, height: displaySize.height)
                    .position(x: displaySize.width / 2, y: displaySize.height / 2)
                    .allowsHitTesting(false)
            }
            if showCenterGuideY {
                Rectangle()
                    .fill(FRTheme.accent.opacity(0.75))
                    .frame(width: displaySize.width, height: 1)
                    .position(x: displaySize.width / 2, y: displaySize.height / 2)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: displaySize.width, height: displaySize.height)
        .clipped()
        .overlay(Rectangle().strokeBorder(Color.black.opacity(0.16), lineWidth: 1))
        .shadow(color: .black.opacity(0.16), radius: 10, y: 4)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 2)
                .onChanged { value in
                    guard canManipulateCanvas else { return }
                    // 上次拖出纸边时，从实际停下的位置继续拖动。
                    let base = dragBaseOffset ?? (x: Double(geometry.effectiveOffset.x), y: Double(geometry.effectiveOffset.y))
                    if dragBaseOffset == nil {
                        dragBaseOffset = base
                    }
                    let rawX = base.x + Double(value.translation.width / max(displaySize.width, 1))
                    let rawY = base.y + Double(value.translation.height / max(displaySize.height, 1))
                    let snapped = PrintLayoutGeometry.snapNormalizedOffset(rawX: rawX, rawY: rawY)
                    model.offsetX = snapped.x
                    model.offsetY = snapped.y
                    showCenterGuideX = snapped.snappedX && model.alignment.horizontalFactor == 0.5
                    showCenterGuideY = snapped.snappedY && model.alignment.verticalFactor == 0.5
                }
                .onEnded { _ in
                    dragBaseOffset = nil
                    showCenterGuideX = false
                    showCenterGuideY = false
                }
        )
        .simultaneousGesture(
            MagnificationGesture()
                .onChanged { value in
                    guard canManipulateCanvas else { return }
                    let start = pinchStartScale ?? effectiveGeometry.effectiveScalePercent
                    if pinchStartScale == nil {
                        pinchStartScale = start
                    }
                    model.setCustomScalePercent(start * Double(value))
                }
                .onEnded { _ in
                    pinchStartScale = nil
                }
        )
        .onTapGesture(count: 2) {
            guard canManipulateCanvas else { return }
            model.resetVisualLayout()
        }
        .help(canManipulateCanvas ? L("拖拽调整打印位置，滚轮缩放，双击重置") : "")
    }

    private func fittedPaperDisplaySize(pageSize: CGSize, in container: CGSize) -> CGSize {
        let padding: CGFloat = 24
        let availW = max(container.width - padding * 2, 60)
        let availH = max(container.height - padding * 2, 60)
        let safeW = max(pageSize.width, 1)
        let safeH = max(pageSize.height, 1)
        let scale = min(availW / safeW, availH / safeH)
        return CGSize(width: max(safeW * scale, 40), height: max(safeH * scale, 40))
    }

    // MARK: - 底部翻页与排版快捷条

    private var bottomToolbar: some View {
        HStack(spacing: 8) {
            if model.totalPageCount > 1 && !model.activeDocumentIsDefaultApp {
                HStack(spacing: 2) {
                    FRIconButton(systemName: "chevron.left", help: "上一页") {
                        model.selectPreviousPage()
                    }
                    .disabled(model.currentPageIndex <= 0)

                    Text(String(format: L("第 %d / %d 页"), model.currentPageIndex + 1, model.totalPageCount))
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                        .foregroundColor(FRTheme.text)
                        .frame(minWidth: 66)

                    FRIconButton(systemName: "chevron.right", help: "下一页") {
                        model.selectNextPage()
                    }
                    .disabled(model.currentPageIndex >= model.totalPageCount - 1)
                }
            } else if canManipulateCanvas {
                Text("拖拽调位置 · 滚轮缩放")
                    .font(.system(size: 11))
                    .foregroundColor(FRTheme.mute)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            if canManipulateCanvas {
                Text(verbatim: "\(Int(effectiveGeometry.effectiveScalePercent.rounded()))%")
                    .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    .foregroundColor(FRTheme.mute)

                if !model.layoutOptions.isDefaultVisualLayout {
                    Button(L("重置排版")) {
                        model.resetVisualLayout()
                    }
                    .buttonStyle(.frLink)
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(FRTheme.card.opacity(0.6))
    }
}

/// 九宫格页面位置选择器
struct PrintAlignmentGrid: View {
    @Binding var alignment: PrintAlignment
    let hasManualOffset: Bool
    let onSelect: (PrintAlignment) -> Void

    private let rows: [[PrintAlignment]] = [
        [.topLeft, .topCenter, .topRight],
        [.middleLeft, .center, .middleRight],
        [.bottomLeft, .bottomCenter, .bottomRight]
    ]

    var body: some View {
        VStack(spacing: 3) {
            ForEach(0..<rows.count, id: \.self) { rowIndex in
                HStack(spacing: 3) {
                    ForEach(rows[rowIndex]) { item in
                        let isSelected = !hasManualOffset && alignment == item
                        Button {
                            onSelect(item)
                        } label: {
                            ZStack {
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(isSelected ? FRTheme.selection : FRTheme.field)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                                            .strokeBorder(isSelected ? FRTheme.accentText.opacity(0.65) : FRTheme.fieldBorder, lineWidth: 1)
                                    )
                                Circle()
                                    .fill(isSelected ? FRTheme.accentText : FRTheme.mute.opacity(0.5))
                                    .frame(width: isSelected ? 5.5 : 4, height: isSelected ? 5.5 : 4)
                            }
                            .frame(width: 20, height: 18)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(Text(LocalizedStringKey(item.titleKey)))
                        .accessibilityLabel(Text(LocalizedStringKey(item.titleKey)))
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
            }
        }
        .padding(4)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(FRTheme.segmentedTrack))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(FRTheme.segmentedTrackBorder, lineWidth: 1))
    }
}

/// 捕获左侧预览工作台内的滚轮事件用于平滑缩放，不影响拖拽手势与右侧参数栏滚动。
private struct PrintCanvasScrollZoomOverlay: NSViewRepresentable {
    let onWheel: (CGFloat) -> Void

    func makeNSView(context: Context) -> ScrollZoomCaptureView {
        let view = ScrollZoomCaptureView()
        view.onWheel = onWheel
        return view
    }

    func updateNSView(_ nsView: ScrollZoomCaptureView, context: Context) {
        nsView.onWheel = onWheel
    }

    static func dismantleNSView(_ nsView: ScrollZoomCaptureView, coordinator: ()) {
        nsView.stopMonitoring()
    }

    final class ScrollZoomCaptureView: NSView {
        var onWheel: ((CGFloat) -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                startMonitoring()
            } else {
                stopMonitoring()
            }
        }

        deinit {
            stopMonitoring()
        }

        private func startMonitoring() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, let win = self.window, event.window === win else { return event }
                let localPoint = self.convert(event.locationInWindow, from: nil)
                guard self.bounds.contains(localPoint) else { return event }
                let delta = event.scrollingDeltaY
                guard abs(delta) > 0.01 else { return event }
                let normalized = event.hasPreciseScrollingDeltas ? delta * 0.35 : delta * 2.5
                self.onWheel?(normalized)
                return nil
            }
        }

        func stopMonitoring() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
}
