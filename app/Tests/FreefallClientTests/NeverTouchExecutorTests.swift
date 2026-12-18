import ApplicationServices
import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// Never-touch apps (Settings > Privacy): the executor refuses every acting
/// command aimed at one, or made while one is in front, before anything is
/// posted or opened, whatever the plan says. Fake processes, points and
/// poster: no real app, window or input is touched.
@Suite struct NeverTouchExecutorTests {
    typealias Poster = RealClickFallbackTests.Poster
    static let bank: pid_t = 501
    static let notes: pid_t = 502
    static let map = RealClickFallbackTests.map
    static let list = NeverTouch(["com.example.bank"])
    /// The left half of the screen shows Notes, the right half the bank app.
    static let bankX = 1000, notesX = 100

    final class World {
        var front: pid_t? = NeverTouchExecutorTests.notes
        var opened: [OpenTarget] = []
        var infoAsked = 0
        /// Where the bank app's floating panel covers Notes (any layer).
        var panelOver: ((CGPoint) -> Bool)?
    }

    func executor(_ mode: InputMode = .background, list: NeverTouch = list) -> (Executor, Poster, World) {
        let poster = Poster(), world = World()
        let ex = Executor(mode: mode, poster: poster)
        ex.neverTouch = list
        ex.preferAX = false
        ex.appAt = { p in p.x >= 756 ? Self.bank : Self.notes }
        ex.ownersAt = { p in (world.panelOver?(p) == true ? [Self.bank] : []) + [p.x >= 756 ? Self.bank : Self.notes] }
        ex.frontmostPID = { world.front }
        ex.pointerLocation = { (Double(Self.bankX), 300) }
        ex.stackFor = { pid in [StackedWindow(x: 0, y: 0, w: 1512, h: 982, isTarget: true)] }
        ex.appInfo = { pid in
            world.infoAsked += 1
            switch pid {
            case Self.bank: return ("com.example.Bank", "Bank")
            case Self.notes: return ("com.apple.Notes", "Notes")
            default: return nil
            }
        }
        ex.appPID = { name in ["Bank": Self.bank, "Notes": Self.notes][name] }
        ex.bundleIDAt = { path in path.hasSuffix("Bank.app") ? "com.example.bank" : "com.apple.Notes" }
        ex.resolveOpen = { name in .app(path: "/Applications/\(name).app") }
        ex.performOpen = { target, _ in world.opened.append(target); return nil }
        ex.broughtForward = { _ in true }
        ex.runningPID = { _ in nil }
        return (ex, poster, world)
    }

    func refused(_ out: ExecOutcome, naming app: String? = "Bank") -> Bool {
        guard !out.ok, out.via == "none", let e = out.error, e.hasPrefix("never_touch: ") else { return false }
        return app.map { e.contains($0) } ?? !e.contains("Bank")
    }

    static func onBank(_ x: Int = bankX) -> [Command] {
        [.move(x: x, y: 300), .click(x: x, y: 300, button: .left, count: 1), .click(x: x, y: 300, button: .right, count: 1),
         .double(x: x, y: 300), .scroll(x: x, y: 300, dx: 0, dy: -5), .drag(x1: x, y1: 300, x2: notesX, y2: 300),
         .drag(x1: notesX, y1: 300, x2: x, y2: 300), .inspect(x: x - 20, y: 280, w: 40, h: 40)]
    }

    /// Every pixel command whose place (or drag end) is on the bank app's
    /// window is refused, naming the app and the list, in every acting mode.
    @Test func everyCommandAimedAtANeverTouchAppIsRefusedAndNothingIsPosted() {
        for mode in [InputMode.background, .drive, .dryRun] {
            let (ex, poster, _) = executor(mode)
            for cmd in Self.onBank() {
                let out = ex.execute(cmd, mapping: Self.map)
                #expect(refused(out), "\(mode) \(cmd)")
                #expect(out.error?.contains("never-touch list") == true)
                #expect(out.localNote == "Bank is on your never-touch list")
            }
            #expect(poster.log.isEmpty && ex.held.isEmpty && ex.postedCount == 0, "\(mode)")
        }
    }

    /// With the bank app in front, keys and clicks would reach it (or its
    /// windows on top): every acting command is refused, even one aimed at Notes.
    @Test func everyActingCommandIsRefusedWhileANeverTouchAppIsInFront() {
        for mode in [InputMode.background, .drive] {
            let (ex, poster, world) = executor(mode)
            world.front = Self.bank
            let cmds: [Command] = [
                .click(x: Self.notesX, y: 300, button: .left, count: 1), .scroll(x: Self.notesX, y: 300, dx: 0, dy: 3),
                .type(text: "secret"), .press(keys: ["cmd", "v"]), .press(keys: ["return"]), .hold(key: "shift"),
                .holdMouse(button: .left), .move(x: Self.notesX, y: 300),
            ]
            for cmd in cmds { #expect(refused(ex.execute(cmd, mapping: Self.map)), "\(mode) \(cmd)") }
            #expect(poster.log.isEmpty && ex.held.isEmpty, "\(mode)")
        }
    }

    /// A floating panel of the bank app (any window layer) over a spot in
    /// Notes: a real click there lands in the panel, so it is refused too.
    @Test func aCommandAtANeverTouchAppsPanelOverAnotherAppIsRefused() {
        for mode in [InputMode.background, .drive, .dryRun] {
            let (ex, poster, world) = executor(mode)
            world.panelOver = { p in p.x < 756 }
            for cmd: Command in [.click(x: Self.notesX, y: 300, button: .left, count: 1), .scroll(x: Self.notesX, y: 300, dx: 0, dy: 3),
                                 .drag(x1: Self.notesX + 10, y1: 300, x2: Self.notesX, y2: 300)] {
                #expect(refused(ex.execute(cmd, mapping: Self.map)), "\(mode) \(cmd)")
            }
            #expect(poster.log.isEmpty, "\(mode)")
        }
    }

    /// Keys aimed at the bank app as the session's target are refused too,
    /// with Notes in front.
    @Test func keysForANeverTouchTargetAreRefused() {
        let (ex, poster, _) = executor()
        ex.targetApp = "Bank"
        ex.restrictClicksToTarget = false
        for cmd: Command in [.type(text: "hi"), .press(keys: ["tab"]), .click(x: Self.notesX, y: 300, button: .left, count: 1)] {
            #expect(refused(ex.execute(cmd, mapping: Self.map)), "\(cmd)")
        }
        #expect(poster.log.isEmpty)
    }

    @Test func openingOrSwitchingToANeverTouchAppIsRefused() {
        let (ex, _, world) = executor()
        #expect(refused(ex.execute(.open(target: "Bank"), mapping: Self.map)))
        // A link that would open in it, too.
        ex.defaultHandler = { _ in URL(fileURLWithPath: "/Applications/Bank.app") }
        #expect(refused(ex.execute(.open(target: "https://example.com"), mapping: Self.map)))
        #expect(world.opened.isEmpty)
        // Another app still opens, even with the bank app in front: it acts in nothing on the list.
        world.front = Self.bank
        #expect(ex.execute(.open(target: "Notes"), mapping: Self.map).ok)
        #expect(world.opened == [.app(path: "/Applications/Notes.app")])
        // Dry-run resolves and refuses the same way.
        let (dry, _, _) = executor(.dryRun)
        #expect(refused(dry.execute(.open(target: "Bank"), mapping: Self.map)))
    }

    /// Instant commands run with no model, but their lines reach this
    /// executor like any other (src/freefall/instant.py): with the bank app
    /// in front, or named, each one is refused before anything is posted.
    @Test func instantCommandLinesAreRefusedInANeverTouchApp() throws {
        let lines = ["press cmd+shift+t", "press cmd+up", "press cmd+0", "press cmd+n", "press cmd+[",
                     "press control+tab", "press cmd+=", "scroll 756 491 0 360", #"type "hello""#, #"open "Bank""#]
        for mode in [InputMode.background, .drive, .dryRun] {
            let (ex, poster, world) = executor(mode)
            world.front = Self.bank
            for line in lines {
                guard case .command(let cmd)? = CommandParser.parse(line, width: 1512, height: 982)?.result else {
                    Issue.record("\(line) did not parse")
                    continue
                }
                #expect(refused(ex.execute(cmd, mapping: Self.map)), "\(mode) \(line)")
            }
            #expect(poster.log.isEmpty && ex.postedCount == 0 && world.opened.isEmpty, "\(mode)")
        }
        // "switch to Bank" with another app in front: the open itself is refused.
        let (ex, _, world) = executor()
        #expect(refused(ex.execute(.open(target: "Bank"), mapping: Self.map)))
        #expect(world.opened.isEmpty)
    }

    @Test func elementCommandsInANeverTouchAppAreRefused() {
        let (ex, poster, world) = executor()
        ex.frontElements = true
        let field = ElementSnapshot(role: "AXTextField", name: "Amount", frame: [900, 290, 80, 20], enabled: true, pid: Self.bank)
        ex.snapshotOf = { _ in field }
        for cmd: Command in [.pressElement(n: 1), .typeElement(n: 1, text: "100"), .focusElement(n: 1), .pointElement(n: 1, label: "here")] {
            let out = ex.executeElement(cmd, node: AXNode.application(pid: Self.bank), expected: field, mapping: Self.map)
            #expect(refused(out), "\(cmd)")
        }
        // A Notes element while the bank app is in front.
        world.front = Self.bank
        let button = ElementSnapshot(role: "AXButton", name: "New", frame: [80, 290, 40, 20], enabled: true, pid: Self.notes)
        ex.snapshotOf = { _ in button }
        let out = ex.executeElement(.pressElement(n: 2), node: AXNode.application(pid: Self.notes), expected: button, mapping: Self.map)
        #expect(refused(out))
        #expect(poster.log.isEmpty)
    }

    /// Saying, waiting, notes, drawings and letting go of held keys still run.
    @Test func commandsThatDoNotActStillRun() {
        let (ex, _, world) = executor()
        world.front = Self.bank
        for cmd: Command in [.say(text: "I can't use that app"), .wait(ms: 0), .release(key: "all"), .releaseMouse,
                             .pointAt(x: Self.bankX, y: 300, label: "this one")] {
            #expect(ex.execute(cmd, mapping: Self.map).ok, "\(cmd)")
        }
    }

    /// Private mode: another app's name never goes to the brain; the person still sees it.
    @Test func privateModeRefusesWithoutNamingAnotherApp() {
        let (ex, _, world) = executor(.drive)
        ex.targetApp = "Notes"
        ex.restrictClicksToTarget = true
        world.front = Self.bank
        let out = ex.execute(.type(text: "hi"), mapping: Self.map)
        #expect(refused(out, naming: nil))
        #expect(out.localNote == "Bank is on your never-touch list")
    }

    @Test func withAnEmptyListNothingIsLookedUp() {
        let (ex, poster, world) = executor(list: NeverTouch())
        world.front = Self.bank
        #expect(ex.execute(.click(x: Self.bankX, y: 300, button: .left, count: 1), mapping: Self.map).ok)
        #expect(world.infoAsked == 0 && !poster.log.isEmpty)
    }
}
