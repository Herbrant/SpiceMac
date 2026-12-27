import CoreGraphics
import SpiceProtocol

/// Places the guest picture in a view: as large as possible, centered, with its proportions.
/// Works in any unit with the origin at the top left.
public struct DisplayGeometry: Equatable, Sendable {
    public let guest: CGSize
    public let frame: CGRect

    public init?(guest: CGSize, container: CGSize) {
        guard guest.width > 0, guest.height > 0, container.width > 0, container.height > 0 else { return nil }
        let scale = min(container.width / guest.width, container.height / guest.height)
        let size = CGSize(width: (guest.width * scale).rounded(), height: (guest.height * scale).rounded())
        self.guest = guest
        frame = CGRect(
            x: ((container.width - size.width) / 2).rounded(.down),
            y: ((container.height - size.height) / 2).rounded(.down), width: size.width, height: size.height)
    }

    public var scale: CGFloat { frame.width / guest.width }

    /// The guest pixel under `location`, or the nearest one.
    public func guestPoint(at location: CGPoint) -> Point {
        let x = (location.x - frame.minX) / frame.width * guest.width
        let y = (location.y - frame.minY) / frame.height * guest.height
        return Point(
            x: Int(min(max(x, 0), guest.width - 1)), y: Int(min(max(y, 0), guest.height - 1)))
    }
}
