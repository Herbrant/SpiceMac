import Foundation

/// Converts uncompressed bitmaps to BGRA.
public enum BitmapDecoder {
    private static let opaque: UInt32 = 0xFF00_0000

    /// Fills `output` with the pixels of `bitmap`, without padding and with the rows in the order of
    /// the bitmap. Formats without alpha become opaque.
    public static func decode(
        _ bitmap: Bitmap, palette: [UInt32]?, into output: UnsafeMutableBufferPointer<UInt32>
    ) throws {
        let (width, height, stride) = (bitmap.width, bitmap.height, bitmap.stride)
        precondition(output.count >= width * height)
        guard bitmap.pixels.count >= stride * height else { throw MalformedData("truncated bitmap") }

        var colors: [UInt32] = []
        if bitmap.format.isIndexed {
            guard let palette, !palette.isEmpty else { throw MalformedData("bitmap without its palette") }
            colors = (0 ..< 256).map { opaque | palette[$0 % palette.count] }
        }
        bitmap.pixels.withUnsafeBytes { bytes in
            for y in 0 ..< height {
                let row = UnsafeRawBufferPointer(rebasing: bytes[y * stride ..< (y + 1) * stride])
                expand(row, bitmap.format, colors: colors, count: width, into: output.baseAddress! + y * width)
            }
        }
    }

    /// Converts `count` pixels stored without padding. The colors of an indexed format must be 256.
    static func expand(
        _ row: UnsafeRawBufferPointer, _ format: BitmapFormat, colors: [UInt32] = [], count: Int,
        into target: UnsafeMutablePointer<UInt32>
    ) {
        precondition(row.count >= (count * format.bitsPerPixel + 7) / 8)
        precondition(!format.isIndexed || colors.count == 256)
        let source = row.baseAddress!
        let bytes = source.assumingMemoryBound(to: UInt8.self)
        switch format {
        case .rgba: UnsafeMutableRawPointer(target).copyMemory(from: source, byteCount: count * 4)
        case .rgb32:
            for x in 0 ..< count { target[x] = opaque | source.loadUnaligned(fromByteOffset: x * 4, as: UInt32.self) }
        case .rgb24:
            for x in 0 ..< count {
                target[x] = opaque | UInt32(bytes[x * 3]) | UInt32(bytes[x * 3 + 1]) << 8
                    | UInt32(bytes[x * 3 + 2]) << 16
            }
        case .rgb16:
            for x in 0 ..< count {
                target[x] = opaque | PixelFormat.rgb555(source.loadUnaligned(fromByteOffset: x * 2, as: UInt16.self))
            }
        case .alpha8: for x in 0 ..< count { target[x] = UInt32(bytes[x]) << 24 }
        case .indexed8: for x in 0 ..< count { target[x] = colors[Int(bytes[x])] }
        case .indexed4BE: for x in 0 ..< count { target[x] = colors[Int(bytes[x / 2] >> (x % 2 == 0 ? 4 : 0) & 0xF)] }
        case .indexed4LE: for x in 0 ..< count { target[x] = colors[Int(bytes[x / 2] >> (x % 2 == 0 ? 0 : 4) & 0xF)] }
        case .mono1BE: for x in 0 ..< count { target[x] = colors[Int(bytes[x / 8] >> (7 - x % 8) & 1)] }
        case .mono1LE: for x in 0 ..< count { target[x] = colors[Int(bytes[x / 8] >> (x % 8) & 1)] }
        }
    }
}
