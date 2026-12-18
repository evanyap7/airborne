import AVFoundation
import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// Records what the on-device voice was asked to do; never makes a sound.
final class FakeSynth: SpeechSynthesizing {
    var spoken: [String] = []
    var stops: [AVSpeechBoundary] = []
    weak var delegate: (any AVSpeechSynthesizerDelegate)?
    func speak(_ utterance: AVSpeechUtterance) { spoken.append(utterance.speechString) }
    func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool { stops.append(boundary); return true }
}

/// Barge-in: the voice goes quiet the moment the user starts talking (the
/// talk keys, the start of speech in Live mode, a typed request), for every
/// engine: playback stops, queued lines are dropped, a request in flight is
/// cancelled. Offline: fake engines, fake fetches, no sound.
@Suite struct BargeInTests {
    typealias Box = GuideTests.Box

    func sayEnvelope(_ text: String) -> Envelope { Envelope(type: EventType.say, ts: 0, data: ["text": .string(text)]) }

    func waitUntil(_ cond: () -> Bool, timeout: Double = 2) async {
        let end = Date().addingTimeInterval(timeout)
        while !cond() && Date() < end { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    // MARK: Every path the user starts talking by

    @MainActor @Test func pushToTalkStopsTheVoice() {
        let s = ClientSession(config: SessionConfig())
        let fake = FakeSpeech()
        s.speaker = fake
        s.handle(sayEnvelope("A long answer that is still being read out."))
        s.beginTalk()
        #expect(fake.stops == 1)
    }

    @MainActor @Test func aTypedRequestStopsTheVoice() {
        let s = ClientSession(config: SessionConfig())
        let fake = FakeSpeech()
        s.speaker = fake
        s.handle(sayEnvelope("A long answer that is still being read out."))
        s.sendText("open notes")
        #expect(fake.stops == 1)
    }

    @MainActor @Test func speechStartingInLiveModeStopsTheVoice() {
        let s = ClientSession(config: SessionConfig())
        let fake = FakeSpeech()
        s.speaker = fake
        s.handle(sayEnvelope("Still reading the last answer."))
        s.startLive()  // turning Live on is the user starting to talk
        #expect(fake.stops == 1)
        s.handle(Envelope(type: EventType.liveActivity, ts: 0, data: ["who": "user", "active": true]))
        #expect(fake.stops == 2)
        // The end of the user's speech and the agent's own turns are not barge-in.
        s.handle(Envelope(type: EventType.liveActivity, ts: 0, data: ["who": "user", "active": false]))
        s.handle(Envelope(type: EventType.liveActivity, ts: 0, data: ["who": "agent", "active": true]))
        #expect(fake.stops == 2)
    }

    // MARK: A correction said while a task runs

    /// The user holds the talk keys to correct the running task. A line the
    /// task says meanwhile shows in the bubble, but the voice never talks
    /// over the correction; once the keys come up the voice talks again.
    @MainActor @Test func aLineTheTaskSaysWhileTheUserCorrectsItIsNotSpokenOverThem() {
        let s = ClientSession(config: SessionConfig())
        let fake = FakeSpeech()
        s.speaker = fake
        var now: TimeInterval = 100
        s.uptime = { now }
        s.handle(sayEnvelope("Opening Mail."))
        #expect(fake.spoken == ["Opening Mail."])
        s.beginTalk()  // "no, use Outlook"
        #expect(fake.stops == 1)
        s.handle(sayEnvelope("Writing the draft now."))
        #expect(fake.spoken == ["Opening Mail."])
        now += 3
        s.endAudio()
        s.handle(sayEnvelope("Switching to Outlook."))
        #expect(fake.spoken == ["Opening Mail.", "Switching to Outlook."])
    }

    /// A press whose release never came (the microphone failed to start,
    /// or the key-up was lost) cannot keep the voice quiet for good.
    @MainActor @Test func aTalkThatNeverEndedDoesNotMuteTheVoiceForGood() {
        let s = ClientSession(config: SessionConfig())
        let fake = FakeSpeech()
        s.speaker = fake
        var now: TimeInterval = 100
        s.uptime = { now }
        s.beginTalk()
        s.cancelTalk()  // the microphone did not start
        s.handle(sayEnvelope("Done."))
        #expect(fake.spoken == ["Done."])
        s.beginTalk()
        now += ClientSession.talkHoldMax + 1
        s.handle(sayEnvelope("Still here."))
        #expect(fake.spoken == ["Done.", "Still here."])
    }

    /// The Mac's own transcript of a correction the brain could not
    /// transcribe goes out like a typed request: a line that began speaking
    /// after the keys came up goes quiet too.
    @MainActor @Test func aCorrectionTranscribedOnThisMacStopsTheVoice() {
        let s = ClientSession(config: SessionConfig())
        let fake = FakeSpeech()
        s.speaker = fake
        s.handle(sayEnvelope("Opening Mail."))
        s.finishOnDevice("no, use Outlook", after: ErrorEvent(code: "audio", message: "no speech key"))
        #expect(fake.stops == 1)
    }

    // MARK: Each engine stops for real

    @Test func onDeviceVoiceStopsAtOnceAndDropsItsQueue() {
        let synth = FakeSynth()
        let tts = SystemSpeech(synth: synth)
        tts.speak("First line.")
        tts.speak("Second line.")
        #expect(synth.spoken == ["First line.", "Second line."])
        tts.stop()
        // .immediate stops mid-word and empties AVSpeechSynthesizer's queue.
        #expect(synth.stops == [.immediate])
    }

    /// A fetch that never sends a byte until cancelled (a cold VoiceStudio
    /// loading its model), and records when its request is cancelled.
    static func hangingFetch(requests: Box<[URLRequest]>, cancelled: Box<Int>) -> OpenAISpeech.Fetch {
        { req in
            requests.value.append(req)
            return AsyncThrowingStream { c in
                c.onTermination = { _ in cancelled.value += 1 }
            }
        }
    }

    @Test func voiceStudioStopCancelsTheRequestStillInFlight() async {
        let sink = FakeSink()
        let fallback = FakeSpeech()
        let reqs = Box<[URLRequest]>([])
        let cancelled = Box(0)
        let tts = OpenAISpeech.voiceStudio(voice: SpeechSettings.voiceStudioDefaultVoice, sink: sink, fallback: fallback,
                                           fetch: Self.hangingFetch(requests: reqs, cancelled: cancelled))
        tts.speak("first line")
        tts.speak("a queued line that must never be fetched")
        await waitUntil { reqs.value.count == 1 }
        tts.stop()
        await waitUntil { cancelled.value == 1 }
        #expect(cancelled.value == 1)  // the request in flight is cancelled, not left to finish
        #expect(sink.flushes == 1)
        #expect(fallback.stops == 1)  // the on-device fallback is silenced too
        try? await Task.sleep(nanoseconds: 200_000_000)
        #expect(reqs.value.count == 1)  // the queued line was dropped
        #expect(sink.chunks.isEmpty && fallback.spoken.isEmpty)  // and nothing speaks late
    }

    @Test func cloudVoiceStopCancelsItsStreamAndDropsTheQueue() async {
        let sink = FakeSink()
        let reqs = Box<[URLRequest]>([])
        let cancelled = Box(0)
        let chunk = Data(repeating: 1, count: 4_800)
        let fetch: OpenAISpeech.Fetch = { req in
            reqs.value.append(req)
            return AsyncThrowingStream { c in
                let t = Task {
                    for _ in 0..<50 {
                        try? await Task.sleep(nanoseconds: 30_000_000)
                        if Task.isCancelled { break }
                        c.yield(chunk)
                    }
                    c.finish()
                }
                c.onTermination = { _ in cancelled.value += 1; t.cancel() }
            }
        }
        let tts = OpenAISpeech(key: "k", sink: sink, fetch: fetch)
        tts.speak("one long line")
        tts.speak("a queued line")
        await waitUntil { !sink.chunks.isEmpty }
        tts.stop()
        let played = sink.chunks.count
        await waitUntil { cancelled.value == 1 }
        try? await Task.sleep(nanoseconds: 200_000_000)
        #expect(cancelled.value == 1)
        #expect(sink.chunks.count == played && sink.flushes == 1)
        #expect(reqs.value.count == 1)
    }

    @Test func aFailedLineAfterAStopNeverFallsBackToTheMacVoice() async {
        // The stop cancels the request, which fails it: that failure must not
        // make the on-device voice say the line the user just talked over.
        let fallback = FakeSpeech()
        let started = Box(false)
        let tts = OpenAISpeech.voiceStudio(voice: "demo0001", sink: FakeSink(), fallback: fallback, fetch: { _ in
            AsyncThrowingStream { c in
                started.value = true
                c.onTermination = { _ in c.finish(throwing: URLError(.cancelled)) }
            }
        })
        tts.speak("hello")
        await waitUntil { started.value }
        tts.stop()
        try? await Task.sleep(nanoseconds: 200_000_000)
        #expect(fallback.spoken.isEmpty)
    }
}

/// The voice says the first sentence of a reply; the bubble keeps it all.
@Suite struct FirstSentenceTests {
    @MainActor @Test func onlyTheFirstSentenceOfASayLineIsSpoken() {
        let s = ClientSession(config: SessionConfig())
        let fake = FakeSpeech()
        s.speaker = fake
        var shown: [String] = []
        s.events.say = { shown.append($0) }
        let reply = "Saved it to ~/Documents/notes.txt. I also opened https://example.com/a/b for you."
        s.handle(Envelope(type: EventType.say, ts: 0, data: ["text": .string(reply)]))
        #expect(fake.spoken == ["Saved it to notes.txt."])
        #expect(shown == [reply])  // the full text is still shown
        // A reply that is only code says nothing.
        s.handle(Envelope(type: EventType.say, ts: 0, data: ["text": .string("```\nls -la\n```")]))
        #expect(fake.spoken.count == 1)
    }
}

/// Each engine says when a line's first audio starts, and the session logs
/// how long that took from the line arriving. No sound: fake players.
@Suite struct FirstAudioTimingTests {
    typealias Box = GuideTests.Box

    func waitUntil(_ cond: () -> Bool, timeout: Double = 2) async {
        let end = Date().addingTimeInterval(timeout)
        while !cond() && Date() < end { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    @Test func theOnDeviceVoiceReportsWhenALineStarts() {
        let synth = FakeSynth()
        let tts = SystemSpeech(synth: synth)
        var starts: [String] = []
        tts.onAudioStart = { line, engine in starts.append("\(engine): \(line)") }
        tts.speak("  Hello there.  ")
        // AVSpeechSynthesizer calls its delegate when the utterance starts.
        synth.delegate?.speechSynthesizer?(AVSpeechSynthesizer(), didStart: AVSpeechUtterance(string: "Hello there."))
        #expect(starts == ["system: Hello there."])
    }

    @Test func voiceStudioReportsTheFirstChunkOfEachLineOnce() async {
        let sink = FakeSink()
        let chunk = Data(repeating: 1, count: 4_800)
        let starts = Box<[String]>([])
        let tts = OpenAISpeech.voiceStudio(voice: SpeechSettings.voiceStudioDefaultVoice, sink: sink, fetch: { _ in
            AsyncThrowingStream { c in c.yield(chunk); c.yield(chunk); c.finish() }
        })
        tts.onAudioStart = { line, engine in starts.value.append("\(engine): \(line)") }
        tts.speak("One.")
        tts.speak("Two.")
        await waitUntil { sink.chunks.count == 4 }
        #expect(starts.value == ["voicestudio: One.", "voicestudio: Two."])
    }

    @Test func aFallbackLineIsReportedByTheMacVoice() async {
        let fallback = FakeSpeech()
        let tts = OpenAISpeech.voiceStudio(voice: "demo0001", sink: FakeSink(), fallback: fallback,
                                           fetch: { _ in AsyncThrowingStream { $0.finish(throwing: URLError(.timedOut)) } })
        let starts = Box<[String]>([])
        tts.onAudioStart = { line, engine in starts.value.append("\(engine): \(line)") }
        #expect(fallback.onAudioStart != nil)  // handed down, so the Mac voice's start is timed too
        fallback.onAudioStart?("hello", "fake")
        #expect(starts.value == ["fake: hello"])
    }

    @MainActor @Test func theSessionLogsTheTimeFromTheLineToItsFirstAudio() {
        let s = ClientSession(config: SessionConfig())
        let clock = Box<TimeInterval>(50)
        s.voiceLatency = VoiceLatency(now: { clock.value })
        let fake = FakeSpeech()
        s.speaker = fake
        var logs: [String] = []
        s.events.log = { logs.append($0) }
        s.handle(Envelope(type: EventType.say, ts: 0, data: ["text": .string("Done. It is saved.")]))
        clock.value += 0.35
        fake.onAudioStart?("Done.", "fake")
        #expect(logs.last == "voice: first audio 0.35 s after the reply (fake); 1 of the last 1 within 1 s")
        // A line the user talked over is never timed.
        s.handle(Envelope(type: EventType.say, ts: 0, data: ["text": .string("Second answer.")]))
        s.stopSpeaking()
        fake.onAudioStart?("Second answer.", "fake")
        #expect(logs.filter { $0.hasPrefix("voice: first audio") }.count == 1)
    }
}
