import Foundation

/// What the player should do with the keys.
nonisolated enum ApexKeySource {
    case none                                   // leave the keys alone
    case effect(ApexEffectEngine)               // computed colors (static or animated)
    case frames([ApexPreparedAnimation.Frame])  // GIF-sampled colors
}

/// Streams the OLED GIF and/or key lighting to the keyboard on one dedicated thread.
/// OLED frames and key updates run on independent clocks.
nonisolated final class ApexGifPlayer: @unchecked Sendable {
    private let device: ApexProController
    private let lock = NSLock()
    private var token = 0            // bumped on every start/stop; a loop exits when its token is stale
    private var thread: Thread?
    private var keySource: ApexKeySource = .none
    private var speed = 1.0

    /// Animated effects are streamed at this rate; static ones are refreshed once a second.
    private static let effectInterval: TimeInterval = 1.0 / 30.0
    private static let staticRefresh: TimeInterval = 1.0

    init(device: ApexProController) {
        self.device = device
    }

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return thread != nil
    }

    /// Starts (or restarts) playback. `onError` is called once, from the playback thread, if a write fails.
    func start(
        oled: [ApexPreparedAnimation.Frame]?,
        keys: ApexKeySource,
        onError: @escaping @Sendable (Error) -> Void
    ) {
        lock.lock()
        token += 1
        let myToken = token
        keySource = keys
        let t = Thread { [weak self] in
            self?.run(oled: oled, token: myToken, onError: onError)
        }
        t.name = "Apex player"
        t.qualityOfService = .userInteractive
        thread = t
        lock.unlock()
        t.start()
    }

    /// Stops playback. If `restore` is true, blanks the OLED and hands the keys back to the
    /// keyboard's own profile.
    func stop(restore: Bool, oled: Bool = true, keys: Bool = true) {
        lock.lock()
        token += 1
        thread = nil
        lock.unlock()
        guard restore else { return }
        // Give a loop mid-write a moment to notice it's been cancelled before we write over it.
        Thread.sleep(forTimeInterval: 0.05)
        if oled { try? device.clearOLED() }
        if keys { try? device.releaseToOnboard() }
    }

    /// Swaps the key source of a running player without restarting it (effect time keeps flowing).
    func updateKeys(_ keys: ApexKeySource) {
        lock.lock(); keySource = keys; lock.unlock()
    }

    /// GIF playback speed multiplier (1 = as authored). Takes effect immediately; effects have their own speed.
    func setSpeed(_ value: Double) {
        lock.lock(); speed = max(0.1, min(8, value)); lock.unlock()
    }

    private func currentSpeed() -> Double {
        lock.lock(); defer { lock.unlock() }
        return speed
    }

    /// Fastest GIF frame rate we'll push (50 fps) so very fast settings don't flood the keyboard.
    private static let minGifInterval: TimeInterval = 0.02

    private func currentKeys() -> ApexKeySource {
        lock.lock(); defer { lock.unlock() }
        return keySource
    }

    private func isCurrent(_ token: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return self.token == token
    }

    private func run(
        oled: [ApexPreparedAnimation.Frame]?, token: Int,
        onError: @Sendable (Error) -> Void
    ) {
        let start = Date()
        var oledIndex = 0, keyIndex = 0
        var oledDue = start, keyDue = start

        func advance(_ due: inout Date, by duration: TimeInterval) {
            due += duration
            // If we fell behind (slow USB), resync rather than racing to catch up.
            if due.timeIntervalSinceNow < -0.25 { due = Date() }
        }

        while isCurrent(token) {
            let now = Date()
            do {
                if let oled, !oled.isEmpty, now >= oledDue {
                    let frame = oled[oledIndex]
                    try device.sendFeature(frame.oled)
                    advance(&oledDue, by: max(frame.duration / currentSpeed(), Self.minGifInterval))
                    oledIndex = (oledIndex + 1) % oled.count
                }
                switch currentKeys() {
                case .none:
                    keyDue = .distantFuture
                case .effect(let engine):
                    if now >= keyDue {
                        try device.sendFeature(engine.report(at: now.timeIntervalSince(start)))
                        advance(&keyDue, by: engine.isAnimated ? Self.effectInterval : Self.staticRefresh)
                    }
                case .frames(let frames):
                    if !frames.isEmpty, now >= keyDue {
                        let frame = frames[keyIndex]
                        try device.sendFeature(frame.keys)
                        advance(&keyDue, by: max(frame.duration / currentSpeed(), Self.minGifInterval))
                        keyIndex = (keyIndex + 1) % frames.count
                    }
                }
            } catch {
                if isCurrent(token) {
                    lock.lock(); self.token += 1; thread = nil; lock.unlock()
                    onError(error)
                }
                return
            }
            let next = min(oled == nil ? .distantFuture : oledDue, keyDue)
            let wait = next.timeIntervalSinceNow
            if wait > 0 { Thread.sleep(forTimeInterval: min(wait, 0.25)) }
        }
    }
}
