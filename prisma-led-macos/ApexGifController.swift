import SwiftUI
import Observation
import AppKit
import UniformTypeIdentifiers
import os

private let apexLog = Logger(subsystem: "szamowski.prismledmacos", category: "apex")

private struct ApexSettings: Codable {
    var gifPath: String?
    var useOLED = true
    var keyMode: ApexKeyMode = .colorShift
    var effect = ApexEffectSettings()
    var wasPlaying = false
    var render = ApexRenderOptions()
    var gifSpeed: Double? = nil   // optional so settings saved before this existed still load
}

/// Drives the Apex Pro from the menu: key lighting effects, plus a GIF on the OLED and/or keys.
@MainActor
@Observable
final class ApexGifController {
    var gifURL: URL? { didSet { if !isConfiguring { settingsChanged(reprepare: true) } } }
    var useOLED = true { didSet { settingsChanged(reprepare: false) } }
    var keyMode: ApexKeyMode = .colorShift { didSet { modeChanged() } }
    var effect = ApexEffectSettings() { didSet { effectChanged() } }
    var render = ApexRenderOptions() { didSet { settingsChanged(reprepare: true) } }
    /// GIF playback speed multiplier (applies to the OLED and to GIF key mode), live while playing.
    var gifSpeed = 1.0 { didSet { player.setSpeed(gifSpeed); persist() } }
    /// Which color stop the picker edits.
    var selectedStop = 0

    private(set) var isPlaying = false
    private(set) var isPreparing = false
    private(set) var isConnected = false
    /// SteelSeries GG also drives the keyboard; running both can override Prismatic or leave the lighting stuck.
    private(set) var ggRunning = false
    private(set) var message: String?
    /// First converted OLED frame, shown in the menu so thresholds can be tuned by eye.
    private(set) var preview: NSImage?

    private let device = ApexProController()
    private let player: ApexGifPlayer
    private let defaultsKey = "prisma.settings.apex"
    private let isPreview = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
    private var isConfiguring = true
    private var prepared: ApexPreparedAnimation?
    private var gifCache: (url: URL, gif: GifAnimation)?
    private var prepareTask: Task<Void, Never>?
    private var oledWasActive = false
    /// Playback was running when the keyboard went away; restart it when it comes back.
    private var resumeOnReconnect = false

    init() {
        player = ApexGifPlayer(device: device)
        let s = Self.load(key: defaultsKey)
        useOLED = s.useOLED
        keyMode = s.keyMode
        effect = s.effect
        render = s.render
        gifSpeed = s.gifSpeed ?? 1.0
        gifURL = s.gifPath.map { importGIF(URL(fileURLWithPath: $0)) }
        isConfiguring = false
        guard !isPreview else { return }
        // On quit, blank the OLED and hand the keys back to the keyboard's own profile.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.shutdown() }
        }
        ggRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.steelseries.SteelSeries-GG").isEmpty
        connect()
        startPolling()
        if gifURL != nil { prepare(thenPlay: s.wasPlaying) } else if s.wasPlaying { play() }
    }

    /// Picks up the keyboard if it's plugged in (or comes back) after launch.
    private func startPolling() {
        Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                // Check faster while waiting for the keyboard to come back.
                try? await Task.sleep(for: .seconds(self.isConnected ? 3 : 1))
                self.ggRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.steelseries.SteelSeries-GG").isEmpty
                if self.isConnected {
                    // A write error catches an unplug while playing; this catches it while idle.
                    if !self.device.isPresent() { self.handleDisconnect() }
                    continue
                }
                self.connectAndResume()
            }
        }
    }

    var gifName: String? { gifURL?.lastPathComponent }
    var needsGIF: Bool { useOLED || keyMode == .gif }
    var canPlay: Bool {
        guard isConnected, !isPreparing else { return false }
        return !(keyMode == .gif && prepared == nil)   // effects and key-only need no GIF
    }

    // MARK: - Color stops

    var stopCount: Int { keyMode == .single ? 1 : effect.stops.count }

    func stopColor(_ i: Int) -> Color {
        let c = effect.stops[min(max(i, 0), effect.stops.count - 1)]
        return Color(rgb: RGB(red: Int(c.r), green: Int(c.g), blue: Int(c.b)))
    }

    func setStopColor(_ color: Color, at i: Int) {
        guard effect.stops.indices.contains(i) else { return }
        let rgb = color.rgb255
        effect.stops[i] = ApexColor(r: UInt8(clamping: rgb.red), g: UInt8(clamping: rgb.green), b: UInt8(clamping: rgb.blue))
    }

    func addStop() {
        guard effect.stops.count < 6 else { return }
        effect.stops.append(effect.stops[min(selectedStop, effect.stops.count - 1)])
        selectedStop = effect.stops.count - 1
    }

    func removeStop() {
        guard effect.stops.count > 1 else { return }
        effect.stops.remove(at: min(selectedStop, effect.stops.count - 1))
        selectedStop = min(selectedStop, effect.stops.count - 1)
    }

    func applyPreset(_ preset: ApexPreset) {
        var e = effect
        e.stops = preset.stops
        e.direction = preset.direction
        selectedStop = 0
        if keyMode == .off || keyMode == .gif { keyMode = .colorShift }
        effect = e
    }

    // MARK: - Actions

    func chooseGIF() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.gif]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Choose a GIF for your Apex Pro"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let previous = gifURL
        let managed = importGIF(url)
        gifURL = managed   // re-prepares, and resumes if it was already playing
        // Don't let replaced copies pile up in Application Support.
        if let previous, previous != managed, Self.isInLibrary(previous) { try? FileManager.default.removeItem(at: previous) }
    }

    // MARK: - GIF library

    /// `~/Library/Application Support/Prismatic/GIFs` — chosen GIFs are copied here so they keep
    /// working if the original is moved, renamed or deleted.
    static var gifLibraryURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Prismatic/GIFs", isDirectory: true)
    }

    private static func isInLibrary(_ url: URL) -> Bool {
        url.standardizedFileURL.deletingLastPathComponent().path == gifLibraryURL.standardizedFileURL.path
    }

    /// Copies `source` into the GIF library (reusing an identical copy, never overwriting a different
    /// one) and returns the copy. Falls back to the original if it can't be copied.
    func importGIF(_ source: URL) -> URL {
        if Self.isInLibrary(source) { return source }
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else { return source }
        do {
            let dir = Self.gifLibraryURL
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let base = source.deletingPathExtension().lastPathComponent
            let ext = source.pathExtension.isEmpty ? "gif" : source.pathExtension
            var dest = dir.appendingPathComponent("\(base).\(ext)")
            var n = 2
            while fm.fileExists(atPath: dest.path) {
                if fm.contentsEqual(atPath: source.path, andPath: dest.path) { return dest }
                dest = dir.appendingPathComponent("\(base) \(n).\(ext)")
                n += 1
            }
            try fm.copyItem(at: source, to: dest)
            return dest
        } catch {
            message = "Couldn't copy the GIF into Application Support; using the original file."
            return source
        }
    }

    func togglePlayback() {
        isPlaying ? stop() : play()
    }

    func play() {
        if needsGIF && prepared == nil && gifURL != nil { prepare(thenPlay: true); return }
        if !isConnected { connect() }
        // Not plugged in yet (e.g. at launch): start as soon as it shows up.
        guard isConnected else { resumeOnReconnect = true; return }
        resumeOnReconnect = false
        message = nil

        let oledFrames = useOLED ? prepared?.frames : nil
        // Changing a running scene: blank the OLED if it's no longer in use.
        if oledWasActive && oledFrames == nil { try? device.clearOLED() }
        oledWasActive = oledFrames != nil

        player.setSpeed(gifSpeed)
        player.start(oled: oledFrames, keys: keySource()) { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                apexLog.error("playback write failed: \(error.localizedDescription, privacy: .public)")
                self.isPlaying = false
                // Any failed write means the connection isn't usable (just unplugged, or replugged
                // but not ready yet). Drop it so the poll reopens it and restarts playback, retrying
                // every second, instead of sitting "connected" with nothing playing.
                self.device.disconnect()
                self.isConnected = false
                self.resumeOnReconnect = true
                self.message = error.localizedDescription
            }
        }
        isPlaying = true
        persist()
    }

    func stop() {
        player.stop(restore: true, oled: true, keys: true)
        oledWasActive = false
        isPlaying = false
        resumeOnReconnect = false
        persist()
    }

    /// The keyboard was unplugged: stop the player, drop the handle, and remember to resume on replug.
    private func handleDisconnect() {
        if isPlaying { resumeOnReconnect = true }
        player.stop(restore: false)
        device.disconnect()
        isPlaying = false
        isConnected = false
        oledWasActive = false
        message = ApexError.disconnected.localizedDescription
    }

    func reconnect() {
        device.disconnect()
        connectAndResume()
    }

    private func connectAndResume() {
        connect()
        guard isConnected, resumeOnReconnect else { return }
        apexLog.notice("keyboard back; resuming playback")
        play()
    }

    func shutdown() {
        if isPlaying { player.stop(restore: true) }
        device.disconnect()
    }

    // MARK: - Internals

    private func keySource() -> ApexKeySource {
        switch keyMode {
        case .gif:
            return prepared.map { .frames($0.frames) } ?? .none
        default:
            return .effect(ApexEffectEngine(mode: keyMode, settings: effect))
        }
    }

    private func connect() {
        do {
            try device.connect()
            isConnected = true
            if message != nil { message = nil }
        } catch {
            isConnected = false
            message = error.localizedDescription
        }
    }

    /// Effect sliders/colors: update live if running, otherwise start (like GG, picking an effect applies it).
    private func effectChanged() {
        guard !isConfiguring else { return }
        selectedStop = min(selectedStop, max(0, effect.stops.count - 1))
        persist()
        guard keyMode.usesColors, isConnected else { return }
        if isPlaying { player.updateKeys(keySource()) } else { play() }
    }

    /// Picking a key mode applies it right away (like GG).
    private func modeChanged() {
        guard !isConfiguring else { return }
        persist()
        guard isConnected else { return }
        if keyMode == .gif && prepared == nil && gifURL == nil { return }   // nothing to show until a GIF is chosen
        play()
    }

    private func settingsChanged(reprepare: Bool) {
        guard !isConfiguring else { return }
        persist()
        if reprepare {
            prepare(thenPlay: isPlaying)
        } else if isConnected && isPlaying {
            play()   // restart so the new OLED selection takes effect
        }
    }

    /// Decodes (once per file) and converts the GIF off the main thread, then optionally resumes playback.
    private func prepare(thenPlay: Bool) {
        guard let url = gifURL else {
            prepared = nil; preview = nil
            if isPlaying { play() }
            return
        }
        prepareTask?.cancel()
        isPreparing = true
        let options = render
        let cached = gifCache?.url == url ? gifCache?.gif : nil
        prepareTask = Task { [weak self] in
            // Dragging a slider calls this on every tick; only convert once it settles.
            if cached != nil { try? await Task.sleep(for: .milliseconds(150)) }
            guard !Task.isCancelled else { return }
            let result: Result<(GifAnimation, ApexPreparedAnimation), Error> = await Task.detached(priority: .userInitiated) {
                do {
                    let gif = try cached ?? GifAnimation.load(url: url)
                    return .success((gif, ApexPreparedAnimation.prepare(gif, options: options)))
                } catch {
                    return .failure(error)
                }
            }.value
            guard let self, !Task.isCancelled else { return }
            self.isPreparing = false
            switch result {
            case .success(let (gif, animation)):
                self.gifCache = (url, gif)
                self.prepared = animation
                self.preview = Self.image(from: animation.previewPixels)
                self.message = nil
                if thenPlay { self.play() }
            case .failure(let error):
                self.prepared = nil
                self.preview = nil
                self.message = error.localizedDescription
                if self.isPlaying { self.play() }
            }
        }
    }

    private static func image(from pixels: [Bool]) -> NSImage? {
        let w = ApexProtocol.oledWidth, h = ApexProtocol.oledHeight
        guard pixels.count == w * h else { return nil }
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        for (i, on) in pixels.enumerated() {
            rgba[i * 4] = on ? 255 : 8
            rgba[i * 4 + 1] = on ? 255 : 8
            rgba[i * 4 + 2] = on ? 255 : 8
            rgba[i * 4 + 3] = 255
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                               space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: w, height: h))
    }

    // MARK: - Persistence

    private func persist() {
        guard !isConfiguring, !isPreview else { return }
        let s = ApexSettings(gifPath: gifURL?.path, useOLED: useOLED, keyMode: keyMode, effect: effect, wasPlaying: isPlaying || resumeOnReconnect, render: render, gifSpeed: gifSpeed)
        if let data = try? JSONEncoder().encode(s) { UserDefaults.standard.set(data, forKey: defaultsKey) }
    }

    private static func load(key: String) -> ApexSettings {
        guard let data = UserDefaults.standard.data(forKey: key),
              let s = try? JSONDecoder().decode(ApexSettings.self, from: data) else { return ApexSettings() }
        return s
    }
}
