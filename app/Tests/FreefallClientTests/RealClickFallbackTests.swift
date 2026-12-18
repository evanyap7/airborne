import ApplicationServices
import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// Background mode, when Accessibility cannot press the thing: Chromium takes
/// the pointer moves posted to its process and drops the button and the wheel,
/// so the link lights up and nothing happens. An app that is in front, at a
/// spot its own window shows, gets a real click instead. And keys go to the
/// app in front once the person has moved on from the app clicked earlier.
@Suite struct RealClickFallbackTests {
    static let app: pid_t = 4242
    static let other: pid_t = 777
    static let map = Mapping(shotW: 1512, shotH: 982, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1512, heightPt: 982, scale: 1))

    final class Front { var pid: pid_t?; init(_ p: pid_t?) { pid = p } }

    /// Records like RecordingPoster, and fails on the first drag step when told to.
    final class Poster: EventPoster {
        var log: [(OSEvent, PostTarget)] = []
        var failOnDrag = false
        func post(_ e: OSEvent, to target: PostTarget) throws {
            if failOnDrag, e.kind == .mouseDrag { throw PostError.createFailed("mouseDrag") }
            log.append((e, target))
        }
    }

    /// An app no Accessibility call can reach, so every command takes the fallback.
    func executor(front: pid_t?, covered: Bool = false) -> (Executor, Poster, Front) {
        let poster = Poster(), now = Front(front)
        let ex = Executor(mode: .background, poster: poster)
        ex.appAt = { _ in Self.app }
        ex.frontmostPID = { now.pid }
        ex.pointerLocation = { (5, 6) }
        ex.stackFor = { pid in
            let own = StackedWindow(x: 0, y: 0, w: 1512, h: 982, isTarget: pid == Self.app)
            return covered ? [StackedWindow(x: 0, y: 0, w: 1512, h: 982, isTarget: false, owner: "Other"), own] : [own]
        }
        return (ex, poster, now)
    }

    func sent(_ poster: Poster) -> [String] {
        poster.log.filter { $0.0.kind != .sleep }.map { e, to in
            let place: String
            switch to {
            case .system: place = "real"
            case .process(let pid): place = "pid \(pid)"
            }
            let at = e.x.map { "@\(Int($0)),\(Int(e.y ?? 0))" } ?? ""
            return "\(e.kind)\(at) \(place)"
        }
    }

    func click(_ ex: Executor) -> ExecOutcome {
        ex.execute(.click(x: 100, y: 200, button: .left, count: 1), mapping: Self.map)
    }

    @Test func aClickGoesOutAsARealOneWhenTheAppIsInFrontThenThePointerGoesBack() {
        let (ex, poster, _) = executor(front: Self.app)
        let out = click(ex)
        #expect(out.ok && out.via == "hid-events")
        #expect(sent(poster) == [
            "mouseMove@100,200 real", "mouseDown@100,200 real", "mouseUp@100,200 real", "mouseMove@5,6 real",
        ])
    }

    @Test func aScrollGoesOutAsARealOneToo() {
        let (ex, poster, _) = executor(front: Self.app)
        let out = ex.execute(.scroll(x: 100, y: 200, dx: 0, dy: 300), mapping: Self.map)
        #expect(out.ok && out.via == "hid-events")
        #expect(sent(poster) == ["mouseMove@100,200 real", "scroll@100,200 real", "mouseMove@5,6 real"])
    }

    @Test func anAppBehindAnotherStillGetsItsClickQuietly() {
        let (ex, poster, _) = executor(front: Self.other)
        let out = click(ex)
        #expect(out.ok && out.via == "pid-events")
        #expect(sent(poster).count == 3 && sent(poster).allSatisfy { $0.hasSuffix("pid \(Self.app)") })
    }

    @Test func aSpotCoveredByAnotherAppsWindowNeverGetsARealClick() {
        // A real click lands on whatever is on top: never on another app.
        let (ex, poster, _) = executor(front: Self.app, covered: true)
        let out = click(ex)
        #expect(out.via == "pid-events")
        #expect(sent(poster).count == 3 && sent(poster).allSatisfy { $0.hasSuffix("pid \(Self.app)") })
    }

    @Test func keysStayWithTheAppsProcessEvenWhenItIsInFront() {
        // Real keys would reach Spotlight or any panel holding the keyboard.
        let (ex, poster, _) = executor(front: Self.app)
        _ = click(ex)
        poster.log = []
        let out = ex.execute(.press(keys: ["cmd", "t"]), mapping: Self.map)
        #expect(out.ok && out.via == "pid-events")
        #expect(!sent(poster).isEmpty && sent(poster).allSatisfy { $0.hasSuffix("pid \(Self.app)") })
    }

    @Test func aRealDragCutShortLetsGoOfTheRealButton() {
        let (ex, poster, _) = executor(front: Self.app)
        poster.failOnDrag = true
        let out = ex.execute(.drag(x1: 100, y1: 200, x2: 300, y2: 400), mapping: Self.map)
        #expect(!out.ok)
        // Down, the drag fails, the button is let go where it went down, the pointer goes back.
        #expect(sent(poster) == [
            "mouseMove@100,200 real", "mouseDown@100,200 real", "mouseUp@100,200 real", "mouseMove@5,6 real",
        ])
        #expect(ex.held.isEmpty)
    }

    @Test func aButtonHeldWithoutAPlaceStaysQuiet() {
        // `hold mouse` goes down wherever the last quiet move went, and the
        // real pointer was never there.
        let (ex, poster, _) = executor(front: Self.app)
        _ = ex.execute(.move(x: 100, y: 200), mapping: Self.map)
        #expect(ex.execute(.holdMouse(button: .left), mapping: Self.map).ok)
        #expect(sent(poster).allSatisfy { $0.hasSuffix("pid \(Self.app)") })
        ex.releaseAll()
        #expect(sent(poster).allSatisfy { $0.hasSuffix("pid \(Self.app)") })
    }

    @Test func keysGoToTheAppInFrontOnceThePersonHasMovedOn() {
        // Clicked in one app; later a request is spoken over another.
        let (ex, poster, now) = executor(front: Self.app)
        _ = click(ex)
        now.pid = Self.other
        poster.log = []
        let out = ex.execute(.press(keys: ["cmd", "t"]), mapping: Self.map)
        #expect(out.ok)
        #expect(!sent(poster).isEmpty && sent(poster).allSatisfy { $0.hasSuffix("pid \(Self.other)") })
    }

    @Test func keysFollowAClickIntoAnAppBehindWhileTheSameAppStaysInFront() {
        let (ex, poster, _) = executor(front: Self.other)
        _ = click(ex)
        poster.log = []
        _ = ex.execute(.press(keys: ["cmd", "t"]), mapping: Self.map)
        #expect(!sent(poster).isEmpty && sent(poster).allSatisfy { $0.hasSuffix("pid \(Self.app)") })
    }

    /// A text field Accessibility can write into, counting the writes.
    func field(_ writes: Front) -> Executor.AXTextField {
        var value = ""
        return Executor.AXTextField(
            readValue: { value },
            isSettable: { $0 == kAXSelectedTextAttribute },
            set: { _, text in
                value += text
                writes.pid = (writes.pid ?? 0) + 1
                return true
            })
    }

    @Test func textForTheAppInFrontIsTypedAsKeys() {
        // Text written through Accessibility shows in the field, but the app
        // may not count it as typed: Chrome's address bar then goes nowhere on Return.
        let (ex, poster, _) = executor(front: Self.app)
        let writes = Front(nil)
        ex.fieldFor = { _ in self.field(writes) }
        _ = click(ex)
        poster.log = []
        let out = ex.execute(.type(text: "example.com"), mapping: Self.map)
        #expect(out.ok && out.via == "pid-events")
        #expect(writes.pid == nil)
        #expect(!sent(poster).isEmpty && sent(poster).allSatisfy { $0 == "unicode pid \(Self.app)" })
    }

    @Test func textForAnAppBehindIsStillWrittenThroughAccessibility() {
        let (ex, poster, _) = executor(front: Self.other)
        let writes = Front(nil)
        ex.fieldFor = { _ in self.field(writes) }
        _ = click(ex)
        poster.log = []
        let out = ex.execute(.type(text: "example.com"), mapping: Self.map)
        #expect(out.ok && out.via == "ax-insert")
        #expect(writes.pid == 1 && sent(poster).isEmpty)
    }

    @Test func heldKeysStayWithTheAppTheyWentDownIn() {
        let (ex, poster, now) = executor(front: Self.app)
        _ = click(ex)
        #expect(ex.execute(.hold(key: "shift"), mapping: Self.map).ok)
        now.pid = Self.other
        poster.log = []
        _ = ex.execute(.press(keys: ["a"]), mapping: Self.map)
        #expect(!sent(poster).isEmpty && sent(poster).allSatisfy { $0.hasSuffix("pid \(Self.app)") })
    }
}
