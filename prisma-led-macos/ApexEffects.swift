import Foundation

// PrismSync-style key lighting effects for the Apex Pro: Single color, Breathe, ColorShift.
// Pure math (no UI, no HID) so it can be tested from the command line.

nonisolated enum ApexKeyMode: String, CaseIterable, Codable, Identifiable {
    case off, single, breathe, colorShift, gif
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: return "Off"
        case .single: return "Single color"
        case .breathe: return "Breathe"
        case .colorShift: return "ColorShift"
        case .gif: return "GIF"
        }
    }
    /// Modes that use the color-stop list.
    var usesColors: Bool { self == .single || self == .breathe || self == .colorShift }
}

nonisolated enum ApexDirection: String, CaseIterable, Codable, Identifiable {
    case right, left, down, up, outward, inward
    var id: String { rawValue }
    var label: String {
        switch self {
        case .right: return "Horizontal Right"
        case .left: return "Horizontal Left"
        case .down: return "Vertical Down"
        case .up: return "Vertical Up"
        case .outward: return "Outward"
        case .inward: return "Inward"
        }
    }
}

nonisolated struct ApexEffectSettings: Codable, Equatable {
    var stops: [ApexColor] = ApexPreset.rainbow.stops
    var direction: ApexDirection = .right
    /// 0…1. Larger = a wider gradient (slower color change across the keyboard).
    var size = 0.45
    /// 0…1.
    var speed = 0.5
    /// 0…1 brightness multiplier.
    var brightness = 1.0
}

nonisolated struct ApexPreset: Identifiable, Equatable {
    let name: String
    let stops: [ApexColor]
    let direction: ApexDirection
    var id: String { name }

    private static func c(_ hex: UInt32) -> ApexColor {
        ApexColor(r: UInt8((hex >> 16) & 0xFF), g: UInt8((hex >> 8) & 0xFF), b: UInt8(hex & 0xFF))
    }

    static let rainbow = ApexPreset(name: "Rainbow", stops: [c(0xFF0000), c(0xFFFF00), c(0x00FF00), c(0x00FFFF), c(0x0000FF), c(0xFF00FF)], direction: .right)
    static let all: [ApexPreset] = [
        rainbow,
        ApexPreset(name: "Neon", stops: [c(0xFF00FF), c(0xFFE600), c(0x3DB4F0)], direction: .right),
        ApexPreset(name: "Ocean", stops: [c(0x00C6FF), c(0x0072FF), c(0x00FFC6)], direction: .right),
        ApexPreset(name: "Sunset", stops: [c(0xFF5F6D), c(0xFFC371), c(0xFF2E93)], direction: .down),
        ApexPreset(name: "Fire", stops: [c(0xFF2A00), c(0xFF9500), c(0xFFE000)], direction: .up),
        ApexPreset(name: "Aurora", stops: [c(0x00FF87), c(0x60EFFF), c(0x8A2BE2)], direction: .left),
        ApexPreset(name: "Ice", stops: [c(0xFFFFFF), c(0x7DD3FC), c(0x3B82F6)], direction: .outward),
    ]
}

/// Computes per-key colors for a given moment in time.
nonisolated struct ApexEffectEngine {
    let mode: ApexKeyMode
    let settings: ApexEffectSettings

    private struct Point { let code: UInt8; let nx: Double; let ny: Double }
    private let points: [Point]

    init(mode: ApexKeyMode, settings: ApexEffectSettings) {
        self.mode = mode
        self.settings = settings
        var pts = ApexKeyLayout.keys.map {
            Point(code: $0.code,
                  nx: ($0.x + 0.5) / ApexKeyLayout.width,
                  ny: ($0.y + 0.5) / ApexKeyLayout.height)
        }
        // Keys we can't place sit at the center so they still follow the effect.
        pts += ApexKeyLayout.unmappedCodes.map { Point(code: $0, nx: 0.5, ny: 0.5) }
        points = pts
    }

    /// True when the output changes over time (so it must be streamed continuously).
    var isAnimated: Bool {
        switch mode {
        case .breathe: return true
        case .colorShift: return settings.stops.count > 1
        default: return false
        }
    }

    func report(at t: Double) -> [UInt8] {
        ApexProtocol.keyReport(colors(at: t))
    }

    func colors(at t: Double) -> [(code: UInt8, color: ApexColor)] {
        let stops = settings.stops.isEmpty ? [ApexColor(r: 255, g: 255, b: 255)] : settings.stops
        let level = max(0, min(1, settings.brightness))

        switch mode {
        case .off, .gif:
            return points.map { ($0.code, .black) }

        case .single:
            let c = Self.scale(stops[0], level)
            return points.map { ($0.code, c) }

        case .breathe:
            // One breath per color; period 6 s (slow) … 1 s (fast).
            let period = 6.0 - 5.0 * max(0, min(1, settings.speed))
            let cycles = t / period
            let index = Int(floor(cycles)) % stops.count
            let phase = cycles - floor(cycles)
            let envelope = 0.5 - 0.5 * cos(phase * 2 * .pi)    // 0 → 1 → 0
            let c = Self.scale(stops[index], level * envelope)
            return points.map { ($0.code, c) }

        case .colorShift:
            // Gradient period in keyboard-widths: 0.15 (tight) … 2.0 (wide).
            let period = 0.15 + 1.85 * max(0, min(1, settings.size))
            // Color travel: 0.03 … 0.63 cycles per second.
            let rate = 0.03 + 0.6 * max(0, min(1, settings.speed))
            return points.map { p in
                let u = coordinate(p)
                let pos = u / period - t * rate
                return (p.code, Self.scale(Self.gradient(stops, at: pos - floor(pos)), level))
            }
        }
    }

    /// 0…1 position of a key along the effect direction.
    private func coordinate(_ p: Point) -> Double {
        switch settings.direction {
        case .right: return p.nx
        case .left: return 1 - p.nx
        case .down: return p.ny
        case .up: return 1 - p.ny
        case .outward, .inward:
            // Distance from center, with y stretched so rows count as much as columns.
            let dx = (p.nx - 0.5) * ApexKeyLayout.width
            let dy = (p.ny - 0.5) * ApexKeyLayout.height * 1.6
            let maxD = hypot(ApexKeyLayout.width / 2, ApexKeyLayout.height / 2 * 1.6)
            let d = min(1, hypot(dx, dy) / maxD)
            return settings.direction == .outward ? d : 1 - d
        }
    }

    /// Cyclic linear gradient through `stops` for `x` in 0…1 (last stop blends back to the first).
    static func gradient(_ stops: [ApexColor], at x: Double) -> ApexColor {
        if stops.count == 1 { return stops[0] }
        let scaled = x * Double(stops.count)
        let i = min(Int(floor(scaled)), stops.count - 1)
        let f = scaled - Double(i)
        let a = stops[i], b = stops[(i + 1) % stops.count]
        func mix(_ p: UInt8, _ q: UInt8) -> UInt8 { UInt8((Double(p) + (Double(q) - Double(p)) * f).rounded()) }
        return ApexColor(r: mix(a.r, b.r), g: mix(a.g, b.g), b: mix(a.b, b.b))
    }

    private static func scale(_ c: ApexColor, _ k: Double) -> ApexColor {
        func s(_ v: UInt8) -> UInt8 { UInt8(max(0, min(255, (Double(v) * k).rounded()))) }
        return ApexColor(r: s(c.r), g: s(c.g), b: s(c.b))
    }
}
