import ApplicationServices
import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// Sharing the whole screen with no app chosen: the client lists the buttons
/// and fields of the app in front, and `press #N`, `type #N` and `focus #N`
/// act on that app. An element is acted on only while the app's own window
/// still shows it, and never when it is Freefall's own.
@Suite struct FrontElementTests {
    typealias Poster = RealClickFallbackTests.Poster
    static let app: pid_t = 4242
    static let other: pid_t = 777
    static let map = Mapping(shotW: 1512, shotH: 982, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1512, heightPt: 982, scale: 1))
    /// Centre 100,200.
    static let button = ElementSnapshot(role: "AXButton", name: "Search", frame: [80, 190, 40, 20], enabled: true, pid: app)
    static let field = ElementSnapshot(role: "AXTextField", name: "Address", frame: [80, 190, 40, 20], enabled: true, pid: app)

    final class Count { var n = 0 }

    /// The brain takes the list of the app in front only from a client that
    /// says it sends one: the whole screen shared, no app chosen, switch on.
    @Test func theSessionOffersTheListOnlyForTheWholeScreenWithTheSwitchOn() {
        let name = "ax.elements.front"
        var cfg = SessionConfig()
        #expect(!cfg.frontElements)  // off unless turned on in Settings
        #expect(!ClientSession(config: cfg).capabilities.contains(name))
        cfg.frontElements = true
        let on = ClientSession(config: cfg)
        #expect(on.capabilities.contains(name) && on.executor.frontElements && on.simulation.frontElements)
        cfg.frontElements = false
        let off = ClientSession(config: cfg)
        #expect(!off.capabilities.contains(name) && !off.executor.frontElements && !off.simulation.frontElements)
        cfg.frontElements = true
        cfg.targetApp = "FixtureApp"  // an app is chosen: its own list, as before
        let chosen = ClientSession(config: cfg)
        #expect(!chosen.capabilities.contains(name) && !chosen.executor.frontElements)
        cfg.captureMode = .app  // Private mode
        #expect(!ClientSession(config: cfg).capabilities.contains(name))
    }

    /// An app no Accessibility call can reach, so a press falls back to a
    /// click at the element's centre. `now`: what the element reads as when
    /// the command arrives.
    func executor(mode: InputMode = .background, front: pid_t? = app, covered: Bool = false,
                  now: ElementSnapshot? = button) -> (Executor, Poster) {
        let poster = Poster()
        let ex = Executor(mode: mode, poster: poster)
        ex.frontElements = true
        ex.snapshotOf = { _ in now }
        ex.appAt = { _ in Self.app }
        ex.frontmostPID = { front }
        ex.pointerLocation = { (5, 6) }
        ex.stackFor = { pid in
            let own = StackedWindow(x: 0, y: 0, w: 1512, h: 982, isTarget: pid == Self.app)
            return covered ? [StackedWindow(x: 0, y: 0, w: 1512, h: 982, isTarget: false, owner: "Other"), own] : [own]
        }
        return (ex, poster)
    }

    func sent(_ poster: Poster) -> [String] { RealClickFallbackTests().sent(poster) }

    func press(_ ex: Executor, expected: ElementSnapshot = button, node: pid_t = app) -> ExecOutcome {
        ex.executeElement(.pressElement(n: 1), node: AXNode.application(pid: node), expected: expected, mapping: Self.map)
    }

    @Test func aPressOnAnElementOfTheAppInFrontClicksItWhenAccessibilityCannot() {
        let (ex, poster) = executor()
        let out = press(ex)
        #expect(out.ok && out.via == "hid-events")
        #expect(sent(poster) == [
            "mouseMove@100,200 real", "mouseDown@100,200 real", "mouseUp@100,200 real", "mouseMove@5,6 real",
        ])
    }

    @Test func anElementCoveredSinceItWasListedIsStaleAndNothingIsSent() {
        let (ex, poster) = executor(covered: true)
        let out = press(ex)
        #expect(!out.ok && out.error == "stale_target" && sent(poster).isEmpty)
    }

    @Test func anElementThatChangedIsStaleAndNothingIsSent() {
        var renamed = Self.button
        renamed.name = "Delete"
        let (ex, poster) = executor(now: renamed)
        let out = press(ex)
        #expect(!out.ok && out.error == "stale_target" && sent(poster).isEmpty)
    }

    @Test func freefallIsNeverItsOwnTarget() {
        let own = ProcessInfo.processInfo.processIdentifier
        var mine = Self.button
        mine.pid = own
        let (ex, poster) = executor(front: own, now: mine)
        ex.stackFor = { _ in [StackedWindow(x: 0, y: 0, w: 1512, h: 982, isTarget: true)] }
        let out = press(ex, expected: mine, node: own)
        #expect(!out.ok && out.error == "off_target_element" && sent(poster).isEmpty)
    }

    @Test func anElementReadFromAnotherProcessIsRefused() {
        let (ex, poster) = executor()
        let out = press(ex, node: Self.other)
        #expect(!out.ok && out.error == "off_target_element" && sent(poster).isEmpty)
    }

    @Test func dryRunSendsNothing() {
        let (ex, poster) = executor(mode: .dryRun)
        let out = press(ex)
        #expect(out.ok && out.via == "dry-run" && sent(poster).isEmpty)
    }

    /// A text field Accessibility can write into, counting the writes.
    func writable(_ writes: Count) -> Executor.AXTextField {
        var value = ""
        return Executor.AXTextField(
            readValue: { value },
            isSettable: { $0 == kAXSelectedTextAttribute },
            set: { _, text in
                value += text
                writes.n += 1
                return true
            })
    }

    func type(_ ex: Executor) -> ExecOutcome {
        ex.executeElement(.typeElement(n: 1, text: "example.com"), node: AXNode.application(pid: Self.app), expected: Self.field,
                          mapping: Self.map)
    }

    @Test func textForAFieldOfTheAppInFrontIsTypedAsKeys() {
        // Text written through Accessibility shows in the field, but the app
        // may not count it as typed: Chrome's address bar then goes nowhere on Return.
        let (ex, poster) = executor(now: Self.field)
        let writes = Count()
        ex.fieldFor = { _ in self.writable(writes) }
        let out = type(ex)
        #expect(out.ok && out.via == "pid-events")
        #expect(writes.n == 0)
        let keys = sent(poster).filter { $0.hasPrefix("unicode") }
        #expect(!keys.isEmpty && keys.allSatisfy { $0 == "unicode pid \(Self.app)" })
    }

    @Test func textForAFieldOfAnAppBehindIsStillWrittenThroughAccessibility() {
        let (ex, poster) = executor(front: Self.other, now: Self.field)
        let writes = Count()
        ex.fieldFor = { _ in self.writable(writes) }
        let out = type(ex)
        #expect(out.ok && out.via == "ax-insert")
        #expect(writes.n == 1 && sent(poster).allSatisfy { !$0.hasPrefix("unicode") })
    }
}
