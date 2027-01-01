import SwiftUI
import FinderRightKit

/// 更新可能在后台完成。使用独立的非激活面板，不唤起设置窗口或改变 Dock 策略。
final class NewYearCardPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { close() }

    static let baseSize = NSSize(width: 600, height: 588)

    static func fittedScale(for visibleSize: NSSize) -> CGFloat {
        guard visibleSize.width > 0, visibleSize.height > 0 else { return 1 }
        let byWidth = (visibleSize.width * 0.60) / baseSize.width
        let byHeight = (visibleSize.height * 0.60) / baseSize.height
        return min(1, max(0.65, min(byWidth, byHeight)))
    }

    static func present() -> NSPanel {
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visibleFrame = screen?.visibleFrame
        let scale = visibleFrame.map { fittedScale(for: $0.size) } ?? 1
        let size = NSSize(width: round(baseSize.width * scale), height: round(baseSize.height * scale))
        let panel = NewYearCardPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.isRestorable = false
        panel.title = NSLocalizedString("新年快乐", comment: "")
        let host = NSHostingView(rootView: NewYearCard(size: size) { [weak panel] in panel?.close() })
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        panel.contentView = host
        if let visibleFrame {
            panel.setFrameOrigin(NSPoint(
                x: round(visibleFrame.midX - size.width / 2),
                y: round(visibleFrame.midY - size.height / 2)
            ))
        } else {
            panel.center()
        }
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        return panel
    }
}

private struct NewYearCard: View {
    let size: NSSize
    let close: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(FRThemeID.storageKey) private var themeID = FRThemeID.current.rawValue
    @FRState private var opening: Date?
    @FRState private var burst: Date?
    @FRState private var point = CGPoint.zero
    @FRState private var nod = false
    @FRState private var accepted = false
    @FRState private var farewell = false
    @FRState private var hoverReplay = false

    private var scale: CGFloat {
        min(size.width / NewYearCardPanel.baseSize.width,
            size.height / NewYearCardPanel.baseSize.height)
    }

    private func replay() {
        guard !accepted, !reduceMotion else { return }
        nod = false
        burst = nil
        opening = Date()
    }

    var body: some View {
        let theme = FRThemeID(rawValue: themeID) ?? .current
        let colors = StarPalette(theme: theme, dark: scheme == .dark)
        ZStack {
            if farewell {
                VStack(spacing: 12) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 56, height: 56)
                    Text("新的一年，所愿皆成。").font(.title3.weight(.medium))
                }
                .foregroundStyle(FRTheme.text)
                .padding(.horizontal, 40).padding(.vertical, 24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22))
            } else {
                folder(colors, theme: theme)
            }
        }
        .frame(width: NewYearCardPanel.baseSize.width, height: NewYearCardPanel.baseSize.height)
        .scaleEffect(scale)
        .frame(width: size.width, height: size.height)
        .onAppear { if !reduceMotion { opening = Date() } }
        .onChange(of: reduceMotion) { enabled in
            if enabled { opening = nil; burst = nil; nod = false }
        }
        .task(id: opening) {
            guard opening != nil else { return }
            do {
                try await Task.sleep(nanoseconds: UInt64(StarArtwork.finish * 1_000_000_000))
                withAnimation(.easeOut(duration: 0.24)) { nod = true }
                try await Task.sleep(nanoseconds: 240_000_000)
                withAnimation(.spring(response: 0.4, dampingFraction: 0.6)) { nod = false }
                try await Task.sleep(nanoseconds: 2_000_000_000)
                opening = nil
            } catch {
                nod = false
            }
        }
        .task(id: burst) {
            guard burst != nil else { return }
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if !Task.isCancelled { burst = nil }
        }
        .task(id: accepted) {
            guard accepted else { return }
            if !reduceMotion { try? await Task.sleep(nanoseconds: 950_000_000) }
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) { farewell = true }
            try? await Task.sleep(nanoseconds: 1_650_000_000)
            if !Task.isCancelled { close() }
        }
    }

    private func folder(_ colors: StarPalette, theme: FRThemeID) -> some View {
        ZStack(alignment: .topLeading) {
            StarArtwork.tab
                .fill(LinearGradient(colors: [colors.tab, colors.end], startPoint: .top, endPoint: .bottom))
                .overlay(StarArtwork.tab.stroke(colors.snow.opacity(0.65), lineWidth: 1.5))
            ForEach(0..<2, id: \.self) { i in
                RoundedRectangle(cornerRadius: 16)
                    .fill(i == 0 ? colors.paper : colors.snow)
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.8)))
                    .frame(width: 570, height: 220)
                    .rotationEffect(.degrees(i == 0 ? -1.6 : 1.1))
                    .offset(x: 15, y: i == 0 ? 59 : 68)
            }
            ZStack(alignment: .topLeading) {
                LinearGradient(colors: [colors.top, colors.end], startPoint: .topLeading, endPoint: .bottomTrailing)
                RadialGradient(colors: [colors.center, .clear], center: .center, startRadius: 30, endRadius: 365)
                RadialGradient(colors: [colors.dawn, .clear], center: UnitPoint(x: 0.5, y: 1.19),
                               startRadius: 0, endRadius: 240)
                Canvas { context, _ in StarArtwork.drawSky(&context, colors) }
                HStack(spacing: 7) {
                    Rectangle().fill(LinearGradient(colors: [.clear, colors.caption], startPoint: .leading, endPoint: .trailing))
                        .frame(width: 48, height: 1)
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 34, height: 34)
                        .scaleEffect(nod ? 1.13 : 1).rotationEffect(.degrees(nod ? -8 : 0))
                    Text(verbatim: "FinderRight").font(.system(size: 18, weight: .semibold))
                    Rectangle().fill(LinearGradient(colors: [colors.caption, .clear], startPoint: .leading, endPoint: .trailing))
                        .frame(width: 48, height: 1)
                }
                .frame(width: 600).offset(y: 20)
                HStack(spacing: 16) {
                    Image(systemName: "sparkle").accessibilityHidden(true)
                    Text("新年快乐")
                        .font(.system(size: 37, weight: .semibold, design: .serif))
                        .tracking(Bundle.main.preferredLocalizations.first == "en" ? 1 : 7)
                        .foregroundStyle(colors.title)
                    Image(systemName: "sparkle").accessibilityHidden(true)
                }
                .font(.system(size: 10)).foregroundStyle(colors.spark)
                .frame(width: 600, height: 52).offset(y: 249)
                VStack(spacing: 8) {
                    Text("愿所有的文件都有归处，")
                    Text("所有的努力都有回音。")
                }
                .font(.system(size: 18)).frame(width: 600, height: 63).offset(y: 318)
                Color.clear.contentShape(Rectangle()).onTapGesture { location in
                    guard !accepted, !reduceMotion else { return }
                    point = location
                    burst = Date()
                }
                Button {
                    guard !accepted else { return }
                    opening = nil
                    accepted = true
                    if !reduceMotion { burst = Date() }
                } label: {
                    Label("收下祝福", systemImage: "sparkles")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(FRTheme.onAccent)
                        .frame(width: 192, height: 48)
                        .background(FRTheme.accentFill(of: theme, for: scheme), in: Capsule())
                        .overlay(Capsule().stroke(.white.opacity(0.45)))
                        .shadow(color: .black.opacity(0.16), radius: 5, y: 3)
                }
                .buttonStyle(.plain).offset(x: 204, y: 418)
                if !reduceMotion && !accepted {
                    Button(action: replay) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(colors.caption)
                            .frame(width: 32, height: 32)
                            .background(colors.snow.opacity(scheme == .dark ? 0.14 : 0.45), in: Circle())
                            .overlay(Circle().stroke(colors.snow.opacity(0.55), lineWidth: 0.8))
                            .opacity(hoverReplay ? 1 : 0.82)
                    }
                    .buttonStyle(.plain)
                    .onHover { hoverReplay = $0 }
                    .help("重新播放")
                    .accessibilityLabel(Text("重新播放"))
                    .offset(x: 552, y: 16)
                }
            }
            .frame(width: 600, height: 510)
            .clipShape(RoundedRectangle(cornerRadius: 24))
            .overlay(RoundedRectangle(cornerRadius: 24).stroke(colors.snow.opacity(0.6)))
            .offset(y: 78)

            // 只在星点飞入、烟花和收尾期间刷新，静止时保留最终画面。
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: opening == nil && burst == nil)) { tick in
                let t = opening.map { tick.date.timeIntervalSince($0) } ?? 6
                let elapsed = burst.map { tick.date.timeIntervalSince($0) }
                let progress = StarArtwork.progress(at: t)
                ZStack(alignment: .topLeading) {
                    HStack(spacing: 6) {
                        Image(systemName: "sparkle")
                        Text(verbatim: progress.count == 2027
                             ? NSLocalizedString("2,027 颗星，送给你", comment: "")
                             : String(format: NSLocalizedString("已点亮 %d 颗星", comment: ""), progress.count))
                    }
                    .font(.system(size: 14, weight: .medium)).monospacedDigit().minimumScaleFactor(0.8)
                    .lineLimit(1).frame(width: 200, height: 28).offset(x: 11, y: 15)
                    ZStack(alignment: .topLeading) {
                        Canvas { context, _ in
                            StarArtwork.drawYear(&context, colors, time: t)
                            if let elapsed {
                                StarArtwork.fireworks(&context, colors, elapsed, at: accepted ? nil : point, large: accepted)
                            } else if t >= StarArtwork.finish && opening != nil {
                                StarArtwork.fireworks(&context, colors, t - StarArtwork.finish)
                            }
                        }
                        .accessibilityLabel(Text(verbatim: "2027"))
                        if let left = progress.left, let right = progress.right {
                            pen("所愿", right: false).offset(x: left, y: 211)
                            pen("皆成", right: true).offset(x: right - 18, y: 70)
                        }
                    }
                    .frame(width: 600, height: 510)
                    .clipShape(RoundedRectangle(cornerRadius: 24))
                    .offset(y: 78)
                }
                .frame(width: 600, height: 588, alignment: .topLeading)
            }
            .allowsHitTesting(false)
        }
        .foregroundStyle(FRTheme.text)
    }

    private func pen(_ label: LocalizedStringKey, right: Bool) -> some View {
        let accent = FRTheme.accentFill(for: scheme)
        return Image(systemName: "cursorarrow").font(.system(size: 17, weight: .bold))
            .foregroundStyle(accent).frame(width: 18, height: 22)
            .rotationEffect(.degrees(right ? 180 : 0))
            .overlay(alignment: right ? .trailing : .leading) {
                Text(label).font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(FRTheme.onAccent).padding(.horizontal, 9).padding(.vertical, 3)
                    .background(accent, in: Capsule()).fixedSize()
                    .offset(x: right ? -17 : 17, y: right ? -10 : 10)
            }
            .shadow(color: .black.opacity(0.2), radius: 3)
            .accessibilityHidden(true)
    }
}
