import Foundation

/// What the voice reads of a reply. The bubble shows the whole text; the
/// voice says only its first sentence, at most `maxCharacters` long, so a
/// spoken answer stays short. Code is never read out (a code block is
/// skipped, inline code that is not plain words becomes "the code on
/// screen"), a web address is said by its site name and a file path by its
/// last name, so nothing is spelled out character by character.
public enum SpokenLine {
    /// About ten seconds of speech at the normal rate.
    public static let maxCharacters = 160
    /// Said instead of code that is not plain words.
    static let codeStandIn = "the code on screen"
    /// Said instead of a link with no site name.
    static let linkStandIn = "the link on screen"
    /// A dot after these does not end the sentence.
    static let abbreviations: Set<String> = ["mr", "mrs", "ms", "dr", "st", "vs", "e.g", "i.e", "approx", "fig"]

    /// The line to speak for `reply`; nil when nothing in it is worth saying.
    public static func of(_ reply: String) -> String? {
        var t = reply.replacingOccurrences(of: "\r\n", with: "\n")
        // An unclosed block is code to the end.
        t = replace(#"```[\s\S]*?(?:```|\z)"#, in: t) { _ in "\n" }
        t = replace(#"`([^`\n]+)`"#, in: t) { g in plainWords(g[1]) ? g[1] : codeStandIn }
        t = replace(#"\[([^\]\n]+)\]\([^)\s]+\)"#, in: t) { g in g[1] }
        t = replace(#"(?i)\b(?:https?://|www\.)[^\s<>"'()\[\]]+"#, in: t) { g in
            let (address, tail) = trailingPunctuation(g[0])
            return (site(address) ?? linkStandIn) + tail
        }
        t = replace(#"(?<![\w/.:~])(?:~|\.{1,2})?/[^\s"'()<>]+"#, in: t) { g in
            let (path, tail) = trailingPunctuation(g[0])
            guard let last = path.split(separator: "/").last(where: { $0 != "~" && $0 != "." && $0 != ".." })
            else { return g[0] }
            return String(last) + tail
        }
        // A relative path to a file (src/app/main.swift): its file name. A
        // file extension is required, so 1/2/2026, TCP/IP and and/or stay.
        t = replace(#"(?<![\w/.:~@])(?:[\w.-]+/)+[\w-][\w.-]*\.[A-Za-z][A-Za-z0-9]{0,7}\b"#, in: t) { g in
            String(g[0].split(separator: "/").last ?? "")
        }
        for raw in t.split(separator: "\n") {
            let line = withoutMarks(String(raw))
            guard line.rangeOfCharacter(from: .alphanumerics) != nil else { continue }
            return capped(firstSentence(line))
        }
        return nil
    }

    /// Inline code a voice can say as it is: a word or two, no symbols.
    static func plainWords(_ s: String) -> Bool {
        s.count <= 30 && s.range(of: #"^[A-Za-z0-9 '\-]+$"#, options: .regularExpression) != nil
    }

    /// "https://www.apple.com/mac/" -> "apple.com".
    static func site(_ address: String) -> String? {
        var a = address.lowercased()
        if let r = a.range(of: "://") { a = String(a[r.upperBound...]) }
        a = String(a.prefix { !"/?#:".contains($0) })
        if a.hasPrefix("www.") { a.removeFirst(4) }
        return a.isEmpty ? nil : a
    }

    /// Splits sentence punctuation off the end of a link or path.
    static func trailingPunctuation(_ s: String) -> (String, String) {
        let body = s.reversed().drop { ".,;:!?".contains($0) }
        let kept = String(body.reversed())
        return (kept, String(s.dropFirst(kept.count)))
    }

    /// Without headings, quote marks, list bullets and emphasis.
    static func withoutMarks(_ line: String) -> String {
        var l = line.trimmingCharacters(in: .whitespaces)
        l = replace(#"^(?:#{1,6}\s+|>\s*|[-*+]\s+|\d{1,3}[.)]\s+)"#, in: l) { _ in "" }
        l = l.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "*", with: "")
        l = replace(#"\s+"#, in: l) { _ in " " }
        return l.trimmingCharacters(in: .whitespaces)
    }

    /// Up to the first ".", "!" or "?" followed by a space or the end (with
    /// any closing quote or bracket), skipping a decimal point and the
    /// abbreviations above.
    static func firstSentence(_ line: String) -> String {
        let chars = Array(line)
        let closers: Set<Character> = ["\"", "'", "\u{201D}", "\u{2019}", ")", "]"]
        var i = 0
        while i < chars.count {
            if ".!?".contains(chars[i]) {
                var end = i + 1
                while end < chars.count, closers.contains(chars[end]) { end += 1 }
                if end == chars.count || chars[end].isWhitespace {
                    let word = String(chars[..<i]).split(separator: " ").last.map { $0.lowercased() } ?? ""
                    if chars[i] != "." || !abbreviations.contains(word) {
                        return String(chars[..<end])
                    }
                }
            }
            i += 1
        }
        return line
    }

    /// At most `maxCharacters`, cut at a word.
    static func capped(_ s: String) -> String {
        guard s.count > maxCharacters else { return s }
        var cut = String(s.prefix(maxCharacters))
        if let space = cut.lastIndex(of: " ") { cut = String(cut[..<space]) }
        return cut.trimmingCharacters(in: CharacterSet(charactersIn: ",;:-").union(.whitespaces))
    }

    /// Every match of `pattern` in `s` replaced by `with(groups)`; group 0
    /// is the whole match, a group that did not take part is "".
    static func replace(_ pattern: String, in s: String, with: ([String]) -> String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return s }
        let ns = s as NSString
        var out = ""
        var last = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let groups = (0..<m.numberOfRanges).map { k -> String in
                let r = m.range(at: k)
                return r.location == NSNotFound ? "" : ns.substring(with: r)
            }
            out += with(groups)
            last = m.range.location + m.range.length
        }
        return out + ns.substring(from: last)
    }
}
