import SpiceProtocol

/// The pointers that the server will use again.
struct CursorCache {
    /// A server uses 256.
    private static let maximumCount = 1024
    private static let maximumPixels = 32 << 20

    private(set) var shapes: [UInt64: CursorShape] = [:]
    private var pixels = 0

    mutating func keep(_ shape: CursorShape) throws {
        forget(shape.id)
        shapes[shape.id] = shape
        pixels += shape.width * shape.height
        guard shapes.count <= Self.maximumCount, pixels <= Self.maximumPixels else {
            throw MalformedData("too many pointers to keep")
        }
    }

    mutating func forget(_ id: UInt64) {
        guard let old = shapes.removeValue(forKey: id) else { return }
        pixels -= old.width * old.height
    }
}
