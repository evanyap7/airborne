import Foundation

/// Routines the user saved: a name for a task Airborne did, which the brain
/// can do again without the model (`routines.set`, protocol/README.md).
///
/// Stored only on this Mac, in `routines.json` in the app's support folder
/// (~/Library/Application Support/Freefall; folder 0700, file 0600), never in
/// user defaults. The app supplies every routine to the brain when a session
/// opens and after each change. A plan holds the request, the app and the
/// buttons and fields by role and label: no typed values, keys or
/// coordinates (the brain builds it that way and refuses anything else).
public final class RoutineStore {
    public struct Contents: Codable, Equatable, Sendable {
        public var version = 1
        public var routines: [NamedRoutine] = []
        public init() {}
    }

    /// The brain holds at most this many (MAX_ROUTINES in server/routines.py).
    public static let maxRoutines = 32
    /// The longest name the brain accepts.
    public static let maxNameChars = 80

    public let directory: URL
    public var url: URL { directory.appendingPathComponent("routines.json") }
    public private(set) var routines: [NamedRoutine] = []

    /// ~/Library/Application Support/Freefall, beside history.json.
    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Freefall", isDirectory: true)
    }

    public init(directory: URL = RoutineStore.defaultDirectory) {
        self.directory = directory
        routines = load().routines
    }

    public func load() -> Contents {
        guard let d = try? Data(contentsOf: url),
              let c = try? JSONDecoder().decode(Contents.self, from: d) else { return Contents() }
        var kept = Contents()
        // A hand-edited file: only what the brain would accept, first of each name.
        for r in c.routines where Self.fitsTheWire(r.plan) {
            guard let name = Self.clean(r.name), !kept.routines.contains(where: { Self.key($0.name) == Self.key(name) }),
                  kept.routines.count < Self.maxRoutines else { continue }
            kept.routines.append(NamedRoutine(name: name, plan: r.plan))
        }
        return kept
    }

    /// How the brain compares names: spaces collapsed, case ignored.
    public static func key(_ name: String) -> String {
        name.split(whereSeparator: \.isWhitespace).joined(separator: " ").folding(options: .caseInsensitive, locale: nil)
    }

    /// The name with its spaces collapsed, or nil when the brain would refuse
    /// it: empty, longer than `maxNameChars`, or holding control characters.
    public static func clean(_ name: String) -> String? {
        let t = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        // Code points, as the brain counts (Python len), not Swift characters.
        guard !t.isEmpty, t.unicodeScalars.count <= maxNameChars else { return nil }
        let unprintable: Set<Unicode.GeneralCategory> = [.control, .format, .surrogate, .privateUse, .unassigned,
                                                         .lineSeparator, .paragraphSeparator, .spaceSeparator]
        guard !t.unicodeScalars.contains(where: { $0 != " " && unprintable.contains($0.properties.generalCategory) })
        else { return nil }
        return t
    }

    /// A task title cut to a name the brain takes (the popover's suggestion).
    public static func suggestedName(_ title: String) -> String {
        var cut = ""
        for c in title {
            guard cut.unicodeScalars.count + c.unicodeScalars.count <= maxNameChars else { break }
            cut.append(c)
        }
        return cut
    }

    /// The routine saved under `name` (case and spaces ignored).
    public func named(_ name: String) -> NamedRoutine? {
        routines.first { Self.key($0.name) == Self.key(name) }
    }

    /// Save `plan` as `name`. A routine already saved under that name gets
    /// the new plan (and keeps its place); a new one goes last.
    public func save(name: String, plan: RoutinePlan) throws {
        guard let n = Self.clean(name) else { throw RoutineError.badName }
        guard Self.fitsTheWire(plan) else { throw RoutineError.badPlan }
        var next = routines
        if let i = next.firstIndex(where: { Self.key($0.name) == Self.key(n) }) {
            next[i] = NamedRoutine(name: n, plan: plan)
        } else {
            guard next.count < Self.maxRoutines else { throw RoutineError.full }
            next.append(NamedRoutine(name: n, plan: plan))
        }
        try write(next)
    }

    public func rename(_ name: String, to newName: String) throws {
        guard let i = routines.firstIndex(where: { Self.key($0.name) == Self.key(name) }) else { throw RoutineError.notFound }
        guard let n = Self.clean(newName) else { throw RoutineError.badName }
        if routines.indices.contains(where: { $0 != i && Self.key(routines[$0].name) == Self.key(n) }) {
            throw RoutineError.nameTaken
        }
        var next = routines
        next[i].name = n
        try write(next)
    }

    public func delete(_ name: String) throws {
        guard routines.contains(where: { Self.key($0.name) == Self.key(name) }) else { throw RoutineError.notFound }
        try write(routines.filter { Self.key($0.name) != Self.key(name) })
    }

    /// The limits of RoutinePlan in protocol/freefall-protocol.v1.json: the
    /// brain refuses the whole `routines.set` when one plan breaks them.
    public static func fitsTheWire(_ p: RoutinePlan) -> Bool {
        (1...512).contains(p.request.unicodeScalars.count) && (1...256).contains(p.target.unicodeScalars.count)
            && (1...40).contains(p.steps.count)
            && p.steps.allSatisfy { ["press", "focus", "type", "plan"].contains($0.action) }
    }

    /// Write with 0600 in a 0700 folder; refuses a folder another user owns or can write.
    func write(_ next: [NamedRoutine]) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let attrs = try fm.attributesOfItem(atPath: directory.path)
        let owner = (attrs[.ownerAccountID] as? NSNumber)?.uint32Value
        let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        guard owner == getuid(), mode & 0o022 == 0 else { throw RoutineError.folderNotPrivate }
        var c = Contents()
        c.routines = next
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let tmp = directory.appendingPathComponent(".routines.json.tmp")
        try? fm.removeItem(at: tmp)
        guard fm.createFile(atPath: tmp.path, contents: try enc.encode(c), attributes: [.posixPermissions: 0o600]) else {
            throw RoutineError.writeFailed
        }
        if fm.fileExists(atPath: url.path) {
            _ = try fm.replaceItemAt(url, withItemAt: tmp)
        } else {
            try fm.moveItem(at: tmp, to: url)
        }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        routines = next
    }
}

public enum RoutineError: Error, Equatable {
    case badName, badPlan, nameTaken, full, notFound, folderNotPrivate, writeFailed

    /// One plain line for the popover and Settings.
    public var message: String {
        switch self {
        case .badName: return "Give it a name of 1 to \(RoutineStore.maxNameChars) characters."
        case .badPlan: return "This task cannot be saved as a routine."
        case .nameTaken: return "Another routine already has that name."
        case .full: return "You have \(RoutineStore.maxRoutines) routines, the most there can be. Delete one first."
        case .notFound: return "That routine is gone."
        case .folderNotPrivate: return "Could not save: other users can write to the folder it is kept in."
        case .writeFailed: return "Could not save the routine on this Mac."
        }
    }
}

/// What the user says or types to run a routine, and what the Run button sends.
public enum RoutineWords {
    /// The text of the Run button's request (`routine_only`): the brain runs
    /// that exact routine or refuses, never plans the name as a new task.
    public static func run(_ name: String) -> String { "run \(name)" }

    /// The hint under a saved routine.
    public static func hint(_ name: String) -> String { "Say \u{201C}do my \(name)\u{201D} to run it." }
}
