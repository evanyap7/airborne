import Foundation
import FreefallCore

/// Keeps VoiceStudio's voice loaded, so a reply never waits for a cold load
/// (VoiceWarmSchedule). While the voice is on and the engine is VoiceStudio,
/// it asks VoiceStudio whether it is open and, when it is, sends a tiny
/// warm-up line whose audio is dropped: no player, never a sound. It never
/// opens VoiceStudio: a closed one is only asked again on the next tick.
/// Turning the voice off, or picking another engine, stops the timer.
public final class VoiceWarmer: @unchecked Sendable {
    /// Runs `action` every `every` seconds until the returned cancel is called.
    public typealias Repeat = (_ every: TimeInterval, _ action: @escaping () -> Void) -> () -> Void

    let load: VoiceCheck.Load
    let now: () -> TimeInterval
    let repeating: Repeat
    /// One line per warm-up, for the client log.
    public var log: (String) -> Void = { _ in }

    private let lock = NSLock()
    private var _voice: String?
    private var rate = 0.5
    private var schedule = VoiceWarmSchedule()
    private var busy = false
    private var running = false
    private var generation = 0
    private var cancelTimer: (() -> Void)?
    private var pending: Task<Void, Never>?

    public init(load: @escaping VoiceCheck.Load = { try await URLSession.shared.data(for: $0) },
                now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                repeating: @escaping Repeat = VoiceWarmer.mainTimer) {
        self.load = load
        self.now = now
        self.repeating = repeating
    }

    /// A repeating timer on the main run loop.
    public static func mainTimer(_ every: TimeInterval, _ action: @escaping () -> Void) -> () -> Void {
        let t = Timer(timeInterval: every, repeats: true) { _ in action() }
        RunLoop.main.add(t, forMode: .common)
        return { t.invalidate() }
    }

    /// The voice kept warm; nil while there is nothing to warm.
    public var voice: String? { lock.withLock { _voice } }

    /// Settings > Voice changed.
    public func update(_ s: SpeechSettings) {
        let v = s.enabled && s.engine == .voicestudio ? (s.voice ?? SpeechSettings.voiceStudioDefaultVoice) : nil
        let changed: Bool = lock.withLock {
            rate = s.rate
            guard v != _voice else { return false }
            _voice = v
            schedule.reset()
            generation += 1
            busy = false
            pending?.cancel()
            pending = nil
            return true
        }
        if changed { restart() }
    }

    /// App start: warm now, then keep it warm.
    public func start() {
        lock.withLock { running = true }
        restart()
    }

    public func stop() {
        lock.withLock {
            running = false
            generation += 1
            busy = false
            pending?.cancel()
            pending = nil
        }
        restart()
    }

    /// VoiceStudio just spoke a line: it is loaded for another 5 minutes.
    public func used() {
        let t = now()
        lock.withLock { schedule.used(at: t) }
    }

    private func restart() {
        let (cancel, go) = lock.withLock { () -> ((() -> Void)?, Bool) in
            let c = cancelTimer
            cancelTimer = nil
            return (c, running && _voice != nil)
        }
        cancel?()
        guard go else { return }
        let c = repeating(VoiceWarmSchedule.tick) { [weak self] in self?.kick() }
        lock.withLock { cancelTimer = c }
        kick()
    }

    /// One tick at a time: while a warm-up is still out (a cold load takes
    /// about 30 s, past the next tick), `pending` stays that task, so turning
    /// the voice off cancels the request in flight.
    private func kick() {
        lock.withLock {
            guard pending == nil else { return }
            let gen = generation
            pending = Task { [weak self] in
                _ = await self?.tick()
                self?.finished(gen)
            }
        }
    }

    private func finished(_ gen: Int) {
        lock.withLock { if generation == gen { pending = nil } }
    }

    /// Sends a warm-up when one is due. False when not: off, too soon, one
    /// already out, or VoiceStudio is not open.
    @discardableResult
    public func tick() async -> Bool {
        let t = now()
        let claimed = lock.withLock { () -> (voice: String, rate: Double, gen: Int)? in
            guard let v = _voice, !busy, schedule.due(at: t) else { return nil }
            busy = true
            return (v, rate, generation)
        }
        guard let (voice, rate, gen) = claimed else { return false }
        defer { lock.withLock { if generation == gen { busy = false } } }

        var list = URLRequest(url: VoiceStudio.voicesURL)
        list.timeoutInterval = 2
        guard let (_, answer) = try? await load(list), Self.succeeded(answer) else { return false }

        let tts = OpenAISpeech.voiceStudio(voice: voice, rate: rate, sink: DiscardSink())
        var req = tts.request(for: VoiceCheck.sample)
        req.timeoutInterval = VoiceCheck.speechWait
        let sent = now()
        let current = lock.withLock { () -> Bool in
            guard generation == gen, !Task.isCancelled else { return false }
            schedule.used(at: sent)  // so a slow load is not sent twice
            return true
        }
        guard current else { return false }
        do {
            let (_, response) = try await load(req)  // the audio is dropped here
            if Self.succeeded(response) {
                log(String(format: "voice: VoiceStudio warmed in %.1f s", now() - sent))
            } else {
                log("voice: VoiceStudio warm-up refused (HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0))")
            }
        } catch {
            log("voice: VoiceStudio warm-up failed")
        }
        return true
    }

    static func succeeded(_ r: URLResponse) -> Bool {
        guard let http = r as? HTTPURLResponse else { return true }
        return (200..<300).contains(http.statusCode)
    }
}
