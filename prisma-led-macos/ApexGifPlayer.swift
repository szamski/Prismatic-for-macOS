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

    private func currentKeys() -> ApexKeySource {
        lock.lock(); defer { lock.unlock() }
        return keySource
    }

    private func isCurrent(_ token: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return self.token == token
    }

    /// Minimum time between an OLED write and a key write (either order). Key and OLED reports that
    /// land close together make the Apex Pro's OLED flash/glitch. Sweeping the gap on real hardware
    /// (25 Hz OLED + 25 Hz keys, watched by eye): artifacts when the OLED frame was written within a
    /// few ms of a key write in either order; clean with keys 8 ms or more after the OLED frame, and
    /// with the OLED frame 4 ms or more after the keys. 15 ms in both directions leaves wide margin.
    private static let crossWriteGap: TimeInterval = 0.015

    /// With keys streaming too, the OLED is held to 25 fps so there is room between its writes for
    /// key writes (it needs 2 × 15 ms). Faster GIF speeds skip frames instead of writing faster.
    private static let oledIntervalWithKeys: TimeInterval = 0.04
    private static let oledIntervalAlone: TimeInterval = 0.02

    private func run(
        oled: [ApexPreparedAnimation.Frame]?, token: Int,
        onError: @Sendable (Error) -> Void
    ) {
        let gap = Self.crossWriteGap
        let oledTimeline = (oled?.isEmpty ?? true) ? nil : oled.map(Timeline.init)
        var keyTimeline: Timeline?
        if case .frames(let frames) = currentKeys(), !frames.isEmpty { keyTimeline = Timeline(frames) }

        let start = Date()
        var oledDue = start, keyDue = start
        var lastOLED = Date.distantPast, lastKey = Date.distantPast
        var gifPosition = 0.0          // seconds into the looping GIF, advanced by wall time × speed
        var lastClock = start

        while isCurrent(token) {
            let now = Date()
            gifPosition += now.timeIntervalSince(lastClock) * currentSpeed()
            lastClock = now
            let source = currentKeys()
            var keysActive = true
            if case .none = source { keysActive = false; keyDue = .distantFuture }

            do {
                // OLED: due, and not right after a key write.
                if let oled, let timeline = oledTimeline, now >= oledDue, now.timeIntervalSince(lastKey) >= gap {
                    let place = timeline.locate(gifPosition)
                    try device.sendFeature(oled[place.index].oled)
                    lastOLED = now
                    let floor = keysActive ? Self.oledIntervalWithKeys : Self.oledIntervalAlone
                    oledDue = now.addingTimeInterval(max(place.untilNext / currentSpeed(), floor))
                }

                // Keys: due, not right after an OLED write, and not right before the next one
                // (a skipped update is fine — effects are time-based and GIF key frames are short).
                if keysActive, now >= keyDue {
                    if oledTimeline != nil && oledDue.timeIntervalSince(now) < gap {
                        keyDue = max(keyDue, oledDue.addingTimeInterval(gap))
                    } else if now.timeIntervalSince(lastOLED) >= gap {
                        switch source {
                        case .none:
                            break
                        case .effect(let engine):
                            try device.sendFeature(engine.report(at: now.timeIntervalSince(start)))
                            lastKey = now
                            keyDue += engine.isAnimated ? Self.effectInterval : Self.staticRefresh
                            if keyDue.timeIntervalSinceNow < -0.25 { keyDue = Date() }   // fell behind: resync
                        case .frames(let frames):
                            if let timeline = keyTimeline, !frames.isEmpty {
                                let place = timeline.locate(gifPosition)
                                try device.sendFeature(frames[place.index].keys)
                                lastKey = now
                                let floor = oledTimeline != nil ? Self.oledIntervalWithKeys : Self.oledIntervalAlone
                                keyDue = now.addingTimeInterval(max(place.untilNext / currentSpeed(), floor))
                            } else {
                                keyDue = .distantFuture
                            }
                        }
                    }
                }
            } catch {
                if isCurrent(token) {
                    lock.lock(); self.token += 1; thread = nil; lock.unlock()
                    onError(error)
                }
                return
            }

            // Sleep until the earliest moment either stream is allowed to write again.
            let oledReady = oledTimeline != nil ? max(oledDue, lastKey.addingTimeInterval(gap)) : Date.distantFuture
            let keyReady = max(keyDue, lastOLED.addingTimeInterval(gap))
            let wait = min(oledReady, keyReady).timeIntervalSinceNow
            Thread.sleep(forTimeInterval: min(max(wait, 0.001), 0.25))
        }
    }
}

/// Start times of a looping animation's frames, to pick the frame for a position in the loop.
nonisolated private struct Timeline {
    let starts: [TimeInterval]
    let total: TimeInterval

    init(_ frames: [ApexPreparedAnimation.Frame]) {
        var t = 0.0
        var s: [TimeInterval] = []
        for f in frames { s.append(t); t += max(f.duration, 0.001) }
        starts = s
        total = t
    }

    /// The frame showing at `position` (seconds into the loop) and how long until the next one starts.
    func locate(_ position: TimeInterval) -> (index: Int, untilNext: TimeInterval) {
        let p = position.truncatingRemainder(dividingBy: total)
        var lo = 0, hi = starts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if starts[mid] <= p { lo = mid } else { hi = mid - 1 }
        }
        let end = lo + 1 < starts.count ? starts[lo + 1] : total
        return (lo, max(end - p, 0.001))
    }
}
