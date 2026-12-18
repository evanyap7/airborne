import Foundation
import FreefallCore

/// One WebSocket to the brain (`/v1/session`). Text frames are JSON
/// envelopes, binary frames are media. Callbacks arrive on the main queue.
public final class BrainConnection: NSObject, URLSessionWebSocketDelegate {
    public let url: URL
    public var onEvent: ((Envelope) -> Void)?
    public var onMedia: ((MediaFrame) -> Void)?
    public var onOpen: (() -> Void)?
    public var onClose: ((String) -> Void)?
    var task: URLSessionWebSocketTask?
    lazy var session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
    public private(set) var isOpen = false
    public private(set) var sentFrames = 0
    public private(set) var sentEvents = 0

    public init(url: URL) { self.url = url }

    public func connect() {
        let t = session.webSocketTask(with: url)
        t.maximumMessageSize = 16 << 20
        task = t
        t.resume()
        receive()
    }

    public func close() {
        task?.cancel(with: .normalClosure, reason: nil)
        isOpen = false
    }

    /// Tests read outgoing events here (no socket needed).
    var sentTap: ((Envelope) -> Void)?

    public func send(_ env: Envelope) {
        guard let text = try? env.encoded() else { return }
        sentEvents += 1
        sentTap?(env)
        task?.send(.string(text)) { [weak self] err in
            if let err { self?.closed("send failed: \(err.localizedDescription)") }
        }
    }

    public func send(media: MediaFrame) {
        sentFrames += 1
        task?.send(.data(media.encoded())) { [weak self] err in
            if let err { self?.closed("send failed: \(err.localizedDescription)") }
        }
    }

    func receive() {
        task?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let e):
                self.closed(e.localizedDescription)
            case .success(let msg):
                if case .string(let s) = msg, let env = try? Envelope.decode(s) {
                    DispatchQueue.main.async { self.onEvent?(env) }
                } else if case .data(let d) = msg, let m = try? MediaFrame.decode(d) {
                    DispatchQueue.main.async { self.onMedia?(m) }
                }
                self.receive()
            }
        }
    }

    // MARK: - Is the brain still there?

    public static let noAnswerAfterWake = "the brain did not answer after the Mac woke"

    /// Replaceable in tests: a WebSocket ping, whose answer may come on any
    /// queue, and something run later on the main queue.
    lazy var ping: (@escaping (Error?) -> Void) -> Void = { [weak self] answer in
        guard let task = self?.task else { return answer(URLError(.notConnectedToInternet)) }
        task.sendPing(pongReceiveHandler: answer)
    }
    var later: (Double, @escaping () -> Void) -> Void = { gap, run in
        DispatchQueue.main.asyncAfter(deadline: .now() + gap, execute: run)
    }
    private var checkTry = 0

    /// Ask the brain to answer (a WebSocket ping). After a sleep the socket
    /// can look open with nobody at the other end. No answer in `timeout`
    /// seconds, or a failed ping: the connection is closed, so `onClose`
    /// runs and the app reconnects. `done` (main queue): true when it answered.
    /// Call on the main queue.
    public func check(timeout: Double, done: @escaping (Bool) -> Void = { _ in }) {
        guard task != nil else { return done(false) }
        checkTry += 1
        let this = checkTry
        var settled = false
        func settle(_ error: Error?) {
            guard !settled, checkTry == this else { return }
            settled = true
            if let error {
                let t = task
                closed(error is TimedOut ? Self.noAnswerAfterWake : "\(Self.noAnswerAfterWake): \(error.localizedDescription)")
                t?.cancel(with: .goingAway, reason: nil)
            }
            done(error == nil)
        }
        ping { error in DispatchQueue.main.async { settle(error) } }
        later(timeout) { settle(TimedOut()) }
    }

    private struct TimedOut: Error {}

    func closed(_ why: String) {
        guard isOpen || task != nil else { return }
        isOpen = false
        task = nil
        DispatchQueue.main.async { self.onClose?(why) }
    }

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        isOpen = true
        DispatchQueue.main.async { self.onOpen?() }
    }

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                           didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
    {
        let r = reason.map { String(decoding: $0, as: UTF8.self) } ?? ""
        closed("closed (\(closeCode.rawValue))\(r.isEmpty ? "" : ": " + r)")
    }
}
