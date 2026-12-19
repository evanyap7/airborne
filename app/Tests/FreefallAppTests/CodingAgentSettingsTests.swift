import Foundation
@testable import FreefallClient
import FreefallCore
import Testing
@testable import FreefallApp

/// Settings > Coding agent: off for a new install, the choices are kept, and
/// the brain the app starts gets them (a change restarts that brain).
@MainActor
@Test func theCodingAgentIsOffUntilTurnedOnAndTheBrainGetsTheSettings() throws {
    let suite = "ai.freefall.app.coding-agent-tests"
    let store = try #require(UserDefaults(suiteName: suite))
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }
    let state = AppState(store: store)
    var restarts = 0
    state.applyBrainSettings = { restarts += 1 }

    #expect(!state.codingAgentOn)
    #expect(state.codingAgentFolders.isEmpty)
    #expect(state.codingAgentCommand == CodingAgent.defaultCommand)
    #expect(!state.brainArguments.contains("--handoff"))

    state.addCodingAgentFolder(path: "/Homes/me/projects/airborne")
    state.addCodingAgentFolder(path: "/Homes/me/projects/airborne")  // listed once
    #expect(state.codingAgentFolders == [CodingAgent.Folder(name: "airborne", path: "/Homes/me/projects/airborne")])
    #expect(restarts == 0)  // off: nothing for the brain to pick up

    state.codingAgentOn = true
    #expect(restarts == 1)
    let i = try #require(state.brainArguments.firstIndex(of: "--handoff"))
    #expect(state.brainArguments[i + 1].contains("/Homes/me/projects/airborne"))

    state.codingAgentCommand = "codex exec --sandbox workspace-write"
    #expect(restarts == 2)
    state.codingAgentCommand = "codex exec --sandbox workspace-write"  // unchanged: no restart
    #expect(restarts == 2)

    let again = AppState(store: store)
    #expect(again.codingAgentOn)
    #expect(again.codingAgentFolders.map(\.name) == ["airborne"])
    #expect(again.codingAgentCommand == "codex exec --sandbox workspace-write")

    state.removeCodingAgentFolder(path: "/Homes/me/projects/airborne")
    #expect(state.codingAgentFolders.isEmpty && restarts == 3)
    state.codingAgentOn = false
    #expect(!state.brainArguments.contains("--handoff") && restarts == 4)
}
