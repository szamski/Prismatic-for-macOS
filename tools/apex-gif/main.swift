// apex-gif — play a GIF on the Apex Pro OLED and/or per-key RGB, without the menu-bar app.
//
//   swiftc -O tools/apex-gif/main.swift prisma-led-macos/ApexProController.swift \
//     prisma-led-macos/ApexGifRenderer.swift prisma-led-macos/ApexEffects.swift prisma-led-macos/ApexGifPlayer.swift -o apex-gif
//   ./apex-gif my.gif [--oled|--keys] [--fit fit|fill|stretch] [--no-dither] [--invert]
//                     [--threshold 0.5] [--gif-speed 1.0] [--seconds 30] [--preview out.png]
//
// --preview writes the converted first OLED frame (4x) as a PNG and exits without touching the keyboard.

import Foundation
import ImageIO
import UniformTypeIdentifiers

var args = Array(CommandLine.arguments.dropFirst())
func flag(_ name: String) -> Bool {
    if let i = args.firstIndex(of: name) { args.remove(at: i); return true }
    return false
}
func value(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let v = args[i + 1]; args.removeSubrange(i...(i + 1)); return v
}

var options = ApexRenderOptions()
if let f = value("--fit"), let fit = ApexFit(rawValue: f) { options.fit = fit }
if flag("--no-dither") { options.dither = false }
if flag("--invert") { options.invert = true }
if let t = value("--threshold"), let d = Double(t) { options.threshold = d }
let gifSpeed = value("--gif-speed").flatMap(Double.init) ?? 1.0
let seconds = value("--seconds").flatMap(Double.init)
let previewPath = value("--preview")
let oledOnly = flag("--oled"), keysOnly = flag("--keys")
let useOLED = !keysOnly, useKeys = !oledOnly

// --effect off|single|breathe|colorshift [--preset Name] [--dir right|left|down|up|outward|inward]
//          [--size 0.45] [--speed 0.5] [--brightness 1] [--sample]   (no GIF needed; --sample prints colors, no device)
if let effectName = value("--effect") {
    let modes: [String: ApexKeyMode] = ["off": .off, "single": .single, "breathe": .breathe, "colorshift": .colorShift]
    guard let mode = modes[effectName.lowercased()] else { print("unknown effect \(effectName)"); exit(64) }
    var fx = ApexEffectSettings()
    if let name = value("--preset"), let preset = ApexPreset.all.first(where: { $0.name.lowercased() == name.lowercased() }) {
        fx.stops = preset.stops; fx.direction = preset.direction
    }
    if let d = value("--dir"), let dir = ApexDirection(rawValue: d) { fx.direction = dir }
    if let v = value("--size").flatMap(Double.init) { fx.size = v }
    if let v = value("--speed").flatMap(Double.init) { fx.speed = v }
    if let v = value("--brightness").flatMap(Double.init) { fx.brightness = v }
    let engine = ApexEffectEngine(mode: mode, settings: fx)
    if flag("--sample") {
        for t in [0.0, 0.5, 1.0] {
            let colors = engine.colors(at: t)
            func hex(_ code: UInt8) -> String { let c = colors.first { $0.code == code }!.color; return String(format: "%02X%02X%02X", c.r, c.g, c.b) }
            // Esc, 1, Q, A, Z, Space, Num0 — left to right / top to bottom samples
            print("t=\(t)s  Esc \(hex(0x29))  1 \(hex(0x1E))  Q \(hex(0x14))  A \(hex(0x04))  Z \(hex(0x1D))  Space \(hex(0x2C))  Num0 \(hex(0x62))")
        }
        exit(0)
    }
    let device = ApexProController()
    do { try device.connect() } catch { print("error: \(error.localizedDescription)"); exit(1) }
    let player = ApexGifPlayer(device: device)
    let done = DispatchSemaphore(value: 0)
    player.start(oled: nil, keys: .effect(engine)) { error in print("playback error: \(error.localizedDescription)"); done.signal() }
    print("\(effectName) running… Ctrl-C to stop")
    signal(SIGINT, SIG_IGN)
    let sig = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    sig.setEventHandler { done.signal() }
    sig.resume()
    DispatchQueue.global().async { if let seconds { Thread.sleep(forTimeInterval: seconds); done.signal() } }
    done.wait()
    player.stop(restore: true, oled: false, keys: true)
    device.disconnect()
    print("stopped")
    exit(0)
}

guard let path = args.first else {
    print("usage: apex-gif <file.gif> [--oled|--keys] [--fit …] [--no-dither] [--invert] [--threshold N] [--seconds N] [--preview out.png]")
    exit(64)
}

do {
    let gif = try GifAnimation.load(url: URL(fileURLWithPath: path))
    let anim = ApexPreparedAnimation.prepare(gif, options: options)
    let total = anim.frames.reduce(0) { $0 + $1.duration }
    print("loaded \(gif.frames.count) frames → \(anim.frames.count) after rate limit, loop \(String(format: "%.2f", total))s")

    if let previewPath {
        let scale = 4, w = ApexProtocol.oledWidth, h = ApexProtocol.oledHeight
        var gray = [UInt8](repeating: 0, count: w * scale * h * scale)
        for y in 0..<(h * scale) { for x in 0..<(w * scale) where anim.previewPixels[(y / scale) * w + x / scale] { gray[y * w * scale + x] = 255 } }
        let provider = CGDataProvider(data: Data(gray) as CFData)!
        let img = CGImage(width: w * scale, height: h * scale, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w * scale,
                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider,
                          decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: previewPath) as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, img, nil)
        CGImageDestinationFinalize(dest)
        print("wrote \(previewPath)")
        exit(0)
    }

    let device = ApexProController()
    try device.connect()
    let player = ApexGifPlayer(device: device)
    player.setSpeed(gifSpeed)
    let done = DispatchSemaphore(value: 0)
    player.start(oled: useOLED ? anim.frames : nil, keys: useKeys ? .frames(anim.frames) : .none) { error in
        print("playback error: \(error.localizedDescription)"); done.signal()
    }
    signal(SIGINT, SIG_IGN)
    let sig = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    sig.setEventHandler { done.signal() }
    sig.resume()
    print("playing… Ctrl-C to stop")
    DispatchQueue.global().async {
        if let seconds { Thread.sleep(forTimeInterval: seconds); done.signal() }
    }
    done.wait()
    player.stop(restore: true, oled: useOLED, keys: useKeys)
    device.disconnect()
    print("stopped")
} catch {
    print("error: \(error.localizedDescription)")
    exit(1)
}
