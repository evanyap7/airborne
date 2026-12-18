import Foundation

/// Settings > Coding agent: hand coding work to a headless coding agent
/// (Claude Code, Codex) by voice. The brain does the work (src/freefall/handoff.py);
/// the app keeps the switch, the folder list and the command, and starts its
/// brain with `serve --handoff <json>` while it is on. Pure, so it is tested
/// without a window.
public enum CodingAgent {
    /// A folder the agent may work in, and the name the user says for it.
    public struct Folder: Codable, Equatable, Hashable, Sendable, Identifiable {
        public var name: String
        public var path: String
        public var id: String { path }
        public init(name: String, path: String) {
            self.name = name
            self.path = path
        }
    }

    /// Claude Code in print mode: JSON output, file edits accepted inside the
    /// working folder only. Never a flag that skips its permission checks.
    public static let defaultCommand = "claude -p --output-format json --permission-mode acceptEdits"

    /// The same refusals as the brain's `check_command` (handoff.py).
    static let skipFlags: Set<String> = ["--dangerously-skip-permissions", "--allow-dangerously-skip-permissions",
                                         "--dangerously-bypass-approvals-and-sandbox", "--yolo"]
    static let skipValues: Set<String> = ["bypasspermissions", "danger-full-access"]
    static let shells: Set<String> = ["sh", "bash", "zsh", "fish", "dash", "ksh", "csh", "tcsh", "env", "osascript", "xargs"]

    /// A typed command line as arguments, without a shell: spaces separate,
    /// quotes group, a backslash keeps the next character. Nothing is
    /// expanded. Nil when a quote is left open.
    public static func arguments(_ line: String) -> [String]? {
        var out: [String] = []
        var current = ""
        var inWord = false
        var quote: Character?
        var escaped = false
        for ch in line {
            if escaped {
                current.append(ch)
                escaped = false
                inWord = true
                continue
            }
            if let q = quote {
                if ch == q {
                    quote = nil
                } else if ch == "\\" && q == "\"" {
                    escaped = true
                } else {
                    current.append(ch)
                }
                continue
            }
            if ch == "\\" {
                escaped = true
            } else if ch == "'" || ch == "\"" {
                quote = ch
                inWord = true
            } else if ch.isWhitespace {
                if inWord { out.append(current) }
                current = ""
                inWord = false
            } else {
                current.append(ch)
                inWord = true
            }
        }
        if quote != nil || escaped { return nil }
        if inWord { out.append(current) }
        return out
    }

    /// Why this command will not run, in plain words, or nil.
    public static func problem(command: String) -> String? {
        guard let args = arguments(command) else { return "A quote is not closed." }
        guard let program = args.first, !program.isEmpty else { return "Set a command, for example: \(defaultCommand)" }
        let name = (program as NSString).lastPathComponent.lowercased()
        if shells.contains(name) { return "Name the agent itself, not a shell (\(name))." }
        for arg in args.dropFirst() {
            let low = arg.lowercased()
            let flag = low.split(separator: "=", maxSplits: 1).first.map(String.init) ?? low
            // A value anywhere in the argument: `-c sandbox_mode="danger-full-access"`,
            // a `--settings` JSON with "defaultMode": "bypassPermissions".
            if skipFlags.contains(flag) || skipValues.contains(where: { low.contains($0) }) {
                return "Remove \(arg): it turns off the agent's permission checks."
            }
        }
        return nil
    }

    /// A folder picked in Settings, named after its last part.
    public static func folder(path: String) -> Folder {
        let clean = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        return Folder(name: (clean as NSString).lastPathComponent, path: clean)
    }

    // MARK: Never-touch apps

    /// The places that belong to the apps on the never-touch list (Settings >
    /// Privacy): each app's bundle and its own data folder
    /// (~/Library/Containers/<bundle id>). The coding agent never works in
    /// one, and is never one of them. `bundlePath`: where an app is
    /// installed, nil when it is not.
    public static func neverTouchPlaces(_ list: NeverTouch, home: String,
                                        bundlePath: (String) -> String?) -> [String] {
        list.bundleIDs.flatMap { id in
            [bundlePath(id), (home as NSString).appendingPathComponent("Library/Containers/\(id)")].compactMap { $0 }
        }
    }

    /// `path` is one of `places` or lies inside one (whole path parts only:
    /// /Applications/Mail.app is not inside /Applications/Mai).
    public static func inside(_ path: String, _ places: [String]) -> Bool {
        let parts = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
        return places.contains { place in
            let root = URL(fileURLWithPath: place).standardizedFileURL.pathComponents
            return root.count > 1 && parts.count >= root.count && Array(parts.prefix(root.count)) == root
        }
    }

    /// Why this folder is not handed to the agent, or nil.
    public static func problem(folder: Folder, neverTouch places: [String]) -> String? {
        inside(folder.path, places)
            ? "Left out: it belongs to an app on your never-touch list (Settings > Privacy)." : nil
    }

    /// Why this command will not run, also when its program lies inside an
    /// app on the never-touch list, or nil.
    public static func problem(command: String, neverTouch places: [String]) -> String? {
        if let why = problem(command: command) { return why }
        if let program = arguments(command)?.first, program.hasPrefix("/") || program.hasPrefix("~"),
           inside((program as NSString).expandingTildeInPath, places) {
            return "That program belongs to an app on your never-touch list (Settings > Privacy)."
        }
        return nil
    }

    /// Arguments for the brain the app starts: nothing while off, or while
    /// the command is refused (the brain then keeps handing off off), else
    /// `--handoff` and the settings as JSON with sorted keys, so the same
    /// settings always give the same argument. A folder that belongs to a
    /// never-touch app (`neverTouch`, from `neverTouchPlaces`) is left out,
    /// so the brain cannot pick it by name.
    public static func serveArguments(enabled: Bool, folders: [Folder], command: String,
                                      neverTouch places: [String] = []) -> [String] {
        guard enabled, problem(command: command, neverTouch: places) == nil, let args = arguments(command) else { return [] }
        let folders = folders.filter { problem(folder: $0, neverTouch: places) == nil }
        struct Payload: Encodable {
            let enabled: Bool
            let folders: [Folder]
            let command: [String]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(Payload(enabled: true, folders: folders, command: args)),
              let json = String(data: data, encoding: .utf8) else { return [] }
        return ["--handoff", json]
    }
}
