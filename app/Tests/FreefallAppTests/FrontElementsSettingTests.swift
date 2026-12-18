import Foundation
@testable import FreefallClient
import FreefallCore
import Testing
@testable import FreefallApp

/// Settings > Privacy: "Send the buttons and fields of the app in front".
/// On for a new install, and what the person picks is kept.
@MainActor
@Test func theListOfTheAppInFrontIsOnUntilTurnedOffAndTheChoiceIsKept() {
    let suite = "ai.freefall.app.front-elements-tests"
    guard let store = UserDefaults(suiteName: suite) else { return }
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }
    let state = AppState(store: store)
    #expect(state.frontElements)
    state.frontElements = false
    #expect(store.object(forKey: "frontElements") as? Bool == false)
    #expect(!AppState(store: store).frontElements)
}
