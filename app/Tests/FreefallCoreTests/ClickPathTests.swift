import Foundation
import Testing
@testable import FreefallCore

/// What a click acts on, for the brain's safety gate: the element under the
/// point and what encloses it, out to the control that takes the click.
@Suite struct ClickPathTests {
    final class Node: ContextNode {
        let role: String, subrole: String, title: String, label = "", value: String?
        let children: [Node] = []
        let parent: Node?
        init(_ role: String, _ title: String = "", in parent: Node? = nil, subrole: String = "", value: String? = nil) {
            (self.role, self.title, self.parent, self.subrole, self.value) = (role, title, parent, subrole, value)
        }
    }

    func path(_ n: Node) -> [String] { ElementContext.clickPath(from: n).map { "\($0.role) \($0.title)" } }

    @Test func aHitOnAControlIsTheControl() {
        let window = Node("AXWindow", "Mail")
        #expect(path(Node("AXButton", "Send", in: window)) == ["AXButton Send"])
        #expect(path(Node("AXTextArea", "Message", in: window)) == ["AXTextArea Message"])
    }

    @Test func whatIsDrawnOnAControlLeadsToIt() {
        let link = Node("AXLink", "Profile", in: Node("AXGroup", "Sidebar"))
        #expect(path(Node("AXImage", "Pay now", in: Node("AXGroup", in: link))) == ["AXImage Pay now", "AXGroup ", "AXLink Profile"])
    }

    @Test func aPointOnNoControlEndsOnWhateverIsThere() {
        // As far as the executor looks (Executor.axClick), no further.
        let deep = Node("AXGroup", "d", in: Node("AXGroup", "c", in: Node("AXGroup", "b", in: Node("AXGroup", "a", in: Node("AXButton", "Far")))))
        #expect(path(deep) == ["AXGroup d", "AXGroup c", "AXGroup b", "AXGroup a"])
    }

    @Test func aPasswordFieldIsNeverNamed() {
        #expect(path(Node("AXTextField", "Master key", subrole: "AXSecureTextField")).isEmpty)
        #expect(path(Node("AXStaticText", "dots", in: Node("AXTextField", "Master key", subrole: "AXSecureTextField"))).isEmpty)
    }

    @Test func theQueryAndTheAnswerCarryThePoint() throws {
        let env = try Envelope.decode(#"{"type":"ax.query","id":"e1","ts":1,"data":{"query_id":"ax_2","x":640,"y":300}}"#)
        let q = try env.payload(AXQuery.self)
        #expect(q.x == 640 && q.y == 300)
        let r = AXResult(queryID: "ax_2", app: "Mail", elements: [], at: [640, 300])
        #expect(String(decoding: try JSONEncoder().encode(r), as: UTF8.self).contains("\"at\":[640,300]"))
        let plain = AXResult(queryID: "ax_1", app: "Mail", elements: [])
        #expect(!String(decoding: try JSONEncoder().encode(plain), as: UTF8.self).contains("\"at\""))
    }
}
