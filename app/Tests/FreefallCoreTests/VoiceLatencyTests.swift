import Foundation
import Testing
@testable import FreefallCore

/// Time from a reply line arriving to its first audio, against the goal of
/// a first spoken reply within 1 s in 9 of 10 tries. A fake clock: no waiting.
struct VoiceLatencyTests {
    final class Clock { var t: TimeInterval = 100 }

    @Test func timesEachLineFromArrivalToItsFirstAudio() throws {
        let c = Clock()
        let l = VoiceLatency(now: { c.t })
        l.arrived("Done.")
        c.t += 0.42
        let s = try #require(l.started("Done."))
        #expect(abs(s - 0.42) < 1e-9)
        #expect(l.started("Done.") == nil)  // a line is timed once
    }

    @Test func aLineThatNeverPlayedIsDroppedNotMatchedLater() throws {
        let c = Clock()
        let l = VoiceLatency(now: { c.t })
        l.arrived("silent line")
        c.t += 1
        l.arrived("Next.")
        c.t += 0.3
        // The first line made no sound; the next line's audio is timed from its own arrival.
        let s = try #require(l.started("Next."))
        #expect(abs(s - 0.3) < 1e-9)
        #expect(l.started("silent line") == nil)
    }

    @Test func bargeInForgetsTheLinesStillWaiting() {
        let c = Clock()
        let l = VoiceLatency(now: { c.t })
        l.arrived("Talked over.")
        l.cancel()
        c.t += 5
        #expect(l.started("Talked over.") == nil)
    }

    @Test func theReportCountsTheLastTenAgainstTheGoal() {
        let c = Clock()
        let l = VoiceLatency(now: { c.t })
        for i in 0..<12 {
            l.arrived("line \(i)")
            c.t += i == 3 ? 2.5 : 0.4  // one slow line among the last ten
            _ = l.started("line \(i)")
        }
        #expect(l.recent.count == VoiceLatency.window)
        #expect(l.withinGoal == 9)
        #expect(l.report(0.4, engine: "voicestudio")
                == "voice: first audio 0.40 s after the reply (voicestudio); 9 of the last 10 within 1 s")
    }
}
