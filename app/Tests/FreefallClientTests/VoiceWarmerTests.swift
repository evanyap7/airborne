import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// Keeping VoiceStudio's voice loaded: a tiny warm-up whose audio is dropped,
/// on start and before its 5 idle minutes run out, only while the voice is
/// on, the engine is VoiceStudio and VoiceStudio answers. A fake clock and a
/// fake timer: no real waiting, nothing reaches the VoiceStudio on this Mac.
@Suite struct VoiceWarmerTests {
    typealias Box = GuideTests.Box

    final class Rig: @unchecked Sendable {
        let clock = Box<TimeInterval>(5_000)
        let requests = Box<[URLRequest]>([])
        let open = Box(true)
        let timers = Box<[TimeInterval]>([])
        let cancels = Box(0)
        let fire = Box<[() -> Void]>([])
        lazy var warmer = VoiceWarmer(
            load: { [requests, open] req in
                requests.value.append(req)
                guard open.value else { throw URLError(.cannotConnectToHost) }
                return (Data(), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
            now: { [clock] in clock.value },
            repeating: { [timers, cancels, fire] every, action in
                timers.value.append(every)
                fire.value.append(action)
                return { cancels.value += 1 }
            })
        var speech: [URLRequest] { requests.value.filter { $0.httpMethod == "POST" } }
    }

    static let on = SpeechSettings(enabled: true, engine: .voicestudio)

    func waitUntil(_ cond: () -> Bool, timeout: Double = 2) async {
        let end = Date().addingTimeInterval(timeout)
        while !cond() && Date() < end { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    @Test func warmsOnStartWithATinyRequestWhoseAudioIsDropped() async throws {
        let r = Rig()
        r.warmer.update(Self.on)
        r.warmer.start()  // app start
        await waitUntil { r.speech.count == 1 }
        #expect(r.timers.value == [VoiceWarmSchedule.tick])
        // VoiceStudio is asked whether it is open first, then the warm-up.
        #expect(r.requests.value.map(\.httpMethod) == ["GET", "POST"])
        let req = try #require(r.speech.first)
        #expect(req.url == SpeechSettings.voiceStudioEndpoint && req.url?.host == "127.0.0.1")
        let body = try JSONSerialization.jsonObject(with: try #require(req.httpBody)) as? [String: Any]
        #expect(body?["input"] as? String == VoiceCheck.sample)
        #expect(body?["voice"] as? String == "bm_george")
        #expect(req.timeoutInterval >= 30)  // long enough for a cold load to finish
    }

    @Test func warmsAgainBeforeTheIdleUnloadAndNotSooner() async {
        let r = Rig()
        r.warmer.update(Self.on)
        #expect(await r.warmer.tick())
        r.clock.value += VoiceWarmSchedule.every - 1
        #expect(await !r.warmer.tick())
        r.clock.value += 1
        #expect(await r.warmer.tick())
        #expect(r.speech.count == 2)
        // Under VoiceStudio's 5 minutes, with a tick to spare.
        #expect(VoiceWarmSchedule.every + VoiceWarmSchedule.tick < 300)
    }

    @Test func aSpokenLineCountsAsUse() async {
        let r = Rig()
        r.warmer.update(Self.on)
        #expect(await r.warmer.tick())
        r.clock.value += 200
        r.warmer.used()  // a reply was just spoken: the voice is loaded
        r.clock.value += 100
        #expect(await !r.warmer.tick())
        r.clock.value += VoiceWarmSchedule.every
        #expect(await r.warmer.tick())
    }

    @Test func aClosedVoiceStudioIsNeverWarmedOrOpened() async {
        let r = Rig()
        r.open.value = false
        r.warmer.update(Self.on)
        #expect(await !r.warmer.tick())
        #expect(r.speech.isEmpty)  // only the cheap "are you open" question
        // Opened later: the next tick warms it.
        r.open.value = true
        r.clock.value += VoiceWarmSchedule.tick
        #expect(await r.warmer.tick())
        #expect(r.speech.count == 1)
    }

    @Test func stopsWhenTheVoiceIsOffOrAnotherEngineIsPicked() async {
        let r = Rig()
        r.warmer.start()
        #expect(r.timers.value.isEmpty)  // voice off by default: no timer at all
        r.warmer.update(Self.on)
        #expect(r.timers.value.count == 1)
        await waitUntil { r.speech.count == 1 }
        r.warmer.update(SpeechSettings(enabled: false, engine: .voicestudio))
        #expect(r.cancels.value == 1 && r.warmer.voice == nil)
        r.clock.value += 3_600
        #expect(await !r.warmer.tick())
        r.warmer.update(SpeechSettings(enabled: true, engine: .system))
        #expect(await !r.warmer.tick())
        #expect(r.speech.count == 1 && r.timers.value.count == 1)
    }

    @Test func anotherVoiceIsWarmedAtOnce() async throws {
        let r = Rig()
        r.warmer.update(Self.on)
        #expect(await r.warmer.tick())
        r.warmer.update(SpeechSettings(enabled: true, engine: .voicestudio, voice: "demo0001"))
        #expect(await r.warmer.tick())  // a new voice is a new model to load
        let body = try JSONSerialization.jsonObject(with: try #require(r.speech.last?.httpBody)) as? [String: Any]
        #expect(body?["voice"] as? String == "demo0001" && body?["model"] as? String == "omnivoice")
    }
}

/// A warm-up still waiting on a cold VoiceStudio (about 30 s) is cancelled
/// when the voice is turned off, even after a later tick looked in.
@Suite struct VoiceWarmerCancelTests {
    typealias Box = GuideTests.Box

    func waitUntil(_ cond: () -> Bool, timeout: Double = 2) async {
        let end = Date().addingTimeInterval(timeout)
        while !cond() && Date() < end { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    @Test func turningTheVoiceOffCancelsAWarmUpStillInFlight() async {
        let posts = Box(0), cancelled = Box(0)
        let fire = Box<[() -> Void]>([])
        let warmer = VoiceWarmer(
            load: { [posts, cancelled] req in
                if req.httpMethod == "POST" {
                    posts.value += 1
                    // A cold VoiceStudio: no answer until the request is cancelled.
                    while true {
                        do { try await Task.sleep(nanoseconds: 5_000_000) } catch {
                            cancelled.value += 1
                            throw error
                        }
                    }
                }
                return (Data(), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
            now: { 5_000 },
            repeating: { [fire] _, action in fire.value.append(action); return { } })
        warmer.update(SpeechSettings(enabled: true, engine: .voicestudio))
        warmer.start()
        await waitUntil { posts.value == 1 }
        fire.value.first?()  // the next tick, 30 s later: the warm-up is still out
        try? await Task.sleep(nanoseconds: 50_000_000)
        warmer.update(SpeechSettings(enabled: false, engine: .voicestudio))
        await waitUntil { cancelled.value == 1 }
        #expect(cancelled.value == 1)
        #expect(posts.value == 1)
    }
}
