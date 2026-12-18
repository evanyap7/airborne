import Foundation
import Testing
@testable import FreefallClient

/// Settings > Voice > Check voice for VoiceStudio: is it open, does the
/// chosen voice exist, how long to the first audio. Stubbed transport and a
/// fake clock: nothing reaches VoiceStudio, nothing is played, no waiting.
@Suite struct VoiceCheckTests {
    typealias Box = GuideTests.Box

    static let voicesJSON = #"""
    {"voices":[
      {"voice_id":"alloy","name":"Alloy","type":"openai_alias","id":"alloy"},
      {"voice_id":"demo0001","name":"Demo Voice","type":"profile","language":"English","id":"demo0001"}
    ],
    "engines":[
      {"id":"omnivoice","available":true,"preset_voices":[]},
      {"id":"mlx-audio","available":true,"preset_voices":["bm_george","af_heart"]}
    ]}
    """#

    static func ok(_ url: URL?, _ status: Int = 200) -> URLResponse {
        HTTPURLResponse(url: url ?? SpeechSettings.voiceStudioEndpoint, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    /// The voices answer, then speech whose first audio comes after `waits`
    /// seconds on the fake clock (one entry per speech request).
    struct Stub {
        let clock = Box<TimeInterval>(1_000)
        let speechRequests = Box<[URLRequest]>([])
        let loads = Box<[URLRequest]>([])
        var voices: Result<(Data, Int), URLError> = .success((Data(VoiceCheckTests.voicesJSON.utf8), 200))
        var waits: [TimeInterval] = [0.4]
        var speechError: Error?

        func run(_ voice: String) async -> VoiceCheck.Result {
            let clock = clock, speech = speechRequests, loads = loads
            let voices = voices, waits = waits, speechError = speechError
            return await VoiceCheck.run(
                voice: voice,
                load: { req in
                    loads.value.append(req)
                    switch voices {
                    case .success(let (data, status)): return (data, VoiceCheckTests.ok(req.url, status))
                    case .failure(let e): throw e
                    }
                },
                fetch: { req in
                    speech.value.append(req)
                    let wait = waits[min(speech.value.count - 1, waits.count - 1)]
                    return AsyncThrowingStream { c in
                        clock.value += wait
                        if let speechError { c.finish(throwing: speechError); return }
                        c.yield(Data(repeating: 0, count: 4_800))
                        c.finish()
                    }
                },
                now: { clock.value })
        }
    }

    @Test func voiceStudioClosedSaysToOpenIt() async {
        var stub = Stub()
        stub.voices = .failure(URLError(.cannotConnectToHost))
        let r = await stub.run(SpeechSettings.voiceStudioDefaultVoice)
        #expect(!r.ok)
        #expect(r.message == "VoiceStudio is not open. Open it and try again.")
        #expect(stub.speechRequests.value.isEmpty)  // nothing more is asked of a closed app
        #expect(stub.loads.value.first?.url?.host == "127.0.0.1")
    }

    @Test func voiceStudioAnsweringWithAnErrorSaysToRestartIt() async {
        var stub = Stub()
        stub.voices = .success((Data(), 500))
        let r = await stub.run(SpeechSettings.voiceStudioDefaultVoice)
        #expect(!r.ok && r.message == "VoiceStudio did not answer (HTTP 500). Quit and reopen it, then try again.")
    }

    @Test func aFastVoiceIsReadyWithItsFirstAudioTime() async throws {
        let stub = Stub()
        let r = await stub.run("kokoro:bm_george")
        #expect(r.ok)
        #expect(r.message == "Ready. Replies start in 0.4 s.")
        #expect(abs((r.firstAudio ?? 0) - 0.4) < 1e-9)
        let req = try #require(stub.speechRequests.value.first)
        #expect(req.url == SpeechSettings.voiceStudioEndpoint)
        let body = try JSONSerialization.jsonObject(with: try #require(req.httpBody)) as? [String: Any]
        #expect(body?["voice"] as? String == "bm_george" && body?["model"] as? String == "mlx-audio")
        // A cold VoiceStudio takes about 30 s to load: the check waits for it.
        #expect(req.timeoutInterval >= 60)
    }

    @Test func aColdStartIsTriedAgainForTheWarmTime() async {
        var stub = Stub()
        stub.waits = [28, 0.4]
        let r = await stub.run("kokoro:bm_george")
        #expect(r.ok)
        #expect(r.message == "Ready. Replies start in 0.4 s. The first try took 28 s while VoiceStudio loaded the voice.")
        #expect(stub.speechRequests.value.count == 2)
    }

    @Test func aSlowSavedVoiceWorksButPointsAtAFastOne() async {
        var stub = Stub()
        stub.waits = [4.2]
        let r = await stub.run("demo0001")
        #expect(r.ok)
        #expect(r.message == "Works, but replies take 4.2 s to start. A fast voice starts in under a second.")
    }

    @Test func tooSlowForAReplyMeansTheMacVoiceSpeaks() async {
        var stub = Stub()
        stub.waits = [12]
        let r = await stub.run("demo0001")
        #expect(!r.ok)
        #expect(r.message == "VoiceStudio took 12 s, longer than a reply waits (10 s), so replies use the voice on this Mac. Pick a fast voice.")
    }

    @Test func aMissingVoiceIsNamed() async {
        let gone = await Stub().run("vanished01")
        #expect(!gone.ok && gone.message == "The saved voice you picked is not in VoiceStudio any more. Pick another voice.")
        let preset = await Stub().run("kokoro:zz_nobody")
        #expect(!preset.ok && preset.message == "VoiceStudio has no voice called zz_nobody. Pick another voice.")
        // A saved voice may be picked by its name too.
        #expect(await Stub().run("Demo Voice").ok)
    }

    @Test func fastVoicesNotSetUpSaySo() async {
        var stub = Stub()
        let off = VoiceCheckTests.voicesJSON.replacingOccurrences(of: #""id":"mlx-audio","available":true"#,
                                                                 with: #""id":"mlx-audio","available":false"#)
        stub.voices = .success((Data(off.utf8), 200))
        let r = await stub.run("kokoro:bm_george")
        #expect(!r.ok && r.message == "VoiceStudio's fast voices are not set up. Install the MLX-Audio engine in VoiceStudio, then try again.")
        var none = Stub()
        none.voices = .success((Data(#"{"voices":[],"engines":[{"id":"omnivoice","available":true}]}"#.utf8), 200))
        let n = await none.run("kokoro:bm_george")
        #expect(!n.ok && n.message == "This VoiceStudio has no fast voices. Update it, or pick a saved voice.")
    }

    @Test func speechErrorsSayWhatToDo() async {
        var licence = Stub()
        licence.speechError = OpenAISpeech.FetchError.status(403)
        #expect(await licence.run("kokoro:bm_george").message
                == "VoiceStudio needs you to accept the voice model's licence. Accept it in VoiceStudio, then try again.")
        var load = Stub()
        load.speechError = OpenAISpeech.FetchError.status(503)
        #expect(await load.run("kokoro:bm_george").message
                == "VoiceStudio could not load the voice. Check its models in VoiceStudio, then try again.")
        var slow = Stub()
        slow.speechError = URLError(.timedOut)
        #expect(await slow.run("kokoro:bm_george").message == "VoiceStudio took over a minute to answer. Quit and reopen it, then try again.")
    }
}
