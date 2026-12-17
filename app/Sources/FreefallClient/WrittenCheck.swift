import ApplicationServices
import Foundation
import FreefallCore

/// Whether a click on "Reply" or "Log in" opens something to write in, or
/// sends what is already written. The name is the same for both, so the
/// window is: a page with no password field and nothing written in its text
/// fields has nothing to send. Only that yes or no leaves this Mac.
enum WrittenCheck {
    typealias Read<T> = SecureFieldMask.AXRead<T>

    /// Names worth the look. The brain decides what the answer means.
    static func opensAForm(_ name: String) -> Bool {
        name.range(of: #"\b(reply|log[ -]?in|sign[ -]?in)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// True: no password field in `window` and no text in its fields, apart
    /// from search boxes and the browser's own toolbar (the address bar).
    /// False: there is one. Nil: a read failed, or the window was too big to
    /// look through in `limit` seconds. The brain then asks.
    static func nothingWritten<E>(in window: E, role: (E) -> Read<String>, subrole: (E) -> Read<String>, value: (E) -> Read<String>,
                                  children: (E) -> Read<[E]>, now: () -> Double, maxNodes: Int = 20_000, limit: Double = 1) -> Bool? {
        let end = now() + limit
        var stack = [(window, false)]
        var seen = 0
        while let (el, onPage) = stack.popLast() {
            guard seen < maxNodes, now() < end else { return nil }
            seen += 1
            var r = "", sr = ""
            switch role(el) {
            case .value(let v): r = v
            case .absent: break
            case .failed: return nil
            }
            if ElementContext.textRoles.contains(r) || r == "AXSecureTextField" {
                switch subrole(el) {
                case .value(let v): sr = v
                case .absent: break
                case .failed: return nil
                }
                if ElementContext.isSecure(role: r, subrole: sr) { return false }
                if r == "AXSearchField" || sr == "AXSearchField" { continue }
                switch value(el) {
                case .value(let v): if !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
                case .absent: break
                case .failed: return nil
                }
                continue
            }
            if r == "AXToolbar", !onPage { continue }
            switch children(el) {
            case .value(let kids): stack += kids.map { ($0, onPage || r == "AXWebArea") }
            case .absent: break
            case .failed: return nil
            }
        }
        return true
    }

    /// The same for the window around `hit`, live.
    static func nothingWritten(around hit: AXNode) -> Bool? {
        var window = hit
        for _ in 0..<200 where window.role != "AXWindow" {
            guard let p = window.parent else { return nil }
            window = p
        }
        guard window.role == "AXWindow" else { return nil }
        let ax = SecureFieldMask.liveAX
        return nothingWritten(in: window.element, role: { ax.setTimeout($0); return ax.role($0) }, subrole: ax.subrole,
                              value: { el in
                                  var v: CFTypeRef?
                                  let err = AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &v)
                                  guard err == .success, let s = v as? String else { return err == .success ? .failed(.illegalArgument) : Read(err, nil) }
                                  return .value(s)
                              },
                              children: ax.children, now: ax.now)
    }
}
