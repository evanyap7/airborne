import ApplicationServices
import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// A click into an address bar or a search field in Background mode goes
/// through Accessibility focus, which left the caret at the start of what
/// the field held: "Search for paper kites" opened
/// `paper kitesexample.com`. A person's click selects it, so typing
/// replaces it. Only fake AX attributes; no app is opened.
@Suite struct AddressBarReplaceTests {
    final class Field {
        var value = "example.com"
        var range = NSRange(location: 0, length: 0)  // where AX focus leaves the caret

        func field(secure: Bool = false) -> Executor.AXTextField {
            var field = Executor.AXTextField(isSecure: secure, readValue: { self.value }, isSettable: { _ in true },
                set: { attribute, text in
                    self.value = attribute == kAXValueAttribute ? text :
                        (self.value as NSString).replacingCharacters(in: self.range, with: text)
                    self.range = NSRange(location: (self.value as NSString).length, length: 0)
                    return true
                })
            field.readRange = { self.range }
            field.setRange = { self.range = $0; return true }
            return field
        }
    }

    @Test func addressBarsAndSearchFieldsAreTold() {
        // Chrome, Edge, Brave and Arc name it; Safari and Firefox by identifier; Firefox's placeholder.
        #expect(ElementContext.clickSelectsAll(role: "AXTextField", subrole: "", identifier: "", names: ["Address and search bar"]))
        #expect(ElementContext.clickSelectsAll(role: "AXTextField", subrole: "", identifier: "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD", names: []))
        #expect(ElementContext.clickSelectsAll(role: "AXComboBox", subrole: "", identifier: "urlbar-input", names: []))
        #expect(ElementContext.clickSelectsAll(role: "AXTextField", subrole: "", identifier: "", names: ["", "Search or enter address"]))
        #expect(ElementContext.clickSelectsAll(role: "AXTextField", subrole: "AXSearchField", identifier: "", names: []))
        #expect(ElementContext.clickSelectsAll(role: "AXSearchField", subrole: "", identifier: "", names: []))
    }

    @Test func formFieldsDocumentsAndPasswordsAreNot() {
        // A field merely named like one is a form field: a click there puts the caret where it lands.
        #expect(!ElementContext.clickSelectsAll(role: "AXTextField", subrole: "", identifier: "", names: ["Email address"]))
        #expect(!ElementContext.clickSelectsAll(role: "AXTextField", subrole: "", identifier: "", names: ["Search notes"]))
        #expect(!ElementContext.clickSelectsAll(role: "AXTextArea", subrole: "", identifier: "urlbar-input", names: []))
        #expect(!ElementContext.clickSelectsAll(role: "AXTextField", subrole: "AXSecureTextField", identifier: "", names: ["Address and search bar"]))
    }

    @Test func typingAfterTheClickReplacesWhatTheAddressBarHeld() throws {
        let ex = Executor(mode: .background, poster: RecordingPoster())
        ex.axTypeSettleTimeout = 0
        let input = Field()
        #expect(Executor.selectWhole(input.field()))
        #expect(input.range == NSRange(location: 0, length: 11))
        let out = try #require(ex.axType("paper kites", field: input.field(), planned: []))
        #expect(out.ok && input.value == "paper kites")
    }

    @Test func typingWhatTheSelectedFieldAlreadyHoldsIsNotWrittenTwice() throws {
        // A search box that still shows "paper kites", searched for again:
        // the selection is replaced by the same words, so the value does not
        // change, and that must not count as a failed write and be appended.
        let ex = Executor(mode: .background, poster: RecordingPoster())
        ex.axTypeSettleTimeout = 0
        let input = Field()
        input.value = "paper kites"
        #expect(Executor.selectWhole(input.field()))
        let out = try #require(ex.axType("paper kites", field: input.field(), planned: []))
        #expect(out.ok && input.value == "paper kites")
    }

    @Test func withoutTheSelectionTheSearchLandsBesideTheOldAddress() throws {
        // What happened before: AX focus only.
        let ex = Executor(mode: .background, poster: RecordingPoster())
        ex.axTypeSettleTimeout = 0
        let input = Field()
        _ = try #require(ex.axType("paper kites", field: input.field(), planned: []))
        #expect(input.value == "paper kitesexample.com")
    }

    @Test func anEmptyFieldAPasswordOrAnIgnoredSelectionIsLeftAsItIs() {
        let empty = Field()
        empty.value = ""
        #expect(!Executor.selectWhole(empty.field()))
        let secure = Field()
        #expect(!Executor.selectWhole(secure.field(secure: true)))
        #expect(secure.range == NSRange(location: 0, length: 0))
        let ignored = Field()
        var field = ignored.field()
        field.setRange = { _ in true }  // says yes, selects nothing
        #expect(!Executor.selectWhole(field))
    }
}
