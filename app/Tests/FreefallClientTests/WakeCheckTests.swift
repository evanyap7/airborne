import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// After the Mac wakes, the app checks that the screen still comes in and
/// that the brain still answers, and recovers when either does not. Before,
/// a wake only restarted capture that had already ended: a stream that kept
/// running with no pictures, or a socket that sleep left dead, waited for
/// the user's next request to fail. No real capture, socket or sleep:
/// `beginCapture`, `later` and the ping are replaced.
@MainActor
@Suite struct WakeCheckTests {
    final class Box: @unchecked Sendable {
        var started: [ScreenCapturer] = []
        var waits: [Double] = []
        var due: [() -> Void] = []
        var states: [String?] = []
        var logs: [String] = []
    }

    func session() -> (ClientSession, Box) {
        let s = ClientSession(config: SessionConfig())
        let b = Box()
        s.beginCapture = { c in await MainActor.run { b.started.append(c) } }
        s.later = { gap, run in b.waits.append(gap); b.due.append(run) }
        s.events.log = { b.logs.append($0) }
        s.connection.sentTap = { e in
            if e.type == EventType.clientState { b.states.append(e.data["frames_held"]?.string) }
        }
        return (s, b)
    }

    func started(_ b: Box, _ n: Int) async {
        for _ in 0..<200 where b.started.count < n { try? await Task.sleep(nanoseconds: 5_000_000) }
        #expect(b.started.count == n)
    }

    @Test func noPictureSinceTheWakeStartsCaptureAgain() async {
        let (s, b) = session()
        s.startCapture()
        await started(b, 1)
        s.noteScreenFrame(at: Date(timeIntervalSinceNow: -60))  // the last picture is from before the sleep
        s.woke("the Mac woke")
        #expect(b.waits == [ClientSession.wakeCheckDelay])
        b.due[0]()
        #expect(b.started[0].stopped && !s.capturing)
        #expect(b.states.last == ClientSession.reconnecting)  // nothing from before the sleep is acted on
        #expect(b.logs.contains { $0.contains("no picture of the screen since the Mac woke") })
        b.due[1]()
        await started(b, 2)
        #expect(s.capturing)
    }

    @Test func picturesSinceTheWakeLeaveCaptureAsItIs() async {
        let (s, b) = session()
        s.startCapture()
        await started(b, 1)
        s.woke("the Mac woke")
        s.noteScreenFrame()
        b.due[0]()
        #expect(!b.started[0].stopped && s.capturing && b.waits.count == 1)
        #expect(b.logs.contains { $0.contains("the screen comes in") })
    }

    @Test func framesHeldForAReasonAreNotACaptureFailure() async {
        let (s, b) = session()
        s.startCapture()
        await started(b, 1)
        s.holdFrames("a password field is on screen", since: 0)
        s.woke("the Mac woke")
        b.due[0]()
        #expect(!b.started[0].stopped && b.waits.count == 1)
    }

    @Test func severalWakeNotificationsCheckOnce() async {
        let (s, b) = session()
        s.startCapture()
        await started(b, 1)
        s.noteScreenFrame(at: Date(timeIntervalSinceNow: -60))
        for why in ["the Mac woke", "the display woke", "the screen was unlocked"] { s.woke(why) }
        #expect(b.waits.count == 3)
        b.due[0]()
        b.due[1]()
        #expect(!b.started[0].stopped)  // out of date: a later wake checks
        b.due[2]()
        #expect(b.started[0].stopped)
    }

    // MARK: - The brain

    final class Pings: @unchecked Sendable {
        var sent = 0
        var answers: [(Error?) -> Void] = []
        var waits: [Double] = []
        var due: [() -> Void] = []
        var closed: [String] = []
    }

    func connection() -> (BrainConnection, Pings) {
        let c = BrainConnection(url: URL(string: "ws://127.0.0.1:9/v1/session")!)
        let p = Pings()
        c.task = c.session.webSocketTask(with: c.url)  // never resumed: nothing goes out
        c.ping = { answer in p.sent += 1; p.answers.append(answer) }
        c.later = { gap, run in p.waits.append(gap); p.due.append(run) }
        c.onClose = { p.closed.append($0) }
        return (c, p)
    }

    func closes(_ p: Pings, _ n: Int) async {
        for _ in 0..<200 where p.closed.count < n { try? await Task.sleep(nanoseconds: 5_000_000) }
        #expect(p.closed.count == n)
    }

    @Test func aBrainThatDoesNotAnswerIsTreatedAsGoneSoTheAppReconnects() async {
        let (c, p) = connection()
        var said: [Bool] = []
        c.check(timeout: 5) { said.append($0) }
        #expect(p.sent == 1 && p.waits == [5])
        p.due[0]()
        await closes(p, 1)
        #expect(p.closed == [BrainConnection.noAnswerAfterWake] && said == [false] && c.task == nil)
        p.answers[0](nil)  // a late answer changes nothing
        try? await Task.sleep(nanoseconds: 20_000_000)
        #expect(said == [false] && p.closed.count == 1)
    }

    @Test func aBrainThatAnswersKeepsItsConnection() async {
        let (c, p) = connection()
        var said: [Bool] = []
        c.check(timeout: 5) { said.append($0) }
        p.answers[0](nil)
        for _ in 0..<200 where said.isEmpty { try? await Task.sleep(nanoseconds: 5_000_000) }
        p.due[0]()
        try? await Task.sleep(nanoseconds: 20_000_000)
        #expect(said == [true] && p.closed.isEmpty && c.task != nil)
    }

    @Test func aFailedPingClosesAtOnce() async {
        let (c, p) = connection()
        c.check(timeout: 5)
        p.answers[0](URLError(.networkConnectionLost))
        await closes(p, 1)
        #expect(p.closed.first?.hasPrefix(BrainConnection.noAnswerAfterWake) == true)
    }

    @Test func noConnectionHasNothingToCheck() {
        let c = BrainConnection(url: URL(string: "ws://127.0.0.1:9/v1/session")!)
        var pinged = false
        c.ping = { _ in pinged = true }
        var said: [Bool] = []
        c.check(timeout: 5) { said.append($0) }
        #expect(!pinged && said == [false])
    }
}
