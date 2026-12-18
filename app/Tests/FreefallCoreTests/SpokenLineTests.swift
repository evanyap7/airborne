import Testing
@testable import FreefallCore

/// What the voice reads of a reply: the first sentence, short, and never
/// code, a file path or a web address spelled out. The bubble keeps the
/// whole text.
struct SpokenLineTests {
    @Test func onlyTheFirstSentenceIsSpoken() {
        #expect(SpokenLine.of("Done. I saved it to your notes and closed the window.") == "Done.")
        #expect(SpokenLine.of("Is this the file you meant? It was edited today.") == "Is this the file you meant?")
        #expect(SpokenLine.of("Found it!  The setting is under Privacy.") == "Found it!")
        #expect(SpokenLine.of("One line without a stop") == "One line without a stop")
        #expect(SpokenLine.of("First line\nSecond line") == "First line")
        #expect(SpokenLine.of("  \n\n  Search is at the top.  ") == "Search is at the top.")
    }

    @Test func dotsInsideASentenceDoNotEndIt() {
        #expect(SpokenLine.of("Version 2.5 is out. Update now.") == "Version 2.5 is out.")
        #expect(SpokenLine.of("Use a short name, e.g. Notes. Then save.") == "Use a short name, e.g. Notes.")
        #expect(SpokenLine.of("Dr. Lee replied. Open it?") == "Dr. Lee replied.")
        #expect(SpokenLine.of("\"Send it.\" That is what I typed.") == "\"Send it.\"")
    }

    @Test func aLongSentenceIsCutAtAWord() throws {
        let long = String(repeating: "word ", count: 80) + "end."
        let spoken = try #require(SpokenLine.of(long))
        #expect(spoken.count <= SpokenLine.maxCharacters)
        #expect(spoken.hasSuffix("word"))
        #expect(!spoken.hasSuffix(" "))
    }

    @Test func webAddressesAreSaidByTheirSiteName() {
        #expect(SpokenLine.of("I opened https://www.apple.com/mac/compare/?modelList=a,b for you.")
                == "I opened apple.com for you.")
        #expect(SpokenLine.of("It is at http://example.org.") == "It is at example.org.")
        #expect(SpokenLine.of("See [the guide](https://docs.example.com/a/b) for more.") == "See the guide for more.")
        #expect(SpokenLine.of("Try www.bbc.co.uk/news today.") == "Try bbc.co.uk today.")
    }

    @Test func filePathsAreSaidByTheirLastName() {
        #expect(SpokenLine.of("Saved to /Users/evan/Documents/Reports/q3-summary.pdf.") == "Saved to q3-summary.pdf.")
        #expect(SpokenLine.of("It is in ~/Downloads/ now.") == "It is in Downloads now.")
        #expect(SpokenLine.of("Run ./scripts/build.sh first.") == "Run build.sh first.")
        // Not paths: a fraction, and/or.
        #expect(SpokenLine.of("Half of it, 1/2, and/or more.") == "Half of it, 1/2, and/or more.")
    }

    @Test func relativePathsAreSaidByTheirFileName() {
        #expect(SpokenLine.of("I changed app/Sources/FreefallCore/SpokenLine.swift for you.")
                == "I changed SpokenLine.swift for you.")
        #expect(SpokenLine.of("Open src/freefall/safety/gate.py. It has the rules.") == "Open gate.py.")
        // Not paths: a date, TCP/IP, and/or.
        #expect(SpokenLine.of("Due 1/2/2026 over TCP/IP and/or Wi-Fi.") == "Due 1/2/2026 over TCP/IP and/or Wi-Fi.")
    }

    @Test func codeIsNeverReadOut() {
        #expect(SpokenLine.of("Run `npm install` in the terminal.") == "Run npm install in the terminal.")
        #expect(SpokenLine.of("I typed `let x = foo(bar)[0];` into the editor.")
                == "I typed the code on screen into the editor.")
        #expect(SpokenLine.of("Here is the script:\n```\nfor f in *.txt; do echo $f; done\n```\nIt lists them.")
                == "Here is the script:")
        #expect(SpokenLine.of("```\nprint(1)\n```") == nil)  // only code: nothing to say
        #expect(SpokenLine.of("```swift\nlet a = 1") == nil)  // an unclosed block is code to the end
    }

    @Test func markdownMarksAreDropped() {
        #expect(SpokenLine.of("**Done.** It is saved.") == "Done.")
        #expect(SpokenLine.of("## Summary\nThree files changed.") == "Summary")
        #expect(SpokenLine.of("- First, open Settings.\n- Then pick Voice.") == "First, open Settings.")
        #expect(SpokenLine.of("> Quoted reply here.") == "Quoted reply here.")
    }

    @Test func blankAndSymbolOnlyRepliesAreNotSpoken() {
        #expect(SpokenLine.of("") == nil)
        #expect(SpokenLine.of("   \n ") == nil)
        #expect(SpokenLine.of("---") == nil)
    }
}
