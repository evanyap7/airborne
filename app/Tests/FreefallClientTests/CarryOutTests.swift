import ApplicationServices
import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// What keeps a plain request from being carried out: a focus report the
/// brain dropped as too early, a "Reply" it could not tell from a send, an app
/// that opened behind the one in front, and a screen nobody was looking at.
@Suite struct CarryOutTests {
    final class Box<T> { var value: T; init(_ v: T) { value = v } }

    // MARK: Focus, read again once a click has settled

    func session() -> (ClientSession, Box<[Envelope]>, Box<[() -> Void]>) {
        var cfg = SessionConfig()
        cfg.mode = .dryRun
        cfg.captureEnabled = false
        cfg.inputTap = false
        let s = ClientSession(config: cfg)
        let sent = Box<[Envelope]>([]), waiting = Box<[() -> Void]>([])
        s.connection.sentTap = { sent.value.append($0) }
        s.axTrusted = { true }
        s.later = { gap, run in
            #expect(gap > 1.2 && gap < 2)  // the brain trusts no report under 1.2 s after a click, and waits 2.5 s
            waiting.value.append(run)
        }
        return (s, sent, waiting)
    }

    func run(_ s: ClientSession, _ id: String) {
        let cmd = WireCommand(cmdID: id, line: "click 10 10")
        s.inFlight = cmd
        s.finish(cmd, ExecOutcome(ok: true, via: "dry-run", postedAt: 0))
    }

    func states(_ sent: Box<[Envelope]>) -> [ClientState] {
        sent.value.filter { $0.type == EventType.clientState }.compactMap { try? $0.payload(ClientState.self) }
    }

    func settle(_ done: () -> Bool) async {
        for _ in 0..<200 where !done() { await MainActor.run {}; try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    @Test @MainActor func theFieldAClickLandedInIsReportedAgainOnceSettled() async {
        let (s, sent, waiting) = session()
        s.readFocus = { _ in ("AXTextField", "Search", "") }
        run(s, "c_1")
        // The timer's own report names the field, but too early for the brain.
        s.publishState()
        await settle { s.lastFocus != nil }
        s.publishState()
        let before = states(sent).count
        s.publishState()
        #expect(states(sent).count == before)  // unchanged: the timer says nothing more
        #expect(waiting.value.count == 1)
        waiting.value[0]()
        await settle { states(sent).count > before }
        let last = states(sent).last
        #expect(states(sent).count == before + 1)
        #expect(last?.ax_focus?.role == "AXTextField" && last?.ax_focus?.after_cmd == "c_1")
    }

    @Test @MainActor func aReadForAnEarlierCommandIsNotSent() async {
        let (s, sent, waiting) = session()
        let reads = Box(0)
        s.readFocus = { _ in reads.value += 1; return ("AXTextField", "Search", "") }
        run(s, "c_1")
        run(s, "c_2")
        #expect(waiting.value.count == 2)
        let before = states(sent).count
        waiting.value[0]()
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(reads.value == 0 && states(sent).count == before)
    }

    // MARK: Nothing written in the window

    typealias Read<T> = SecureFieldMask.AXRead<T>

    /// Window 1 and what is under it: role, subrole, value, children.
    final class Page: @unchecked Sendable {
        var role: [Int: Read<String>] = [1: .value("AXWindow")]
        var subrole: [Int: Read<String>] = [:]
        var value: [Int: Read<String>] = [:]
        var kids: [Int: Read<[Int]>] = [:]
        var clock = 0.0, tick = 0.0

        func add(_ id: Int, _ r: String, in parent: Int = 1, subrole sr: String = "", value v: Read<String> = .absent) {
            role[id] = .value(r)
            subrole[id] = .value(sr)
            value[id] = v
            if case .value(let k)? = kids[parent] { kids[parent] = .value(k + [id]) } else { kids[parent] = .value([id]) }
        }

        func check(maxNodes: Int = 100) -> Bool? {
            WrittenCheck.nothingWritten(
                in: 1, role: { self.role[$0] ?? .absent }, subrole: { self.subrole[$0] ?? .absent },
                value: { self.value[$0] ?? .absent }, children: { self.kids[$0] ?? .absent },
                now: { self.clock += self.tick; return self.clock }, maxNodes: maxNodes, limit: 1)
        }
    }

    @Test func anEmptyReplyBoxIsNothingWritten() {
        let p = Page()
        p.add(2, "AXWebArea")
        p.add(3, "AXTextArea", in: 2, value: .value(" \n"))
        p.add(4, "AXButton", in: 2)
        #expect(p.check() == true)
    }

    @Test func textInABoxOrAPasswordFieldIsSomethingWritten() {
        for (role, subrole, value) in [("AXTextArea", "", "thanks, see you"), ("AXTextField", "", "sam"), ("AXComboBox", "", "a@example.com"),
                                       ("AXTextField", "AXSecureTextField", ""), ("AXSecureTextField", "", "")] {
            let p = Page()
            p.add(2, "AXWebArea")
            p.add(3, "AXGroup", in: 2)
            p.add(4, role, in: 3, subrole: subrole, value: .value(value))
            #expect(p.check() == false, "\(role) \(subrole)")
        }
    }

    @Test func theAddressBarAndSearchBoxesDoNotCount() {
        let p = Page()
        p.add(2, "AXToolbar")
        p.add(3, "AXTextField", in: 2, value: .value("mail.example.com"))
        p.add(4, "AXWebArea")
        p.add(5, "AXTextField", in: 4, subrole: "AXSearchField", value: .value("invoice"))
        #expect(p.check() == true)
        // A page's own toolbar is part of the page.
        p.add(6, "AXToolbar", in: 4)
        p.add(7, "AXTextField", in: 6, value: .value("half a reply"))
        #expect(p.check() == false)
    }

    @Test func whatCannotBeReadIsUnknownNotEmpty() {
        let failed = Page()
        failed.add(2, "AXTextArea", value: .failed(.cannotComplete))
        #expect(failed.check() == nil)
        let noRole = Page()
        noRole.add(2, "AXGroup")
        noRole.role[2] = .failed(.cannotComplete)
        #expect(noRole.check() == nil)
        let noKids = Page()
        noKids.kids[1] = .failed(.cannotComplete)
        #expect(noKids.check() == nil)
        let big = Page()
        for i in 2..<40 { big.add(i, "AXGroup") }
        #expect(big.check(maxNodes: 10) == nil)
        let slow = Page()
        for i in 2..<40 { slow.add(i, "AXGroup") }
        slow.tick = 0.1
        #expect(slow.check() == nil)
    }

    @Test func onlyAReplyOrSignInButtonIsLookedInto() {
        for name in ["Reply", "Reply all", "2 replies. Reply", "Log in", "Log-in", "Sign in", "SIGN IN"] {
            #expect(WrittenCheck.opensAForm(name), "\(name)")
        }
        for name in ["Send", "Delete", "Pay", "", "Search"] { #expect(!WrittenCheck.opensAForm(name), "\(name)") }
    }

    @Test func theAnswerCarriesOnlyYesOrNo() throws {
        let r = AXResult(queryID: "ax_1", app: nil, elements: [], at: [1, 2], blank: true)
        let text = String(decoding: try JSONEncoder().encode(r), as: UTF8.self)
        #expect(text.contains("\"blank\":true"))
        let none = String(decoding: try JSONEncoder().encode(AXResult(queryID: "ax_1", app: nil, elements: [])), as: UTF8.self)
        #expect(!none.contains("blank"))
    }

    // MARK: An opened app comes to the front

    func opener(_ mode: InputMode = .background, target: String? = nil) -> (Executor, Box<[Bool]>) {
        let e = Executor(mode: mode, targetApp: target)
        let front = Box<[Bool]>([])
        e.resolveOpen = { name in
            name == "downloads" ? .folder(path: "/Homes/me/Downloads") : .app(path: "/Applications/\(name).app")
        }
        e.performOpen = { _, activate in front.value.append(activate); return nil }
        return (e, front)
    }

    @Test func aBackgroundOpenThatStaysBehindIsNotReportedAsDone() {
        let (e, front) = opener()
        e.broughtForward = { _ in false }
        let out = e.execute(.open(target: "Notes"), mapping: nil)
        #expect(!out.ok && out.error == "open_behind" && front.value == [true])
        e.broughtForward = { path in path == "/Applications/Notes.app" }
        #expect(e.execute(.open(target: "Notes"), mapping: nil).ok)
    }

    @Test func aSharedAppIsStillOpenedWithoutTakingTheFront() {
        let (e, front) = opener(target: "Notes")
        e.broughtForward = { _ in false }
        #expect(e.execute(.open(target: "Notes"), mapping: nil).ok && front.value == [false])
    }

    @Test func comingForwardIsWaitedForAndAskedForOnceMore() {
        let front = Box<pid_t>(1), raised = Box(0)
        // It comes by itself.
        #expect(Executor.comesForward(pid: { 7 }, front: { 7 }, raise: { _ in raised.value += 1 }, wait: 0.2))
        #expect(raised.value == 0)
        // It comes when asked again.
        #expect(Executor.comesForward(pid: { 7 }, front: { front.value }, raise: { front.value = $0; raised.value += 1 }, wait: 0.2))
        #expect(raised.value == 1)
        // It never comes, or never runs.
        #expect(!Executor.comesForward(pid: { 7 }, front: { 1 }, raise: { _ in raised.value += 1 }, wait: 0.1))
        #expect(raised.value == 2)
        #expect(!Executor.comesForward(pid: { nil }, front: { 1 }, raise: { _ in raised.value += 1 }, wait: 0.1))
        #expect(raised.value == 2)
    }

    // MARK: The picture follows the front window to another display

    static let left = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1920, heightPt: 1080, scale: 1)
    static let right = DisplayGeometry(id: 2, x: 1920, y: 161, widthPt: 1512, heightPt: 982, scale: 2)

    @Test func theDisplayHoldingMostOfAWindowIsItsDisplay() {
        let all = [Self.left, Self.right]
        #expect(Displays.holding((x: 2000, y: 200, w: 800, h: 600), among: all) == 2)
        #expect(Displays.holding((x: 1700, y: 200, w: 800, h: 600), among: all) == 2)
        #expect(Displays.holding((x: 1200, y: 200, w: 800, h: 600), among: all) == 1)
        #expect(Displays.holding((x: 9000, y: 200, w: 800, h: 600), among: all) == nil)
    }

    @Test @MainActor func thePictureFollowsWhileIdleAndAfterAnOpenOnly() {
        let (s, _, _) = session()
        let asked = Box<[UInt32]>([])
        s.frontDisplay = { 2 }
        s.followDisplay = { asked.value.append($0) }
        s.followFrontWindow()
        #expect(asked.value == [2])
        // A task is under way: the screen it works on stays put.
        s.atRest = false
        s.followFrontWindow()
        #expect(asked.value == [2])
        // Unless the task itself just opened something.
        let open = WireCommand(cmdID: "c_9", line: "open \"Notes\"", mode: "background")
        s.inFlight = open
        s.finish(open, ExecOutcome(ok: true, via: "workspace", postedAt: 0))
        #expect(asked.value == [2, 2])
        s.inFlight = open
        s.finish(open, ExecOutcome(ok: false, error: "open_not_found", via: "none"))
        #expect(asked.value == [2, 2])
    }
}
