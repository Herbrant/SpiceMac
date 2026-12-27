import SpiceProtocol

/// Turns lines, characters and masks into coverage, which the GPU then paints.
enum Rasterizer {
    /// Counts how many times a line touches each pixel of `area`: 0, 1, or 2 for any even number.
    /// A raster operation that inverts what it finds gives another result when repeated, but never
    /// more than two.
    static func draw(_ stroke: Stroke, in area: Rect, _ output: UnsafeMutableBufferPointer<UInt8>) {
        precondition(output.count >= area.width * area.height)
        let dashes = Dashes(stroke)
        for line in stroke.lines {
            var travelled = 0
            for (start, end) in zip(line, line.dropFirst()) {
                draw(from: start, to: end, travelled: travelled, dashes, in: area, output)
                travelled += max(abs(end.x - start.x), abs(end.y - start.y))
            }
        }
    }

    /// The pattern moves by one for each pixel, whatever the slope, like the lines of Windows.
    private struct Dashes {
        /// Where each part ends, for the pattern repeated twice: with an odd number of parts, dashes
        /// and gaps swap every time.
        private var ends: [Int] = []
        private let firstIsGap: Bool

        init(_ stroke: Stroke) {
            firstIsGap = stroke.startsWithGap
            guard stroke.dashes.contains(where: { $0 > 0 }) else { return }
            var total = 0
            for length in stroke.dashes + stroke.dashes {
                total += length
                ends.append(total)
            }
        }

        func isGap(at position: Int) -> Bool {
            guard let period = ends.last else { return false }
            let index = ends.firstIndex { position % period < $0 }!
            return (index % 2 == 0) == firstIsGap
        }
    }

    /// The Bresenham line of spice-common (`miZeroLine` in common/lines.c), without the last point.
    private static func draw(
        from start: Point, to end: Point, travelled: Int, _ dashes: Dashes, in area: Rect,
        _ output: UnsafeMutableBufferPointer<UInt8>
    ) {
        let (dx, dy) = (end.x - start.x, end.y - start.y)
        let alongX = abs(dx) > abs(dy)
        let (major, minor) = alongX ? (abs(dx), abs(dy)) : (abs(dy), abs(dx))
        guard major > 0 else { return }
        let (stepX, stepY) = (dx < 0 ? -1 : 1, dy < 0 ? -1 : 1)
        // Makes a line cover the same pixels in both directions.
        let bias = alongX ? (dx < 0 ? 1 : 0) : (dy < 0 ? 1 : 0)

        // Only the points inside the area: the coordinates can be anything.
        let (first, step) = alongX ? (start.x, stepX) : (start.y, stepY)
        let (low, high) = alongX ? (area.left, area.right - 1) : (area.top, area.bottom - 1)
        let from = max(0, step > 0 ? low - first : first - high)
        let through = min(major - 1, step > 0 ? high - first : first - low)
        guard from <= through else { return }
        for position in from ... through {
            let across = (2 * minor * position + major - bias) / (2 * major)
            let x = start.x + stepX * (alongX ? position : across) - area.left
            let y = start.y + stepY * (alongX ? across : position) - area.top
            guard 0 ..< area.width ~= x, 0 ..< area.height ~= y else { continue }
            if dashes.isGap(at: travelled + position) { continue }
            let index = y * area.width + x
            output[index] = output[index] == 1 ? 2 : 1
        }
    }

    /// Merges the characters in one image, whose values go from 0 to 255.
    static func draw(_ glyphs: [Glyph], in area: Rect, _ output: UnsafeMutableBufferPointer<UInt8>) {
        precondition(output.count >= area.width * area.height)
        for glyph in glyphs {
            let visible = glyph.box.intersection(area)
            guard !visible.isEmpty, glyph.pixels.count >= glyph.bytesPerRow * glyph.box.height else { continue }
            let bits = glyph.bitsPerPixel
            glyph.pixels.withUnsafeBytes { bytes in
                for y in visible.top ..< visible.bottom {
                    let row = glyph.topDown ? y - glyph.box.top : glyph.box.bottom - 1 - y
                    let target = (y - area.top) * area.width - area.left
                    for x in visible.left ..< visible.right {
                        let bit = (x - glyph.box.left) * bits
                        let byte = bytes[row * glyph.bytesPerRow + bit / 8]
                        let value: UInt8 = switch bits {
                        case 1: (byte >> (7 - bit % 8) & 1) * 255
                        case 4: (byte >> (4 - bit % 8) & 0xF) * 17
                        default: byte
                        }
                        output[target + x] = max(output[target + x], value)
                    }
                }
            }
        }
    }

    /// Expands a one-bit image, top row first: 1 where it is drawn.
    static func expand(_ bitmap: Bitmap, _ output: UnsafeMutableBufferPointer<UInt8>) throws {
        guard bitmap.format == .mono1BE || bitmap.format == .mono1LE else {
            throw MalformedData("mask in format \(bitmap.format)")
        }
        guard bitmap.pixels.count >= bitmap.stride * bitmap.height else { throw MalformedData("truncated mask") }
        precondition(output.count >= bitmap.width * bitmap.height)
        let reversed = bitmap.format == .mono1BE
        bitmap.pixels.withUnsafeBytes { bytes in
            for y in 0 ..< bitmap.height {
                let row = (bitmap.topDown ? y : bitmap.height - 1 - y) * bitmap.stride
                for x in 0 ..< bitmap.width {
                    output[y * bitmap.width + x] = bytes[row + x / 8] >> (reversed ? 7 - x % 8 : x % 8) & 1
                }
            }
        }
    }
}
