import Foundation
import Testing
@testable import FreefallClient

/// The VoiceStudio voice: VoiceStudio's OpenAI-compatible speech endpoint on
/// this Mac, with one of its saved voices. Nothing leaves the Mac, no key.
struct VoiceStudioSpeechTests {
    typealias Box = GuideTests.Box

    @Test func voiceStudioDefaultsToAFastKokoroVoice() throws {
        let tts = try #require(Speech.make(SpeechSettings(enabled: true, engine: .voicestudio), openAIKey: { nil }) as? OpenAISpeech)
        let data = try #require(tts.request(for: "hi").httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(SpeechSettings.voiceStudioDefaultVoice.hasPrefix("kokoro:"))
        #expect(body["model"] as? String == "mlx-audio")
        #expect(body["voice"] as? String == String(SpeechSettings.voiceStudioDefaultVoice.dropFirst("kokoro:".count)))
        #expect(body["num_step"] == nil)  // OmniVoice's setting, not Kokoro's
    }

    @Test func kokoroVoicesAreListedWithTheirOwnIDs() {
        #expect(!SpeechSettings.kokoroVoices.isEmpty)
        #expect(SpeechSettings.kokoroVoices.allSatisfy { $0.id.hasPrefix("kokoro:") })
        #expect(SpeechSettings.kokoroVoices.contains { $0.id == SpeechSettings.voiceStudioDefaultVoice })
    }

    @Test func aSavedVoiceUsesOmniVoiceOnTheLocalServerWithoutAKey() throws {
        let s = SpeechSettings(enabled: true, engine: .voicestudio, voice: "demo0001")
        let tts = try #require(Speech.make(s, openAIKey: { "sk-never-sent" }) as? OpenAISpeech)
        let req = tts.request(for: "Done, it's in your notes.")
        #expect(req.url == SpeechSettings.voiceStudioEndpoint)
        #expect(req.url?.host == "127.0.0.1")
        #expect(req.value(forHTTPHeaderField: "Authorization") == nil)  // the OpenAI key stays home
        let data = try #require(req.httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["model"] as? String == "omnivoice")
        #expect(body["voice"] as? String == "demo0001")
        #expect(body["response_format"] as? String == "pcm")
        #expect(body["num_step"] as? Int == SpeechSettings.voiceStudioSteps)
        #expect(body["input"] as? String == "Done, it's in your notes.")
        // A cold VoiceStudio takes about 30 s: the line is not held that long,
        // the on-device voice says it instead.
        #expect(req.timeoutInterval == OpenAISpeech.voiceStudioWait && req.timeoutInterval <= 10)
    }

    @Test func aPickedVoiceStudioVoiceIsSentAsIs() throws {
        let s = SpeechSettings(enabled: true, engine: .voicestudio, voice: "53e47a8b")
        let tts = try #require(Speech.make(s, openAIKey: { nil }) as? OpenAISpeech)
        let data = try #require(tts.request(for: "hi").httpBody)
        let body = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(body?["voice"] as? String == "53e47a8b")
    }

    @Test func voiceStudioClosedFallsBackToTheMacVoice() async {
        let fallback = FakeSpeech()
        let errors = Box<[String]>([])
        let tts = OpenAISpeech.voiceStudio(voice: "demo0001", sink: FakeSink(), fallback: fallback,
                                           fetch: { _ in AsyncThrowingStream { $0.finish(throwing: URLError(.cannotConnectToHost)) } })
        tts.onError = { errors.value.append($0) }
        tts.speak("hello")
        let end = Date().addingTimeInterval(2)
        while fallback.spoken.isEmpty && Date() < end { try? await Task.sleep(nanoseconds: 10_000_000) }
        #expect(fallback.spoken == ["hello"])
        #expect(errors.value.first?.contains("VoiceStudio") == true)
    }

    @Test func voiceListKeepsSavedVoicesAndDropsOpenAINames() {
        let json = #"""
        {"voices":[
          {"voice_id":"alloy","name":"Alloy","type":"openai_alias","id":"alloy"},
          {"voice_id":"demo0001","name":"Demo Voice","type":"profile","language":"English","id":"demo0001"},
          {"voice_id":"53e47a8b","name":"Evan","type":"profile","language":"Auto","id":"53e47a8b"}
        ]}
        """#
        let rows = VoiceStudio.voices(from: Data(json.utf8))
        #expect(rows.map(\.id) == ["demo0001", "53e47a8b"])
        #expect(rows.map(\.name) == ["Demo Voice", "Evan"])
        #expect(VoiceStudio.voices(from: Data("not json".utf8)).isEmpty)
    }
}
