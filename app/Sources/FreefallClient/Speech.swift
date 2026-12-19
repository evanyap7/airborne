import AVFoundation
import Foundation

/// Spoken replies: every `say` line is spoken as it arrives.
///
/// The default engine is the on-device voice (AVSpeechSynthesizer): no key,
/// no network. The optional cloud voice uses the OpenAI key the app already
/// keeps for the brain, streams PCM and starts playing on the first chunk.
/// It is off by default and falls back to the on-device voice without a key.
/// The VoiceStudio voice sends the line to VoiceStudio's OpenAI-compatible
/// endpoint on this Mac (127.0.0.1, no key): one of its saved voices, more
/// human than the system voices but slower to start. While VoiceStudio is
/// not open, the on-device voice speaks.
/// `stop()` silences any engine at once: the talk keys, the start of speech
/// in Live mode, a typed request, Esc.
public protocol SpeechEngine: AnyObject {
    var name: String { get }
    /// Queue one line; lines play in order.
    func speak(_ text: String)
    /// Stop now and drop everything queued.
    func stop()
    /// A line's first audio started playing: (the line as `speak` got it
    /// trimmed, the engine that played it). Once per line; nil = not asked.
    var onAudioStart: ((_ line: String, _ engine: String) -> Void)? { get set }
}

/// What the user picked in Settings > Voice.
public struct SpeechSettings: Equatable, Sendable {
    public enum Engine: String, CaseIterable, Sendable {
        case system  // on-device, default
        case openai  // cloud, optional
        case voicestudio  // VoiceStudio on this Mac, optional
    }

    /// Spoken replies are opt-in: off unless the user turned them on.
    public var enabled = false
    public var engine: Engine = .system
    /// On-device: an AVSpeechSynthesisVoice identifier (nil = the system
    /// voice for the user's language). Cloud: an OpenAI voice name.
    public var voice: String?
    /// 0...1, 0.5 is normal speed.
    public var rate: Double = 0.5

    public init(enabled: Bool = false, engine: Engine = .system, voice: String? = nil, rate: Double = 0.5) {
        self.enabled = enabled
        self.engine = engine
        self.voice = voice
        self.rate = rate
    }

    public static let cloudVoices = ["alloy", "ash", "coral", "echo", "fable", "nova", "onyx", "sage", "shimmer"]

    /// VoiceStudio's backend port is fixed (its config/app.json).
    public static let voiceStudioEndpoint = URL(string: "http://127.0.0.1:3900/v1/audio/speech")!
    /// VoiceStudio's Kokoro voices (its mlx-audio engine, Apple silicon):
    /// about 0.4 s for a short line once loaded, so replies start at once.
    /// Their ids carry "kokoro:"; any other VoiceStudio voice is one of its
    /// saved voices (OmniVoice), which sounds like its recording but needs
    /// about 4 s a line.
    public static let kokoroVoices: [(id: String, name: String)] = [
        ("kokoro:bm_george", "George (British, fast)"),
        ("kokoro:bm_lewis", "Lewis (British, fast)"),
        ("kokoro:bf_emma", "Emma (British, fast)"),
        ("kokoro:am_michael", "Michael (American, fast)"),
        ("kokoro:af_heart", "Heart (American, fast)"),
        ("kokoro:af_bella", "Bella (American, fast)"),
    ]
    public static let voiceStudioDefaultVoice = "kokoro:bm_george"
    /// OmniVoice's quality preset is 32 steps: about 25 s for a short line on
    /// an Apple silicon Mac. 8 speaks the same line in about 4 s.
    public static let voiceStudioSteps = 8
}

public enum Speech {
    /// The engine for these settings, or nil when voice is off. The cloud
    /// voice needs an OpenAI key; without one the on-device voice speaks.
    public static func make(_ s: SpeechSettings, openAIKey: () -> String?) -> SpeechEngine? {
        guard s.enabled else { return nil }
        let local = SystemSpeech(voice: s.engine == .system ? s.voice : nil, rate: s.rate)
        if s.engine == .voicestudio {
            return OpenAISpeech.voiceStudio(voice: s.voice ?? SpeechSettings.voiceStudioDefaultVoice, rate: s.rate, fallback: local)
        }
        if s.engine == .openai, let key = openAIKey()?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            let voice = s.voice.flatMap { SpeechSettings.cloudVoices.contains($0) ? $0 : nil } ?? "alloy"
            return OpenAISpeech(key: key, voice: voice, rate: s.rate, fallback: local)
        }
        return local
    }
}

// MARK: - On-device

/// What `SystemSpeech` drives: AVSpeechSynthesizer, or a recorder in tests.
public protocol SpeechSynthesizing: AnyObject {
    func speak(_ utterance: AVSpeechUtterance)
    func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool
    var delegate: (any AVSpeechSynthesizerDelegate)? { get set }
}

extension AVSpeechSynthesizer: SpeechSynthesizing {}

/// Tells `SystemSpeech` when an utterance starts (the synthesizer holds its
/// delegate weakly, so `SystemSpeech` keeps this).
final class UtteranceStarts: NSObject, AVSpeechSynthesizerDelegate {
    var onStart: ((String) -> Void)?
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        onStart?(utterance.speechString)
    }
}

public final class SystemSpeech: SpeechEngine {
    public let name = "system"
    let synth: SpeechSynthesizing
    /// The voice picked in Settings, if any.
    let chosenVoice: AVSpeechSynthesisVoice?
    let naturalDefault = NaturalDefault()
    var voice: AVSpeechSynthesisVoice? { chosenVoice ?? naturalDefault.voice }
    let rate: Float
    let starts = UtteranceStarts()
    public var onAudioStart: ((String, String) -> Void)?

    /// `voice` nil ("Default"): the most natural voice installed for the
    /// user's language (`best`), else the system's own voice for it.
    public init(voice: String? = nil, rate: Double = 0.5, synth: SpeechSynthesizing = AVSpeechSynthesizer()) {
        self.synth = synth
        self.chosenVoice = voice.flatMap { AVSpeechSynthesisVoice(identifier: $0) }
        if voice == nil { naturalDefault.lookUp() }
        // AVSpeechUtterance's own scale: 0...1, default 0.5.
        let lo = Double(AVSpeechUtteranceMinimumSpeechRate), hi = Double(AVSpeechUtteranceMaximumSpeechRate)
        self.rate = Float(lo + (hi - lo) * min(1, max(0, rate)))
        starts.onStart = { [weak self] line in
            guard let self else { return }
            self.onAudioStart?(line, self.name)
        }
        synth.delegate = starts
    }

    /// The utterance `speak` plays for a line; nil for a blank one.
    public func utterance(_ text: String) -> AVSpeechUtterance? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        let u = AVSpeechUtterance(string: t)
        u.voice = voice
        u.rate = rate
        return u
    }

    public func speak(_ text: String) {
        guard let u = utterance(text) else { return }
        synth.speak(u)  // queued after anything still speaking
    }

    /// Mid-word, and AVSpeechSynthesizer drops every queued utterance.
    public func stop() { _ = synth.stopSpeaking(at: .immediate) }

    /// The voice "Default" speaks with, looked up on a GCD thread. Apple's
    /// lookup (currentLanguageCode, speechVoices) blocks its thread on work it
    /// schedules on Swift's concurrency pool, so making it from a pool thread
    /// deadlocks once every pool thread waits that way: the tests did on a
    /// 3-core CI Mac. Until it answers, the system's own voice for the
    /// language speaks, as it did before "Default" picked a natural voice.
    final class NaturalDefault: @unchecked Sendable {
        private let lock = NSLock()
        private var found: AVSpeechSynthesisVoice?
        var voice: AVSpeechSynthesisVoice? { lock.withLock { found } }

        func lookUp() {
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let id = SystemSpeech.best(for: AVSpeechSynthesisVoice.currentLanguageCode(), among: SystemSpeech.installed)?.id
                let v = id.flatMap { AVSpeechSynthesisVoice(identifier: $0) }
                lock.withLock { found = v }
            }
        }
    }

    /// Installed voices for the Settings picker, most natural first.
    public static var voices: [(id: String, name: String)] { pickerRows(installed) }

    /// What the picker and `best` need to know about one installed voice.
    public struct VoiceInfo: Equatable, Sendable {
        /// Standard voices (compact, Eloquence, the old MacinTalk ones) sound
        /// synthetic; enhanced (Siri natural among them) and premium are
        /// close to a person.
        public enum Quality: Int, Comparable, Sendable {
            case standard, enhanced, premium
            public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
        }

        public var id: String
        public var name: String
        public var language: String
        public var quality: Quality
        /// Bubbles, Bells, Zarvox and the like: never a default, never listed.
        public var novelty = false

        public init(id: String, name: String, language: String, quality: Quality, novelty: Bool = false) {
            self.id = id
            self.name = name
            self.language = language
            self.quality = quality
            self.novelty = novelty
        }
    }

    static var installed: [VoiceInfo] {
        AVSpeechSynthesisVoice.speechVoices().map { v in
            let q: VoiceInfo.Quality
            switch v.quality {
            case .premium: q = .premium
            case .enhanced: q = .enhanced
            default: q = .standard
            }
            return VoiceInfo(id: v.identifier, name: v.name, language: v.language, quality: q,
                             novelty: v.voiceTraits.contains(.isNoveltyVoice))
        }
    }

    /// The voice "Default" speaks with for `locale` (such as "en-GB"): the
    /// highest quality voice of that language, the user's own region first on
    /// a tie. Nil when the language has no voice better than standard, so the
    /// system's own voice for it stays, as before this choice existed.
    public static func best(for locale: String, among voices: [VoiceInfo]) -> VoiceInfo? {
        let lang = locale.split(separator: "-").first.map(String.init)?.lowercased() ?? ""
        func language(_ v: VoiceInfo) -> String { v.language.split(separator: "-").first.map(String.init)?.lowercased() ?? "" }
        return voices
            .filter { !$0.novelty && $0.quality > .standard && language($0) == lang }
            .max { a, b in
                (a.quality, a.language == locale ? 1 : 0) < (b.quality, b.language == locale ? 1 : 0)
            }
    }

    /// Picker rows: (identifier, "Name (language, natural)"), the natural
    /// voices first, novelty voices left out.
    public static func pickerRows(_ voices: [VoiceInfo]) -> [(id: String, name: String)] {
        voices
            .filter { !$0.novelty }
            .sorted { ($1.quality.rawValue, $0.language, $0.name) < ($0.quality.rawValue, $1.language, $1.name) }
            .map { v in
                let tag = v.quality == .premium ? ", premium" : v.quality == .enhanced ? ", natural" : ""
                return (v.id, "\(v.name) (\(v.language)\(tag))")
            }
    }
}

// MARK: - Cloud (OpenAI), streamed

/// Where streamed PCM16 24 kHz mono audio goes. `VoicePlayer` plays it.
public protocol PCMSink: AnyObject {
    func play(_ pcm: Data)
    func flush()
}

extension VoicePlayer: PCMSink {}

public final class OpenAISpeech: SpeechEngine {
    public let name: String
    public static let endpoint = URL(string: "https://api.openai.com/v1/audio/speech")!
    public static let model = "gpt-4o-mini-tts"
    /// 100 ms of PCM16 at 24 kHz: the first chunk played, and each after it.
    static let chunkBytes = 4_800

    /// Bytes of the response body as they arrive; throws on a non-2xx status.
    public typealias Fetch = (URLRequest) -> AsyncThrowingStream<Data, Error>

    /// Nil: no Authorization header (VoiceStudio on this Mac).
    let key: String?
    let endpoint: URL
    let model: String
    /// More body fields, such as VoiceStudio's `num_step`.
    let extra: [String: Any]
    let timeout: TimeInterval
    /// Who speaks, in error messages: "cloud voice" or "VoiceStudio".
    let label: String
    let voice: String
    let speed: Double
    let sink: PCMSink
    let fetch: Fetch
    let fallback: SpeechEngine?
    /// Plain-words errors (never the key), for the client log.
    public var onError: ((String) -> Void)?
    /// Handed to the fallback too, so a line the Mac voice says is timed.
    public var onAudioStart: ((String, String) -> Void)? {
        didSet { fallback?.onAudioStart = onAudioStart }
    }

    private let lock = NSLock()
    private var queue: [String] = []
    private var worker: Task<Void, Never>?
    private var generation = 0

    public init(key: String?, voice: String = "alloy", rate: Double = 0.5, sink: PCMSink = VoicePlayer(),
                fallback: SpeechEngine? = nil, fetch: @escaping Fetch = OpenAISpeech.urlSessionFetch,
                endpoint: URL = OpenAISpeech.endpoint, model: String = OpenAISpeech.model, extra: [String: Any] = [:],
                timeout: TimeInterval = 20, name: String = "openai", label: String = "cloud voice") {
        self.key = key
        self.endpoint = endpoint
        self.model = model
        self.extra = extra
        self.timeout = timeout
        self.name = name
        self.label = label
        self.voice = voice
        // 0.5 -> 1x; 0 -> 0.5x; 1 -> 2x (the API takes 0.25...4).
        self.speed = pow(2, (min(1, max(0, rate)) - 0.5) * 2)
        self.sink = sink
        self.fallback = fallback
        self.fetch = fetch
    }

    /// VoiceStudio on this Mac, PCM at 24 kHz like OpenAI's: a "kokoro:"
    /// voice on its Kokoro engine (mlx-audio), any other `voice` as a saved
    /// voice (a profile id or name) on OmniVoice.
    public static func voiceStudio(voice: String, rate: Double = 0.5, sink: PCMSink = VoicePlayer(),
                                   fallback: SpeechEngine? = nil,
                                   fetch: @escaping Fetch = OpenAISpeech.urlSessionFetch) -> OpenAISpeech {
        let kokoro = voice.hasPrefix("kokoro:")
        return OpenAISpeech(key: nil, voice: kokoro ? String(voice.dropFirst("kokoro:".count)) : voice, rate: rate,
                     sink: sink, fallback: fallback, fetch: fetch,
                     endpoint: SpeechSettings.voiceStudioEndpoint, model: kokoro ? "mlx-audio" : "omnivoice",
                     extra: kokoro ? [:] : ["num_step": SpeechSettings.voiceStudioSteps],
                     // VoiceStudio sends nothing until the line is done (Kokoro
                     // about 0.4 s, OmniVoice about 4 s), and loading a model
                     // takes up to 30 s: the first line after it opens or sat
                     // idle 5 minutes. Past this the on-device voice says the line.
                     timeout: voiceStudioWait, name: "voicestudio", label: "VoiceStudio")
    }

    /// The longest a line waits for VoiceStudio before the on-device voice says it.
    public static let voiceStudioWait: TimeInterval = 10

    public func request(for text: String) -> URLRequest {
        var r = URLRequest(url: endpoint)
        r.httpMethod = "POST"
        r.timeoutInterval = timeout
        if let key { r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["model": model, "input": text, "voice": voice, "response_format": "pcm",
                                   "speed": (speed * 100).rounded() / 100]
        body.merge(extra) { mine, _ in mine }
        r.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return r
    }

    public func speak(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        lock.lock()
        queue.append(String(t.prefix(4_000)))
        let start = worker == nil
        let gen = generation
        if start { worker = Task { [weak self] in await self?.drain(gen) } }
        lock.unlock()
    }

    /// Barge-in: the queue is dropped, the line in flight is cancelled (its
    /// request with it), and what the player already holds is flushed. The
    /// flush runs under the lock `play` takes, so no chunk of the stopped
    /// line is scheduled after it.
    public func stop() {
        lock.lock()
        generation += 1
        queue.removeAll()
        worker?.cancel()
        worker = nil
        sink.flush()
        lock.unlock()
        fallback?.stop()
    }

    /// Schedules `pcm` unless the line was stopped; false when it was.
    func play(_ pcm: Data, _ gen: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard gen == generation, !Task.isCancelled else { return false }
        sink.play(pcm)
        return true
    }

    func next(_ gen: Int) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard gen == generation, !queue.isEmpty else {
            if gen == generation { worker = nil }
            return nil
        }
        return queue.removeFirst()
    }

    func current(_ gen: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return gen == generation && !Task.isCancelled
    }

    /// One line at a time; each line's audio is scheduled while it streams,
    /// so the player starts on the first chunk and lines stay in order.
    func drain(_ gen: Int) async {
        while let text = next(gen) {
            var pending = Data()
            var played = false
            do {
                for try await bytes in fetch(request(for: text)) {
                    guard current(gen) else { return }
                    pending.append(bytes)
                    while pending.count >= Self.chunkBytes {
                        guard play(pending.prefix(Self.chunkBytes), gen) else { return }
                        pending.removeFirst(Self.chunkBytes)
                        if !played { played = true; onAudioStart?(text, name) }
                    }
                }
                guard current(gen) else { return }
                let even = pending.count - pending.count % 2
                if even > 0 {
                    guard play(pending.prefix(even), gen) else { return }
                    if !played { played = true; onAudioStart?(text, name) }
                }
            } catch {
                guard current(gen) else { return }
                onError?("\(label) failed: \(Self.describe(error)); using the on-device voice")
                if !played { fallback?.speak(text) }
            }
        }
    }

    public enum FetchError: Error, Equatable { case status(Int) }

    static func describe(_ error: Error) -> String {
        if case FetchError.status(let code) = error { return "HTTP \(code)" }
        return (error as? URLError).map { "network error \($0.code.rawValue)" } ?? "error"
    }

    /// URLSession streaming: yields the body in pieces as they arrive.
    public static func urlSessionFetch(_ request: URLRequest) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await URLSession.shared.bytes(for: request)
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        throw FetchError.status(http.statusCode)
                    }
                    var buf = Data()
                    buf.reserveCapacity(chunkBytes)
                    for try await b in bytes {
                        buf.append(b)
                        if buf.count >= chunkBytes {
                            continuation.yield(buf)
                            buf = Data()
                            buf.reserveCapacity(chunkBytes)
                        }
                    }
                    if !buf.isEmpty { continuation.yield(buf) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// MARK: - VoiceStudio's saved voices

public enum VoiceStudio {
    static let voicesURL = URL(string: "http://127.0.0.1:3900/v1/audio/voices")!

    /// The saved voices (profiles) in a `/v1/audio/voices` answer, without the
    /// OpenAI voice names VoiceStudio also lists (those all play its default).
    public static func voices(from data: Data) -> [(id: String, name: String)] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["voices"] as? [[String: Any]] else { return [] }
        return list.compactMap { v in
            guard v["type"] as? String == "profile", let id = v["id"] as? String else { return nil }
            return (id, (v["name"] as? String) ?? id)
        }
    }

    /// The saved voices, for the Settings picker; empty while VoiceStudio is not open.
    public static func voices() async -> [(id: String, name: String)] {
        var r = URLRequest(url: voicesURL)
        r.timeoutInterval = 3
        guard let (data, _) = try? await URLSession.shared.data(for: r) else { return [] }
        return voices(from: data)
    }
}
