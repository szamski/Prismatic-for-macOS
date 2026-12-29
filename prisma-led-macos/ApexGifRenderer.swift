import Foundation
import CoreGraphics
import ImageIO

// Turns a GIF into precomputed Apex Pro reports: one for the OLED, one for the per-key RGB.

// MARK: - Key layout

/// Approximate physical key positions (in key units, top-left of each 1u key) so a GIF can be
/// sampled across the keyboard. Keycodes are USB HID usage IDs as used by the Apex protocol.
nonisolated enum ApexKeyLayout {
    struct Key {
        let code: UInt8
        let x: Double
        let y: Double
    }

    static let width = 22.5
    static let height = 6.5

    static let keys: [Key] = {
        var keys: [Key] = []
        func run(_ y: Double, _ x: Double, _ codes: [UInt8]) {
            for (i, c) in codes.enumerated() { keys.append(Key(code: c, x: x + Double(i), y: y)) }
        }
        // Function row
        run(0, 0, [0x29])
        run(0, 2, [0x3A, 0x3B, 0x3C, 0x3D])
        run(0, 6.5, [0x3E, 0x3F, 0x40, 0x41])
        run(0, 11, [0x42, 0x43, 0x44, 0x45])
        run(0, 15.25, [0x46, 0x47, 0x48])
        // Number row
        run(1.5, 0, [0x35, 0x1E, 0x1F, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2D, 0x2E])
        run(1.5, 13.5, [0x2A])
        run(1.5, 15.25, [0x49, 0x4A, 0x4B])
        run(1.5, 18.5, [0x53, 0x54, 0x55, 0x56])
        // QWERTY row
        run(2.5, 0.5, [0x2B])
        run(2.5, 1.5, [0x14, 0x1A, 0x08, 0x15, 0x17, 0x1C, 0x18, 0x0C, 0x12, 0x13, 0x2F, 0x30])
        run(2.5, 14, [0x31])
        run(2.5, 15.25, [0x4C, 0x4D, 0x4E])
        run(2.5, 18.5, [0x5F, 0x60, 0x61])
        run(3.0, 21.5, [0x57])
        // Home row
        run(3.5, 0.6, [0x39])
        run(3.5, 1.75, [0x04, 0x16, 0x07, 0x09, 0x0A, 0x0B, 0x0D, 0x0E, 0x0F, 0x33, 0x34])
        run(3.5, 13.9, [0x28])
        run(3.5, 18.5, [0x5C, 0x5D, 0x5E])
        // Bottom letter row
        run(4.5, 1.1, [0xE1])
        run(4.5, 2.25, [0x1D, 0x1B, 0x06, 0x19, 0x05, 0x11, 0x10, 0x36, 0x37, 0x38])
        run(4.5, 13.4, [0xE5])
        run(4.5, 16.25, [0x52])
        run(4.5, 18.5, [0x59, 0x5A, 0x5B])
        run(5.0, 21.5, [0x58])
        // Space row
        run(5.5, 0.6, [0xE0, 0xE3, 0xE2])
        run(5.5, 7.1, [0x2C])
        run(5.5, 10.9, [0xE6, 0xE7, 0xF0])
        run(5.5, 14, [0xE4])
        run(5.5, 15.25, [0x50, 0x51, 0x4F])
        run(5.5, 18.5, [0x62])
        run(5.5, 20.5, [0x63])
        return keys
    }()

    /// Keys the keyboard reports that we can't place (ISO/intl keys, media key). They get the
    /// frame's average color so they don't stay dark.
    static let unmappedCodes: [UInt8] = [0x64, 0x87, 0x88, 0x89, 0x8A, 0x8B, 0xFB]
}

// MARK: - Options

nonisolated enum ApexFit: String, CaseIterable, Codable, Identifiable {
    case fit, fill, stretch
    var id: String { rawValue }
    var label: String {
        switch self {
        case .fit: return "Fit"
        case .fill: return "Fill"
        case .stretch: return "Stretch"
        }
    }
}

nonisolated struct ApexRenderOptions: Equatable, Codable {
    var fit: ApexFit = .fit
    /// Ordered (Bayer) dithering for the OLED; stable across frames, unlike error diffusion.
    var dither = true
    var invert = false
    /// OLED brightness cutoff, 0…1 (lower = more pixels lit).
    var threshold = 0.5
    /// Key RGB brightness multiplier, 0…1.
    var keyBrightness = 1.0
    /// Boost saturation of sampled key colors; GIFs look washed out on LEDs otherwise.
    var keySaturation = 1.3
}

// MARK: - GIF

nonisolated struct GifAnimation {
    let frames: [CGImage]
    let delays: [TimeInterval]

    enum LoadError: LocalizedError {
        case unreadable
        case empty
        var errorDescription: String? {
            switch self {
            case .unreadable: return "Couldn't read that image."
            case .empty: return "That file has no frames."
            }
        }
    }

    /// Decodes every frame (ImageIO composites GIF disposal for us) and downsizes to
    /// `maxDimension` so long GIFs don't eat memory.
    static func load(url: URL, maxDimension: Int = 256) throws -> GifAnimation {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw LoadError.unreadable }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { throw LoadError.empty }

        var frames: [CGImage] = []
        var delays: [TimeInterval] = []
        for i in 0..<count {
            guard let image = CGImageSourceCreateImageAtIndex(source, i, nil) else { continue }
            frames.append(downscale(image, maxDimension: maxDimension))
            delays.append(frameDelay(source, index: i))
        }
        guard !frames.isEmpty else { throw LoadError.unreadable }
        return GifAnimation(frames: frames, delays: delays)
    }

    private static func frameDelay(_ source: CGImageSource, index: Int) -> TimeInterval {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let gif = props[kCGImagePropertyGIFDictionary] as? [CFString: Any] else { return 0.1 }
        let unclamped = gif[kCGImagePropertyGIFUnclampedDelayTime] as? Double
        let clamped = gif[kCGImagePropertyGIFDelayTime] as? Double
        let d = unclamped ?? clamped ?? 0.1
        return d < 0.011 ? 0.1 : d   // browsers treat ≤10 ms as "unspecified"
    }

    private static func downscale(_ image: CGImage, maxDimension: Int) -> CGImage {
        let longest = max(image.width, image.height)
        guard longest > maxDimension else { return image }
        let scale = Double(maxDimension) / Double(longest)
        let w = max(1, Int(Double(image.width) * scale)), h = max(1, Int(Double(image.height) * scale))
        guard let ctx = bitmapContext(width: w, height: h) else { return image }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? image
    }
}

// MARK: - Rendering

nonisolated func bitmapContext(width: Int, height: Int) -> CGContext? {
    CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
}

nonisolated enum ApexRenderer {
    /// Resolution the keyboard colors are sampled from (2 px per key unit).
    static let keyCanvasWidth = 45
    static let keyCanvasHeight = 13

    /// Draws `image` onto a black `width`×`height` RGBA canvas using the chosen fit.
    static func rgba(_ image: CGImage, width: Int, height: Int, fit: ApexFit) -> [UInt8] {
        guard let ctx = bitmapContext(width: width, height: height) else {
            return [UInt8](repeating: 0, count: width * height * 4)
        }
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.interpolationQuality = .high

        let iw = Double(image.width), ih = Double(image.height)
        let cw = Double(width), ch = Double(height)
        let scale: (Double, Double)
        switch fit {
        case .stretch: scale = (cw / iw, ch / ih)
        case .fit: let s = min(cw / iw, ch / ih); scale = (s, s)
        case .fill: let s = max(cw / iw, ch / ih); scale = (s, s)
        }
        let dw = iw * scale.0, dh = ih * scale.1
        ctx.draw(image, in: CGRect(x: (cw - dw) / 2, y: (ch - dh) / 2, width: dw, height: dh))

        guard let data = ctx.data else { return [UInt8](repeating: 0, count: width * height * 4) }
        // CGContext memory is top-row-first for the image we drew, so no flip is needed.
        return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: width * height * 4))
    }

    private static let bayer8: [Double] = {
        var m = [[0]]
        var size = 1
        while size < 8 {
            var next = [[Int]](repeating: [Int](repeating: 0, count: size * 2), count: size * 2)
            for y in 0..<size {
                for x in 0..<size {
                    let v = 4 * m[y][x]
                    next[y][x] = v
                    next[y][x + size] = v + 2
                    next[y + size][x] = v + 3
                    next[y + size][x + size] = v + 1
                }
            }
            m = next
            size *= 2
        }
        return m.flatMap { $0 }.map { (Double($0) + 0.5) / 64.0 }
    }()

    /// 128×40 on/off pixels from an RGBA canvas of the same size.
    static func oledPixels(rgba: [UInt8], options: ApexRenderOptions) -> [Bool] {
        let w = ApexProtocol.oledWidth, h = ApexProtocol.oledHeight
        var pixels = [Bool](repeating: false, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                let lum = (0.299 * Double(rgba[i]) + 0.587 * Double(rgba[i + 1]) + 0.114 * Double(rgba[i + 2])) / 255.0
                let cutoff = options.dither
                    ? min(max(bayer8[(y % 8) * 8 + (x % 8)] + (options.threshold - 0.5), 0), 1)
                    : options.threshold
                var on = lum > cutoff
                if options.invert { on.toggle() }
                pixels[y * w + x] = on
            }
        }
        return pixels
    }

    /// Per-key colors sampled from a `keyCanvasWidth`×`keyCanvasHeight` RGBA canvas.
    static func keyColors(rgba: [UInt8], options: ApexRenderOptions) -> [(code: UInt8, color: ApexColor)] {
        let w = keyCanvasWidth, h = keyCanvasHeight
        func sample(_ code: UInt8, _ kx: Double, _ ky: Double) -> (UInt8, ApexColor) {
            let px = min(w - 1, max(0, Int((kx + 0.5) / ApexKeyLayout.width * Double(w))))
            let py = min(h - 1, max(0, Int((ky + 0.5) / ApexKeyLayout.height * Double(h))))
            let i = (py * w + px) * 4
            return (code, adjust(rgba[i], rgba[i + 1], rgba[i + 2], options))
        }
        var out = ApexKeyLayout.keys.map { sample($0.code, $0.x, $0.y) }

        var r = 0, g = 0, b = 0
        for (_, c) in out { r += Int(c.r); g += Int(c.g); b += Int(c.b) }
        let n = max(1, out.count)
        let avg = ApexColor(r: UInt8(r / n), g: UInt8(g / n), b: UInt8(b / n))
        out += ApexKeyLayout.unmappedCodes.map { ($0, avg) }
        return out.map { (code: $0.0, color: $0.1) }
    }

    private static func adjust(_ r: UInt8, _ g: UInt8, _ b: UInt8, _ o: ApexRenderOptions) -> ApexColor {
        let rf = Double(r), gf = Double(g), bf = Double(b)
        let gray = 0.299 * rf + 0.587 * gf + 0.114 * bf
        func f(_ v: Double) -> UInt8 {
            let sat = gray + (v - gray) * o.keySaturation
            return UInt8(max(0, min(255, sat * o.keyBrightness)).rounded())
        }
        return ApexColor(r: f(rf), g: f(gf), b: f(bf))
    }
}

// MARK: - Prepared animation

/// A GIF fully converted to device reports, ready to stream.
nonisolated struct ApexPreparedAnimation {
    struct Frame {
        let oled: [UInt8]
        let keys: [UInt8]
        let duration: TimeInterval
    }
    let frames: [Frame]
    /// First OLED frame as pixels, for UI preview.
    let previewPixels: [Bool]

    /// Playback never goes faster than this (USB control transfers + OLED refresh).
    static let minFrameInterval: TimeInterval = 1.0 / 25.0

    static func prepare(_ gif: GifAnimation, options: ApexRenderOptions) -> ApexPreparedAnimation {
        // Drop frames that start closer than minFrameInterval to the last kept one, folding
        // their time into it so overall speed is preserved.
        var kept: [(index: Int, duration: TimeInterval)] = []
        var lastStart = -Double.infinity
        var t = 0.0
        for (i, d) in gif.delays.enumerated() {
            if kept.isEmpty || t - lastStart >= minFrameInterval - 0.0005 {
                kept.append((i, d))
                lastStart = t
            } else {
                kept[kept.count - 1].duration += d
            }
            t += d
        }

        var frames: [Frame] = []
        var preview: [Bool] = []
        for (index, duration) in kept {
            let image = gif.frames[index]
            let oledPx = ApexRenderer.oledPixels(
                rgba: ApexRenderer.rgba(image, width: ApexProtocol.oledWidth, height: ApexProtocol.oledHeight, fit: options.fit),
                options: options)
            if preview.isEmpty { preview = oledPx }
            let keyCanvas = ApexRenderer.rgba(image, width: ApexRenderer.keyCanvasWidth, height: ApexRenderer.keyCanvasHeight, fit: options.fit)
            frames.append(Frame(
                oled: ApexProtocol.oledReport(pixels: oledPx),
                keys: ApexProtocol.keyReport(ApexRenderer.keyColors(rgba: keyCanvas, options: options)),
                duration: duration))
        }
        return ApexPreparedAnimation(frames: frames, previewPixels: preview)
    }
}
