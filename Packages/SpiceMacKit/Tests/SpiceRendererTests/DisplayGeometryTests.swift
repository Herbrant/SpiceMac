import CoreGraphics
import SpiceProtocol
import Testing
@testable import SpiceRenderer

struct DisplayGeometryTests {
    @Test func centersKeepingProportions() throws {
        let geometry = try #require(DisplayGeometry(
            guest: CGSize(width: 1000, height: 500), container: CGSize(width: 2000, height: 2000)))
        #expect(geometry.frame == CGRect(x: 0, y: 500, width: 2000, height: 1000))
        #expect(geometry.scale == 2)
    }

    @Test func mapsAndClampsPoints() throws {
        let geometry = try #require(DisplayGeometry(
            guest: CGSize(width: 1000, height: 500), container: CGSize(width: 2000, height: 2000)))
        #expect(geometry.guestPoint(at: CGPoint(x: 1000, y: 1000)) == Point(x: 500, y: 250))
        #expect(geometry.guestPoint(at: CGPoint(x: -50, y: 0)) == Point(x: 0, y: 0))
        #expect(geometry.guestPoint(at: CGPoint(x: 5000, y: 5000)) == Point(x: 999, y: 499))
    }

    /// A guest a few pixels smaller than the window is shown as it is.
    @Test func prefersWholeScales() throws {
        let retina = try #require(DisplayGeometry(
            guest: CGSize(width: 1464, height: 900), container: CGSize(width: 2940, height: 1801)))
        #expect(retina.frame == CGRect(x: 6, y: 0, width: 2928, height: 1800))
        let far = try #require(DisplayGeometry(
            guest: CGSize(width: 1000, height: 1000), container: CGSize(width: 1500, height: 1500)))
        #expect(far.scale == 1.5)
    }

    /// A side of the frame would be zero, and the position not a number.
    @Test func thinGuests() throws {
        for guest in [CGSize(width: 16384, height: 1), CGSize(width: 1, height: 16384)] {
            let geometry = try #require(DisplayGeometry(guest: guest, container: CGSize(width: 1024, height: 768)))
            #expect(geometry.frame.width >= 1 && geometry.frame.height >= 1)
            let point = geometry.guestPoint(at: CGPoint(x: 5000, y: 5000))
            #expect(point == Point(x: Int(guest.width) - 1, y: Int(guest.height) - 1))
        }
    }

    @Test func emptySizes() {
        #expect(DisplayGeometry(guest: .zero, container: CGSize(width: 1, height: 1)) == nil)
        #expect(DisplayGeometry(guest: CGSize(width: 1, height: 1), container: .zero) == nil)
    }
}
