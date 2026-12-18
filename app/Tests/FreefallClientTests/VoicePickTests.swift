import Foundation
import Testing
@testable import FreefallClient

/// The on-device voice: "Default" speaks with the most natural voice
/// installed for the user's language, and the picker lists those first.
struct VoicePickTests {
    typealias V = SystemSpeech.VoiceInfo

    static let installed: [V] = [
        V(id: "compact.en-GB.Daniel", name: "Daniel", language: "en-GB", quality: .standard),
        V(id: "eloquence.en-GB.Grandpa", name: "Grandpa", language: "en-GB", quality: .standard),
        V(id: "novelty.Bubbles", name: "Bubbles", language: "en-US", quality: .standard, novelty: true),
        V(id: "siri.natural.Gordon", name: "Voice 1", language: "en-AU", quality: .enhanced),
        V(id: "siri.natural.Arthur", name: "Voice 2", language: "en-GB", quality: .enhanced),
        V(id: "compact.fr-FR.Thomas", name: "Thomas", language: "fr-FR", quality: .standard),
    ]

    @Test func defaultPicksTheMostNaturalVoiceInTheUsersOwnLocale() {
        #expect(SystemSpeech.best(for: "en-GB", among: Self.installed)?.id == "siri.natural.Arthur")
    }

    @Test func anotherRegionOfTheSameLanguageBeatsARoboticVoice() {
        // en-SG has no voice of its own: an enhanced English voice beats a compact one.
        let pick = SystemSpeech.best(for: "en-SG", among: Self.installed)
        #expect(pick?.quality == .enhanced)
    }

    @Test func premiumBeatsEnhancedBeatsStandard() {
        let voices = Self.installed + [V(id: "premium.en-US.Zoe", name: "Zoe", language: "en-US", quality: .premium)]
        #expect(SystemSpeech.best(for: "en-GB", among: voices)?.id == "premium.en-US.Zoe")
    }

    @Test func withoutANaturalVoiceTheSystemDefaultStays() {
        // Nothing better than standard for French, nothing at all for Japanese:
        // nil keeps the system's own voice for the language, as before.
        #expect(SystemSpeech.best(for: "ja-JP", among: Self.installed) == nil)
        #expect(SystemSpeech.best(for: "fr-FR", among: Self.installed) == nil)
    }

    @Test func noveltyVoicesAreNeverPicked() {
        let onlyNovelty = [V(id: "novelty.Bubbles", name: "Bubbles", language: "en-US", quality: .standard, novelty: true)]
        #expect(SystemSpeech.best(for: "en-US", among: onlyNovelty) == nil)
    }

    @Test func pickerListsNaturalVoicesFirstAndSaysSo() {
        let rows = SystemSpeech.pickerRows(Self.installed)
        #expect(rows.map(\.id).prefix(2) == ["siri.natural.Gordon", "siri.natural.Arthur"])
        #expect(rows.first?.name == "Voice 1 (en-AU, natural)")
        #expect(rows.contains { $0.name == "Daniel (en-GB)" })
        #expect(!rows.contains { $0.id == "novelty.Bubbles" })
    }
}
