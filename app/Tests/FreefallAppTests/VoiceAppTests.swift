import AVFoundation
import Foundation
@testable import FreefallClient
import FreefallCore
import Testing
@testable import FreefallApp

/// Records what it was asked to say; never makes a sound.
private final class SilentSpeech: SpeechEngine {
    let name = "silent"
    var spoken: [String] = []
    var stops = 0
    var onAudioStart: ((String, String) -> Void)?
    func speak(_ text: String) { spoken.append(text) }
    func stop() { stops += 1 }
}

private final class QuietMic: MicrophoneStreaming {
    var onChunk: ((Data) -> Void)?
    var onLevel: ((Double) -> Void)?
    var deviceID: UInt32?
    func start() throws {}
    func stop() {}
}

/// An AppState on a throwaway settings suite, connected to a session that
/// never opens a socket. Nothing is spoken out loud.
@MainActor
private func voiceState(_ name: String) -> AppState {
    KeychainStore.service = "ai.freefall.voice-app-tests"
    let suite = "ai.freefall.app.voice-tests.\(name)"
    let store = UserDefaults(suiteName: suite)!
    store.removePersistentDomain(forName: suite)
    let s = AppState(store: store, mic: QuietMic())
    s.keyIsSaved = { _ in false }
    s.chatgptSignIn = .chatgpt
    s.agentAccounts = [.codex: .signedIn, .claude: .missing, .antigravity: .missing]
    s.speechModel = ""
    s.provider = "OpenAI"
    s.model = "gpt-6-luna"
    s.captureMode = .screen
    s.consent = Disclosure.Consent(accepted: Set(s.recipients(includeLive: true)))
    s.startAudioWatch = { _ in { } }
    s.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .allowed) }
    s.recordReadiness = { _ in }
    s.session = ClientSession(config: SessionConfig())
    s.status = .connected
    return s
}

@MainActor @Test func theTalkKeysAndATypedRequestSilenceEveryVoice() {
    let s = voiceState("barge-in")
    let reply = SilentSpeech(), test = SilentSpeech()
    s.session?.speaker = reply
    s.testVoice = test
    s.ask("open notes")
    #expect(reply.stops >= 1 && test.stops == 1)
    s.startListening()
    #expect(reply.stops >= 2 && test.stops == 2)
    s.stopListening()
}

@MainActor @Test func checkVoiceShowsTheResultAndClearsWhenTheVoiceChanges() async {
    let s = voiceState("check")
    s.voiceOn = true
    s.voiceEngine = .voicestudio
    var asked: [String] = []
    s.runVoiceCheck = { voice, _ in
        asked.append(voice)
        return VoiceCheck.Result(ok: false, message: "VoiceStudio is not open. Open it and try again.")
    }
    s.checkVoice()
    #expect(s.voiceCheck == .checking)
    let end = Date().addingTimeInterval(2)
    while s.voiceCheck == .checking && Date() < end { try? await Task.sleep(nanoseconds: 10_000_000) }
    #expect(asked == [SpeechSettings.voiceStudioDefaultVoice])  // "Default" is the fast voice
    #expect(s.voiceCheck == .done(VoiceCheck.Result(ok: false, message: "VoiceStudio is not open. Open it and try again.")))
    s.voiceName = "kokoro:af_heart"
    #expect(s.voiceCheck == nil)  // that answer was about the old voice
}

@MainActor @Test func theWarmerFollowsTheVoiceSettingsAndIsNeverStartedByTests() async {
    let s = voiceState("warm")
    var asked = 0
    s.voiceWarmer = VoiceWarmer(load: { _ in asked += 1; throw URLError(.cannotConnectToHost) },
                                repeating: { _, _ in { } })
    s.voiceOn = true
    #expect(s.voiceWarmer.voice == nil)  // the on-device voice: nothing to warm
    s.voiceEngine = .voicestudio
    #expect(s.voiceWarmer.voice == SpeechSettings.voiceStudioDefaultVoice)
    s.voiceName = "kokoro:af_heart"
    #expect(s.voiceWarmer.voice == "kokoro:af_heart")
    s.voiceOn = false
    #expect(s.voiceWarmer.voice == nil)
    try? await Task.sleep(nanoseconds: 50_000_000)
    #expect(asked == 0)  // only the app delegate starts it
}

@MainActor @Test func aCheckStillRunningWhenTheVoiceChangesNeverShowsItsAnswer() async {
    let s = voiceState("check-stale")
    s.voiceOn = true
    s.voiceEngine = .voicestudio
    var release = false
    s.runVoiceCheck = { _, _ in
        while !release { try? await Task.sleep(nanoseconds: 5_000_000) }
        return VoiceCheck.Result(ok: true, message: "Ready. Replies start in 0.4 s.", firstAudio: 0.4)
    }
    s.checkVoice()
    #expect(s.voiceCheck == .checking)
    s.voiceName = "kokoro:af_heart"  // another voice while the old one is checked
    #expect(s.voiceCheck == nil)
    release = true
    try? await Task.sleep(nanoseconds: 100_000_000)
    #expect(s.voiceCheck == nil)  // the answer was about the old voice
}

@MainActor @Test func onlyALineTheVoiceSaysPutsOffTheWarmUp() async {
    let s = voiceState("warm-use")
    var clock: TimeInterval = 1_000
    s.voiceWarmer = VoiceWarmer(load: { req in (Data(), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!) },
                                now: { clock }, repeating: { _, _ in { } })
    s.voiceOn = true
    s.voiceEngine = .voicestudio
    let reply = SilentSpeech()
    s.session?.speaker = reply  // never the real VoiceStudio
    s.wire(s.session!)
    #expect(await s.voiceWarmer.tick())
    clock += VoiceWarmSchedule.every
    // A reply that is only code says nothing: VoiceStudio was not used.
    s.session?.handle(Envelope(type: EventType.say, ts: 0, data: ["text": .string("```\nls -la\n```")]))
    #expect(reply.spoken.isEmpty)
    #expect(await s.voiceWarmer.tick())
    clock += VoiceWarmSchedule.every
    // A spoken line did use it: no warm-up for another few minutes.
    s.session?.handle(Envelope(type: EventType.say, ts: 0, data: ["text": .string("Done.")]))
    #expect(reply.spoken == ["Done."])
    #expect(await !s.voiceWarmer.tick())
}
