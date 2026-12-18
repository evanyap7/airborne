import Foundation
import FreefallCore

/// Takes streamed PCM and drops it: a check or a warm-up never plays a sound.
final class DiscardSink: PCMSink {
    func play(_ pcm: Data) {}
    func flush() {}
}

/// Settings > Voice > Check voice, for the VoiceStudio engine: is VoiceStudio
/// open, does the chosen voice exist, how long until a reply's first audio.
/// The answer is one plain sentence with the fix. Only 127.0.0.1 is asked;
/// the audio it sends back is dropped, never played.
public enum VoiceCheck {
    /// One request, whole body (URLSession.data in the app, a stub in tests).
    public typealias Load = (URLRequest) async throws -> (Data, URLResponse)

    public struct Result: Equatable, Sendable {
        public var ok: Bool
        public var message: String
        /// Seconds from asking to the first audio (warm, when a cold try was repeated).
        public var firstAudio: TimeInterval?

        public init(ok: Bool, message: String, firstAudio: TimeInterval? = nil) {
            self.ok = ok
            self.message = message
            self.firstAudio = firstAudio
        }
    }

    /// The line VoiceStudio is asked to say (and the warm-up's).
    public static let sample = "Hi."
    /// Long enough for VoiceStudio to load a voice (about 30 s).
    static let speechWait: TimeInterval = 60
    /// A first try slower than this is tried again, for the warm time.
    static let coldOver: TimeInterval = 3

    static let notOpen = "VoiceStudio is not open. Open it and try again."

    public static func run(voice: String, rate: Double = 0.5,
                           load: Load = { try await URLSession.shared.data(for: $0) },
                           fetch: @escaping OpenAISpeech.Fetch = OpenAISpeech.urlSessionFetch,
                           now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) async -> Result {
        var list = URLRequest(url: VoiceStudio.voicesURL)
        list.timeoutInterval = 3
        let data: Data
        do {
            let (body, response) = try await load(list)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return Result(ok: false, message: "VoiceStudio did not answer (HTTP \(http.statusCode)). Quit and reopen it, then try again.")
            }
            data = body
        } catch {
            return Result(ok: false, message: notOpen)
        }
        if let problem = voiceProblem(voice, in: data) { return Result(ok: false, message: problem) }

        let tts = OpenAISpeech.voiceStudio(voice: voice, rate: rate, sink: DiscardSink(), fetch: fetch)
        var req = tts.request(for: sample)
        req.timeoutInterval = speechWait
        var first: TimeInterval
        switch await firstAudio(req, fetch: fetch, now: now) {
        case .failure(let message): return Result(ok: false, message: message)
        case .success(let s): first = s
        }
        var cold: TimeInterval?
        if first > coldOver, case .success(let again) = await firstAudio(req, fetch: fetch, now: now) {
            if first - again > 2 { cold = first }
            first = again
        }
        return verdict(first, cold: cold, fast: voice.hasPrefix("kokoro:"))
    }

    /// What is wrong with `voice` going by a `/v1/audio/voices` answer; nil
    /// when it is there, or when the answer does not say (an older VoiceStudio).
    static func voiceProblem(_ voice: String, in data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if voice.hasPrefix("kokoro:") {
            let preset = String(voice.dropFirst("kokoro:".count))
            guard let engines = root["engines"] as? [[String: Any]] else { return nil }
            guard let kokoro = engines.first(where: { $0["id"] as? String == "mlx-audio" }) else {
                return "This VoiceStudio has no fast voices. Update it, or pick a saved voice."
            }
            if kokoro["available"] as? Bool == false {
                return "VoiceStudio's fast voices are not set up. Install the MLX-Audio engine in VoiceStudio, then try again."
            }
            if let presets = kokoro["preset_voices"] as? [String], !presets.isEmpty, !presets.contains(preset) {
                return "VoiceStudio has no voice called \(preset). Pick another voice."
            }
            return nil
        }
        let key = voice.trimmingCharacters(in: .whitespaces).lowercased()
        let saved = VoiceStudio.voices(from: data)
        if saved.contains(where: { $0.id == voice || $0.name.trimmingCharacters(in: .whitespaces).lowercased() == key }) { return nil }
        return "The saved voice you picked is not in VoiceStudio any more. Pick another voice."
    }

    enum Timed { case success(TimeInterval), failure(String) }

    /// Seconds until the first audio bytes of `req`; the rest is not waited for.
    static func firstAudio(_ req: URLRequest, fetch: OpenAISpeech.Fetch, now: () -> TimeInterval) async -> Timed {
        let start = now()
        do {
            for try await bytes in fetch(req) where !bytes.isEmpty {
                return .success(now() - start)
            }
            return .failure("VoiceStudio sent no audio. Pick another voice and try again.")
        } catch OpenAISpeech.FetchError.status(let code) {
            switch code {
            case 403: return .failure("VoiceStudio needs you to accept the voice model's licence. Accept it in VoiceStudio, then try again.")
            case 429: return .failure("VoiceStudio is busy. Try again in a moment.")
            case 503: return .failure("VoiceStudio could not load the voice. Check its models in VoiceStudio, then try again.")
            default: return .failure("VoiceStudio could not speak (HTTP \(code)). Pick another voice and try again.")
            }
        } catch let e as URLError where e.code == .timedOut {
            return .failure("VoiceStudio took over a minute to answer. Quit and reopen it, then try again.")
        } catch {
            return .failure(notOpen)
        }
    }

    static func verdict(_ s: TimeInterval, cold: TimeInterval?, fast: Bool) -> Result {
        let wait = OpenAISpeech.voiceStudioWait
        if s > wait {
            return Result(ok: false, message: "VoiceStudio took \(seconds(s)) s, longer than a reply waits (\(seconds(wait)) s), so replies use the voice on this Mac."
                          + (fast ? " Quit and reopen VoiceStudio, then try again." : " Pick a fast voice."), firstAudio: s)
        }
        if s > VoiceLatency.goal {
            return Result(ok: true, message: "Works, but replies take \(seconds(s)) s to start."
                          + (fast ? " VoiceStudio may be busy; try again." : " A fast voice starts in under a second."), firstAudio: s)
        }
        let note = cold.map { " The first try took \(seconds($0)) s while VoiceStudio loaded the voice." } ?? ""
        return Result(ok: true, message: "Ready. Replies start in \(seconds(s)) s." + note, firstAudio: s)
    }

    /// 0.4 -> "0.4", 28.0 -> "28".
    static func seconds(_ s: TimeInterval) -> String {
        let t = String(format: "%.1f", s)
        return t.hasSuffix(".0") ? String(t.dropLast(2)) : t
    }
}
