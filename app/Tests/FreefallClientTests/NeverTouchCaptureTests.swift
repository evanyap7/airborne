import CoreVideo
import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// Never-touch apps stay out of every frame, also when one starts after the
/// capture filter was built: frames are dropped until a new filter leaves it
/// out. Synthetic frames, processes and a fake filter switch: no real
/// capture, display, window or permission is used.
@Suite struct NeverTouchCaptureTests {
    typealias Box = DisplayMoveTests.Box
    static let first = DisplayMoveTests.first
    static let list = NeverTouch(["com.example.bank"])

    final class Running: @unchecked Sendable {
        var pids: Set<pid_t> = [201]
        var asked = 0
        /// The processes with a window on screen now.
        var shown: Set<pid_t> = [201, 305]
    }

    func screen(_ list: NeverTouch = list, running: Running) -> (ScreenCapturer, Box) {
        let box = Box()
        var options = CaptureOptions()
        options.mode = .screen
        options.neverTouch = list
        let c = ScreenCapturer(options: options, clock: SessionClock()) { box.frames.append($0) }
        c.display = Self.first
        c.fullDisplay = Self.first
        c.secureFields = { _ in .mask([]) }
        c.onError = { box.errors.append($0) }
        c.listedPIDs = {
            running.asked += 1
            return running.pids
        }
        c.onScreenOwners = { running.shown }
        c.neverTouchHidden = [201]  // what the filter on the stream leaves out
        c.retargetScreen = { dest, done in
            box.requests.append(dest)
            box.pending = done
        }
        return (c, box)
    }

    func frame(_ c: ScreenCapturer) throws { try DisplayMoveTests().frame(c) }
    func drain(_ c: ScreenCapturer) { c.queue.sync {} }

    @Test func aListedAppStartedAfterTheFilterWasBuiltHoldsFramesUntilANewFilterLeavesItOut() throws {
        let running = Running()
        let (c, box) = screen(running: running)
        try frame(c)
        #expect(box.frames.count == 1 && box.requests.isEmpty)

        running.pids = [201, 305]  // the bank app started
        try frame(c)
        #expect(box.frames.count == 1)  // dropped: the filter does not leave it out yet
        #expect(box.requests == [1])  // the filter is set again, on the same display
        try frame(c)
        #expect(box.frames.count == 1 && box.requests == [1])  // still dropped, asked once

        let done = try #require(box.pending)
        done(ScreenCapturer.DisplayMove(full: Self.first, area: Self.first, filter: nil, hidden: [201, 305]))
        drain(c)
        try frame(c)
        #expect(box.frames.count == 2 && c.neverTouchHidden == [201, 305])

        running.pids = [305]  // one quit: nothing new to leave out
        try frame(c)
        #expect(box.frames.count == 3 && box.requests == [1])
    }

    /// A just-started app can be missing from the shareable content when the
    /// new filter is built (its window is not there yet): the filter cannot
    /// leave it out, so frames stay held while its window shows, and the
    /// filter is set again until one leaves it out.
    @Test func aListedAppTheNewFilterCouldNotLeaveOutKeepsFramesHeld() throws {
        let running = Running()
        let (c, box) = screen(running: running)
        running.pids = [201, 305]
        try frame(c)
        #expect(box.frames.isEmpty && box.requests == [1])

        let done = try #require(box.pending)
        done(ScreenCapturer.DisplayMove(full: Self.first, area: Self.first, filter: nil, hidden: [201]))
        drain(c)
        try frame(c)
        try frame(c)
        #expect(box.frames.isEmpty)  // its window still shows unfiltered
        #expect(box.requests == [1, 1])  // set again, once a second at most

        let again = try #require(box.pending)
        again(ScreenCapturer.DisplayMove(full: Self.first, area: Self.first, filter: nil, hidden: [201, 305]))
        drain(c)
        try frame(c)
        #expect(box.frames.count == 1 && box.requests == [1, 1])
    }

    /// A listed app with no window on screen shows nothing to leave out: frames
    /// go on (none are held for an app that only runs), until a window shows.
    @Test func aListedAppWithNoWindowOnScreenHoldsNoFrames() throws {
        let running = Running()
        let (c, box) = screen(running: running)
        running.pids = [201, 305]
        running.shown = [201]
        try frame(c)
        #expect(box.frames.count == 1 && box.requests.isEmpty)

        running.shown = [201, 305]  // its window opened
        try frame(c)
        #expect(box.frames.count == 1 && box.requests == [1])
    }

    @Test func aFailedNewFilterKeepsDroppingFrames() throws {
        let running = Running()
        let (c, box) = screen(running: running)
        running.pids = [201, 305]
        try frame(c)
        let done = try #require(box.pending)
        done(nil)
        drain(c)
        try frame(c)
        try frame(c)
        #expect(box.frames.isEmpty)
        #expect(box.requests == [1, 1])  // tried again
    }

    @Test func withAnEmptyListNothingIsChecked() throws {
        let running = Running()
        running.pids = [201, 305]
        let (c, box) = screen(NeverTouch(), running: running)
        try frame(c)
        try frame(c)
        #expect(box.frames.count == 2 && box.requests.isEmpty && running.asked == 0)
    }

    /// Private mode shares one app and nothing else, so no other app can show;
    /// sharing an app on the list is refused outright.
    @Test func privateModeNeverSharesAnAppOnTheList() {
        var options = CaptureOptions()
        options.mode = .app
        options.targetApp = "Bank"
        options.neverTouch = Self.list
        let why = ScreenCapturer.neverTouchTarget(options, bundleID: "com.example.Bank", name: "Bank")
        #expect(why?.contains("Bank") == true && why?.contains("never-touch list") == true)
        #expect(ScreenCapturer.neverTouchTarget(options, bundleID: "com.apple.Notes", name: "Notes") == nil)
        options.mode = .screen  // the whole screen leaves it out instead
        #expect(ScreenCapturer.neverTouchTarget(options, bundleID: "com.example.Bank", name: "Bank") == nil)
    }

    /// The session tells the person without naming the app, and does not retry.
    @MainActor
    @Test func aRefusedSharedAppIsReportedWithoutItsNameAndNotRetried() {
        var config = SessionConfig()
        config.captureMode = .app
        config.targetApp = "Bank"
        config.capture.neverTouch = Self.list
        let session = ClientSession(config: config)
        #expect(session.configCapture().neverTouch == Self.list)
        let source = ScreenCapturer(options: session.configCapture(), clock: session.clock) { _ in }
        session.capturer = source
        session.capturing = true
        var errors: [String] = []
        var logs: [String] = []
        var retried = false
        session.events.error = { errors.append($0.message) }
        session.events.log = { logs.append($0) }
        session.later = { _, _ in retried = true }
        let refused = NSError(domain: "Freefall", code: 4, userInfo: [NSLocalizedDescriptionKey: "Bank is on your never-touch list"])
        session.captureStartFailed(source, error: refused, permitted: true)
        #expect(errors == ["The shared app is on your never-touch list"])
        #expect(!logs.joined().contains("Bank") && !retried && !session.capturing)
    }

    /// The password-field scan never walks a never-touch app in front.
    @Test func thePasswordScanSkipsANeverTouchAppInFront() throws {
        #expect(ScreenCapturer.screenScope(front: (201, "com.example.Bank"), neverTouch: Self.list) == .screen(front: nil))
        #expect(ScreenCapturer.screenScope(front: (202, "com.apple.Notes"), neverTouch: Self.list) == .screen(front: 202))
        #expect(ScreenCapturer.screenScope(front: nil, neverTouch: Self.list) == .screen(front: nil))
        let running = Running()
        let (c, box) = screen(running: running)
        var scopes: [SecureFieldMask.Scope] = []
        c.secureFields = { scopes.append($0); return .mask([]) }
        c.frontProcess = { (201, "com.example.bank") }
        try frame(c)
        #expect(box.frames.count == 1 && scopes == [.screen(front: nil)])
    }
}
