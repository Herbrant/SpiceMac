import Foundation

/// Decodes LZ4 images: two bytes of header, then blocks that can refer to the previous ones.
///
/// Written from the description of the LZ4 block format.
public enum LZ4Decoder {
    private static let headerSize = 2

    /// How `decode` will arrange the pixels.
    public static func layout(_ data: Data, width: Int, height: Int) throws -> PixelLayout {
        guard data.count > headerSize else { throw MalformedData("truncated LZ4 image") }
        return try PixelLayout(
            width: width, height: height, rowPixels: width, topDown: data[data.startIndex] != 0)
    }

    /// Fills `output`, arranged as `layout`. Formats without alpha become opaque.
    public static func decode(
        _ data: Data, layout: PixelLayout, into output: UnsafeMutableBufferPointer<UInt32>
    ) throws {
        guard data.count > headerSize, let format = BitmapFormat(rawValue: data[data.startIndex + 1]) else {
            throw MalformedData("LZ4 image with an unknown format")
        }
        precondition(output.count >= layout.count)
        let blocks = data.dropFirst(headerSize)
        let pixels = output.baseAddress!
        switch format {
        case .rgba, .rgb32:
            try decode(blocks, into: UnsafeMutableRawPointer(pixels), size: layout.count * 4)
            if format == .rgb32 {
                for index in 0 ..< layout.count { pixels[index] |= 0xFF00_0000 }
            }
        case .rgb16, .rgb24:
            let size = layout.count * format.bitsPerPixel / 8
            try withUnsafeTemporaryAllocation(byteCount: size, alignment: 16) { packed in
                try decode(blocks, into: packed.baseAddress!, size: size)
                BitmapDecoder.expand(UnsafeRawBufferPointer(packed), format, count: layout.count, into: pixels)
            }
        default: throw MalformedData("LZ4 image in format \(format)")
        }
    }

    private static func decode(_ data: Data, into output: UnsafeMutableRawPointer, size: Int) throws {
        let start = output.assumingMemoryBound(to: UInt8.self)
        var done = 0
        try data.withUnsafeBytes { bytes in
            let input = bytes.assumingMemoryBound(to: UInt8.self)
            var position = 0
            while position < input.count {
                guard input.count - position >= 4 else { throw MalformedData("truncated LZ4 image") }
                let length = Int(UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: position, as: UInt32.self)))
                position += 4
                guard length <= input.count - position else { throw MalformedData("truncated LZ4 block") }
                let block = UnsafeBufferPointer(rebasing: input[position ..< position + length])
                try decodeBlock(block, into: start, done: &done, size: size)
                position += length
            }
        }
        guard done == size else { throw MalformedData("LZ4 image of \(done) bytes, \(size) expected") }
    }

    private static func decodeBlock(
        _ block: UnsafeBufferPointer<UInt8>, into output: UnsafeMutablePointer<UInt8>, done: inout Int, size: Int
    ) throws {
        guard let input = block.baseAddress else { return }
        let end = block.count
        var position = 0
        var written = done

        @inline(__always)
        func extended(_ nibble: Int) throws -> Int {
            guard nibble == 15 else { return nibble }
            var length = 15
            var byte: Int
            repeat {
                guard position < end else { throw MalformedData("truncated LZ4 block") }
                byte = Int(input[position])
                position += 1
                length += byte
            } while byte == 255
            return length
        }

        // Most pieces are short: copying more than needed is faster than counting.
        @inline(__always)
        func copy16(from source: UnsafePointer<UInt8>, to target: UnsafeMutablePointer<UInt8>) {
            let value = UnsafeRawPointer(source).loadUnaligned(as: SIMD16<UInt8>.self)
            UnsafeMutableRawPointer(target).storeBytes(of: value, as: SIMD16<UInt8>.self)
        }

        while position < end {
            let token = Int(input[position])
            position += 1
            let literals = try extended(token >> 4)
            guard literals <= end - position, literals <= size - written else {
                throw MalformedData("LZ4 literals out of range")
            }
            if literals <= 16, end - position >= 16, size - written >= 16 {
                copy16(from: input + position, to: output + written)
            } else {
                (output + written).update(from: input + position, count: literals)
            }
            position += literals
            written += literals
            // The last sequence of a block has no match.
            if position == end { break }

            guard end - position >= 2 else { throw MalformedData("truncated LZ4 block") }
            let distance = Int(input[position]) | Int(input[position + 1]) << 8
            position += 2
            let length = try extended(token & 15) + 4
            guard distance > 0, distance <= written, length <= size - written else {
                throw MalformedData("LZ4 match out of range")
            }
            let target = output + written
            if distance >= 16, length <= 16, size - written >= 16 {
                copy16(from: target - distance, to: target)
            } else if distance >= length {
                target.update(from: target - distance, count: length)
            } else {
                // Doubles the repeated part at each step.
                var copied = 0
                while copied < length {
                    let step = min(distance + copied, length - copied)
                    (target + copied).update(from: target - distance, count: step)
                    copied += step
                }
            }
            written += length
        }
        done = written
    }
}
