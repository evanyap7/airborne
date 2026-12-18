import Foundation
import Testing
@testable import FreefallCore

/// Settings > Coding agent: the command line the user types, what is refused
/// before the brain sees it, and the `serve --handoff` argument the brain gets.
@Suite struct CodingAgentTests {
    @Test func aCommandLineSplitsIntoArgumentsWithoutAShell() {
        #expect(CodingAgent.arguments("claude -p --output-format json") == ["claude", "-p", "--output-format", "json"])
        #expect(CodingAgent.arguments("  codex   exec  ") == ["codex", "exec"])
        #expect(CodingAgent.arguments(#"'/Applications/My Agent/agent' -p"#) == ["/Applications/My Agent/agent", "-p"])
        #expect(CodingAgent.arguments(#""/opt/my agent" --flag "a \"b\"""#) == ["/opt/my agent", "--flag", #"a "b""#])
        #expect(CodingAgent.arguments(#"/opt/my\ agent -p"#) == ["/opt/my agent", "-p"])
        // Nothing is expanded: $HOME, ~ and $(...) stay as written.
        #expect(CodingAgent.arguments("agent $HOME ~ $(id)") == ["agent", "$HOME", "~", "$(id)"])
        #expect(CodingAgent.arguments("") == [])
        #expect(CodingAgent.arguments(#"claude "unclosed"#) == nil)
    }

    @Test func theDefaultIsClaudeCodeInPrintModeWithEditsInTheFolderOnly() {
        let args = CodingAgent.arguments(CodingAgent.defaultCommand) ?? []
        #expect(args == ["claude", "-p", "--output-format", "json", "--permission-mode", "acceptEdits"])
        #expect(CodingAgent.problem(command: CodingAgent.defaultCommand) == nil)
        #expect(CodingAgent.problem(command: "codex exec --sandbox workspace-write") == nil)
    }

    @Test func commandsThatSkipPermissionChecksOrRunAShellAreRefused() {
        for bad in ["claude -p --dangerously-skip-permissions", "claude -p --permission-mode bypassPermissions",
                    "claude -p --permission-mode=bypassPermissions", "codex exec --yolo",
                    "codex exec --dangerously-bypass-approvals-and-sandbox", "codex exec -s danger-full-access",
                    #"codex exec -c 'sandbox_mode="danger-full-access"'"#,
                    #"claude -p --settings '{"permissions":{"defaultMode":"bypassPermissions"}}'"#,
                    "sh -c claude", "/bin/zsh -c 'claude -p'", "env claude -p", "", "   ", "claude 'open"] {
            #expect(CodingAgent.problem(command: bad) != nil, "\(bad)")
        }
        #expect(CodingAgent.problem(command: "claude --dangerously-skip-permissions")?.contains("permission checks") == true)
    }

    @Test func aFolderIsNamedAfterItsLastPart() {
        #expect(CodingAgent.folder(path: "/Users/me/projects/airborne/") == CodingAgent.Folder(name: "airborne", path: "/Users/me/projects/airborne"))
        #expect(CodingAgent.folder(path: "/Users/me/Univers-Web-Dev").name == "Univers-Web-Dev")
    }

    @Test func offSendsNothingAndOnSendsTheSettingsAsJSON() throws {
        let folders = [CodingAgent.Folder(name: "airborne", path: "/Users/me/airborne")]
        #expect(CodingAgent.serveArguments(enabled: false, folders: folders, command: CodingAgent.defaultCommand) == [])
        let args = CodingAgent.serveArguments(enabled: true, folders: folders, command: "codex exec")
        #expect(args.count == 2 && args[0] == "--handoff")
        let json = try #require(try JSONSerialization.jsonObject(with: Data(args[1].utf8)) as? [String: Any])
        #expect(json["enabled"] as? Bool == true)
        #expect(json["command"] as? [String] == ["codex", "exec"])
        #expect(json["folders"] as? [[String: String]] == [["name": "airborne", "path": "/Users/me/airborne"]])
        // The same settings give the same argument, so the brain restarts only on a change.
        #expect(args == CodingAgent.serveArguments(enabled: true, folders: folders, command: "codex exec"))
    }

    @Test func aRefusedCommandIsNeverSentSoTheBrainKeepsItOff() {
        let folders = [CodingAgent.Folder(name: "a", path: "/a")]
        #expect(CodingAgent.serveArguments(enabled: true, folders: folders, command: "claude --yolo") == [])
        #expect(CodingAgent.serveArguments(enabled: true, folders: folders, command: "bash -c x") == [])
    }

    // MARK: Never-touch apps

    /// An app on the never-touch list is off limits to the coding agent too:
    /// its bundle and its own data folder are never handed to the brain as a
    /// project, and a program inside its bundle is never run.
    @Test func neverTouchAppsAreNeverACodingAgentsFolderOrProgram() throws {
        let list = NeverTouch(["com.example.bank", "com.example.notinstalled"])
        let places = CodingAgent.neverTouchPlaces(list, home: "/Users/me") { id in
            id == "com.example.bank" ? "/Applications/Bank.app" : nil
        }
        #expect(places == ["/Applications/Bank.app", "/Users/me/Library/Containers/com.example.bank",
                           "/Users/me/Library/Containers/com.example.notinstalled"])
        let folders = [
            CodingAgent.Folder(name: "airborne", path: "/Users/me/airborne"),
            CodingAgent.Folder(name: "Bank.app", path: "/Applications/Bank.app"),
            CodingAgent.Folder(name: "Resources", path: "/Applications/Bank.app/Contents/Resources/"),
            CodingAgent.Folder(name: "Data", path: "/Users/me/Library/Containers/com.example.bank/Data"),
            CodingAgent.Folder(name: "Banking", path: "/Applications/Bank.apps"),  // a name that only starts the same
        ]
        #expect(folders.map { CodingAgent.problem(folder: $0, neverTouch: places) != nil } == [false, true, true, true, false])
        let args = CodingAgent.serveArguments(enabled: true, folders: folders, command: "claude -p", neverTouch: places)
        let json = try #require(try JSONSerialization.jsonObject(with: Data(args[1].utf8)) as? [String: Any])
        let sent = (json["folders"] as? [[String: String]])?.map { $0["name"] ?? "" }
        #expect(sent == ["airborne", "Banking"])
        // A program inside a listed app's bundle: handing off stays off.
        let inBundle = "/Applications/Bank.app/Contents/MacOS/agent -p"
        #expect(CodingAgent.problem(command: inBundle, neverTouch: places)?.contains("never-touch") == true)
        #expect(CodingAgent.serveArguments(enabled: true, folders: folders, command: inBundle, neverTouch: places) == [])
        // An empty list changes nothing.
        #expect(CodingAgent.serveArguments(enabled: true, folders: folders, command: "claude -p", neverTouch: [])
            == CodingAgent.serveArguments(enabled: true, folders: folders, command: "claude -p"))
    }
}
