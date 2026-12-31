import SwiftUI
import FinderRightKit

struct StarPalette {
    let tab, paper, snow, caption, title, top, end, center, dawn, spark: Color
    let hills: [Color]
    let stars: GraphicsContext.Shading

    init(theme: FRThemeID, dark: Bool) {
        let p = theme.palette
        func resolve(_ pair: FRColorPair) -> NSColor { dark ? pair.dark : pair.light }
        func mix(_ a: NSColor, _ b: NSColor, _ weight: CGFloat) -> NSColor {
            a.blended(withFraction: weight, of: b) ?? a
        }
        let base = resolve(p.window), ink = resolve(p.text)
        let a = resolve(p.accentGradient?.start ?? p.accent)
        let b = resolve(p.accentGradient?.end ?? p.accent)
        let mid = mix(a, b, 0.5)
        tab = Color(nsColor: mix(base, a, dark ? 0.42 : 0.28))
        paper = Color(nsColor: mix(base, b, dark ? 0.53 : 0.15))
        snow = Color(nsColor: mix(.white, mid, dark ? 0.53 : 0.2))
        caption = Color(nsColor: dark ? mix(mid, .white, 0.67) : mix(p.accentText.light, ink, 0.32))
        title = Color(nsColor: dark ? mix(mid, .white, 0.67) : mix(ink, a, 0.38))
        top = Color(nsColor: mix(base, a, dark ? 0.32 : 0.22))
        end = Color(nsColor: mix(base, b, dark ? 0.21 : 0.27))
        center = Color(nsColor: mix(base, mid, dark ? 0.075 : 0.03))
        dawn = Color(nsColor: mix(base, b, dark ? 0.72 : 0.49))
        spark = Color(nsColor: dark ? mix(a, .white, 0.48) : p.accentText.light)
        let weights: [CGFloat] = dark ? [0.52, 0.36, 0.19, 0.075] : [0.26, 0.42, 0.65, 0.87]
        hills = weights.map { Color(nsColor: mix(dark ? NSColor(hex: 0x090A13) : .white, mid, $0)) }
        let pigments = [a, b].map { Color(nsColor: mix($0, ink, dark ? 0.43 : 0.3)) }
        stars = .linearGradient(Gradient(colors: pigments), startPoint: CGPoint(x: 76, y: 0),
                                endPoint: CGPoint(x: 524, y: 0))
    }
}

/// 统一使用原稿的 600 × 510 坐标。固定图形只生成一次，动画按经过时间定位，不依赖帧数。
enum StarArtwork {
    static let tab = Path { p in
        p.move(to: CGPoint(x: 5, y: 33))
        p.addQuadCurve(to: CGPoint(x: 36, y: 1), control: CGPoint(x: 5, y: 1))
        p.addLine(to: CGPoint(x: 203, y: 1))
        p.addQuadCurve(to: CGPoint(x: 228, y: 15), control: CGPoint(x: 216, y: 1))
        p.addLine(to: CGPoint(x: 244, y: 32))
        p.addQuadCurve(to: CGPoint(x: 268, y: 41), control: CGPoint(x: 252, y: 41))
        p.addLine(to: CGPoint(x: 565, y: 41))
        p.addQuadCurve(to: CGPoint(x: 595, y: 71), control: CGPoint(x: 595, y: 41))
        p.addLine(to: CGPoint(x: 595, y: 524))
        p.addLine(to: CGPoint(x: 5, y: 524))
        p.closeSubpath()
    }

    private static func dot(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) -> CGRect {
        CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)
    }

    private static func glint(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) -> Path {
        Path { p in
            p.move(to: CGPoint(x: x, y: y - r))
            for (dx, dy) in [(0.76, 0.0), (0, 1), (-0.76, 0), (0, -1)] {
                p.addQuadCurve(to: CGPoint(x: x + dx * r, y: y + dy * r), control: CGPoint(x: x, y: y))
            }
        }
    }

    static func drawSky(_ context: inout GraphicsContext, _ colors: StarPalette) {
        var seed = 1996
        func random() -> CGFloat {
            seed = seed * 16807 % 2147483647
            return CGFloat(seed) / 2147483647
        }
        var dust = Path()
        for _ in 0..<515 {
            let x = random() * 600, y = random() * 490
            if (y < 244 ? 94...506 : 161...439).contains(x) { continue }
            dust.addEllipse(in: dot(x, y, 0.25 + pow(random(), 3) * 1.1))
        }
        context.fill(dust, with: .color(colors.caption.opacity(0.52)))
        for (x, y, r) in [(53.0,83.0,6.0),(129,43,3),(38,198,3),(536,62,4),(572,141,7),
                          (449,36,3),(74,272,4),(528,310,4),(153,356,3),(466,340,3)] {
            context.fill(glint(x, y, r), with: .color(colors.spark))
        }
        let ridges: [[(CGFloat, CGFloat)]] = [
            [(0,315),(46,351),(61,345),(112,381),(137,377),(198,422),(277,437),(357,417),
             (409,413),(449,386),(466,389),(496,359),(507,363),(548,326),(558,327),(600,298)],
            [(0,348),(72,408),(116,400),(155,419),(183,417),(228,451),(324,470),
             (407,424),(461,405),(479,410),(540,380),(600,365)],
            [(0,391),(78,431),(177,446),(268,443),(361,469),(489,453),(600,411)],
            [(0,430),(47,457),(161,469),(344,495),(486,489),(600,447)]
        ]
        for (i, ridge) in ridges.enumerated() {
            var hill = Path()
            hill.addLines(ridge.map { CGPoint(x: $0.0, y: $0.1) })
            hill.addLine(to: CGPoint(x: 600, y: 510))
            hill.addLine(to: CGPoint(x: 0, y: 510))
            hill.closeSubpath()
            context.fill(hill, with: .color(colors.hills[i]))
            context.stroke(hill, with: .color(colors.snow.opacity(0.45)), lineWidth: 0.7)
        }
        var trees = Path(), lights = Path()
        for _ in 0..<175 {
            let x = random() * 600, distance = min(x, 600 - x)
            guard distance < 207 else { continue }
            let y = 438 + distance * 0.23 + random() * 35 - 10 * sin(x / 47)
            let size = pow(random(), 3) * 56 * (1 - distance / 220) + 7
            for j in 1...4 {
                let w = size * CGFloat(j) * 0.05, base = y - size + CGFloat(j) * size / 4
                trees.move(to: CGPoint(x: x, y: base - 0.45 * size))
                trees.addLine(to: CGPoint(x: x - w, y: base))
                trees.addLine(to: CGPoint(x: x + w, y: base))
                trees.closeSubpath()
            }
            lights.addEllipse(in: dot(x, 398 + sin(x * 0.038) * 6 + 0.30 * distance + random() * 10, 1))
        }
        context.fill(trees, with: .color(colors.hills[3]))
        context.fill(lights, with: .color(colors.snow))
    }

    private struct Star {
        let x, y, seed: Double
        var radius: Double { 1.12 + seed * 0.45 }
    }

    private struct Column {
        let stars: [Star]
        let right: Bool
        let arrival: Double
        let settled: Path
    }

    private static let cadence = 0.051
    private static let flight = 0.455

    /// 两侧从外向内书写。右笔写完 7，接手左笔剩余列的一半，模拟原型的任务交接。
    private static let columns: [Column] = {
        let two = Path { p in
            p.move(to: CGPoint(x: 2, y: 36))
            p.addCurve(to: CGPoint(x: 52, y: 0), control1: CGPoint(x: 7, y: 9), control2: CGPoint(x: 25, y: 0))
            p.addCurve(to: CGPoint(x: 98, y: 39), control1: CGPoint(x: 81, y: 0), control2: CGPoint(x: 98, y: 15))
            p.addCurve(to: CGPoint(x: 65, y: 87), control1: CGPoint(x: 98, y: 58), control2: CGPoint(x: 86, y: 71))
            for (x, y) in [(42,105),(99,105),(99,128),(2,128),(2,108),(48,70)] {
                p.addLine(to: CGPoint(x: x, y: y))
            }
            p.addCurve(to: CGPoint(x: 71, y: 40), control1: CGPoint(x: 65, y: 56), control2: CGPoint(x: 71, y: 50))
            p.addCurve(to: CGPoint(x: 51, y: 23), control1: CGPoint(x: 71, y: 29), control2: CGPoint(x: 63, y: 23))
            p.addCurve(to: CGPoint(x: 27, y: 43), control1: CGPoint(x: 38, y: 23), control2: CGPoint(x: 30, y: 30))
            p.closeSubpath()
        }
        var zero = Path(roundedRect: CGRect(x: 0, y: 0, width: 100, height: 128), cornerRadius: 50)
        zero.addRoundedRect(in: CGRect(x: 27, y: 23, width: 46, height: 82), cornerSize: CGSize(width: 23, height: 23))
        var seven = Path()
        seven.addLines([(0,1),(100,1),(100,22),(46,128),(16,128),(70,25),(0,25)].map { CGPoint(x: $0, y: $1) })
        seven.closeSubpath()

        // 六角网格采样后等距抽取，精确保留 2,027 个星点。
        let step = 3.9
        var samples = [(Int, Star)]()
        for (digit, shape) in [two, zero, two, seven].enumerated() {
            for i in 0..<26 {
                for j in 0..<38 {
                    let x = (Double(i) + 0.25 + Double(j % 2) * 0.5) * step
                    let y = (Double(j) + 0.45) * step * 0.866
                    guard shape.contains(CGPoint(x: x, y: y), eoFill: true) else { continue }
                    let seed = Double((samples.count * 983) % 2027) / 2027
                    let star = Star(x: 76 + Double(digit) * 116 + x, y: 85 + y, seed: seed)
                    samples.append((digit * 26 + i, star))
                }
            }
        }
        var lanes = [[Star]](repeating: [], count: 104)
        for i in 0..<2027 {
            let (lane, star) = samples[(2 * i + 1) * samples.count / 4054]
            lanes[lane].append(star)
        }
        let active = lanes.filter { !$0.isEmpty }
        return active.enumerated().map { index, stars in
            let distance = min(index, active.count - 1 - index)
            var path = Path()
            for s in stars {
                path.addEllipse(in: dot(s.x, s.y, s.radius))
                if s.seed < 0.019 { path.addPath(glint(s.x, s.y, 3.8)) }
            }
            return Column(stars: stars, right: index >= active.count / 2,
                          arrival: Double(distance) * cadence + flight, settled: path)
        }
    }()

    static let finish = columns.map(\.arrival).max() ?? 0

    static func progress(at time: Double) -> (count: Int, left: Double?, right: Double?) {
        var count = 0
        var left: Double?, right: Double?
        for col in columns where col.arrival <= time {
            count += col.stars.count
            if col.right { right = right ?? col.stars.first?.x } else { left = col.stars.first?.x }
        }
        if time > finish + 0.45 { return (count, nil, nil) }
        return (count, left, right)
    }

    static func drawYear(_ context: inout GraphicsContext, _ colors: StarPalette, time: Double) {
        var flying = Path(), shine = Path()
        let sweep = (time - finish) * 380 + 42
        for col in columns {
            let age = time - col.arrival + flight
            let settled = time >= col.arrival
            context.fill(col.settled, with: settled ? colors.stars : .color(colors.caption.opacity(0.2)))
            if settled {
                if time >= finish && abs((col.stars.first?.x ?? 0) - sweep) < 40 {
                    context.fill(col.settled, with: .color(colors.snow.opacity(0.7)))
                }
                continue
            }
            guard age > 0 else { continue }
            let sign = col.right ? 1.0 : -1.0
            for s in col.stars {
                let t = min(1, (age - s.seed * 0.094) / 0.36)
                guard t > 0 else { continue }
                let k = sign * (1 - t) * (1 - t)
                let x = s.x + (65 + 120 * s.seed) * k
                let y = s.y - (130 - 78 * s.seed) * k + sign * 28 * sin(t * .pi)
                flying.addEllipse(in: dot(x, y, s.radius + 0.4 * sin(t * .pi)))
                if s.seed < 0.02 { shine.addPath(glint(x, y, 4)) }
            }
        }
        context.fill(flying, with: .color(colors.spark))
        context.fill(shine, with: .color(colors.snow))
    }

    static func fireworks(_ context: inout GraphicsContext, _ colors: StarPalette, _ time: Double,
                          at location: CGPoint? = nil, large: Bool = false) {
        let shells: [(Double, Double, Double, Double)]
        if let location {
            shells = [(location.x, location.y, 66, 0)]
        } else if large {
            shells = [(103,182,115,0),(485,166,126,0.18),(302,103,103,0.315)]
        } else {
            shells = [(58,238,77,0),(535,271,83,0.17),(513,80,48,0.38)]
        }
        for (x, y, radius, delay) in shells {
            let age = time - delay
            guard age >= 0, age < 1.72 else { continue }
            if age < 0.32 {
                context.fill(glint(x, y, 10), with: .color(colors.snow.opacity(1 - age / 0.32)))
            }
            for i in 0..<88 {
                let seed = Double((i * 37) % 89) / 89
                let t = age / (0.82 + seed * 0.89)
                guard t < 1 else { continue }
                let angle = 2 * Double.pi * (Double(i) + seed * 0.45) / 88
                let v = radius * (0.48 + 0.6 * seed)
                func position(_ t: Double) -> CGPoint {
                    let d = v * (1 - exp(-4.3 * t))
                    return CGPoint(x: x + cos(angle) * d, y: y + sin(angle) * d + radius * t * t * 0.54)
                }
                var streak = Path()
                streak.move(to: position(max(0, t - 0.067)))
                streak.addLine(to: position(t))
                let color = i % 4 == 0 ? colors.snow : colors.spark
                context.stroke(streak, with: .color(color.opacity(pow(1 - t, 1.35))),
                               style: StrokeStyle(lineWidth: 1 + seed * 1.7, lineCap: .round))
            }
        }
    }
}
