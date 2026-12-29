#!/usr/bin/env swift
//
// make-marquee.swift — turn a logo (SVG or PNG) into a looping, seamless, left-to-right
// scrolling GIF sized for the Apex Pro OLED (128×40, 1-bit look: white on black).
//
//   swift tools/make-marquee.swift logo.svg out.gif [--height 32] [--gap 12] [--step 2]
//                                  [--fps 25] [--threshold 0.45] [--no-invert] [--rtl]
//
// The artwork is auto-cropped to its ink, scaled to --height pixels, then repeated with --gap
// pixels between copies and shifted --step pixels per frame, so the loop has no seam.
// Frames are pure black/white so Prismatic's dither setting doesn't make small text noisy.
// --fps defaults to 25, the most Prismatic plays on the OLED (see the README's "GIF frame rate").

import AppKit
import ImageIO
import UniformTypeIdentifiers

var args = Array(CommandLine.arguments.dropFirst())
func flag(_ n: String) -> Bool { if let i = args.firstIndex(of: n) { args.remove(at: i); return true }; return false }
func value(_ n: String) -> Double? {
    guard let i = args.firstIndex(of: n), i + 1 < args.count, let v = Double(args[i + 1]) else { return nil }
    args.removeSubrange(i...(i + 1)); return v
}
let height = Int(value("--height") ?? 32)
let requestedGap = Int(value("--gap") ?? 12)
let step = Int(value("--step") ?? 2)
let fps = value("--fps") ?? 25
let threshold = value("--threshold") ?? 0.45
let invert = !flag("--no-invert")     // default: dark artwork becomes white-on-black
let rtl = flag("--rtl")               // default is left → right
guard args.count == 2 else { print("usage: make-marquee.swift <logo.svg|png> <out.gif> [options]"); exit(64) }
let W = 128, H = 40

// 1. Render the artwork large, on white. AppKit's SVG support is patchy, so prefer rsvg-convert
//    (brew install librsvg) for .svg input and fall back to AppKit if it isn't installed.
var inputPath = args[0]
if inputPath.lowercased().hasSuffix(".svg"),
   let rsvg = ["/opt/homebrew/bin/rsvg-convert", "/usr/local/bin/rsvg-convert"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
    let tmp = NSTemporaryDirectory() + "make-marquee-\(getpid()).png"
    let p = Process()
    p.executableURL = URL(fileURLWithPath: rsvg)
    p.arguments = ["-w", "2000", "-b", "white", "-o", tmp, inputPath]
    try? p.run(); p.waitUntilExit()
    if p.terminationStatus == 0 { inputPath = tmp }
}
guard let art = NSImage(contentsOf: URL(fileURLWithPath: inputPath)), art.size.width > 0 else {
    print("couldn't load \(args[0])"); exit(1)
}
let S = 2000
let scale = Double(S) / Double(max(art.size.width, art.size.height))
let rw = Int(art.size.width * scale), rh = Int(art.size.height * scale)
let gray = CGColorSpaceCreateDeviceGray()
guard let big = CGContext(data: nil, width: rw, height: rh, bitsPerComponent: 8, bytesPerRow: rw, space: gray, bitmapInfo: CGImageAlphaInfo.none.rawValue) else { exit(1) }
big.setFillColor(gray: 1, alpha: 1); big.fill(CGRect(x: 0, y: 0, width: rw, height: rh))
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(cgContext: big, flipped: false)
art.draw(in: NSRect(x: 0, y: 0, width: rw, height: rh), from: .zero, operation: .sourceOver, fraction: 1)
NSGraphicsContext.restoreGraphicsState()

// 2. Auto-crop to the ink and compute "ink" = darkness (0…255).
let px = big.data!.assumingMemoryBound(to: UInt8.self)
var minX = rw, maxX = -1, minY = rh, maxY = -1
for y in 0..<rh { for x in 0..<rw where px[y * rw + x] < 200 {
    minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
} }
guard maxX >= 0 else { print("artwork is blank"); exit(1) }
let cw = maxX - minX + 1, ch = maxY - minY + 1
print("artwork ink box: \(cw)×\(ch) px at \(S)px canvas")
let tileW = max(1, Int((Double(cw) / Double(ch) * Double(height)).rounded()))

// 3. Downscale the crop to tileW×height (antialiased), then threshold to pure on/off.
guard let small = CGContext(data: nil, width: tileW, height: height, bitsPerComponent: 8, bytesPerRow: tileW, space: gray, bitmapInfo: CGImageAlphaInfo.none.rawValue),
      let cropped = big.makeImage()?.cropping(to: CGRect(x: minX, y: minY, width: cw, height: ch)) else { exit(1) }
small.setFillColor(gray: 1, alpha: 1); small.fill(CGRect(x: 0, y: 0, width: tileW, height: height))
small.interpolationQuality = .high
small.draw(cropped, in: CGRect(x: 0, y: 0, width: tileW, height: height))
let sp = small.data!.assumingMemoryBound(to: UInt8.self)
// CGContext memory is top-row-first, matching how we index below.
func lit(_ x: Int, _ y: Int) -> Bool {
    let dark = 1.0 - Double(sp[y * tileW + x]) / 255.0          // 1 = ink
    return invert ? dark > threshold : dark <= threshold
}

// 4. Build frames: tile of (tileW + gap) px, shifted `step` px per frame, centered vertically.
// The loop must be a whole number of steps, or it jumps at the seam; nudge the gap up if needed.
var period = tileW + requestedGap
if period % step != 0 { period += step - period % step }
let gap = period - tileW
let top = (H - height) / 2
let frameCount = max(1, period / step)
let delay = 1.0 / fps
guard let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: args[1]) as CFURL, UTType.gif.identifier as CFString, frameCount, nil) else { exit(1) }
CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
let frameProps = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]] as CFDictionary
for k in 0..<frameCount {
    let shift = (rtl ? -1 : 1) * k * step
    var data = [UInt8](repeating: 0, count: W * H)
    for y in 0..<height {
        for x in 0..<W {
            let t = ((x - shift) % period + period) % period     // position inside the repeating tile
            if t < tileW && lit(t, y) { data[(top + y) * W + x] = 255 }
        }
    }
    let provider = CGDataProvider(data: Data(data) as CFData)!
    let frame = CGImage(width: W, height: H, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: W, space: gray,
                        bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    CGImageDestinationAddImage(dest, frame, frameProps)
}
guard CGImageDestinationFinalize(dest) else { print("failed to write GIF"); exit(1) }
print("wrote \(args[1]): \(frameCount) frames, logo \(tileW)×\(height) px, gap \(gap) px, \(step) px/frame at \(Int(fps)) fps → loop \(String(format: "%.1f", Double(frameCount) * delay))s")
