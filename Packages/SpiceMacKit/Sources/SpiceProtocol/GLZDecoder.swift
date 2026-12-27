// Swift port of the GLZ decoder of spice-gtk (src/decode-glz.c, src/decode-glz-tmpl.c).
// Copyright (C) 2009-2010 Red Hat, Inc., LGPL-2.1-or-later. See THIRD_PARTY_NOTICES.md.

import Compression
import Foundation

/// Decodes SPICE's global LZ compression to BGRA. An image can repeat pixels of the ones before, so
/// the decoder keeps them until the server says that they are no longer needed.
///
/// Not thread-safe: images must be decoded in the order of arrival, even those that are not drawn.
public final class GLZDecoder<Storage> {
    /// Memory for the pixels of an image, alive as long as `storage`.
    public typealias Pixels = (storage: Storage, pixels: UnsafeMutableBufferPointer<UInt32>)

    private struct Picture {
        let pixels: Pixels
        let count: Int
    }

    /// Pixels of past images to keep at most, whatever the server asks.
    private let capacity: Int
    private var pictures: [UInt64: Picture] = [:]
    /// The images in `pictures`, from the oldest.
    private var order: ArraySlice<UInt64> = []
    private var pixelsKept = 0

    /// `window` is the size of the dictionary announced to the server, in pixels.
    public init(window: Int) {
        // The server does not count the image it is compressing, always smaller than the window.
        capacity = 2 * window
    }

    public func reset() {
        pictures = [:]
        order = []
        pixelsKept = 0
    }

    /// The memory of the images that the next ones can refer to.
    package var kept: [Storage] { pictures.values.map(\.pixels.storage) }

    private struct Header {
        static var size: Int { 33 }

        let type: UInt8
        let layout: PixelLayout
        let id: UInt64
        /// The oldest image that this one and the next ones can use.
        let oldest: UInt64

        /// Pixels in one unit of the compressed stream.
        var pixelsPerUnit: Int {
            switch type {
            case 1, 2: 8
            case 3, 4: 2
            default: 1
            }
        }

        init(_ data: Data, width: Int, height: Int) throws {
            var reader = try ByteReader(data)
            func word() throws -> UInt32 { try reader.read(UInt32.self).byteSwapped }
            guard try word() == 0x2020_5A4C, try word() == 0x0001_0001 else {
                throw MalformedData("not a GLZ image")
            }
            let flags = try reader.read(UInt8.self)
            type = flags & 0xF
            guard 1 ... 9 ~= type else { throw MalformedData("GLZ format \(type)") }
            guard try word() == width, try word() == height, width > 0, height > 0 else {
                throw MalformedData("GLZ image of an unexpected size")
            }
            let stride = Int(try word())
            id = try reader.read(UInt64.self).byteSwapped
            let distance = UInt64(try word())
            oldest = id >= distance ? id - distance : 0
            var rowPixels = width
            if type <= 5 { rowPixels = stride * (type <= 2 ? 8 : type <= 4 ? 2 : 1) }
            layout = try PixelLayout(width: width, height: height, rowPixels: rowPixels, topDown: flags & 0x10 != 0)
        }
    }

    /// Decodes an image in the memory given by `allocate`. Do not change the pixels afterwards: the
    /// next images can refer to them.
    public func decode(
        _ data: Data, palette: [UInt32]?, width: Int, height: Int,
        allocate: (PixelLayout) throws -> Pixels
    ) throws -> (storage: Storage, layout: PixelLayout) {
        let header = try Header(data, width: width, height: height)
        let result = try allocate(header.layout)
        let count = header.layout.count
        precondition(result.pixels.count >= count)
        let output = result.pixels.baseAddress!
        try data.withUnsafeBytes { bytes in
            var input = GLZInput(bytes, from: Header.size)
            let opaque: UInt32 = 0xFF00_0000
            func run(_ lengthBias: Int, _ literal: (inout GLZInput, UnsafeMutablePointer<UInt32>) throws -> Void) throws {
                let step = header.pixelsPerUnit
                try decodeColors(&input, header, into: output, count: count, lengthBias: lengthBias) { input, target, units in
                    for unit in 0 ..< units { try literal(&input, target + unit * step) }
                }
            }
            switch header.type {
            case 1 ... 5:
                guard let palette, !palette.isEmpty else { throw MalformedData("GLZ image without its palette") }
                let colors = (0 ..< 256).map { opaque | palette[$0 % palette.count] }
                try colors.withUnsafeBufferPointer { colors in
                    switch header.type {
                    case 1: try run(2) { input, pixel in
                        let byte = try input.next()
                        for bit in 0 ..< 8 { pixel[bit] = colors[byte >> bit & 1] }
                    }
                    case 2: try run(2) { input, pixel in
                        let byte = try input.next()
                        for bit in 0 ..< 8 { pixel[bit] = colors[byte >> (7 - bit) & 1] }
                    }
                    case 3: try run(2) { input, pixel in
                        let byte = try input.next()
                        (pixel[0], pixel[1]) = (colors[byte & 0xF], colors[byte >> 4])
                    }
                    case 4: try run(2) { input, pixel in
                        let byte = try input.next()
                        (pixel[0], pixel[1]) = (colors[byte >> 4], colors[byte & 0xF])
                    }
                    default: try run(2) { input, pixel in pixel.pointee = colors[try input.next()] }
                    }
                }
            case 6:
                try run(1) { input, pixel in
                    let value = UInt16(try input.next() << 8 | input.next())
                    pixel.pointee = opaque | PixelFormat.rgb555(value)
                }
            default:
                try decodeColors(&input, header, into: output, count: count, lengthBias: 0) { input, target, count in
                    try input.colors(count, to: target)
                }
                if header.type == 9 { try decodeAlpha(&input, header, into: output, count: count) }
            }
        }
        keep(Picture(pixels: result, count: count), id: header.id, oldest: header.oldest)
        return (result.storage, header.layout)
    }

    private func keep(_ picture: Picture, id: UInt64, oldest: UInt64) {
        if let replaced = pictures.updateValue(picture, forKey: id) {
            pixelsKept -= replaced.count
        } else {
            order.append(id)
        }
        pixelsKept += picture.count
        while let first = order.first, first < oldest || pixelsKept > capacity {
            pixelsKept -= pictures.removeValue(forKey: first)?.count ?? 0
            order.removeFirst()
        }
    }

    /// The pixels a match refers to: in the same image, or `offset` pixels from the start of another.
    @inline(__always)
    private func source(
        _ match: GLZInput.Match, _ header: Header, length: Int, output: UnsafeMutablePointer<UInt32>, done: Int
    ) throws -> (pixels: UnsafePointer<UInt32>, readable: Int) {
        let offset = match.offset * header.pixelsPerUnit
        if match.imageDistance == 0 {
            guard offset <= done else { throw MalformedData("GLZ match out of range") }
            return (UnsafePointer(output + done - offset), offset + length)
        }
        guard header.id >= match.imageDistance, let other = pictures[header.id - match.imageDistance],
              offset <= other.count - length else {
            throw MalformedData("GLZ match in a missing image")
        }
        return (UnsafePointer(other.pixels.pixels.baseAddress! + offset), other.count - offset)
    }

    @inline(__always)
    private func decodeColors(
        _ input: inout GLZInput, _ header: Header, into output: UnsafeMutablePointer<UInt32>, count: Int,
        lengthBias: Int, literals: (inout GLZInput, UnsafeMutablePointer<UInt32>, Int) throws -> Void
    ) throws {
        let pixelsPerUnit = header.pixelsPerUnit
        var done = 0
        while done < count {
            let control = try input.next()
            if control < 32 {
                let units = control + 1
                guard units * pixelsPerUnit <= count - done else { throw MalformedData("GLZ literals past the end") }
                try literals(&input, output + done, units)
                done += units * pixelsPerUnit
                continue
            }
            let match = try input.match(control)
            let length = (match.length + lengthBias) * pixelsPerUnit
            guard length <= count - done else { throw MalformedData("GLZ match past the end") }
            let source = try source(match, header, length: length, output: output, done: done)
            PixelCopy.copy(
                source.pixels, readable: source.readable, to: output + done, writable: count - done, count: length,
                distance: match.imageDistance == 0 ? match.offset * pixelsPerUnit : nil)
            done += length
        }
    }

    /// The alpha channel follows the colors, compressed in the same way.
    private func decodeAlpha(
        _ input: inout GLZInput, _ header: Header, into output: UnsafeMutablePointer<UInt32>, count: Int
    ) throws {
        // The most significant byte, hence the last one in memory.
        let alpha = UnsafeMutableRawPointer(output).assumingMemoryBound(to: UInt8.self) + 3
        var done = 0
        while done < count {
            let control = try input.next()
            if control < 32 {
                guard control < count - done else { throw MalformedData("GLZ literals past the end") }
                for _ in 0 ... control {
                    alpha[done * 4] = UInt8(truncatingIfNeeded: try input.next())
                    done += 1
                }
                continue
            }
            let match = try input.match(control)
            let length = match.length + 2
            guard length <= count - done else { throw MalformedData("GLZ match past the end") }
            let source = UnsafeRawPointer(try source(match, header, length: length, output: output, done: done).pixels)
                .assumingMemoryBound(to: UInt8.self) + 3
            for index in 0 ..< length { alpha[(done + index) * 4] = source[index * 4] }
            done += length
        }
    }
}

struct GLZInput {
    struct Match {
        let length: Int
        /// Distance of the image, 0 for the one being decoded.
        let imageDistance: UInt64
        /// Distance in the same image, or offset from the start of another one. In units.
        let offset: Int
    }

    private var position: UnsafePointer<UInt8>
    private let end: UnsafePointer<UInt8>

    /// The header has been read already, so `bytes` is not shorter than `offset`.
    init(_ bytes: UnsafeRawBufferPointer, from offset: Int) {
        let base = bytes.assumingMemoryBound(to: UInt8.self).baseAddress!
        position = base + offset
        end = base + bytes.count
    }

    @inline(__always)
    mutating func next() throws -> Int {
        guard position < end else { throw MalformedData("truncated GLZ image") }
        defer { position += 1 }
        return Int(position.pointee)
    }

    /// Reads `count` opaque pixels.
    @inline(__always)
    mutating func colors(_ count: Int, to target: UnsafeMutablePointer<UInt32>) throws {
        guard end - position >= count * 3 else { throw MalformedData("truncated GLZ image") }
        PixelCopy.expandBGR(position, available: end - position, to: target, count: count)
        position += count * 3
    }

    @inline(__always)
    mutating func match(_ control: Int) throws -> Match {
        var length = control >> 5
        if length == 7 {
            var code: Int
            repeat {
                code = try next()
                length += code
            } while code == 255
        }
        var offset = control & 0xF | (try next()) << 4
        let flags = try next()
        let distanceBytes = flags >> 6
        var distance = 0
        if control & 0x10 == 0 {
            distance = flags & 0x3F
            for index in 0 ..< distanceBytes { distance |= try next() << (6 + 8 * index) }
        } else {
            offset |= (flags & 0x1F) << 12
            for index in 0 ..< distanceBytes { distance |= try next() << (8 * index) }
            if flags & 0x20 != 0 { offset |= try next() << 17 }
        }
        return Match(length: length, imageDistance: UInt64(distance), offset: distance == 0 ? offset + 1 : offset)
    }
}

/// Some servers compress the GLZ images again, with zlib, for slow networks.
public enum ZlibDecoder {
    public static func decode(_ data: Data, size: Int, limit: Int) throws -> Data {
        // Two bytes of zlib header, then the raw stream.
        guard data.count > 2, data[data.startIndex] & 0xF == 8, 1 ... limit ~= size else {
            throw MalformedData("invalid zlib data")
        }
        var output = Data(count: size)
        let count = output.withUnsafeMutableBytes { output in
            data.dropFirst(2).withUnsafeBytes { input in
                compression_decode_buffer(
                    output.baseAddress!, output.count, input.baseAddress!, input.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard count == size else { throw MalformedData("truncated zlib data") }
        return output
    }
}
