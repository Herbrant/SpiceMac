import CoreGraphics
import SpiceProtocol

/// Places the guest picture in a view: as large as possible, centered, with its proportions.
/// `container` is in the pixels of the screen, with the origin at the top left.
public struct DisplayGeometry: Equatable, Sendable {
    public let guest: CGSize
    public let frame: CGRect

    public init?(guest: CGSize, container: CGSize) {
        guard guest.width > 0, guest.height > 0, container.width > 0, container.height > 0 else { return nil }
        var scale = min(container.width / guest.width, container.height / guest.height)
        // Guests round their resolution, usually to 8 pixels: a thin border is better than a blurred
        // picture.
        let whole = scale.rounded(.down)
        if whole >= 1, min(container.width - guest.width * whole, container.height - guest.height * whole) < 8 * whole {
            scale = whole
        }
        // Never less than a pixel, however long and thin the guest is: positions are divided by it.
        let size = CGSize(
            width: max(1, (guest.width * scale).rounded()), height: max(1, (guest.height * scale).rounded()))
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
