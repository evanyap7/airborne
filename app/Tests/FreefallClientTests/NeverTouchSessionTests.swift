import AppKit
import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// A never-touch app's buttons and fields are never read or sent: not in the
/// element table, not in an ax.query answer, not as the focused element in
/// client.state. The app found is this test process, named as the bank app
/// by a fake lookup; no other app is read.
@Suite struct NeverTouchSessionTests {
    final class Box<T>: @unchecked Sendable { var value: T; init(_ v: T) { value = v } }
    static let map = RealClickFallbackTests.map
    static let list = NeverTouch(["com.example.bank"])

    func session(_ list: NeverTouch = list) -> (ClientSession, Box<[Envelope]>, Box<Int>) {
        var cfg = SessionConfig()
        cfg.mode = .dryRun
        cfg.captureEnabled = false
        cfg.inputTap = false
        cfg.frontElements = true  // the whole screen, no app chosen: the app in front is listed
        cfg.capture.neverTouch = list
        let s = ClientSession(config: cfg)
        let sent = Box<[Envelope]>([]), reads = Box(0)
        s.connection.sentTap = { sent.value.append($0) }
        s.axTrusted = { true }
        s.axApp = { _, _ in NSRunningApplication.current }
        s.executor.appInfo = { _ in ("com.example.Bank", "Bank") }
        s.readTable = { _, _, _ in
            reads.value += 1
            return ([], false)
        }
        return (s, sent, reads)
    }

    @Test func theSessionAndBothExecutorsGetTheList() {
        let (s, _, _) = session()
        #expect(s.executor.neverTouch == Self.list && s.simulation.neverTouch == Self.list)
        #expect(s.configCapture().neverTouch == Self.list)
    }

    @Test func theElementsOfANeverTouchAppAreNeverRead() {
        let (s, _, reads) = session()
        s.refreshElements(seq: 1, mapping: Self.map)
        s.axWork.sync {}
        #expect(reads.value == 0)
        #expect(s.readableApp(nil, nil) == nil)
    }

    @Test func theElementsOfAnotherAppAreReadAsBefore() {
        let (s, _, reads) = session(NeverTouch(["com.example.vault"]))
        s.refreshElements(seq: 1, mapping: Self.map)
        s.axWork.sync {}
        #expect(reads.value == 1)
        #expect(s.readableApp(nil, nil) == NSRunningApplication.current)
    }

    @Test @MainActor func theFocusedElementOfANeverTouchAppIsNeverRead() async {
        let (s, sent, _) = session()
        let asked = Box<[NSRunningApplication?]>([])
        s.readFocus = { app in
            asked.value.append(app)
            return app == nil ? nil : ("AXTextField", "Account number", "")
        }
        s.publishState()
        for _ in 0..<200 where asked.value.isEmpty || s.readingFocus { try? await Task.sleep(nanoseconds: 5_000_000) }
        s.publishState(force: true)
        #expect(asked.value.allSatisfy { $0 == nil } && !asked.value.isEmpty)
        let states = sent.value.filter { $0.type == EventType.clientState }.compactMap { try? $0.payload(ClientState.self) }
        #expect(!states.isEmpty && states.allSatisfy { $0.ax_focus == nil })
    }

    @Test @MainActor func anAXQueryAboutANeverTouchAppAnswersWithNothing() async {
        let (s, sent, _) = session()
        s.answerAX(AXQuery(query_id: "q1", app: "Bank"))
        for _ in 0..<200 where !sent.value.contains(where: { $0.type == EventType.axResult }) {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        let result = sent.value.first { $0.type == EventType.axResult }.flatMap { try? $0.payload(AXResult.self) }
        #expect(result?.app == nil && result?.elements.isEmpty == true)
    }

    /// The focus read again after a click settles is not read either.
    @Test @MainActor func theSettledFocusOfANeverTouchAppIsNeverRead() async {
        let (s, _, _) = session()
        let asked = Box<[NSRunningApplication?]>([]), waiting = Box<[() -> Void]>([])
        s.readFocus = { app in
            asked.value.append(app)
            return nil
        }
        s.later = { _, run in waiting.value.append(run) }
        let cmd = WireCommand(cmdID: "c_1", line: "click 10 10")
        s.inFlight = cmd
        s.finish(cmd, ExecOutcome(ok: true, via: "dry-run", postedAt: 0))
        #expect(waiting.value.count == 1)
        waiting.value.forEach { $0() }
        for _ in 0..<200 where asked.value.isEmpty { try? await Task.sleep(nanoseconds: 5_000_000) }
        #expect(!asked.value.isEmpty)
        #expect(asked.value.allSatisfy { $0 == nil }, "\(asked.value)")
    }
}
