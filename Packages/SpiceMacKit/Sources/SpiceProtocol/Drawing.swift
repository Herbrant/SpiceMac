import Foundation

public struct DrawBase: Sendable, Equatable {
    public let surfaceID: UInt32
    public let box: Rect
    public let clip: Clip

    public init(surfaceID: UInt32, box: Rect, clip: Clip = .none) {
        self.surfaceID = surfaceID
        self.box = box
        self.clip = clip
    }

    init(from reader: inout ByteReader) throws {
        surfaceID = try reader.read()
        box = try Rect(from: &reader)
        clip = try Clip(from: &reader)
    }
}

/// How brush, source and destination combine: the truth table of a bitwise function, as in the
/// Windows ternary raster operations. Bit `brush << 2 | source << 1 | destination` is the result.
public struct RasterOperation: RawRepresentable, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let brush = RasterOperation(rawValue: 0b1111_0000)
    public static let source = RasterOperation(rawValue: 0b1100_1100)
    public static let destination = RasterOperation(rawValue: 0b1010_1010)
    public static let blackness = RasterOperation(rawValue: 0)

    public static func | (a: Self, b: Self) -> Self { Self(rawValue: a.rawValue | b.rawValue) }
    public static func & (a: Self, b: Self) -> Self { Self(rawValue: a.rawValue & b.rawValue) }
    public static func ^ (a: Self, b: Self) -> Self { Self(rawValue: a.rawValue ^ b.rawValue) }
    public static prefix func ~ (a: Self) -> Self { Self(rawValue: ~a.rawValue) }

    public var usesBrush: Bool { rawValue >> 4 != rawValue & 0xF }
    public var usesSource: Bool { rawValue >> 2 & 0x33 != rawValue & 0x33 }
    public var usesDestination: Bool { rawValue >> 1 & 0x55 != rawValue & 0x55 }

    /// Reads the operation between two operands, described by flags.
    init(from reader: inout ByteReader, _ first: RasterOperation, _ second: RasterOperation) throws {
        self.init(flags: try reader.read(), first, second)
    }

    init(flags: UInt16, _ first: RasterOperation, _ second: RasterOperation) {
        func has(_ bit: UInt16) -> Bool { flags & 1 << bit != 0 }
        func inverted(_ operand: RasterOperation) -> RasterOperation {
            has(operand == .source ? 0 : operand == .brush ? 1 : 2) ? ~operand : operand
        }
        let (a, b) = (inverted(first), inverted(second))
        let result = if has(3) { a } else if has(4) { a | b } else if has(5) { a & b } else if has(6) { a ^ b }
        else if has(7) { Self.blackness } else if has(8) { ~Self.blackness } else if has(9) { ~second } else { first }
        // The last three ignore the inversion of the result, like the reference implementation.
        self = has(10) && flags & 0b111_1000 != 0 ? ~result : result
    }
}

public enum Brush: Sendable, Equatable {
    case none
    case solid(UInt32)
    /// An image repeated in both directions from `origin`.
    case pattern(Image, origin: Point)

    init(from reader: inout ByteReader) throws {
        switch try reader.read(UInt8.self) {
        case 0: self = .none
        case 1: self = .solid(try reader.read())
        case 2:
            let image = try Image.required(from: &reader)
            self = .pattern(image, origin: try Point(from: &reader))
        case let type: throw MalformedData("brush type \(type)")
        }
    }
}

/// A one-bit image that limits a drawing to some pixels.
public struct Mask: Sendable, Equatable {
    public let image: Image
    /// Position in the image of the upper left corner of the drawing.
    public let origin: Point
    public let inverted: Bool

    public init(image: Image, origin: Point = Point(x: 0, y: 0), inverted: Bool = false) {
        self.image = image
        self.origin = origin
        self.inverted = inverted
    }

    static func optional(from reader: inout ByteReader) throws -> Mask? {
        let flags = try reader.read(UInt8.self)
        let origin = try Point(from: &reader)
        guard let image = try Image.optional(from: &reader) else { return nil }
        return Mask(image: image, origin: origin, inverted: flags & 1 != 0)
    }
}

public struct ImageCopy: Sendable, Equatable {
    public let base: DrawBase
    public let image: Image
    public let source: Rect
    public let brush: Brush
    public let operation: RasterOperation
    public let smooth: Bool
    public let mask: Mask?

    public init(
        base: DrawBase, image: Image, source: Rect, brush: Brush = .none, operation: RasterOperation = .source,
        smooth: Bool = false, mask: Mask? = nil
    ) {
        self.base = base
        self.image = image
        self.source = source
        self.brush = brush
        self.operation = operation
        self.smooth = smooth
        self.mask = mask
    }
}

/// A line one pixel wide through some points.
public struct Stroke: Sendable, Equatable {
    /// Longest path accepted, in points.
    static let maximumPoints = 1 << 20

    public let base: DrawBase
    /// Each line, in pixels. The last point of a line is not drawn.
    public let lines: [[Point]]
    /// Lengths of dashes and gaps, in turn; empty for a solid line.
    public let dashes: [Int]
    /// The first length is a gap.
    public let startsWithGap: Bool
    public let brush: Brush
    public let operation: RasterOperation

    public init(
        base: DrawBase, lines: [[Point]], dashes: [Int] = [], startsWithGap: Bool = false, brush: Brush,
        operation: RasterOperation = .brush
    ) {
        self.base = base
        self.lines = lines
        self.dashes = dashes
        self.startsWithGap = startsWithGap
        self.brush = brush
        self.operation = operation
    }

    init(from reader: inout ByteReader) throws {
        base = try DrawBase(from: &reader)
        var path = try ByteReader(reader.data, at: Int(try reader.read(UInt32.self)))
        lines = try Self.lines(from: &path)

        let flags = try reader.read(UInt8.self)
        startsWithGap = flags & 4 != 0
        if flags & 8 != 0 {
            let count = Int(try reader.read(UInt8.self))
            var style = try ByteReader(reader.data, at: Int(try reader.read(UInt32.self)))
            dashes = try style.array(count: count, elementSize: 4) {
                pixels(fromSixteenths: Int(try $0.read(Int32.self)))
            }
            guard dashes.allSatisfy({ $0 >= 0 }) else { throw MalformedData("dash with a negative length") }
        } else {
            dashes = []
        }
        brush = try Brush(from: &reader)
        operation = try RasterOperation(from: &reader, .brush, .destination)
        _ = try reader.read(UInt16.self) // The gaps are transparent.
    }

    /// A path is made of segments, which can continue a line, with coordinates in 1/16 of pixel.
    private static func lines(from reader: inout ByteReader) throws -> [[Point]] {
        let count = Int(try reader.read(UInt32.self))
        var lines: [[Point]] = []
        var line: [Point] = []
        var total = 0
        func finish() {
            if line.count > 1 { lines.append(line) }
            line = []
        }
        for _ in 0 ..< count {
            let flags = try reader.read(UInt8.self)
            let count = Int(try reader.read(UInt32.self))
            var points = try reader.array(count: count, elementSize: 8) { try Point(from: &$0) }[...]
            total += count
            if flags & 1 != 0 {
                finish()
                if let first = points.popFirst() { line.append(first.rounded) }
            }
            if flags & 16 != 0 {
                guard let last = line.last, points.count % 3 == 0 else { throw MalformedData("incomplete curve") }
                var start = Point(x: last.x << 4, y: last.y << 4)
                let before = line.count
                while points.count >= 3 {
                    let curve = points.prefix(3)
                    points = points.dropFirst(3)
                    let end = curve[curve.startIndex + 2]
                    appendCurve(
                        start, curve[curve.startIndex], curve[curve.startIndex + 1], end, depth: 0, to: &line)
                    guard total + line.count - before <= maximumPoints else { throw MalformedData("path too long") }
                    start = line.last.map { Point(x: $0.x << 4, y: $0.y << 4) } ?? end
                }
                total += line.count - before
            } else {
                line.append(contentsOf: points.map(\.rounded))
            }
            guard total <= maximumPoints else { throw MalformedData("path too long") }
            if flags & 2 != 0 {
                if flags & 8 != 0, let first = line.first { line.append(first) }
                finish()
            }
        }
        finish()
        return lines
    }

    /// Splits a Bézier curve until the parts are straight, as spice-common does.
    private static func appendCurve(
        _ p0: Point, _ p1: Point, _ p2: Point, _ p3: Point, depth: Int, to line: inout [Point]
    ) {
        // Hostile coordinates overflow: they give a wrong line and nothing worse.
        func dot(_ a: Point, _ b: Point, _ origin: Point, _ other: Point) -> Int {
            ((a.x - origin.x) &* (b.x - other.x) &+ (a.y - origin.y) &* (b.y - other.y)) >> 4
        }
        let chord = dot(p3, p3, p0, p0)
        let (start, end) = (dot(p1, p1, p0, p0), dot(p2, p2, p3, p3))
        let (alongStart, alongEnd) = (dot(p1, p3, p0, p0), dot(p2, p0, p3, p3))
        // Distance of the control points from the chord, less than half a pixel.
        let straight = (start &* chord &- alongStart &* alongStart) >> 3 < chord
            && (end &* chord &- alongEnd &* alongEnd) >> 3 < chord
        if straight || depth == 12 {
            line.append(p3.rounded)
            return
        }
        func middle(_ a: Point, _ b: Point) -> Point { Point(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2) }
        let (p01, p12, p23) = (middle(p0, p1), middle(p1, p2), middle(p2, p3))
        let (p012, p123) = (middle(p01, p12), middle(p12, p23))
        let half = middle(p012, p123)
        appendCurve(p0, p01, p012, half, depth: depth + 1, to: &line)
        appendCurve(half, p123, p23, p3, depth: depth + 1, to: &line)
    }
}

/// Half a pixel is rounded down.
private func pixels(fromSixteenths value: Int) -> Int { (value + 7) >> 4 }

private extension Point {
    var rounded: Point { Point(x: pixels(fromSixteenths: x), y: pixels(fromSixteenths: y)) }
}

/// A character as an image of its coverage.
public struct Glyph: Sendable, Equatable {
    public let box: Rect
    public let bitsPerPixel: Int
    public let topDown: Bool
    /// Rows aligned to the byte, most significant bits first.
    public let pixels: Data

    public init(box: Rect, bitsPerPixel: Int, topDown: Bool, pixels: Data) {
        self.box = box
        self.bitsPerPixel = bitsPerPixel
        self.topDown = topDown
        self.pixels = pixels
    }

    public var bytesPerRow: Int { (box.width * bitsPerPixel + 7) / 8 }

    fileprivate init(from reader: inout ByteReader, bitsPerPixel: Int, topDown: Bool) throws {
        let position = try Point(from: &reader)
        let origin = try Point(from: &reader)
        let width = Int(try reader.read(UInt16.self))
        let height = Int(try reader.read(UInt16.self))
        box = Rect(x: position.x + origin.x, y: position.y + origin.y, width: width, height: height)
        self.bitsPerPixel = bitsPerPixel
        self.topDown = topDown
        pixels = try reader.bytes((width * bitsPerPixel + 7) / 8 * height)
    }
}

public struct Text: Sendable, Equatable {
    public let base: DrawBase
    public let glyphs: [Glyph]
    /// Area painted with `background` before the characters.
    public let backgroundArea: Rect
    public let foreground: Brush
    public let background: Brush

    public init(base: DrawBase, glyphs: [Glyph], backgroundArea: Rect, foreground: Brush, background: Brush) {
        self.base = base
        self.glyphs = glyphs
        self.backgroundArea = backgroundArea
        self.foreground = foreground
        self.background = background
    }

    init(from reader: inout ByteReader) throws {
        base = try DrawBase(from: &reader)
        var string = try ByteReader(reader.data, at: Int(try reader.read(UInt32.self)))
        backgroundArea = try Rect(from: &reader)
        foreground = try Brush(from: &reader)
        background = try Brush(from: &reader)
        _ = try reader.bytes(4) // Modes: only one makes sense.

        let count = Int(try string.read(UInt16.self))
        let flags = try string.read(UInt8.self)
        guard let bitsPerPixel = [1: 1, 2: 4, 4: 8][flags & 7] else { throw MalformedData("text flags \(flags)") }
        glyphs = try string.array(count: count, elementSize: 20) {
            try Glyph(from: &$0, bitsPerPixel: bitsPerPixel, topDown: flags & 8 != 0)
        }
    }
}
