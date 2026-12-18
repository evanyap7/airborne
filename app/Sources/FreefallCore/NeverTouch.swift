import Foundation

/// Apps the person never lets Airborne see or act in (Settings > Privacy >
/// Never touch), kept as bundle ids. Empty by default. The Mac client only:
/// the Windows and Linux clients do not read this list.
///
/// For every app on the list the Mac client
/// - leaves its windows out of every captured frame (`ScreenFilterPlan`), and
///   Private mode refuses to share it,
/// - refuses every acting command aimed at it, or made while it is in front,
///   with `refusal` (`Executor`),
/// - never reads or sends its buttons and fields (element tables, `ax.query`
///   answers, the focused element in `client.state`).
public struct NeverTouch: Equatable, Sendable {
    /// The bundle ids as the person picked them, trimmed, without duplicates
    /// (compared without case), in a stable order.
    public let bundleIDs: [String]
    private let keys: Set<String>

    public init(_ ids: [String] = []) {
        var seen = Set<String>()
        var kept: [String] = []
        for raw in ids {
            guard let id = Self.cleaned(raw), seen.insert(id.lowercased()).inserted else { continue }
            kept.append(id)
        }
        bundleIDs = kept.sorted { $0.lowercased() < $1.lowercased() }
        keys = seen
    }

    public var isEmpty: Bool { bundleIDs.isEmpty }

    /// Is this bundle id on the list (case does not matter)? Nil is never on it.
    public func contains(_ bundleID: String?) -> Bool {
        guard let id = bundleID.flatMap(Self.cleaned) else { return false }
        return keys.contains(id.lowercased())
    }

    public func adding(_ bundleID: String) -> NeverTouch { NeverTouch(bundleIDs + [bundleID]) }

    public func removing(_ bundleID: String) -> NeverTouch {
        NeverTouch(bundleIDs.filter { $0.lowercased() != bundleID.lowercased() })
    }

    /// A bundle id worth keeping: trimmed, 1-255 characters of letters,
    /// digits, dots, hyphens and underscores. Anything else is dropped.
    static func cleaned(_ raw: String) -> String? {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, id.count <= 255,
              id.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0) }),
              id.unicodeScalars.allSatisfy(\.isASCII) else { return nil }
        return id
    }

    // MARK: Settings

    /// The UserDefaults key the app keeps the list under (an array of strings).
    public static let defaultsKey = "neverTouchApps"

    public static func load(from store: UserDefaults) -> NeverTouch {
        NeverTouch(store.stringArray(forKey: defaultsKey) ?? [])
    }

    public func save(to store: UserDefaults) {
        store.set(bundleIDs, forKey: Self.defaultsKey)
    }

    // MARK: Settings copy

    public static let settingsNote = "Apps Airborne never sees or touches, such as your bank, password manager "
        + "or work chat. Their windows are left out of every screenshot, their buttons and fields are never read, "
        + "and Airborne refuses to click, type in or open them."
    public static let settingsMacOnly = "Mac only: the Windows and Linux apps do not have this list yet."

    // MARK: Refusals

    /// The error code the brain reads (`x-client-errors`).
    public static let code = "never_touch"

    /// Commands refused in a never-touch app: everything that posts input,
    /// opens or switches to an app, or reads an app's elements. Saying,
    /// waiting, notes, tasks, drawings, copying a picture to the clipboard
    /// and letting go of held keys or buttons are not. A case added later
    /// must be listed here (no default).
    public static func touches(_ cmd: Command) -> Bool {
        switch cmd {
        case .move, .click, .double, .drag, .scroll, .type, .press, .hold, .holdMouse, .inspect,
             .pressElement, .typeElement, .focusElement, .open:
            return true
        case .release, .releaseMouse, .wait, .say, .done, .note, .taskAdd, .taskActivate, .taskDone,
             .copyRegion, .pointAt, .pointElement, .draw, .clearInk:
            return false
        }
    }

    /// The refusal the brain gets. `app`: the app's name, or nil where its
    /// name may not be sent (Private mode, another app than the shared one).
    public static func refusal(app: String?) -> String {
        let who = app.flatMap(shortName) ?? "That app"
        return "\(code): \(who) is on the never-touch list in Airborne's Settings, so Airborne does not act in it"
    }

    /// What the person reads (the pill and the client log).
    public static func note(app: String?) -> String {
        "\(app.flatMap(shortName) ?? "This app") is on your never-touch list"
    }

    /// A name fit for one line: control characters dropped, at most 60 characters.
    static func shortName(_ name: String) -> String? {
        let flat = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespaces)
        guard !flat.isEmpty else { return nil }
        return flat.count > 60 ? String(flat.prefix(59)) + "…" : flat
    }
}

// MARK: - Capture: what the whole-display filter leaves out

/// The whole-display capture filter: Airborne's own windows as
/// `OwnWindowFilter` says, and every running app on the never-touch list
/// left out entirely.
public enum ScreenFilterPlan: Equatable, Sendable {
    /// Leave these processes out, except these windows (Airborne's own that stay).
    case excludeApps(pids: [Int32], exceptWindows: [UInt32])
    /// Leave only these windows out: Airborne is shown and no app on the list runs.
    case excludeWindows([UInt32])

    public struct App: Equatable, Sendable {
        public var pid: Int32
        public var bundleID: String?
        public init(pid: Int32, bundleID: String?) {
            self.pid = pid
            self.bundleID = bundleID
        }
    }

    public struct Window: Equatable, Sendable {
        public var id: UInt32
        public var pid: Int32?
        public init(id: UInt32, pid: Int32?) {
            self.id = id
            self.pid = pid
        }
    }

    /// `own`: what to do with Airborne's windows; `me`: Airborne's pid;
    /// `apps` and `windows`: what is running and shown now.
    public static func choose(own: OwnWindowFilter, me: Int32, apps: [App], windows: [Window],
                              neverTouch: NeverTouch) -> ScreenFilterPlan {
        let listed = apps.filter { $0.pid != me && neverTouch.contains($0.bundleID) }.map(\.pid)
        switch own {
        case .excludeApp(let except):
            return .excludeApps(pids: [me] + listed, exceptWindows: except)
        case .excludeWindows(let ids):
            if listed.isEmpty { return .excludeWindows(ids) }
            if ids.isEmpty { return .excludeApps(pids: listed, exceptWindows: []) }
            // Airborne shown except some of its windows, and apps to leave
            // out: one filter cannot do both, so Airborne is left out too and
            // its other windows are kept (one it opens later shows after the
            // next filter change).
            let keep = windows.filter { $0.pid == me && !ids.contains($0.id) }.map(\.id)
            return .excludeApps(pids: [me] + listed, exceptWindows: keep)
        }
    }

    /// The never-touch processes this plan leaves out (never Airborne itself).
    public func hidden(me: Int32) -> Set<Int32> {
        switch self {
        case .excludeApps(let pids, _): return Set(pids).subtracting([me])
        case .excludeWindows: return []
        }
    }
}
