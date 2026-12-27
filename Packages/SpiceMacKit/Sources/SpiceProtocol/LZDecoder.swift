// Swift port of the LZ decoder of spice-common (common/lz.c, common/lz_decompress_tmpl.c).
// Copyright (C) 2009 Red Hat, Inc. and/or its affiliates, LGPL-2.1-or-later. The compression is
// derived from FastLZ, Copyright (C) 2005 Ariya Hidayat, MIT. See THIRD_PARTY_NOTICES.md.

import Foundation

/// Decodes SPICE's LZ image compression to BGRA.
public enum LZDecoder {
    private enum Format: UInt32 {
        case mono1LE = 1, mono1BE, indexed4LE, indexed4BE, indexed8, rgb16, rgb24, rgb32, rgba, alphaOnly, alpha8

        /// Pixels in one unit of the compressed stream; more than one only for packed palettes.
        var pixelsPerUnit: Int {
            switch self {
            case .mono1LE, .mono1BE: 8
            case .indexed4LE, .indexed4BE: 2
            default: 1
            }
        }

        var isIndexed: Bool { rawValue <= Self.indexed8.rawValue }
    }

    private struct Header {
        static let size = 28

        let format: Format
        let width: Int
        let height: Int
        let stride: Int
        let topDown: Bool

        init(_ data: Data) throws {
            var reader = try ByteReader(data)
            // The header is big-endian, unlike the rest of the protocol.
            func word() throws -> UInt32 { try reader.read(UInt32.self).byteSwapped }
            guard try word() == 0x2020_5A4C, try word() == 0x0001_0001 else {
                throw MalformedData("not an LZ image")
            }
            let type = try word()
            guard let format = Format(rawValue: type) else { throw MalformedData("LZ format \(type)") }
            self.format = format
            width = Int(try word())
            height = Int(try word())
            stride = Int(try word())
            topDown = try word() != 0
        }

        func layout(width: Int, height: Int) throws -> PixelLayout {
            guard self.width == width, self.height == height, width > 0, height > 0 else {
                throw MalformedData("LZ image of \(self.width)×\(self.height), \(width)×\(height) expected")
            }
            // Packed palettes have padding at the end of the rows.
            let rowPixels = format.isIndexed ? stride * format.pixelsPerUnit : width
            return try PixelLayout(width: width, height: height, rowPixels: rowPixels, topDown: topDown)
        }
    }

    /// How `decode` will arrange the pixels.
    public static func layout(_ data: Data, width: Int, height: Int) throws -> PixelLayout {
        try Header(data).layout(width: width, height: height)
    }

    /// Fills `output`, arranged as `layout`. Formats without alpha become opaque.
    public static func decode(
        _ data: Data, palette: [UInt32]?, layout: PixelLayout, into output: UnsafeMutableBufferPointer<UInt32>
    ) throws {
        let header = try Header(data)
        guard try header.layout(width: layout.width, height: layout.height) == layout else {
            throw MalformedData("LZ image with an unexpected layout")
        }
        precondition(output.count >= layout.count)
        try decodePlanes(data, header.format, palette, into: output.baseAddress!, count: layout.count)
    }

    /// Replaces the alpha of an image already in `output`, as used by JPEG images with alpha.
    public static func decodeAlpha(
        _ data: Data, width: Int, height: Int, into output: UnsafeMutableBufferPointer<UInt32>
    ) throws {
        let header = try Header(data)
        guard header.format == .alphaOnly else { throw MalformedData("LZ alpha expected") }
        _ = try header.layout(width: width, height: height)
        precondition(output.count >= width * height)
        let pixels = output.baseAddress!
        // The stream starts from the last row when it is bottom-up.
        if !header.topDown { flip(pixels, width: width, height: height) }
        try data.withUnsafeBytes { bytes in
            var input = Input(bytes, from: Header.size)
            try decodeAlphaPlane(&input, into: pixels, count: width * height)
        }
        if !header.topDown { flip(pixels, width: width, height: height) }
    }

    private static func flip(_ pixels: UnsafeMutablePointer<UInt32>, width: Int, height: Int) {
        for y in 0 ..< height / 2 {
            let top = UnsafeMutableBufferPointer(start: pixels + y * width, count: width)
            let bottom = pixels + (height - 1 - y) * width
            for x in 0 ..< width { swap(&top[x], &bottom[x]) }
        }
    }

    private static func decodePlanes(
        _ data: Data, _ format: Format, _ palette: [UInt32]?,
        into output: UnsafeMutablePointer<UInt32>, count: Int
    ) throws {
        let opaque: UInt32 = 0xFF00_0000
        var colors: [UInt32] = []
        if format.isIndexed {
            guard let palette, !palette.isEmpty else { throw MalformedData("LZ image without its palette") }
            // A fixed size makes every index of the stream valid.
            colors = (0 ..< 256).map { opaque | palette[$0 % palette.count] }
        }
        try data.withUnsafeBytes { bytes in
            var input = Input(bytes, from: Header.size)
            // `lengthBias` is what the encoder subtracts from the match length of each format.
            func run(
                _ lengthBias: Int, _ literal: (inout Input, UnsafeMutablePointer<UInt32>) throws -> Void
            ) throws {
                let step = format.pixelsPerUnit
                try decodePlane(
                    &input, into: output, count: count, pixelsPerUnit: step, lengthBias: lengthBias
                ) { input, target, units in
                    for unit in 0 ..< units { try literal(&input, target + unit * step) }
                }
            }
            switch format {
            case .mono1LE:
                try run(3) { input, pixel in
                    let byte = try input.next()
                    for bit in 0 ..< 8 { pixel[bit] = colors[byte >> bit & 1] }
                }
            case .mono1BE:
                try run(3) { input, pixel in
                    let byte = try input.next()
                    for bit in 0 ..< 8 { pixel[bit] = colors[byte >> (7 - bit) & 1] }
                }
            case .indexed4LE:
                try run(3) { input, pixel in
                    let byte = try input.next()
                    pixel[0] = colors[byte & 0xF]
                    pixel[1] = colors[byte >> 4]
                }
            case .indexed4BE:
                try run(3) { input, pixel in
                    let byte = try input.next()
                    pixel[0] = colors[byte >> 4]
                    pixel[1] = colors[byte & 0xF]
                }
            case .indexed8:
                try run(3) { input, pixel in pixel.pointee = colors[try input.next()] }
            case .alpha8:
                try run(3) { input, pixel in pixel.pointee = UInt32(try input.next()) << 24 }
            case .rgb16:
                try run(2) { input, pixel in
                    let value = UInt16(try input.next() << 8 | input.next())
                    pixel.pointee = opaque | PixelFormat.rgb555(value)
                }
            case .rgb24, .rgb32, .rgba:
                try decodePlane(&input, into: output, count: count, pixelsPerUnit: 1, lengthBias: 1) { input, target, count in
                    try input.colors(count, to: target)
                }
                if format == .rgba { try decodeAlphaPlane(&input, into: output, count: count) }
            case .alphaOnly:
                output.initialize(repeating: 0, count: count)
                try decodeAlphaPlane(&input, into: output, count: count)
            }
        }
    }

    private struct Input {
        private var position: UnsafePointer<UInt8>
        private let end: UnsafePointer<UInt8>

        /// The header has been read already, so `bytes` is longer than `offset`.
        init(_ bytes: UnsafeRawBufferPointer, from offset: Int) {
            let base = bytes.assumingMemoryBound(to: UInt8.self).baseAddress!
            position = base + offset
            end = base + bytes.count
        }

        @inline(__always)
        mutating func next() throws -> Int {
            guard position < end else { throw MalformedData("truncated LZ image") }
            defer { position += 1 }
            return Int(position.pointee)
        }

        /// Reads `count` opaque pixels.
        @inline(__always)
        mutating func colors(_ count: Int, to target: UnsafeMutablePointer<UInt32>) throws {
            guard end - position >= count * 3 else { throw MalformedData("truncated LZ image") }
            PixelCopy.expandBGR(position, available: end - position, to: target, count: count)
            position += count * 3
        }
    }

    /// Length and distance of a match, in units.
    @inline(__always)
    private static func match(
        _ control: Int, _ input: inout Input, lengthBias: Int
    ) throws -> (length: Int, distance: Int) {
        var length = (control >> 5) - 1
        if length == 6 {
            var code: Int
            repeat {
                code = try input.next()
                length += code
            } while code == 255
        }
        let low = try input.next()
        var distance = (control & 31) << 8 + low
        if low == 255, control & 31 == 31 {
            distance = try input.next() << 8 + input.next() + 8191
        }
        return (length + lengthBias, distance + 1)
    }

    /// `literals` writes a number of units.
    @inline(__always)
    private static func decodePlane(
        _ input: inout Input, into output: UnsafeMutablePointer<UInt32>, count: Int,
        pixelsPerUnit: Int, lengthBias: Int,
        literals: (inout Input, UnsafeMutablePointer<UInt32>, Int) throws -> Void
    ) throws {
        var done = 0
        while done < count {
            let control = try input.next()
            if control < 32 {
                let units = control + 1
                guard units * pixelsPerUnit <= count - done else { throw MalformedData("LZ literals past the end") }
                try literals(&input, output + done, units)
                done += units * pixelsPerUnit
                continue
            }
            var (length, distance) = try match(control, &input, lengthBias: lengthBias)
            length *= pixelsPerUnit
            distance *= pixelsPerUnit
            guard distance <= done, length <= count - done else { throw MalformedData("LZ match out of range") }
            let target = output + done
            PixelCopy.copy(
                target - distance, readable: count - done + distance, to: target, writable: count - done, count: length,
                distance: distance)
            done += length
        }
    }

    /// Like `decodePlane`, writing only the alpha byte of each pixel.
    private static func decodeAlphaPlane(
        _ input: inout Input, into output: UnsafeMutablePointer<UInt32>, count: Int
    ) throws {
        // Alpha is the most significant byte, hence the last one in memory.
        let alpha = UnsafeMutableRawPointer(output).assumingMemoryBound(to: UInt8.self) + 3
        var done = 0
        while done < count {
            let control = try input.next()
            if control < 32 {
                guard control < count - done else { throw MalformedData("LZ literals past the end") }
                for _ in 0 ... control {
                    alpha[done * 4] = UInt8(try input.next())
                    done += 1
                }
                continue
            }
            let (length, distance) = try match(control, &input, lengthBias: 3)
            guard distance <= done, length <= count - done else { throw MalformedData("LZ match out of range") }
            for _ in 0 ..< length {
                alpha[done * 4] = alpha[(done - distance) * 4]
                done += 1
            }
        }
    }
}
