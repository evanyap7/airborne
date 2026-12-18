import Foundation
@testable import FreefallClient
import FreefallCore
import Testing
@testable import FreefallApp

/// Settings > Privacy > Never touch: empty for a new install, kept as bundle
/// ids under its own key, in a test-only suite (never the app's own domain).
@MainActor
@Suite struct NeverTouchSettingTests {
    static let suite = "ai.freefall.tests.never-touch-settings"

    func store() throws -> UserDefaults {
        let store = try #require(UserDefaults(suiteName: Self.suite))
        store.removePersistentDomain(forName: Self.suite)
        return store
    }

    @Test func theListIsEmptyUntilAppsArePickedAndThePicksAreKept() throws {
        let store = try store()
        defer { store.removePersistentDomain(forName: Self.suite) }
        let state = AppState(store: store)
        #expect(state.neverTouch.isEmpty)
        state.addNeverTouch("com.example.bank")
        state.addNeverTouch("com.example.vault")
        state.addNeverTouch("COM.EXAMPLE.BANK")  // already there
        #expect(store.stringArray(forKey: "neverTouchApps") == ["com.example.bank", "com.example.vault"])
        #expect(AppState(store: store).neverTouch.bundleIDs == ["com.example.bank", "com.example.vault"])
        state.removeNeverTouch("com.example.bank")
        #expect(AppState(store: store).neverTouch.bundleIDs == ["com.example.vault"])
    }

    /// The running apps offered: never Airborne itself, never one already listed.
    @Test func thePickerOffersRunningAppsNotAlreadyListed() {
        let running: [AppState.RunningApp] = [
            .init(name: "Bank", bundleID: "com.example.bank"), .init(name: "Airborne", bundleID: "ai.freefall.app"),
            .init(name: "Notes", bundleID: "com.apple.Notes"), .init(name: "Notes", bundleID: "com.apple.Notes"),
            .init(name: "Helper", bundleID: nil),
        ]
        let offered = AppState.neverTouchChoices(running: running, listed: NeverTouch(["COM.example.bank"]),
                                                 own: "ai.freefall.app")
        #expect(offered == [.init(name: "Notes", bundleID: "com.apple.Notes")])
    }

    /// The Settings note says plainly that only the Mac app keeps the list.
    @Test func theSettingsCopyIsPlainAndSaysMacOnly() {
        #expect(NeverTouch.settingsMacOnly.contains("Mac"))
        #expect(NeverTouch.settingsMacOnly.contains("Windows") && NeverTouch.settingsMacOnly.contains("Linux"))
        for line in [NeverTouch.settingsNote, NeverTouch.settingsMacOnly] {
            #expect(!line.contains("\u{2014}") && line.count < 300)
        }
    }
}
