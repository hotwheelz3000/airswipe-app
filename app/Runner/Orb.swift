import SwiftUI

/// The colors of the disk and its rings, from blue to orange. Each has three kinds: at rest, warm while it listens and cool while it works.
enum Hue {
    typealias RGB = SIMD3<Double>
    struct Kinds { let rest, warm, cool: [RGB] }
    private static func list(_ all: UInt32...) -> [RGB] { all.map { RGB(Double($0 >> 16), Double($0 >> 8 & 255), Double($0 & 255)) / 255 } }

    /// Along the disk, from the lower left to the upper right.
    static let disk = Kinds(rest: list(0xC6E2FF, 0xAED0FF, 0x93BAFF, 0x9FA0F7, 0xCC88C7, 0xFA726E, 0xFF6E37, 0xFF822F, 0xFF9638),
                            warm: list(0xBEBFFC, 0xD5A2E5, 0xF08CB2, 0xFE787D, 0xFF6551, 0xFF6032, 0xFF6C28, 0xFF862F, 0xFF9E38),
                            cool: list(0xC9E7FF, 0xAAD3FF, 0x86BAFF, 0x6BA1FF, 0x5588FF, 0x5277FD, 0x5C6FF9, 0x7B7BF7, 0x9F89F5))
    /// From the ring next to the disk to the last.
    static let ring = Kinds(rest: list(0xFF9A2E, 0xFF6440, 0xA874EC, 0x3F74FF),
                            warm: list(0xFF8A24, 0xFF5128, 0xFF4F78, 0x9A74F2),
                            cool: list(0x9A7CF5, 0x5B78FF, 0x2A5CF0, 0x38A0FF))

    /// The color at u, from 0 to 1.
    static func at(_ k: Kinds, _ u: Double, warm: Double = 0, cool: Double = 0) -> Color {
        func pick(_ l: [RGB]) -> RGB {
            let f = max(0, min(Double(l.count) - 1.001, u * Double(l.count - 1))), i = Int(f)
            return l[i] + (l[i + 1] - l[i]) * (f - Double(i))
        }
        let r = pick(k.rest), c = r + (pick(k.warm) - r) * warm + (pick(k.cool) - r) * cool
        return Color(.sRGB, red: c.x, green: c.y, blue: c.z)
    }
    static func gradient(warm: Double = 0, cool: Double = 0) -> Gradient { Gradient(colors: (0..<9).map { at(disk, Double($0) / 8, warm: warm, cool: cool) }) }
    /// Where the gradient begins and ends in a square of size 1.
    static let from = UnitPoint(x: 0.13, y: 0.886), to = UnitPoint(x: 0.814, y: 0.157)
}

extension GraphicsContext {
    /// Fills a circle as the disk: the gradient, and light from the upper right.
    func disk(_ p: Path, warm: Double = 0, cool: Double = 0) {
        let b = p.boundingRect
        func at(_ u: UnitPoint) -> CGPoint { CGPoint(x: b.minX + u.x * b.width, y: b.minY + u.y * b.height) }
        fill(p, with: .linearGradient(Hue.gradient(warm: warm, cool: cool), startPoint: at(Hue.from), endPoint: at(Hue.to)))
        let light = Color(.sRGB, red: 1, green: 0.761, blue: 0.322), k = 1 - 0.8 * cool
        let fade = Gradient(colors: [0.85, 0.731, 0.425, 0.119, 0].map { light.opacity($0 * k) })
        fill(p, with: .radialGradient(fade, center: at(UnitPoint(x: 0.87, y: 0.1)), startRadius: 0, endRadius: 0.54 * b.width))
    }
}

private func circle(_ c: CGPoint, _ r: Double) -> Path { Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)) }

/// The disk alone, which is the logo.
struct Orb: View {
    var body: some View {
        Canvas { g, size in g.disk(circle(CGPoint(x: size.width / 2, y: size.height / 2), min(size.width, size.height) / 2)) }.accessibilityHidden(true)
    }
}

/// The disk and its rings. They show what airswipe does: at rest, hearing you, or swiping by itself.
struct Rings: View {
    enum Mode { case idle, listening, working, asking }
    var mode: Mode
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var motion = Motion()
    @State private var calm = true
    /// How wide the disk is at rest.
    static let disc: CGFloat = 164

    var body: some View {
        // At rest it only breathes, which needs fewer pictures.
        TimelineView(.animation(minimumInterval: calm ? 1 / 30 : nil, paused: still)) { t in
            Canvas { g, size in
                motion.step(to: mode, at: t.date, still: still)
                let scale = min(size.width / 390, size.height / 360, 1.15)
                g.translateBy(x: size.width / 2, y: size.height / 2)
                g.scaleBy(x: scale, y: scale)
                let (warm, cool) = (motion.now.warm, motion.now.cool)
                for i in (1..<Motion.count).reversed() {
                    let u = Double(i - 1) / 10
                    g.stroke(motion.ring(i), with: .color(Hue.at(Hue.ring, u, warm: warm, cool: cool).opacity(0.83 - 0.66 * u)), lineWidth: 1.75)
                }
                g.disk(motion.ring(0), warm: warm, cool: cool)
            }
        }
        .accessibilityHidden(true)
        .task(id: mode) {
            calm = false
            guard mode == .idle || mode == .asking else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { calm = true }
        }
    }

    /// Where the rings are. Drawing moves it on, so it isn't observed.
    @MainActor final class Motion {
        static let count = 12
        /// size: the disk's radius. gap: between two rings. sweep: how far it swipes. warm and cool: see Hue.
        struct Shape { var size, gap, voice, sweep, warm, cool: Double }
        private static func shape(_ m: Mode) -> Shape {
            switch m {
            case .idle: Shape(size: Double(Rings.disc) / 2, gap: 0, voice: 0, sweep: 0, warm: 0, cool: 0)
            case .listening: Shape(size: 64, gap: 5.6, voice: 1, sweep: 0, warm: 1, cool: 0)
            case .working: Shape(size: 60, gap: -3.6, voice: 0, sweep: 1, warm: 0, cool: 1)
            case .asking: Shape(size: 70, gap: 5, voice: 0, sweep: 0, warm: 0, cool: 0)
            }
        }
        private(set) var now = Motion.shape(.idle)
        private var t = 0.53, last: Date?, level = 0.0
        /// How loud it was, newest first, one every 1/60 s. Each ring hears it a little later, so the voice travels outwards.
        private var heard = [Double](repeating: 0, count: 48)

        func step(to mode: Mode, at date: Date, still: Bool) {
            let to = Self.shape(mode)
            if still { now = to; t = 0.53; heard = .init(repeating: 0.3, count: heard.count); last = nil; return }
            let dt = min(max(date.timeIntervalSince(last ?? date), 0), 0.05), k = 1 - exp(-dt * 7)
            last = date; t += dt
            for p in [\Shape.size, \.gap, \.voice, \.sweep, \.warm, \.cool] { now[keyPath: p] += (to[keyPath: p] - now[keyPath: p]) * k }
            // Quick to rise and slow to fall, as an ear expects.
            let loud = Voice.loudness
            level += (loud - level) * (1 - exp(-dt * (loud > level ? 25 : 6)))
            for _ in 0..<Int((dt * 60).rounded()) { heard.insert(level, at: 0); heard.removeLast() }
        }

        func ring(_ i: Int) -> Path {
            let n = Double(i), v = now.voice * heard[i * 4]
            let breath = 1.6 * (1 - min(1, now.voice + now.sweep)) * sin(t * 1.4)
            // At rest the rings hide behind the disk.
            let r = now.size + breath + n * (now.gap + 4.6 * v) + (i == 0 ? 4 * v : -2)
            let a = t * 1.7 - n * 0.12
            let x = now.sweep * 112 * sin(a), y = -now.sweep * 46 * cos(2 * a)
            return Path { p in
                for k in 0..<72 {
                    let b = Double(k) / 72 * 2 * .pi
                    let w = 1 + 0.035 * v * n / 11 * (sin(3 * b + t + n * 0.2) + sin(5 * b - t * 0.8))
                    let point = CGPoint(x: x + r * w * cos(b), y: y + r * w * sin(b))
                    if k == 0 { p.move(to: point) } else { p.addLine(to: point) }
                }
                p.closeSubpath()
            }
        }
    }
}

/// A swipe, frozen: on the sign-in page. The rings come in from the left and end in the disk.
struct Trail: View {
    var body: some View {
        Canvas { g, size in
            // Drawn for 390 by 300. A lower page makes it flatter, and the circles smaller.
            let kx = size.width / 390, ky = min(size.height / 300, kx), s = min(kx, ky), top = (size.height - 300 * ky) / 2
            func along(_ u: Double) -> CGPoint {
                let v = 1 - u, (a, b, c, d) = (v * v * v, 3 * v * v * u, 3 * v * u * u, u * u * u)
                return CGPoint(x: (-24 * a + 40 * b + 196 * c + 268 * d) * kx, y: top + (149 * a + 281 * b + 295 * c + 95 * d) * ky)
            }
            for i in 0..<30 {
                let u = Double(i) / 30
                g.stroke(circle(along(u), (14 + 76 * pow(u, 1.15)) * s), with: .color(Hue.at(Hue.ring, 1 - u).opacity(0.25 + 0.6 * u)), lineWidth: 1.5)
            }
            g.disk(circle(along(1), 90 * s))
        }
        .accessibilityHidden(true)
    }
}

/// The disk rising at the bottom of a page that has little on it.
struct Horizon: View {
    var body: some View {
        Canvas { g, size in
            let k = size.width / 390, c = CGPoint(x: size.width / 2, y: size.height + 100 * k)
            for i in (0..<10).reversed() {
                let u = Double(i) / 9
                g.stroke(circle(c, (182 + 12 * Double(i)) * k), with: .color(Hue.at(Hue.ring, u).opacity(0.73 - 0.61 * u)), lineWidth: 1.75)
            }
            g.disk(circle(c, 170 * k))
        }
        .frame(height: 230).frame(maxHeight: .infinity, alignment: .bottom).ignoresSafeArea().accessibilityHidden(true)
    }
}

/// The disk with a microphone, on the pages about it. on: with rings, as while it listens. Otherwise gray.
struct MicrophoneDisk: View {
    let on: Bool
    var body: some View {
        ZStack {
            Canvas { g, size in
                let c = CGPoint(x: size.width / 2, y: size.height / 2), disk = circle(c, 70)
                guard on else {
                    let b = disk.boundingRect
                    return g.fill(disk, with: .linearGradient(Gradient(colors: [Color(.sRGB, red: 0.863, green: 0.894, blue: 0.898), Color(.sRGB, red: 0.576, green: 0.639, blue: 0.659)]),
                        startPoint: CGPoint(x: b.minX + 0.13 * b.width, y: b.minY + 0.886 * b.height), endPoint: CGPoint(x: b.minX + 0.814 * b.width, y: b.minY + 0.157 * b.height)))
                }
                // Closer together on a low page, so that none is cut off above and below.
                let room = Double(size.height) / 2 - 71, gap = max(0, min(9.8, room / 11))
                for i in (1..<12).reversed() {
                    let u = Double(i - 1) / 10
                    g.stroke(circle(c, 70 + gap * Double(i)), with: .color(Hue.at(Hue.ring, u, warm: 1).opacity(0.85 - 0.66 * u)), lineWidth: 1.75)
                }
                g.disk(disk, warm: 1)
            }
            Image(systemName: on ? "mic" : "mic.slash").font(.system(size: 36)).foregroundStyle(Look.onDisk)
        }
        .accessibilityHidden(true)
    }
}
