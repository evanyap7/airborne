import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// The client half of saved routines: it offers them only when the app keeps
/// them, sends them only to a brain that said it takes them, and the Run
/// button names a routine, never a new request. No socket, no capture.
@MainActor @Suite struct RoutinesClientTests {
    static let inbox = NamedRoutine(name: "Inbox", plan: RoutinePlan(request: "open the inbox", target: "Mail", steps: [
        RoutineStep(action: "press", role: "AXButton", label: "Inbox"), RoutineStep(action: "plan"),
    ]))

    func session(routines: Bool) -> (ClientSession, () -> [Envelope]) {
        var cfg = SessionConfig()
        cfg.mode = .dryRun
        cfg.inputTap = false
        cfg.captureEnabled = false
        cfg.routines = routines
        let s = ClientSession(config: cfg)
        var sent: [Envelope] = []
        s.connection.sentTap = { sent.append($0) }
        return (s, { sent })
    }

    func created(_ s: ClientSession, routines: Bool?) {
        var data: [String: JSONValue] = ["session": .string("s_r")]
        if let routines { data["routines"] = .bool(routines) }
        s.handle(Envelope(type: EventType.sessionCreated, ts: 0, data: .object(data)))
    }

    @Test func theAppAdvertisesRoutinesAndTheCommandLineClientDoesNot() {
        #expect(session(routines: true).0.capabilities.contains("routines"))
        #expect(!session(routines: false).0.capabilities.contains("routines"))
    }

    @Test func routinesGoOnlyToABrainThatTakesThem() throws {
        let (s, sent) = session(routines: true)
        #expect(!s.setRoutines([Self.inbox]))  // before session.created: nothing
        created(s, routines: true)
        #expect(s.setRoutines([Self.inbox]))
        let set = try #require(sent().last { $0.type == EventType.routinesSet })
        let back = try set.data.decode([String: [NamedRoutine]].self)
        #expect(back == ["routines": [Self.inbox]])
        // The plan step is sent as the brain wrote it, with no empty fields.
        let encoded = try set.encoded()
        #expect(encoded.contains("{\"action\":\"plan\"}"))

        let (old, oldSent) = session(routines: true)
        created(old, routines: nil)  // an older brain
        #expect(!old.setRoutines([Self.inbox]))
        #expect(!oldSent().contains { $0.type == EventType.routinesSet })
    }

    @Test func theRunButtonAsksForThatRoutineOnly() throws {
        let (s, sent) = session(routines: true)
        created(s, routines: true)
        s.runRoutine("Inbox")
        let ask = try #require(sent().last { $0.type == EventType.inputTextAppend })
        #expect(ask.data["text"]?.string == "run Inbox")
        #expect(ask.data["routine_only"]?.bool == true)
        #expect(ask.data["replay"] == nil && ask.data["spoken"] == nil)
    }
}
