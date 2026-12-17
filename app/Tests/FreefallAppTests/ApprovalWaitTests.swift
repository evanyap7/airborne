import Foundation
import Testing
@testable import FreefallApp

/// How long an approval waits: a minute unless the user picks less, never
/// under ten seconds. The old 1 to 10 s setting is not carried over.
@MainActor
@Test func approvalsWaitAMinuteByDefault() {
    let suite = "ai.freefall.app.approval-wait-tests"
    guard let store = UserDefaults(suiteName: suite) else { return }
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }
    store.set(3, forKey: "countdown")
    let state = AppState(store: store)
    #expect(state.approvalWait == 60)
    state.approvalWait = 5
    #expect(state.approvalWait == 10)
    state.approvalWait = 90
    #expect(state.approvalWait == 60)
    state.approvalWait = 30
    #expect(AppState(store: store).approvalWait == 30)
}
