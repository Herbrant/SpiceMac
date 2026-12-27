// Swift port of the QUIC decoder of spice-common (common/quic.c, common/quic_tmpl.c,
// common/quic_family_tmpl.c). Copyright (C) 2009 Red Hat, Inc. and/or its affiliates,
// LGPL-2.1-or-later. The algorithm is based on SFALIC by Roman Starosolski.
// See THIRD_PARTY_NOTICES.md.

import Foundation

/// Decodes SPICE's QUIC image compression to BGRA: each pixel is predicted from its neighbors and
/// the error is written with an adaptive Golomb-Rice code.
///
/// Not thread-safe. Keep one to reuse its memory.
public final class QUICDecoder {
    private enum Format: UInt32 {
        case gray = 1, rgb16, rgb24, rgb32, rgba
    }

    private static let maximumWaitIndex = 6
    /// Symbols decoded before increasing the wait index.
    private static let waitIndexPeriod = 2048

    private let planes = (Plane(), Plane(), Plane(), Plane())

    public init() {}

    /// Fills `output` with `width` × `height` pixels, rows top to bottom. Formats without alpha
    /// become opaque.
    public func decode(
        _ data: Data, width: Int, height: Int, into output: UnsafeMutableBufferPointer<UInt32>
    ) throws {
        precondition(output.count >= width * height)
        try data.withUnsafeBytes { bytes in
            var bits = BitReader(bytes)
            guard bits.word() == 0x4349_5551, bits.word() == 0 else { throw MalformedData("not a QUIC image") }
            let type = bits.word()
            guard let format = Format(rawValue: type), format != .gray else {
                throw MalformedData("QUIC format \(type)")
            }
            guard bits.word() == width, bits.word() == height, width > 0, height > 0 else {
                throw MalformedData("QUIC image of an unexpected size")
            }
            let pixels = output.baseAddress!
            switch format {
            case .rgb16: try decodeRows(&bits, Color555.self, alpha: false, width, height, pixels)
            case .rgb24, .rgb32: try decodeRows(&bits, Color888.self, alpha: false, width, height, pixels)
            case .rgba: try decodeRows(&bits, Color888.self, alpha: true, width, height, pixels)
            case .gray: break
            }
        }
    }

    private func decodeRows<Color: Samples>(
        _ bits: inout BitReader, _: Color.Type, alpha: Bool, _ width: Int, _ height: Int,
        _ pixels: UnsafeMutablePointer<UInt32>
    ) throws {
        for plane in [planes.0, planes.1, planes.2, planes.3] { plane.reset(width: width, code: Color.code) }
        var colorState = State()
        var alphaState = State()
        for y in 0 ..< height {
            let row = pixels + y * width
            let previous = y == 0 ? nil : row - width
            try decodeRow(&bits, &colorState, Color.self, (planes.0, planes.1, planes.2), previous, row, width)
            if alpha {
                try decodeRow(&bits, &alphaState, Alpha.self, (planes.3, planes.3, planes.3), previous, row, width)
            }
            // A truncated image reads as zeros: checking once per row is enough to stop early.
            guard !bits.isExhausted else { throw MalformedData("truncated QUIC image") }
        }
    }

    private typealias Planes = (Plane, Plane, Plane)

    private func decodeRow<S: Samples>(
        _ bits: inout BitReader, _ state: inout State, _: S.Type, _ planes: Planes,
        _ previous: UnsafeMutablePointer<UInt32>?, _ row: UnsafeMutablePointer<UInt32>, _ width: Int
    ) throws {
        // The context of the first pixel is the first pixel of the row above.
        planes.0.errors[0] = previous == nil ? 0 : planes.0.errors[1]
        if S.channels == 3 {
            planes.1.errors[0] = previous == nil ? 0 : planes.1.errors[1]
            planes.2.errors[0] = previous == nil ? 0 : planes.2.errors[1]
        }
        var position = 0
        while position < width {
            var end = width
            if state.waitIndex < Self.maximumWaitIndex {
                if state.untilNextIndex <= width - position {
                    end = position + state.untilNextIndex
                    state.untilNextIndex = 0
                } else {
                    state.untilNextIndex -= width - position
                }
            }
            if end > position {
                if let previous {
                    try decodeSegment(&bits, &state, S.self, planes, previous, row, position, end)
                } else {
                    try decodeSegment(&bits, &state, S.self, planes, nil, row, position, end)
                }
            }
            position = end
            if state.waitIndex < Self.maximumWaitIndex, state.untilNextIndex == 0 {
                state.waitIndex += 1
                state.untilNextIndex = Self.waitIndexPeriod
            }
        }
    }

    @inline(__always)
    private func decodeSegment<S: Samples>(
        _ bits: inout BitReader, _ state: inout State, _: S.Type, _ planes: Planes,
        _ previous: UnsafeMutablePointer<UInt32>?, _ row: UnsafeMutablePointer<UInt32>, _ start: Int, _ end: Int
    ) throws {
        let code = S.code
        let (errors0, errors1, errors2) = (planes.0.errors, planes.1.errors, planes.2.errors)
        let (best0, best1, best2) = (planes.0.best, planes.1.best, planes.2.best)
        let bucket = code.bucket
        let trigger = Self.trigger[state.waitIndex]
        let waitMask = 1 << state.waitIndex - 1
        var wait = state.wait
        var i = start
        // Contexts: the errors of the pixel on the left.
        var context0 = Int(errors0[i]), context1 = Int(errors1[i]), context2 = Int(errors2[i])

        /// Decodes one sample: `near` and `above` hold the neighbors.
        @inline(__always)
        func sample(
            _ context: inout Int, _ best: UnsafeMutablePointer<UInt8>, _ errors: UnsafeMutablePointer<UInt8>,
            _ shift: UInt32, _ prediction: UInt32
        ) -> UInt32 {
            let error = bits.golomb(Int(best[Int(bucket[context])]), code)
            context = Int(error)
            errors[i + 1] = error
            return S.place(UInt32(code.value[Int(error)]) &+ prediction, shift)
        }
        /// Decodes the pixel at `i`; `predict` returns the prediction for the bits at a shift.
        @inline(__always)
        func pixel(_ predict: (UInt32) -> UInt32) {
            if S.channels == 3 {
                let red = sample(&context0, best0, errors0, 16, predict(16))
                let green = sample(&context1, best1, errors1, 8, predict(8))
                let blue = sample(&context2, best2, errors2, 0, predict(0))
                row[i] = 0xFF00_0000 | red | green | blue
            } else {
                row[i] = row[i] & ~S.mask | sample(&context0, best0, errors0, 24, predict(24))
            }
        }
        @inline(__always)
        func update(at index: Int) {
            planes.0.update(context: errors0[index], error: errors0[index + 1], code, trigger)
            if S.channels == 3 {
                planes.1.update(context: errors1[index], error: errors1[index + 1], code, trigger)
                planes.2.update(context: errors2[index], error: errors2[index + 1], code, trigger)
            }
        }

        if i == 0 {
            if let previous {
                let above = previous[0]
                pixel { S.sample(above, $0) }
            } else {
                pixel { _ in 0 }
            }
            if wait > 0 {
                wait -= 1
            } else {
                wait = state.random() & waitMask
                update(at: 0)
            }
            i = 1
        }
        var stop = i + wait
        var runStart = 0
        while true {
            let limit = min(stop, end - 1)
            var run = false
            if let previous {
                while i <= limit {
                    let above = previous[i]
                    let near = row[i - 1]
                    if (previous[i - 1] ^ above) & S.mask == 0, runStart != i, i > 2, (near ^ row[i - 2]) & S.mask == 0 {
                        run = true
                        break
                    }
                    pixel { (S.sample(near, $0) &+ S.sample(above, $0)) >> 1 }
                    i += 1
                }
            } else {
                while i <= limit {
                    let near = row[i - 1]
                    pixel { S.sample(near, $0) }
                    i += 1
                }
            }
            if run {
                state.wait = stop - i
                runStart = i
                let length = state.runLength(&bits, limit: end - i)
                guard length <= end - i else { throw MalformedData("QUIC run past the end of the row") }
                let color = row[i - 1] & S.mask
                if S.channels == 3 {
                    (row + i).update(repeating: 0xFF00_0000 | color, count: length)
                } else {
                    for index in i ..< i + length { row[index] = row[index] & ~S.mask | color }
                }
                i += length
                if i == end { return }
                stop = i + state.wait
                // The errors under a run keep the values of the rows above.
                (context0, context1, context2) = (Int(errors0[i]), Int(errors1[i]), Int(errors2[i]))
                continue
            }
            if stop >= end { break }
            update(at: stop)
            stop = i + state.random() & waitMask
        }
        state.wait = stop - end
    }

    // MARK: Model

    /// What the counters of a bucket reach before they are halved, for each wait index.
    private static let trigger: [UInt32] = [110, 550, 900, 800, 550, 400, 350]

    /// Adaptive state shared by the samples of a pixel.
    private struct State {
        /// Pixels before the next update of the model.
        var wait = 0
        var waitIndex = 0
        var untilNextIndex = QUICDecoder.waitIndexPeriod
        private var seed: UInt8 = 0xFF
        private var runIndex = 0

        /// Expected length of a run, as a power of two.
        private static let runBits: [UInt8] = [
            0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 9, 10, 11, 12, 13, 14, 15,
        ]

        @inline(__always)
        mutating func random() -> Int {
            seed &+= 1
            return Int(QUICDecoder.randomBytes[Int(seed)])
        }

        /// The result can be larger than `limit`, which is then an error of the data.
        mutating func runLength(_ bits: inout BitReader, limit: Int) -> Int {
            var length = 0
            while bits.take(1) == 1 {
                length += 1 << Int(Self.runBits[runIndex])
                if length > limit { return length }
                runIndex = min(runIndex + 1, Self.runBits.count - 1)
            }
            let remainder = Int(Self.runBits[runIndex])
            if remainder > 0 { length += Int(bits.take(remainder)) }
            runIndex = max(runIndex - 1, 0)
            return length
        }
    }

    /// Statistics and errors of one color channel.
    private final class Plane {
        private static let buckets = 8

        /// Best Golomb code of each bucket of contexts.
        let best = UnsafeMutablePointer<UInt8>.allocate(capacity: buckets)
        private let counters = UnsafeMutablePointer<SIMD8<UInt32>>.allocate(capacity: buckets)
        /// Prediction errors of the last row, after the one that precedes it.
        private(set) var errors = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        private var capacity = 1

        deinit {
            best.deallocate()
            counters.deallocate()
            errors.deallocate()
        }

        func reset(width: Int, code: Code) {
            best.initialize(repeating: UInt8(code.bits - 1), count: Self.buckets)
            counters.initialize(repeating: code.unused, count: Self.buckets)
            if capacity < width + 1 {
                errors.deallocate()
                capacity = width + 1
                errors = .allocate(capacity: capacity)
            }
            errors.initialize(repeating: 0, count: capacity)
        }

        @inline(__always)
        func update(context: UInt8, error: UInt8, _ code: Code, _ trigger: UInt32) {
            let bucket = Int(code.bucket[Int(context)])
            let updated = counters[bucket] &+ code.lengths[Int(error)]
            // The highest code wins a tie.
            let smallest = updated.min()
            var index = code.bits - 1
            while updated[index] != smallest { index -= 1 }
            best[bucket] = UInt8(index)
            counters[bucket] = smallest > trigger ? (updated &>> 1) | code.unused : updated
        }
    }

    // MARK: Golomb codes

    /// Tables for samples of a number of bits.
    fileprivate final class Code: @unchecked Sendable {
        private static let maximumLength = 26

        let bits: Int
        /// Bucket of each context: 0, 1-2, 3-6, 7-14…
        let bucket = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
        /// Difference from the prediction of each error: 0, -1, 1, -2, 2…
        let value = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
        /// Length of each error with every code.
        let lengths = UnsafeMutablePointer<SIMD8<UInt32>>.allocate(capacity: 256)
        /// All ones for the codes that samples of this size do not use: they are never the best.
        let unused: SIMD8<UInt32>
        /// Escape codes, for the errors too large for a Golomb-Rice code.
        let escapes = UnsafeMutablePointer<Escape>.allocate(capacity: 8)

        struct Escape {
            /// Codewords up to this value, seen as 32 bits, are escapes.
            var limit: UInt32 = 0
            var length: UInt32 = 0
            var suffixMask: UInt32 = 0
            var first: UInt32 = 0
        }

        init(bits: Int) {
            self.bits = bits
            let largest = 1 << bits - 1
            func length(_ value: Int) -> Int { value.bitWidth - value.leadingZeroBitCount }
            for index in 0 ..< 256 {
                let context = index & largest
                bucket[index] = UInt8(min(length(context + 1), bits) - 1)
                value[index] = UInt8(context & 1 == 0 ? context >> 1 : largest - context >> 1)
            }
            var unused = SIMD8<UInt32>(repeating: .max)
            escapes.initialize(repeating: Escape(), count: 8)
            lengths.initialize(repeating: .zero, count: 256)
            for code in 0 ..< bits {
                unused[code] = 0
                let prefix = min(Self.maximumLength - bits, 1 << (bits - code) - 1)
                let regular = prefix << code
                let suffix = length(largest - regular)
                escapes[code] = Escape(
                    limit: UInt32.max >> UInt32(prefix), length: UInt32(prefix + suffix),
                    suffixMask: UInt32(1 << suffix - 1), first: UInt32(regular))
                for error in 0 ..< 256 {
                    lengths[error][code] = UInt32(error < regular ? error >> code + code + 1 : prefix + suffix)
                }
            }
            self.unused = unused
        }

        deinit {
            bucket.deallocate()
            value.deallocate()
            lengths.deallocate()
            escapes.deallocate()
        }

        static let eightBits = Code(bits: 8)
        static let fiveBits = Code(bits: 5)
    }

    private struct BitReader {
        private let words: UnsafeRawPointer
        private let count: Int
        private var next = 0
        /// The bits to read, from the most significant one, and how many there are.
        private var buffer: UInt64 = 0
        private var available = 0

        init(_ bytes: UnsafeRawBufferPointer) {
            count = bytes.count / 4
            words = bytes.baseAddress ?? UnsafeRawPointer(bitPattern: 4)!
        }

        /// The encoder ends with more than one spare word, so a whole image stops before.
        var isExhausted: Bool { next > count + 1 }

        /// Makes at least 32 bits available. Past the end they are zeros.
        @inline(__always)
        private mutating func refill() {
            guard available < 32 else { return }
            if next < count {
                let word = words.loadUnaligned(fromByteOffset: next &* 4, as: UInt32.self).littleEndian
                buffer |= UInt64(word) &<< UInt64(32 &- available)
            }
            next &+= 1
            available &+= 32
        }

        /// Reads 1 to 32 bits.
        @inline(__always)
        mutating func take(_ length: Int) -> UInt32 {
            refill()
            let result = UInt32(truncatingIfNeeded: buffer &>> UInt64(64 &- length))
            buffer &<<= UInt64(length)
            available &-= length
            return result
        }

        mutating func word() -> UInt32 { take(32) }

        @inline(__always)
        mutating func golomb(_ index: Int, _ code: Code) -> UInt8 {
            refill()
            let window = UInt32(truncatingIfNeeded: buffer &>> 32)
            let escape = code.escapes[index]
            let length: UInt32
            let result: UInt32
            if window > escape.limit {
                let zeros = UInt32(truncatingIfNeeded: window.leadingZeroBitCount)
                let suffix = UInt32(truncatingIfNeeded: index)
                length = zeros &+ 1 &+ suffix
                result = zeros &<< suffix | (window &>> (32 &- length)) & (1 &<< suffix &- 1)
            } else {
                length = escape.length
                result = escape.first &+ (window &>> (32 &- length)) & escape.suffixMask
            }
            buffer &<<= UInt64(length)
            available &-= Int(length)
            return UInt8(truncatingIfNeeded: result)
        }
    }

    /// The model is updated at pseudo-random distances. Only the lowest bits of the original table
    /// matter.
    private static let randomBytes: [UInt8] = [
        0x42, 0x17, 0x53, 0x55, 0x07, 0x52, 0x28, 0x8E, 0x8C, 0xE0, 0xAF, 0xAC, 0x64, 0x86, 0x92, 0x4B,
        0x44, 0x13, 0xEA, 0x1D, 0x50, 0x7F, 0xB9, 0x33, 0xD0, 0x03, 0x05, 0x4E, 0x0F, 0x9E, 0x94, 0x89,
        0xA4, 0x6D, 0x43, 0xF9, 0xBD, 0x00, 0x08, 0x45, 0x29, 0xCE, 0x6B, 0x5B, 0xAB, 0xBB, 0x1F, 0xE3,
        0x27, 0x7C, 0x2A, 0xA6, 0x4D, 0x36, 0x7E, 0xC1, 0x1A, 0xC3, 0x0B, 0x3D, 0x74, 0xA2, 0xC7, 0xF0,
        0x04, 0x3B, 0x16, 0x0C, 0x96, 0x88, 0xB2, 0x84, 0x8A, 0x46, 0x2C, 0xC8, 0x8B, 0xEE, 0xDF, 0x73,
        0x75, 0x11, 0x01, 0x2B, 0x6E, 0x3C, 0xE4, 0x76, 0x0A, 0x9B, 0x67, 0x6C, 0x56, 0xE9, 0x57, 0xC2,
        0xEC, 0x40, 0x68, 0xB5, 0xA8, 0xB0, 0x90, 0xEB, 0x60, 0x5C, 0xE1, 0x4C, 0x54, 0x02, 0x78, 0xBE,
        0x77, 0xFA, 0x12, 0x14, 0x0D, 0x37, 0x26, 0x9D, 0x79, 0xD3, 0x31, 0x21, 0x6F, 0xBF, 0xFB, 0x80,
        0x23, 0xFD, 0x93, 0x19, 0x2E, 0x66, 0xFC, 0xC4, 0x63, 0x41, 0x9A, 0xE8, 0x9C, 0xCA, 0x85, 0x0E,
        0xD9, 0xD2, 0x70, 0xF1, 0xD4, 0x7B, 0x3E, 0xE2, 0xAE, 0x87, 0xA1, 0x34, 0x22, 0x7A, 0xC9, 0x5D,
        0x48, 0xF7, 0xFE, 0xBC, 0xA5, 0x24, 0xE5, 0x72, 0xC6, 0x83, 0x4A, 0x1C, 0x30, 0x98, 0x5A, 0x7D,
        0x39, 0x1E, 0xCB, 0xB6, 0x82, 0x06, 0x32, 0xEF, 0x47, 0x91, 0xA3, 0x35, 0x20, 0xCC, 0xD7, 0xD1,
        0xC5, 0x15, 0x71, 0xB7, 0xB3, 0x2D, 0xB4, 0x1B, 0xE7, 0x99, 0xA7, 0xFF, 0xD6, 0xD8, 0xAA, 0xF4,
        0x38, 0xE6, 0x69, 0xA9, 0xB8, 0xA0, 0xCD, 0x58, 0xDA, 0xF3, 0xDB, 0xF8, 0x3A, 0x65, 0x18, 0x6A,
        0x8F, 0xDC, 0x51, 0x5E, 0x5F, 0xCF, 0x10, 0x97, 0x59, 0xF6, 0x61, 0x62, 0x81, 0xDD, 0x9F, 0xF2,
        0xF5, 0x95, 0xB1, 0x4F, 0x2F, 0x49, 0xC0, 0xBA, 0x25, 0xAD, 0xDE, 0x8D, 0x09, 0xED, 0x3F, 0xD5,
    ]
}

/// How the samples of a pixel are stored in a BGRA one.
private protocol Samples {
    static var bits: Int { get }
    static var channels: Int { get }
    static var mask: UInt32 { get }
    static var code: QUICDecoder.Code { get }
    /// The sample at `shift`.
    static func sample(_ pixel: UInt32, _ shift: UInt32) -> UInt32
    /// The low bits of `value` moved to `shift`.
    static func place(_ value: UInt32, _ shift: UInt32) -> UInt32
}

private enum Color888: Samples {
    static var bits: Int { 8 }
    static var channels: Int { 3 }
    static var mask: UInt32 { 0x00FF_FFFF }
    static var code: QUICDecoder.Code { .eightBits }
    @inline(__always) static func sample(_ pixel: UInt32, _ shift: UInt32) -> UInt32 { pixel &>> shift & 0xFF }
    @inline(__always) static func place(_ value: UInt32, _ shift: UInt32) -> UInt32 { (value & 0xFF) &<< shift }
}

/// Five bits for each sample, expanded to eight.
private enum Color555: Samples {
    static var bits: Int { 5 }
    static var channels: Int { 3 }
    static var mask: UInt32 { 0x00FF_FFFF }
    static var code: QUICDecoder.Code { .fiveBits }
    @inline(__always) static func sample(_ pixel: UInt32, _ shift: UInt32) -> UInt32 { pixel &>> (shift &+ 3) & 0x1F }
    @inline(__always) static func place(_ value: UInt32, _ shift: UInt32) -> UInt32 {
        let sample = value & 0x1F
        return (sample &<< 3 | sample &>> 2) &<< shift
    }
}

/// The alpha channel alone, which follows the colors of each row.
private enum Alpha: Samples {
    static var bits: Int { 8 }
    static var channels: Int { 1 }
    static var mask: UInt32 { 0xFF00_0000 }
    static var code: QUICDecoder.Code { .eightBits }
    @inline(__always) static func sample(_ pixel: UInt32, _ shift: UInt32) -> UInt32 { pixel &>> shift & 0xFF }
    @inline(__always) static func place(_ value: UInt32, _ shift: UInt32) -> UInt32 { (value & 0xFF) &<< shift }
}
