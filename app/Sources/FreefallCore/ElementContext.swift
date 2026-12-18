import Foundation

/// What the brain's safety gate reads around an element besides its own
/// name: the dialog it sits in and, for an element with no name, its nearest
/// named ancestor. Pure rules, so they are testable without the
/// Accessibility API.
public enum ElementContext {
    public static let dialogLimit = 200
    public static let nameLimit = 120
    public static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"]
    public static let pressRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXMenuButton", "AXPopUpButton",
        "AXLink", "AXDisclosureTriangle", "AXMenuBarItem", "AXTab",
    ]
    /// How far out from the hit element a click looks for its control.
    public static let clickDepth = 4

    /// A container whose title and text make the context of the buttons in
    /// it: a sheet, a dialog or alert window, or a web page's dialog (a group
    /// with subrole AXApplicationDialog or AXApplicationAlertDialog, from
    /// role="dialog" and role="alertdialog"). An OK button under "Delete
    /// “Report 12”? This cannot be undone." is a delete. Titled groups are
    /// not: a settings pane titled "Notifications for sent mail" would make
    /// every switch in it ask.
    public static func isDialog(role: String, subrole: String, title: String) -> Bool {
        role == "AXSheet" || role == "AXDialog" || subrole == "AXDialog" || subrole == "AXSystemDialog"
            || subrole == "AXApplicationDialog" || subrole == "AXApplicationAlertDialog"
    }

    /// Containers that open on top of an app for a moment: an open menu, a
    /// popover, a sheet, a dialog or alert window. What sits in one is what
    /// the user is looking at, and controls behind it are often covered, so
    /// the element table lists it first (`layer`).
    public static func layer(role: String, subrole: String) -> String? {
        switch role {
        case "AXMenu": return "menu"
        case "AXPopover": return "popover"
        case "AXSheet": return "sheet"
        case "AXDialog": return "dialog"
        default:
            return subrole == "AXDialog" || subrole == "AXSystemDialog" || subrole == "AXApplicationDialog"
                || subrole == "AXApplicationAlertDialog" ? "dialog" : nil
        }
    }

    /// The dialog's title, then its texts, on one line and capped.
    public static func dialogText(title: String, texts: [String], limit: Int = dialogLimit) -> String {
        let parts = ([title] + texts).map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .filter { !$0.isEmpty }
        var seen = Set<String>()
        let unique = parts.filter { seen.insert($0).inserted }
        return String(unique.joined(separator: " ").prefix(limit))
    }

    /// The name an element is reported by: title, description, placeholder,
    /// then help (tooltip). Empty when it has none of them.
    public static func name(title: String, label: String, placeholder: String, help: String) -> String {
        let n = [title, label, placeholder, help].first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
        return String(n.prefix(nameLimit))
    }

    /// The name an unnamed element inherits for its children: its own title
    /// or description, else the one it inherited. Windows pass theirs on
    /// to nobody: a document title ("Blog post draft") says nothing about
    /// the buttons in it.
    public static func ancestor(role: String, ownName: String, inherited: String) -> String {
        if role == "AXWindow" { return "" }
        return ownName.isEmpty ? inherited : String(ownName.prefix(nameLimit))
    }

    /// An unnamed control is listed when it has a tooltip or a named
    /// ancestor, so a pixel click on it can still be named for the gate.
    public static func listsUnnamed(pressable: Bool, help: String, ancestor: String) -> Bool {
        pressable && !(help.isEmpty && ancestor.isEmpty)
    }

    /// Browser address bars, by exact identifier (Safari, Firefox) or exact
    /// name (the Chromium browsers' name, Firefox's placeholder), lowercase.
    /// The same lists as the brain's gate (`search_or_address_field`).
    public static let addressBarIDs: Set<String> = ["web_browser_address_and_search_field", "urlbar-input"]
    public static let addressBarNames: Set<String> = ["address and search bar", "search or enter address"]

    /// A field a click selects the whole of, so what is typed next replaces
    /// it: a search field or a browser's address bar, as when a person clicks
    /// into one. Focus through Accessibility left the caret at the start, and
    /// a search landed in front of the old address. A field merely named like
    /// one ("Email address", "Search notes") is a form field: the caret stays
    /// where the click puts it. Never a password field.
    public static func clickSelectsAll(role: String, subrole: String, identifier: String, names: [String]) -> Bool {
        if isSecure(role: role, subrole: subrole) { return false }
        if role == "AXSearchField" || (role == "AXTextField" && subrole == "AXSearchField") { return true }
        guard role == "AXTextField" || role == "AXComboBox" else { return false }
        if addressBarIDs.contains(identifier.trimmingCharacters(in: .whitespaces).lowercased()) { return true }
        return names.contains { addressBarNames.contains($0.trimmingCharacters(in: .whitespaces).lowercased()) }
    }

    /// A password field: never read, and nothing under it either.
    public static func isSecure(role: String, subrole: String) -> Bool {
        role == "AXSecureTextField" || subrole == "AXSecureTextField"
    }

    /// A dialog's title and the text in it (static texts, a bounded walk,
    /// never under a password field), for the gate: "Delete “Report 12”?
    /// This cannot be undone."
    public static func dialogText<N: ContextNode>(of d: N, title: String, maxNodes: Int = 80) -> String {
        var texts: [String] = []
        var stack = Array(d.children.reversed())
        var seen = 0
        while let n = stack.popLast(), seen < maxNodes {
            seen += 1
            let role = n.role
            if isSecure(role: role, subrole: n.subrole) { continue }
            if role == "AXStaticText", let v = n.value, !v.isEmpty { texts.append(v) }
            stack.append(contentsOf: n.children.reversed())
        }
        return dialogText(title: title, texts: texts)
    }

    /// What a click on `hit` acts on: `hit`, then what encloses it, out to the
    /// first control, as `Executor.axClick` looks for it. Without a control
    /// the last one is whatever is there. Empty for a password field.
    public static func clickPath<N: ContextNode>(from hit: N) -> [N] {
        var out: [N] = []
        var node: N? = hit
        while let n = node, out.count < clickDepth {
            let role = n.role
            if isSecure(role: role, subrole: n.subrole) { return [] }
            out.append(n)
            if textRoles.contains(role) || pressRoles.contains(role) { break }
            node = n.parent
        }
        return out
    }

    /// The dialog text an open container inherits when the walk starts at
    /// the container itself rather than at its window: that of its nearest
    /// dialog ancestor, up to and including its window. A popover in a
    /// "Delete account? This cannot be undone." dialog keeps that text for
    /// the gate. "" when no ancestor up to the window is a dialog.
    public static func inheritedDialogText<N: ContextNode>(_ n: N, maxDepth: Int = 32) -> String {
        var p = n.parent
        var depth = 0
        while let a = p, depth < maxDepth {
            depth += 1
            let own = a.title.isEmpty ? a.label : a.title
            if isDialog(role: a.role, subrole: a.subrole, title: own) { return dialogText(of: a, title: own) }
            if a.role == "AXWindow" || a.role == "AXApplication" { return "" }
            p = a.parent
        }
        return ""
    }
}

/// A node of the accessibility tree as the context rules read it: AXNode
/// in the client, a small fake tree in tests.
public protocol ContextNode {
    var role: String { get }
    var subrole: String { get }
    var title: String { get }
    var label: String { get }
    var value: String? { get }
    var children: [Self] { get }
    var parent: Self? { get }
}
