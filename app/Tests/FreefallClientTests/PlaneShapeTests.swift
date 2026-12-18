import CoreGraphics
import SwiftUI
import Testing

@testable import FreefallClient

/// The companion is an aeroplane seen from above. The overlay puts the point (3, 3)
/// of its 28 pt box on the spot it points at and draws the state glyph at (16, 16),
/// so the nose and the middle of the body have to stay there.
@Suite struct PlaneShapeTests {
    let box = CGRect(x: 0, y: 0, width: 28, height: 28)
    var plane: Path { PlaneShape().path(in: box) }

    @Test func theNoseIsTheHotspot() {
        #expect(plane.contains(CGPoint(x: 3.5, y: 3.5)))
        #expect(!plane.contains(CGPoint(x: 2.4, y: 2.4)))
    }

    @Test func theStateGlyphSitsOnTheBody() {
        // The pause bars, the check and the "!" are at most 7 pt across, centred on (16, 16).
        for dx in stride(from: -3.3, through: 3.3, by: 1.1) {
            for dy in stride(from: -3.5, through: 3.5, by: 3.5) {
                #expect(plane.contains(CGPoint(x: 16 + dx, y: 16 + dy)), "(\(16 + dx), \(16 + dy))")
            }
        }
    }

    @Test func bothWingsAreTheSame() {
        for x in stride(from: 1.0, through: 27.0, by: 2.0) {
            for y in stride(from: 1.0, through: 27.0, by: 2.0) {
                #expect(plane.contains(CGPoint(x: x, y: y)) == plane.contains(CGPoint(x: y, y: x)), "(\(x), \(y))")
            }
        }
    }

    @Test func itHasWingsAndATailNotARoundBody() {
        // A wing reaches out to the side of the body, and the air between wing and tail is empty.
        #expect(plane.contains(CGPoint(x: 24, y: 13)))
        #expect(!plane.contains(CGPoint(x: 25.5, y: 17)))
        #expect(plane.contains(CGPoint(x: 25.6, y: 21.2)))
    }

    @Test func itStaysInsideItsBoxAtAnySize() {
        for side in [16.0, 28.0, 36.0] {
            let r = CGRect(x: 10, y: 20, width: side, height: side)
            #expect(r.contains(PlaneShape().path(in: r).boundingRect))
        }
    }
}
