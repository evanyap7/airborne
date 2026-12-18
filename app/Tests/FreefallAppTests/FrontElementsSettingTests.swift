import Foundation
@testable import FreefallClient
import FreefallCore
import Testing
@testable import FreefallApp

/// Settings > Privacy: "Send the buttons and fields of the app in front".
/// Off for a new install, and what the person picks is kept.
@MainActor
@Test func theListOfTheAppInFrontIsOffUntilTurnedOnAndTheChoiceIsKept() {
    let suite = "ai.freefall.app.front-elements-tests"
    guard let store = UserDefaults(suiteName: suite) else { return }
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }
    let state = AppState(store: store)
    #expect(!state.frontElements)
    state.frontElements = true
    #expect(store.object(forKey: "frontElements") as? Bool == true)
    #expect(AppState(store: store).frontElements)
}
