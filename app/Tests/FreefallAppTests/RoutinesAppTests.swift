import AppKit
import Foundation
import Testing
@testable import FreefallApp
@testable import FreefallClient
@testable import FreefallCore

/// Routines in the app: offered after a task, saved from the popover or by
/// voice, listed, renamed, deleted and run from Settings, and supplied to the
/// brain when it connects. Settings, memory and routines all live in a
/// throwaway suite and folder; no brain, socket or capture.
@MainActor @Suite struct RoutinesAppTests {
    nonisolated static let plan = RoutinePlan(request: "search for Jev", target: "FixtureApp", steps: [
        RoutineStep(action: "type", role: "AXTextField", label: "Search", word: 3),
        RoutineStep(action: "press", role: "AXButton", label: "Search"),
        RoutineStep(action: "press", role: "AXButton", label: "Results"),
    ])

    final class Fixture {
        let state: AppState
        let dir: URL
        let suite: String
        var sent: [Envelope] = []
        var session: ClientSession?

        init() {
            KeychainStore.service = "ai.freefall.routines-tests"  // never the real keys
            suite = "ai.freefall.routines-tests.\(UUID().uuidString)"
            dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent(".build/test-scratch/\(UUID().uuidString)")
            let store = UserDefaults(suiteName: suite)!  // never the real settings
            state = AppState(store: store, memory: MemoryStore(directory: dir.appendingPathComponent("memory")),
                             routines: RoutineStore(directory: dir.appendingPathComponent("Freefall")))
            state.keyIsSaved = { _ in false }
            state.chatgptSignIn = .chatgpt
            state.provider = "OpenAI"
            state.model = "gpt-6-luna"
            state.companion.memoryEnabled = false
            state.consent = Disclosure.Consent(accepted: Set(state.recipients(includeLive: false)))
            state.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .allowed) }
            state.recordReadiness = { _ in }
        }

        /// A session that is connected to a brain which takes routines.
        func connect(routines: Bool = true) {
            var cfg = SessionConfig()
            cfg.mode = .dryRun
            cfg.inputTap = false
            cfg.captureEnabled = false
            cfg.routines = true
            let s = ClientSession(config: cfg)
            s.connection.sentTap = { [unowned self] in self.sent.append($0) }
            session = s
            state.session = s
            state.status = .connecting
            state.wire(s)
            var data: [String: JSONValue] = ["session": .string("s_app")]
            if routines { data["routines"] = .bool(true) }
            s.handle(Envelope(type: EventType.sessionCreated, ts: 0, data: .object(data)))
        }

        /// The routines the brain was last given.
        var supplied: [NamedRoutine]? {
            sent.last { $0.type == EventType.routinesSet }.flatMap { try? $0.data.decode(RoutinesSet.self).routines }
        }

        deinit {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
    }

    func done(_ id: String, plan: RoutinePlan? = RoutinesAppTests.plan, origin: String = "user",
              saveAs: String? = nil) -> TaskUpdated {
        var t = TaskUpdated(taskID: id, state: "done", title: "search for Jev", origin: origin)
        t.routine = plan
        t.save_as = saveAs
        return t
    }

    @Test func aDoneTaskWithACandidateIsOfferedAndANewTaskEndsTheOffer() {
        let f = Fixture()
        f.state.routineUpdate(done("1"))
        #expect(f.state.routineOffer == RoutineOffer(taskID: "1", title: "search for Jev", plan: Self.plan))
        f.state.routineUpdate(TaskUpdated(taskID: "2", state: "active", title: "open Mail", origin: "user"))
        #expect(f.state.routineOffer == nil)

        f.state.routineUpdate(done("3", plan: nil))
        #expect(f.state.routineOffer == nil)  // nothing the brain could replay
        f.state.routineUpdate(done("4", origin: "model"))
        #expect(f.state.routineOffer == nil)  // only tasks the user asked for
    }

    @Test func savingFromThePopoverStoresItAndSuppliesTheBrain() throws {
        let f = Fixture()
        f.connect()
        #expect(f.supplied == [])  // on connect: the (empty) list
        f.state.routineUpdate(done("1"))
        #expect(f.state.saveOffer(as: "  Monday report "))
        #expect(f.state.routineOffer == nil)
        #expect(f.state.routineList == [NamedRoutine(name: "Monday report", plan: Self.plan)])
        #expect(f.supplied == f.state.routineList)
        #expect(f.state.routineNote == "Saved \u{201C}Monday report\u{201D}. Say \u{201C}do my Monday report\u{201D} to run it.")
        // Kept in the folder the test gave, and nowhere else.
        let file = f.dir.appendingPathComponent("Freefall/routines.json")
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(RoutineStore(directory: file.deletingLastPathComponent()).routines == f.state.routineList)
    }

    @Test func aBadNameKeepsTheOfferAndSaysWhy() {
        let f = Fixture()
        f.state.routineUpdate(done("1"))
        #expect(!f.state.saveOffer(as: "   "))
        #expect(f.state.routineOffer != nil)
        #expect(f.state.routineNote == RoutineError.badName.message)
        #expect(f.state.routineList.isEmpty)
    }

    @Test func sayingSaveThatAsSavesItWithoutTouchingHistory() throws {
        let f = Fixture()
        f.connect()
        f.state.routineUpdate(done("1"))
        let before = f.state.tasks
        f.state.taskUpdated(done("1", saveAs: "Monday report"))
        #expect(f.state.routineList.map(\.name) == ["Monday report"])
        #expect(f.state.routineList.first?.plan == Self.plan)
        #expect(f.supplied?.map(\.name) == ["Monday report"])
        #expect(f.state.routineOffer == nil)
        #expect(f.state.tasks == before)  // the same task again, not a new record
        #expect(f.state.routineNote?.hasPrefix("Saved \u{201C}Monday report\u{201D}") == true)
    }

    @Test func savedRoutinesAreSuppliedWhenTheBrainConnects() throws {
        let f = Fixture()
        try f.state.routines.save(name: "Monday report", plan: Self.plan)
        try f.state.routines.save(name: "Inbox", plan: RoutinePlan(request: "open the inbox", target: "Mail",
                                                                   steps: [RoutineStep(action: "plan")]))
        f.state.pendingText = ["open Notes"]
        f.connect()
        #expect(f.supplied?.map(\.name) == ["Monday report", "Inbox"])
        let order = f.sent.map(\.type)
        // Before any request the user queued, like memory.
        let set = try #require(order.firstIndex(of: EventType.routinesSet))
        #expect(set < (try #require(order.firstIndex(of: EventType.inputTextAppend))))

        let older = Fixture()
        try older.state.routines.save(name: "Monday report", plan: Self.plan)
        older.connect(routines: false)  // a brain without routines gets none
        #expect(older.supplied == nil)
    }

    @Test func renameAndDeleteChangeTheFileAndTheBrainsList() throws {
        let f = Fixture()
        try f.state.routines.save(name: "Monday report", plan: Self.plan)
        try f.state.routines.save(name: "Inbox", plan: Self.plan)
        f.connect()
        #expect(f.state.renameRoutine("Monday report", to: "Weekly report") == nil)
        #expect(f.state.routineList.map(\.name) == ["Weekly report", "Inbox"])
        #expect(f.supplied?.map(\.name) == ["Weekly report", "Inbox"])
        #expect(f.state.renameRoutine("Inbox", to: "weekly report") == RoutineError.nameTaken.message)
        #expect(f.state.routineList.map(\.name) == ["Weekly report", "Inbox"])

        f.state.deleteRoutine("Weekly report")
        #expect(f.state.routineList.map(\.name) == ["Inbox"])
        #expect(f.supplied?.map(\.name) == ["Inbox"])
        #expect(RoutineStore(directory: f.dir.appendingPathComponent("Freefall")).routines.map(\.name) == ["Inbox"])
    }

    @Test func runAsksTheBrainForThatRoutineInItsApp() throws {
        let f = Fixture()
        try f.state.routines.save(name: "Monday report", plan: Self.plan)
        f.state.captureMode = .app
        f.state.privateApp = "FixtureApp"
        f.connect()
        f.state.runRoutine("Monday report")
        let ask = try #require(f.sent.last { $0.type == EventType.inputTextAppend })
        #expect(ask.data["text"]?.string == "run Monday report")
        #expect(ask.data["routine_only"]?.bool == true)
    }

    @Test func settingsNameTheAppTheStepsAndWhatToSay() {
        #expect(SettingsView.routineDetail(NamedRoutine(name: "Monday report", plan: Self.plan))
            == "FixtureApp, 3 steps. Say \u{201C}do my Monday report\u{201D}.")
        var one = Self.plan
        one.steps = [RoutineStep(action: "plan")]
        #expect(SettingsView.routineDetail(NamedRoutine(name: "x", plan: one)).hasPrefix("FixtureApp, 1 step."))
    }

    @Test func thePopoverMakesRoomForTheOfferAndTheSavedLine() throws {
        _ = NSApplication.shared
        let f = Fixture()
        f.state.tasks = []
        func height() -> CGFloat {
            let host = PopoverView(state: f.state).makeController()
            host.view.layoutSubtreeIfNeeded()
            return host.sizeThatFits(in: CGSize(width: 360, height: 2000)).height
        }
        let plain = height()
        f.state.routineUpdate(done("1"))
        let offered = height()
        #expect(offered > plain + 60)
        #expect(f.state.saveOffer(as: "Monday report"))
        let saved = height()
        #expect(saved > plain && saved < offered)
        f.state.routineNote = nil
        #expect(height() == plain)
    }

    @Test func runOutsideTheRoutinesAppSaysWhereItRuns() throws {
        let f = Fixture()
        try f.state.routines.save(name: "Monday report", plan: Self.plan)
        f.state.captureMode = .screen
        f.connect()
        f.state.runRoutine("Monday report")
        #expect(!f.sent.contains { $0.type == EventType.inputTextAppend })
        #expect(f.state.routineNote == "Monday report runs in FixtureApp. Choose FixtureApp in Private mode first.")
    }
}
