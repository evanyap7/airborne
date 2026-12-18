import Foundation

/// When to warm VoiceStudio's voice. VoiceStudio unloads a voice after about
/// 5 idle minutes, and the next line then waits about 30 s for it to load:
/// past the 10 s a reply waits, so the Mac voice would say it. A warm-up
/// (or a spoken line) every `every` seconds keeps it loaded; a timer checks
/// every `tick` seconds.
public struct VoiceWarmSchedule: Equatable, Sendable {
    public static let every: TimeInterval = 240
    public static let tick: TimeInterval = 30

    /// The last warm-up or spoken line; nil = never (warm at once).
    public private(set) var lastUse: TimeInterval?

    public init() {}

    public func due(at now: TimeInterval) -> Bool {
        guard let lastUse else { return true }
        return now - lastUse >= Self.every
    }

    public mutating func used(at now: TimeInterval) { lastUse = now }
    /// Another voice, or the voice turned back on: warm at once.
    public mutating func reset() { lastUse = nil }
}
