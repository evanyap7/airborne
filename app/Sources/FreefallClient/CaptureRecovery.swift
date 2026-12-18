import AppKit
import FreefallCore
import ScreenCaptureKit

/// When screen capture that ended on its own starts again: soon at first,
/// then further apart while it keeps failing (the display is asleep, say).
struct CaptureRecovery {
    static let gaps: [Double] = [0.5, 1, 2, 5, 10, 30]
    private var attempts = 0

    mutating func nextGap() -> Double {
        defer { attempts += 1 }
        return Self.gaps[min(attempts, Self.gaps.count - 1)]
    }

    mutating func reset() { attempts = 0 }
}

extension ScreenCapturer {
    /// How a running capture ended without `stop()`.
    enum Ending: Equatable {
        case byUser  // turned off in macOS's own sharing menu: it stays off
        case failed  // macOS ended it
        case silent  // no callback and no screenshot: it ended without a word
    }

    static func ending(_ error: Error) -> Ending {
        let e = error as NSError
        guard e.domain == SCStreamErrorDomain else { return .failed }
        let byUser = [SCStreamError.Code.userStopped, .userDeclined].map(\.rawValue)
        return byUser.contains(e.code) ? .byUser : .failed
    }

    /// The captured display is gone, or has another size or place: frames
    /// would be mapped with the old one.
    var displayChanged: Bool { displays().first { $0.id == fullDisplay.id } != fullDisplay }
}

/// macOS can end capture at any time: its recording service restarts when the
/// display wakes, for one. Listening and the brain go on, so without this every
/// request failed for want of a picture until the user reconnected.
extension ClientSession {
    /// `frames_held` while capture restarts. The brain waits, and acts on
    /// nothing it saw before.
    static let reconnecting = "reconnecting to the screen"
    static let sharingOff = "screen sharing was turned off; reconnect Airborne to share the screen again"

    func captureEnded(_ source: ScreenCapturer, _ why: ScreenCapturer.Ending) {
        guard capturer === source, !source.stopped else { return }
        source.stop()
        capturing = false
        events.log("capture ended: \(why)")
        guard why != .byUser else {
            sharingTurnedOff = true
            holdFrames(Self.sharingOff, since: clock.now())
            overlay?.model.showError("Screen sharing is off")
            events.error(ErrorEvent(code: "capture_stopped", message: "Screen sharing was turned off. Reconnect Airborne to share the screen again."))
            return
        }
        holdFrames(Self.reconnecting, since: clock.now())
        retryCapture()
    }

    /// Start again after the next gap, unless something starts it first.
    func retryCapture() {
        captureTry += 1
        let this = captureTry
        later(recovery.nextGap()) { [weak self] in
            guard let self, self.captureTry == this else { return }
            self.restartCapture()
        }
    }

    /// The display woke or changed, or the user asked for something: no
    /// reason to wait for the gap.
    func reviveCapture(_ why: String) {
        guard !capturing, capturer != nil, !sharingTurnedOff else { return }
        events.log("capture: starting again now (\(why))")
        recovery.reset()
        restartCapture()
    }

    private func restartCapture() {
        guard !capturing, !sharingTurnedOff else { return }  // `close` sets capturing: no more retries
        capturer?.stop()
        startCapture()
    }

    /// The user asked for something. Capture that is down starts now, and the
    /// overlay says what the wait is for.
    func wantScreen() {
        guard !capturing, capturer != nil else { return }
        overlay?.model.showError(sharingTurnedOff ? "Screen sharing is off" : "Reconnecting to your screen")
        reviveCapture("a new request")
    }

    /// How long after a wake the screen and the brain have to answer.
    static let wakeCheckDelay = 5.0

    /// The Mac or its display woke, or the screen was unlocked. Capture
    /// that ended starts now; then the brain is asked to answer and, a moment
    /// later, a picture taken since the wake must have come. A stream that
    /// runs with no pictures starts again; a brain that does not answer is
    /// treated as gone, and the app reconnects. Several notifications of one
    /// wake check once.
    func woke(_ why: String) {
        guard !stopped else { return }
        reviveCapture(why)
        wakeTry += 1
        let this = wakeTry, since = Date()
        events.log("\(why): checking the screen and the brain")
        connection.check(timeout: Self.wakeCheckDelay) { [weak self] ok in
            if ok { self?.events.log("after the wake: the brain answers") }
        }
        later(Self.wakeCheckDelay) { [weak self] in
            guard let self, self.wakeTry == this, !self.stopped else { return }
            self.checkScreen(since: since)
        }
    }

    private func checkScreen(since: Date) {
        // Not running (already starting again or off), or held on purpose
        // (a password field, a reconnect under way): nothing to check.
        guard capturing, let c = capturer, !c.stopped, framesHeld == nil, !sharingTurnedOff else { return }
        if let last = lastScreenFrameAt, last >= since {
            events.log("after the wake: the screen comes in")
            return
        }
        events.log("after the wake: no picture of the screen since the Mac woke; starting capture again")
        captureEnded(c, .silent)
    }

    func watchDisplays() {
        guard displayObservers.isEmpty else { return }
        let ws = NSWorkspace.shared.notificationCenter
        let woke: (Notification) -> Void = { [weak self] _ in self?.woke("the Mac woke") }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            displayObservers.append((ws, ws.addObserver(forName: name, object: nil, queue: .main, using: woke)))
        }
        let unlock = DistributedNotificationCenter.default()
        displayObservers.append((unlock, unlock.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil,
                                                            queue: .main, using: woke)))
        let app = NotificationCenter.default
        displayObservers.append((app, app.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil,
                                                      queue: .main) { [weak self] _ in self?.displaysChanged() }))
    }

    private func displaysChanged() {
        guard capturing, let c = capturer else { return reviveCapture("the displays changed") }
        c.queue.async { [weak self] in
            guard c.delivering, c.displayChanged else { return }
            DispatchQueue.main.async { self?.captureEnded(c, .failed) }
        }
    }

    func unwatchDisplays() {
        displayObservers.forEach { $0.0.removeObserver($0.1) }
        displayObservers.removeAll()
    }
}
