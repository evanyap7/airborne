import Foundation
import Testing
@testable import FreefallCore

/// Routines live in one file in a folder the test makes; never the user's.
@Suite struct RoutineStoreTests {
    func scratchDir() -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/test-scratch/\(UUID().uuidString)/Freefall")
    }

    func mode(_ url: URL) throws -> Int {
        try (FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as! NSNumber).intValue & 0o777
    }

    static let report = RoutinePlan(request: "export this week", target: "Numbers", steps: [
        RoutineStep(action: "press", role: "AXButton", label: "Export"),
        RoutineStep(action: "type", role: "AXTextField", label: "Search", word: 2),
        RoutineStep(action: "plan"),
    ])
    static let other = RoutinePlan(request: "open the inbox", target: "Mail", steps: [
        RoutineStep(action: "press", role: "AXButton", label: "Inbox"),
    ])

    @Test func saveListAndReloadKeepEveryStepAndThePermissions() throws {
        let dir = scratchDir()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        let store = RoutineStore(directory: dir)
        #expect(store.routines.isEmpty)
        try store.save(name: "  Monday   report ", plan: Self.report)
        try store.save(name: "Inbox", plan: Self.other)
        #expect(store.routines.map(\.name) == ["Monday report", "Inbox"])
        #expect(try mode(dir) == 0o700)
        #expect(try mode(store.url) == 0o600)
        #expect(store.url.lastPathComponent == "routines.json")

        let again = RoutineStore(directory: dir)
        #expect(again.routines == store.routines)
        #expect(again.named("monday REPORT")?.plan == Self.report)
        // The plan step goes back exactly as the brain sent it: only "action".
        let text = try String(contentsOf: again.url, encoding: .utf8)
        #expect(text.contains("\"action\" : \"plan\"\n"))
    }

    @Test func savingANameAgainReplacesItsPlanInPlace() throws {
        let dir = scratchDir()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        let store = RoutineStore(directory: dir)
        try store.save(name: "Monday report", plan: Self.report)
        try store.save(name: "Inbox", plan: Self.other)
        try store.save(name: "monday report", plan: Self.other)
        #expect(store.routines.map(\.name) == ["monday report", "Inbox"])
        #expect(store.routines[0].plan == Self.other)
    }

    @Test func renameKeepsThePlanAndRefusesATakenName() throws {
        let dir = scratchDir()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        let store = RoutineStore(directory: dir)
        try store.save(name: "Monday report", plan: Self.report)
        try store.save(name: "Inbox", plan: Self.other)
        try store.rename("monday report", to: "Weekly report")
        #expect(store.routines.map(\.name) == ["Weekly report", "Inbox"])
        #expect(store.named("Weekly report")?.plan == Self.report)
        try store.rename("Weekly report", to: "weekly REPORT")  // its own name, other case
        #expect(store.routines[0].name == "weekly REPORT")
        #expect(throws: RoutineError.nameTaken) { try store.rename("Inbox", to: "Weekly report") }
        #expect(throws: RoutineError.badName) { try store.rename("Inbox", to: "   ") }
        #expect(throws: RoutineError.notFound) { try store.rename("Gone", to: "Other") }
        #expect(RoutineStore(directory: dir).routines.map(\.name) == ["weekly REPORT", "Inbox"])
    }

    @Test func deleteRemovesOnlyThatRoutine() throws {
        let dir = scratchDir()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        let store = RoutineStore(directory: dir)
        try store.save(name: "Monday report", plan: Self.report)
        try store.save(name: "Inbox", plan: Self.other)
        try store.delete("MONDAY report")
        #expect(store.routines.map(\.name) == ["Inbox"])
        #expect(RoutineStore(directory: dir).routines.map(\.name) == ["Inbox"])
        #expect(throws: RoutineError.notFound) { try store.delete("Monday report") }
    }

    @Test func namesFollowTheBrainsRules() {
        #expect(RoutineStore.clean(" a\tb  c ") == "a b c")
        #expect(RoutineStore.clean("") == nil)
        #expect(RoutineStore.clean(String(repeating: "x", count: 81)) == nil)
        #expect(RoutineStore.clean(String(repeating: "x", count: 80)) != nil)
        #expect(RoutineStore.clean("bad\u{200B}name") == nil)
        #expect(RoutineStore.key("Monday  Report") == RoutineStore.key("monday report"))
    }

    @Test func lengthsAreCountedTheWayTheBrainCountsThem() throws {
        // The brain counts code points (Python len), not what Swift shows as
        // one character: 41 flags are 82 code points, and a name the brain
        // refuses would make it refuse every routine in routines.set.
        let flags = String(repeating: "\u{1F1F8}\u{1F1EC}", count: 41)
        #expect(flags.count == 41)
        #expect(RoutineStore.clean(flags) == nil)
        #expect(RoutineStore.clean(String(repeating: "\u{1F1F8}\u{1F1EC}", count: 40)) != nil)
        // The popover's suggested name fits too.
        let title = String(repeating: "e\u{301}", count: 60)
        let suggested = RoutineStore.suggestedName(title)
        #expect(suggested.unicodeScalars.count <= RoutineStore.maxNameChars)
        #expect(RoutineStore.clean(suggested) != nil)
        // A plan the brain would refuse for its length stays out of the list.
        var long = Self.other
        long.request = String(repeating: "e\u{301}", count: 300)  // 300 characters, 600 code points
        #expect(!RoutineStore.fitsTheWire(long))
    }

    @Test func thirtyTwoIsTheMostAndBadPlansAreRefused() throws {
        let dir = scratchDir()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        let store = RoutineStore(directory: dir)
        for i in 0..<RoutineStore.maxRoutines { try store.save(name: "r\(i)", plan: Self.other) }
        #expect(throws: RoutineError.full) { try store.save(name: "one more", plan: Self.other) }
        try store.save(name: "r0", plan: Self.report)  // replacing still works when full
        var empty = Self.other
        empty.steps = []
        #expect(throws: RoutineError.badPlan) { try store.save(name: "x", plan: empty) }
        #expect(!RoutineError.full.message.isEmpty)
    }

    @Test func aHandEditedFileKeepsOnlyWhatTheBrainAccepts() throws {
        let dir = scratchDir()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var c = RoutineStore.Contents()
        var empty = Self.other
        empty.steps = []
        c.routines = [NamedRoutine(name: "Inbox", plan: Self.other), NamedRoutine(name: "INBOX", plan: Self.report),
                      NamedRoutine(name: "", plan: Self.other), NamedRoutine(name: "Empty", plan: empty)]
        try JSONEncoder().encode(c).write(to: dir.appendingPathComponent("routines.json"))
        #expect(RoutineStore(directory: dir).routines == [NamedRoutine(name: "Inbox", plan: Self.other)])
        try Data("not json".utf8).write(to: dir.appendingPathComponent("routines.json"))
        #expect(RoutineStore(directory: dir).routines.isEmpty)
    }

    @Test func aFolderOthersCanWriteIsRefused() throws {
        let dir = scratchDir()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: dir.path)
        let store = RoutineStore(directory: dir)
        #expect(throws: RoutineError.folderNotPrivate) { try store.save(name: "Inbox", plan: Self.other) }
        #expect(store.routines.isEmpty)
    }

    @Test func aSavedRoutineDecodesFromTheBrainsTaskUpdate() throws {
        let json = """
        {"task_id": 4, "state": "done", "title": "export this week", "origin": "user", "save_as": "Monday report",
         "routine": {"request": "export this week", "target": "Numbers",
                     "steps": [{"action": "press", "role": "AXButton", "label": "Export"}, {"action": "plan"}]}}
        """
        let t = try JSONDecoder().decode(TaskUpdated.self, from: Data(json.utf8))
        #expect(t.save_as == "Monday report" && t.routine?.steps.count == 2)
        #expect(t.routine?.steps[1] == RoutineStep(action: "plan"))
        #expect(RoutineWords.run("Monday report") == "run Monday report")
    }
}
