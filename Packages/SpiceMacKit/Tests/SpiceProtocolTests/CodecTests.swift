import Foundation
import Testing
@testable import SpiceProtocol

struct QUICDecoderTests {
    static func decode(_ data: Data, _ decoder: QUICDecoder = QUICDecoder()) throws -> [UInt32] {
        try Pattern.pixels(PixelLayout(width: Pattern.width, height: Pattern.height)) {
            try decoder.decode(data, width: Pattern.width, height: Pattern.height, into: $0)
        }
    }

    @Test(arguments: ["rgb32.quic", "rgb24.quic"])
    func opaqueColor(name: String) throws {
        #expect(try Self.decode(Pattern.fixture(name)) == Pattern.expected(Pattern.opaque))
    }

    @Test func colorWithAlpha() throws {
        #expect(try Self.decode(Pattern.fixture("rgba.quic")) == Pattern.expected { $0 })
    }

    @Test func sixteenBits() throws {
        #expect(try Self.decode(Pattern.fixture("rgb16.quic")) == Pattern.expected(Pattern.rgb16))
    }

    /// Nothing of an image must influence the next one.
    @Test func decoderIsReusable() throws {
        let decoder = QUICDecoder()
        for name in ["rgba.quic", "rgb16.quic", "rgb32.quic", "rgba.quic"] {
            let data = try Pattern.fixture(name)
            #expect(try Self.decode(data, decoder) == Self.decode(data))
            _ = try? Self.decode(data.prefix(9000), decoder)
        }
    }

    @Test func truncatedDataFails() throws {
        let data = try Pattern.fixture("rgba.quic")
        for length in stride(from: 0, to: data.count - 64, by: 1997) {
            #expect(throws: MalformedData.self) { try Self.decode(data.prefix(length)) }
        }
    }

    @Test(arguments: ["rgb32.quic", "rgba.quic", "rgb16.quic"])
    func corruptedDataDoesNotCrash(name: String) throws {
        for data in try Pattern.corrupted(Pattern.fixture(name), header: 20) { _ = try? Self.decode(data) }
    }
}

struct GLZDecoderTests {
    /// Keeps the memory of an image.
    final class Memory {
        let pixels: UnsafeMutableBufferPointer<UInt32>
        init(_ count: Int) {
            pixels = .allocate(capacity: count)
            pixels.initialize(repeating: 0xDEAD_BEEF)
        }
        deinit { pixels.deallocate() }
    }

    typealias Decoder = GLZDecoder<Memory>

    static func decode(_ data: Data, _ decoder: Decoder, palette: [UInt32]? = LZDecoderTests.palette) throws -> [UInt32] {
        let (memory, layout) = try decoder.decode(
            data, palette: palette, width: Pattern.width, height: Pattern.height
        ) { layout in
            let memory = Memory(layout.count)
            return (memory, memory.pixels)
        }
        return Pattern.ordered(Array(memory.pixels)[...], layout)
    }

    static func decoder() -> Decoder { Decoder(window: Pattern.width * Pattern.height * 3) }

    static func sequence() throws -> [Data] {
        var reader = try ByteReader(Pattern.fixture("sequence.glz"))
        var images: [Data] = []
        while reader.remaining > 0 { images.append(try reader.bytes(Int(try reader.read(UInt32.self)))) }
        return images
    }

    /// Most of these images repeat the ones before, with other shifts, orders and formats.
    @Test func sequenceSharesADictionary() throws {
        let palette = { (pixel: UInt32) in 0xFF00_0000 | LZDecoderTests.palette[Int(pixel & 0xFF)] }
        let expected: [(Int, (UInt32) -> UInt32)] = [
            (0, Pattern.opaque), (7, Pattern.opaque), (0, { $0 }), (7, Pattern.opaque), (13, { $0 }),
            (0, Pattern.rgb16), (3, Pattern.rgb16), (0, palette), (40, palette), (0, Pattern.opaque),
        ]
        let decoder = Self.decoder()
        let images = try Self.sequence()
        #expect(images.count == expected.count)
        for (image, (shift, transform)) in zip(images, expected) {
            #expect(try Self.decode(image, decoder) == Pattern.expected(shift: shift, transform))
        }
    }

    @Test func missingImageFails() throws {
        #expect(throws: MalformedData("GLZ match in a missing image")) {
            try Self.decode(Self.sequence()[1], Self.decoder())
        }
        let decoder = Self.decoder()
        let images = try Self.sequence()
        _ = try Self.decode(images[0], decoder)
        decoder.reset()
        #expect(throws: MalformedData.self) { try Self.decode(images[1], decoder) }
    }

    @Test func compressedWithZlib() throws {
        var reader = try ByteReader(Pattern.fixture("rgb32.zglz"))
        let size = Int(try reader.read(UInt32.self))
        let data = reader.rest()
        let image = try ZlibDecoder.decode(data, size: size, limit: 1 << 20)
        #expect(try Self.decode(image, Self.decoder()) == Pattern.expected(Pattern.opaque))
        #expect(throws: MalformedData.self) { try ZlibDecoder.decode(data, size: size, limit: size - 1) }
        #expect(throws: MalformedData.self) { try ZlibDecoder.decode(data.prefix(500), size: size, limit: 1 << 20) }
    }

    @Test func truncatedDataFails() throws {
        let data = try Self.sequence()[0]
        for length in stride(from: 0, to: data.count, by: 997) {
            #expect(throws: MalformedData.self) { try Self.decode(data.prefix(length), Self.decoder()) }
        }
    }

    @Test func corruptedDataDoesNotCrash() throws {
        let decoder = Self.decoder()
        for image in try Self.sequence() {
            for data in Pattern.corrupted(image, header: 33) { _ = try? Self.decode(data, decoder) }
            _ = try? Self.decode(image, decoder)
        }
    }
}

struct LZ4DecoderTests {
    static func decode(_ data: Data) throws -> [UInt32] {
        let layout = try LZ4Decoder.layout(data, width: Pattern.width, height: Pattern.height)
        return try Pattern.pixels(layout) { try LZ4Decoder.decode(data, layout: layout, into: $0) }
    }

    @Test(arguments: ["rgb32.lz4", "rgb32-bottom-up.lz4", "rgb24.lz4"])
    func opaqueColor(name: String) throws {
        #expect(try Self.decode(Pattern.fixture(name)) == Pattern.expected(Pattern.opaque))
    }

    @Test func otherFormats() throws {
        #expect(try Self.decode(Pattern.fixture("rgba.lz4")) == Pattern.expected { $0 })
        #expect(try Self.decode(Pattern.fixture("rgb16.lz4")) == Pattern.expected(Pattern.rgb16))
    }

    @Test func truncatedDataFails() throws {
        let data = try Pattern.fixture("rgba.lz4")
        for length in stride(from: 0, to: data.count, by: 997) {
            #expect(throws: MalformedData.self) { try Self.decode(data.prefix(length)) }
        }
    }

    @Test(arguments: ["rgb32.lz4", "rgb24.lz4"])
    func corruptedDataDoesNotCrash(name: String) throws {
        for data in try Pattern.corrupted(Pattern.fixture(name), header: 2) { _ = try? Self.decode(data) }
    }
}
