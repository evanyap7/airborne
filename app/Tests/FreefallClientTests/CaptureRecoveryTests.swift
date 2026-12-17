import CoreVideo
import Foundation
import ScreenCaptureKit
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// macOS can end screen capture on its own (its recording service restarts
/// when the display wakes), with or without an error. Push to talk kept
/// working, so every request failed without a picture until a reconnect.
/// Capture now starts again by itself. No real capture or permission prompt:
/// `beginCapture` and `later` are replaced.
@MainActor
@Suite struct CaptureRecoveryTests {
    final class Box: @unchecked Sendable {
        var started: [ScreenCapturer] = []
        var waits: [Double] = []
        var due: [() -> Void] = []
        var states: [String?] = []
        var errors: [ErrorEvent] = []
    }

    func session() -> (ClientSession, Box) {
        let s = ClientSession(config: SessionConfig())
        let b = Box()
        s.beginCapture = { c in await MainActor.run { b.started.append(c) } }
        s.later = { gap, run in b.waits.append(gap); b.due.append(run) }
        s.events.error = { b.errors.append($0) }
        s.connection.sentTap = { e in
            if e.type == EventType.clientState { b.states.append(e.data["frames_held"]?.string) }
        }
        return (s, b)
    }

    /// Wait for the start task of the newest capturer.
    func started(_ b: Box, _ n: Int) async {
        for _ in 0..<200 where b.started.count < n { try? await Task.sleep(nanoseconds: 5_000_000) }
        #expect(b.started.count == n)
    }

    @Test func gapsGrowAndAFrameResetsThem() {
        var r = CaptureRecovery()
        #expect((0..<8).map { _ in r.nextGap() } == [0.5, 1, 2, 5, 10, 30, 30, 30])
        r.reset()
        #expect(r.nextGap() == 0.5)
    }

    @Test func captureThatEndsStartsAgainAndTheBrainIsTold() async {
        let (s, b) = session()
        s.startCapture()
        await started(b, 1)
        let first = b.started[0]
        s.lastFrameSeq = 41
        s.captureEnded(first, .failed)
        #expect(first.stopped && !s.capturing)
        #expect(b.states.last == ClientSession.reconnecting)  // no old picture is acted on meanwhile
        #expect(b.waits == [0.5])
        b.due[0]()
        await started(b, 2)
        #expect(b.started[1] !== first && b.started[1].seq == 41)  // frame numbers keep rising
        #expect(s.capturing)
    }

    @Test func aFailedRestartTriesAgainLater() async {
        let (s, b) = session()
        s.startCapture()
        await started(b, 1)
        s.captureEnded(b.started[0], .failed)
        b.due[0]()
        await started(b, 2)
        s.captureStartFailed(b.started[1], error: NSError(domain: "com.apple.ScreenCaptureKit", code: -3815), permitted: true)
        #expect(b.waits == [0.5, 1])
        // Without permission, or with no app to share, trying again cannot help.
        b.due[1]()
        await started(b, 3)
        s.captureStartFailed(b.started[2], error: NSError(domain: "Other", code: 1), permitted: false)
        #expect(b.waits.count == 2)
    }

    @Test func aLateEndOfAReplacedOrClosedCaptureIsIgnored() async {
        let (s, b) = session()
        s.startCapture()
        await started(b, 1)
        s.captureEnded(b.started[0], .failed)
        s.captureEnded(b.started[0], .silent)
        #expect(b.waits == [0.5])
        s.close()
        b.due[0]()
        try? await Task.sleep(nanoseconds: 30_000_000)
        #expect(b.started.count == 1)
    }

    @Test func sharingTheUserTurnedOffStaysOff() async {
        let (s, b) = session()
        s.startCapture()
        await started(b, 1)
        s.captureEnded(b.started[0], .byUser)
        #expect(b.waits.isEmpty)
        #expect(b.states.last == ClientSession.sharingOff)
        #expect(b.errors.last?.code == "capture_stopped")
        s.reviveCapture("the display woke")
        s.sendText("open Mail")
        try? await Task.sleep(nanoseconds: 30_000_000)
        #expect(b.started.count == 1)
    }

    @Test func wakingOrANewRequestDoesNotWaitForTheGap() async {
        let (s, b) = session()
        s.startCapture()
        await started(b, 1)
        s.reviveCapture("the display woke")  // capture runs: nothing to do
        s.captureEnded(b.started[0], .failed)
        s.sendText("open Mail")
        await started(b, 2)
        b.due[0]()  // the retry that was waiting is out of date
        try? await Task.sleep(nanoseconds: 30_000_000)
        #expect(b.started.count == 2)
        s.captureEnded(b.started[1], .failed)
        s.beginTalk()  // so the picture is back by the time the user finished speaking
        await started(b, 3)
    }

    @Test func theErrorSaysWhoEndedIt() {
        let scerr = { (code: Int) in NSError(domain: SCStreamErrorDomain, code: code) }
        #expect(ScreenCapturer.ending(scerr(-3817)) == .byUser)
        #expect(ScreenCapturer.ending(scerr(-3801)) == .byUser)
        #expect(ScreenCapturer.ending(scerr(-3821)) == .failed)
        #expect(ScreenCapturer.ending(NSError(domain: "Other", code: -3817)) == .failed)
    }

    @Test func aSilentStreamWhoseScreenshotsFailHasEnded() throws {
        let quiet = QuietStreamTests()
        let (c, box) = try quiet.capturer(quiet: 5, answer: false)
        var ended: [ScreenCapturer.Ending] = []
        c.onEnded = { ended.append($0) }
        c.quietTick()  // asks for a screenshot first
        #expect(box.asked == 1 && ended.isEmpty)
        c.quietTick()  // still no answer, and no callback for 5 s
        c.quietTick()
        #expect(ended == [.silent])  // said once
    }

    @Test func aQuietScreenWhoseScreenshotsWorkHasNotEnded() throws {
        let quiet = QuietStreamTests()
        let (c, _) = try quiet.capturer(quiet: 5)
        var ended: [ScreenCapturer.Ending] = []
        c.onEnded = { ended.append($0) }
        for _ in 0..<3 { c.quietTick(); quiet.drain(c) }
        #expect(ended.isEmpty)
    }

    @Test func aChangedDisplayNeedsANewCapture() throws {
        let (c, _) = try QuietStreamTests().capturer(quiet: 0)
        c.displays = { [SecureFieldMaskTests.area] }
        #expect(!c.displayChanged)
        c.displays = { [] }
        #expect(c.displayChanged)
    }
}
