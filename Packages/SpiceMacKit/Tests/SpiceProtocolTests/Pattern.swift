import Foundation
import Testing
@testable import SpiceProtocol

/// The picture in the codec fixtures, which come from the encoders of the SPICE server: see
/// `Tests/Reference`.
enum Pattern {
    static let width = 199
    static let height = 120

    /// Flat areas, short repeats, noise, then everything again further than a short match reaches.
    static func pixel(_ x: Int, _ row: Int) -> UInt32 {
        let y = row >= 80 ? row - 80 : row
        if y < 20 { return 0x8033_6699 }
        if y < 40 { return 0xFF00_0000 | UInt32(x % 16) * 0x0F0705 }
        let value = UInt32(y * width + x) &* 2_654_435_761
        return value ^ (value >> 15)
    }

    /// `shift` moves the picture up, as when scrolling.
    static func expected(shift: Int = 0, _ transform: (UInt32) -> UInt32) -> [UInt32] {
        (0 ..< height).flatMap { y in (0 ..< width).map { x in transform(pixel(x, (y + shift) % height)) } }
    }

    static func opaque(_ pixel: UInt32) -> UInt32 { pixel | 0xFF00_0000 }

    /// What remains of a color sent with 5 bits for each channel.
    static func rgb16(_ pixel: UInt32) -> UInt32 {
        let value = (pixel >> 19 & 31) << 10 | (pixel >> 11 & 31) << 5 | (pixel >> 3 & 31)
        return 0xFF00_0000 | PixelFormat.rgb555(UInt16(value))
    }

    static func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: #require(Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: nil)))
    }

    /// Decodes in the memory of `layout` and puts the rows in order.
    static func pixels(
        _ layout: PixelLayout, _ decode: (UnsafeMutableBufferPointer<UInt32>) throws -> Void
    ) throws -> [UInt32] {
        var pixels = [UInt32](repeating: 0xDEAD_BEEF, count: layout.count)
        try pixels.withUnsafeMutableBufferPointer { try decode($0) }
        return ordered(pixels[...], layout)
    }

    static func ordered(_ pixels: ArraySlice<UInt32>, _ layout: PixelLayout) -> [UInt32] {
        (0 ..< layout.height).flatMap { y in
            let row = pixels.startIndex + (layout.topDown ? y : layout.height - 1 - y) * layout.rowPixels
            return pixels[row ..< row + layout.width]
        }
    }

    /// Damaged copies of `data`, whose first `header` bytes are kept.
    static func corrupted(_ data: Data, header: Int, count: Int = 60) -> [Data] {
        (0 ..< count).map { _ in
            var copy = Data(data)
            for _ in 0 ..< 8 { copy[Int.random(in: header ..< data.count)] = .random(in: 0 ... 255) }
            return copy
        }
    }
}
