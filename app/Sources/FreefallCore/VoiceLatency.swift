import Foundation

/// How long a spoken reply takes to start: from the reply line arriving to
/// its first audio. The goal is a first spoken reply within 1 s in 9 of 10
/// tries; each line's time is logged with the count over the last 10, so the
/// owner can check it in the log (`voice: first audio ...`).
/// Lines arrive on the main thread and engines report from their own, so
/// everything is behind one lock.
public final class VoiceLatency: @unchecked Sendable {
    public static let goal: TimeInterval = 1
    public static let window = 10
    /// Lines waiting for their first audio; more than this are not kept.
    static let maxWaiting = 20

    let now: () -> TimeInterval
    private let lock = NSLock()
    private var waiting: [(line: String, at: TimeInterval)] = []
    private var _recent: [TimeInterval] = []

    public init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now
    }

    /// The last `window` times, oldest first.
    public var recent: [TimeInterval] { lock.withLock { _recent } }
    /// How many of `recent` met the goal.
    public var withinGoal: Int { recent.filter { $0 <= Self.goal }.count }

    /// A line was handed to the voice.
    public func arrived(_ line: String) {
        let t = now()
        lock.withLock {
            waiting.append((line, t))
            if waiting.count > Self.maxWaiting { waiting.removeFirst(waiting.count - Self.maxWaiting) }
        }
    }

    /// The first audio of `line` started: seconds since it arrived, or nil
    /// when it was not waiting. Lines that arrived before it and are still
    /// waiting never made a sound, so they are dropped.
    public func started(_ line: String) -> TimeInterval? {
        let t = now()
        return lock.withLock {
            guard let i = waiting.firstIndex(where: { $0.line == line }) else { return nil }
            let seconds = t - waiting[i].at
            waiting.removeFirst(i + 1)
            _recent.append(seconds)
            if _recent.count > Self.window { _recent.removeFirst(_recent.count - Self.window) }
            return seconds
        }
    }

    /// The user talked over the voice: lines still waiting will not play.
    public func cancel() { lock.withLock { waiting.removeAll() } }

    /// One log line for a line that took `seconds` on `engine`.
    public func report(_ seconds: TimeInterval, engine: String) -> String {
        let r = recent
        return String(format: "voice: first audio %.2f s after the reply (%@); %d of the last %d within %g s",
                      seconds, engine, r.filter { $0 <= Self.goal }.count, r.count, Self.goal)
    }
}
