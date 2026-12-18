import Foundation
import Testing
@testable import FreefallCore

/// Settings > Privacy > Never touch: apps Airborne never sees or acts in.
/// Pure parts: the list, which commands count as acting, the refusal, and
/// what the whole-display capture filter leaves out.
@Suite struct NeverTouchTests {
    static let me: Int32 = 100
    static let bank = ScreenFilterPlan.App(pid: 201, bundleID: "com.example.Bank")
    static let vault = ScreenFilterPlan.App(pid: 202, bundleID: "com.example.vault")
    static let notes = ScreenFilterPlan.App(pid: 203, bundleID: "com.apple.Notes")
    static let ownApp = ScreenFilterPlan.App(pid: me, bundleID: "ai.freefall.app")
    static let running = [ownApp, bank, vault, notes, ScreenFilterPlan.App(pid: 204, bundleID: nil)]
    static let list = NeverTouch(["com.example.bank", "com.example.vault"])

    @Test func theListIsEmptyByDefaultAndComparesBundleIdsWithoutCase() {
        #expect(NeverTouch().isEmpty)
        let l = NeverTouch([" com.example.Bank ", "COM.EXAMPLE.BANK", "", "not a bundle id", "com.example.vault"])
        #expect(l.bundleIDs == ["com.example.Bank", "com.example.vault"])
        #expect(l.contains("com.example.bank") && l.contains("COM.example.VAULT"))
        #expect(!l.contains("com.apple.Notes") && !l.contains(nil) && !l.contains(""))
        #expect(l.removing("COM.EXAMPLE.BANK").bundleIDs == ["com.example.vault"])
        #expect(l.adding("com.apple.Notes").contains("com.apple.notes"))
    }

    /// Kept in a test-only suite, never the app's own domain.
    @Test func theListIsKeptUnderItsOwnKey() throws {
        let suite = "ai.freefall.tests.never-touch-core"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }
        #expect(NeverTouch.load(from: store).isEmpty)
        Self.list.save(to: store)
        #expect(store.stringArray(forKey: "neverTouchApps") == ["com.example.bank", "com.example.vault"])
        #expect(NeverTouch.load(from: store) == Self.list)
    }

    @Test func everyCommandThatActsOrReadsCountsAndTheRestDoNot() {
        let acting: [Command] = [
            .move(x: 1, y: 1), .click(x: 1, y: 1, button: .left, count: 1), .double(x: 1, y: 1),
            .drag(x1: 1, y1: 1, x2: 2, y2: 2), .scroll(x: 1, y: 1, dx: 0, dy: 3), .type(text: "hi"),
            .press(keys: ["return"]), .hold(key: "shift"), .holdMouse(button: .left), .inspect(x: 0, y: 0, w: 9, h: 9),
            .pressElement(n: 1), .typeElement(n: 1, text: "hi"), .focusElement(n: 1), .open(target: "Bank"),
        ]
        let not: [Command] = [
            .release(key: "all"), .releaseMouse, .wait(ms: 5), .say(text: "hi"), .done(text: "ok"), .note(text: "n"),
            .taskAdd(text: "t"), .taskActivate(id: 1), .taskDone(id: 1), .copyRegion(x: 0, y: 0, w: 9, h: 9),
            .pointAt(x: 1, y: 1, label: "here"), .pointElement(n: 1, label: "here"), .clearInk,
        ]
        #expect(acting.allSatisfy(NeverTouch.touches))
        #expect(!not.contains(where: NeverTouch.touches))
    }

    @Test func theRefusalNamesTheAppAndTheListUnlessTheNameMayNotBeSent() {
        let r = NeverTouch.refusal(app: "Bank")
        #expect(r.hasPrefix("never_touch: ") && r.contains("Bank") && r.contains("never-touch list"))
        #expect(NeverTouch.refusal(app: nil) == "never_touch: That app is on the never-touch list in Airborne's Settings, "
            + "so Airborne does not act in it")
        #expect(NeverTouch.note(app: "Bank") == "Bank is on your never-touch list")
        #expect(!NeverTouch.refusal(app: "Evil\nApp").contains("\n"))
        #expect(NeverTouch.refusal(app: String(repeating: "x", count: 500)).count < 200)
    }

    /// The default (Airborne hidden, its drawings shown): Airborne and every
    /// listed app that runs are left out, only the drawing windows stay.
    @Test func theCaptureFilterLeavesOutEveryListedApp() {
        let plan = ScreenFilterPlan.choose(own: .excludeApp(except: [7, 8]), me: Self.me, apps: Self.running, windows: [],
                                           neverTouch: Self.list)
        #expect(plan == .excludeApps(pids: [Self.me, 201, 202], exceptWindows: [7, 8]))
        #expect(plan.hidden(me: Self.me) == [201, 202])
    }

    /// In every choice of what to do with Airborne's own windows, every app on
    /// the list is left out, and nothing else is.
    @Test func everyOwnWindowChoiceStillLeavesOutEveryListedApp() {
        let windows = [ScreenFilterPlan.Window(id: 7, pid: Self.me), ScreenFilterPlan.Window(id: 9, pid: Self.me),
                       ScreenFilterPlan.Window(id: 30, pid: 201)]
        for includeOwn in [false, true] {
            for drawVisible in [false, true] {
                let own = OwnWindowFilter.choose(includeOwn: includeOwn, drawVisible: drawVisible, drawWindows: [7])
                let plan = ScreenFilterPlan.choose(own: own, me: Self.me, apps: Self.running, windows: windows,
                                                   neverTouch: Self.list)
                #expect(plan.hidden(me: Self.me) == [201, 202], "includeOwn \(includeOwn) drawVisible \(drawVisible)")
                guard case .excludeApps(let pids, let keep) = plan else {
                    Issue.record("listed apps must be left out by app")
                    continue
                }
                #expect(!pids.contains(203) && !keep.contains(30))
                // Airborne as before: hidden unless the person lets the model see it.
                if includeOwn && drawVisible { #expect(!pids.contains(Self.me)) }
                if includeOwn && !drawVisible { #expect(pids.contains(Self.me) && keep == [9]) }
                if !includeOwn { #expect(pids.contains(Self.me) && keep == (drawVisible ? [7] : [])) }
            }
        }
    }

    /// Nothing on the list (or nothing on it running): the filter is the one
    /// Airborne always built.
    @Test func anEmptyListLeavesTheFilterAsItWas() {
        for includeOwn in [false, true] {
            for drawVisible in [false, true] {
                let own = OwnWindowFilter.choose(includeOwn: includeOwn, drawVisible: drawVisible, drawWindows: [7])
                let plan = ScreenFilterPlan.choose(own: own, me: Self.me, apps: Self.running, windows: [], neverTouch: NeverTouch())
                switch own {
                case .excludeApp(let except): #expect(plan == .excludeApps(pids: [Self.me], exceptWindows: except))
                case .excludeWindows(let ids): #expect(plan == .excludeWindows(ids))
                }
                #expect(plan.hidden(me: Self.me).isEmpty)
            }
        }
        let notRunning = ScreenFilterPlan.choose(own: .excludeWindows([]), me: Self.me, apps: [Self.notes], windows: [],
                                                 neverTouch: Self.list)
        #expect(notRunning == .excludeWindows([]))
    }

    /// Airborne itself is never on the list, even if its bundle id is.
    @Test func airborneItselfIsNeverLeftOutAsAListedApp() {
        let plan = ScreenFilterPlan.choose(own: .excludeWindows([]), me: Self.me, apps: Self.running, windows: [],
                                           neverTouch: NeverTouch(["ai.freefall.app"]))
        #expect(plan == .excludeWindows([]))
    }
}
