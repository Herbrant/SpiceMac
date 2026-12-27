import Foundation

/// Converts uncompressed bitmaps to BGRA.
public enum BitmapDecoder {
    /// Fills `output` with the pixels of `bitmap`, rows top to bottom. Formats without alpha
    /// become opaque.
    public static func decode(
        _ bitmap: Bitmap, palette: [UInt32]?, into output: UnsafeMutableBufferPointer<UInt32>
    ) throws {
        let (width, height, stride) = (bitmap.width, bitmap.height, bitmap.stride)
        precondition(output.count >= width * height)
        guard bitmap.pixels.count >= stride * height else { throw MalformedData("truncated bitmap") }

        let opaque: UInt32 = 0xFF00_0000
        var colors: [UInt32] = []
        switch bitmap.format {
        case .mono1LE, .mono1BE, .indexed4LE, .indexed4BE, .indexed8:
            guard let palette, !palette.isEmpty else { throw MalformedData("bitmap without its palette") }
            colors = (0 ..< 256).map { opaque | palette[$0 % palette.count] }
        default: break
        }

        bitmap.pixels.withUnsafeBytes { bytes in
            for y in 0 ..< height {
                let rowIndex = bitmap.topDown ? y : height - 1 - y
                let row = UnsafeRawBufferPointer(rebasing: bytes[rowIndex * stride ..< (rowIndex + 1) * stride])
                let target = output.baseAddress! + y * width
                switch bitmap.format {
                case .rgba:
                    UnsafeMutableRawPointer(target).copyMemory(from: row.baseAddress!, byteCount: width * 4)
                case .rgb32:
                    for x in 0 ..< width {
                        target[x] = opaque | row.loadUnaligned(fromByteOffset: x * 4, as: UInt32.self)
                    }
                case .rgb24:
                    for x in 0 ..< width {
                        target[x] = opaque | UInt32(row[x * 3]) | UInt32(row[x * 3 + 1]) << 8
                            | UInt32(row[x * 3 + 2]) << 16
                    }
                case .rgb16:
                    for x in 0 ..< width {
                        let value = row.loadUnaligned(fromByteOffset: x * 2, as: UInt16.self)
                        target[x] = opaque | PixelFormat.rgb555(value)
                    }
                case .alpha8: for x in 0 ..< width { target[x] = UInt32(row[x]) << 24 }
                case .indexed8: for x in 0 ..< width { target[x] = colors[Int(row[x])] }
                case .indexed4BE: for x in 0 ..< width { target[x] = colors[Int(row[x / 2] >> (x % 2 == 0 ? 4 : 0) & 0xF)] }
                case .indexed4LE: for x in 0 ..< width { target[x] = colors[Int(row[x / 2] >> (x % 2 == 0 ? 0 : 4) & 0xF)] }
                case .mono1BE: for x in 0 ..< width { target[x] = colors[Int(row[x / 8] >> (7 - x % 8) & 1)] }
                case .mono1LE: for x in 0 ..< width { target[x] = colors[Int(row[x / 8] >> (x % 8) & 1)] }
                }
            }
        }
    }
}
