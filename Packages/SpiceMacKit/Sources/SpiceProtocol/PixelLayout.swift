/// How the rows of an image are arranged in memory: some come from the bottom, some have padding.
public struct PixelLayout: Sendable, Equatable {
    /// Largest padding accepted at the end of a row.
    private static let maximumPadding = 64

    public let width: Int
    public let height: Int
    /// Pixels from the start of a row to the next one.
    public let rowPixels: Int
    /// The first row in memory is the top one.
    public let topDown: Bool

    /// Rows top to bottom, without padding.
    public init(width: Int, height: Int) {
        (self.width, self.height, rowPixels, topDown) = (width, height, width, true)
    }

    init(width: Int, height: Int, rowPixels: Int, topDown: Bool) throws {
        guard width ... width + Self.maximumPadding ~= rowPixels else {
            throw MalformedData("rows of \(rowPixels) pixels for a width of \(width)")
        }
        (self.width, self.height, self.rowPixels, self.topDown) = (width, height, rowPixels, topDown)
    }

    /// Pixels in memory, padding included.
    public var count: Int { rowPixels * height }
}
