import Foundation
import Testing
@testable import SpiceProtocol

/// The fixtures come from the reference encoder (`lz_encode` in spice-common), fed with `pattern`.
struct LZDecoderTests {
    static func fixture(_ name: String) throws -> Data { try Pattern.fixture("\(name).lz") }

    static func decode(_ data: Data, palette: [UInt32]? = nil) throws -> [UInt32] {
        let layout = try LZDecoder.layout(data, width: Pattern.width, height: Pattern.height)
        return try Pattern.pixels(layout) {
            try LZDecoder.decode(data, palette: palette, layout: layout, into: $0)
        }
    }

    static func expected(_ transform: (UInt32) -> UInt32) -> [UInt32] { Pattern.expected(transform) }

    static let palette = (0 ..< 256).map { UInt32($0) * 0x01_0305 & 0xFF_FFFF }

    @Test(arguments: ["rgb32", "rgb32-bottom-up", "rgb24"])
    func opaqueColor(name: String) throws {
        #expect(try Self.decode(Self.fixture(name)) == Self.expected { $0 | 0xFF00_0000 })
    }

    @Test func colorWithAlpha() throws {
        #expect(try Self.decode(Self.fixture("rgba")) == Self.expected { $0 })
    }

    @Test func sixteenBits() throws {
        #expect(try Self.decode(Self.fixture("rgb16")) == Self.expected(Pattern.rgb16))
    }

    @Test(arguments: [("plt8", 255), ("plt4be", 15), ("plt1be", 1)] as [(String, UInt32)])
    func indexedColor(name: String, mask: UInt32) throws {
        let palette = Array(Self.palette.prefix(Int(mask) + 1))
        let expected = Self.expected { 0xFF00_0000 | palette[Int($0 & mask)] }
        #expect(try Self.decode(Self.fixture(name), palette: palette) == expected)
    }

    @Test func alphaPlaneOverExistingColors() throws {
        var pixels = Self.expected { $0 & 0xFF_FFFF | 0xFF00_0000 }
        try pixels.withUnsafeMutableBufferPointer {
            try LZDecoder.decodeAlpha(Self.fixture("alpha"), width: Pattern.width, height: Pattern.height, into: $0)
        }
        #expect(pixels == Self.expected { $0 })
    }

    @Test func indexedColorNeedsPalette() throws {
        #expect(throws: MalformedData.self) { try Self.decode(Self.fixture("plt8")) }
    }

    @Test func truncatedDataFails() throws {
        let data = try Self.fixture("rgba")
        for length in stride(from: 0, to: data.count, by: 997) {
            #expect(throws: MalformedData.self) { try Self.decode(data.prefix(length)) }
        }
    }

    /// Whatever the bytes, decoding returns or throws: it never reads or writes out of bounds.
    @Test(arguments: ["rgb32", "rgba", "rgb16", "plt8", "plt4be", "plt1be"])
    func corruptedDataDoesNotCrash(name: String) throws {
        let original = try Self.fixture(name)
        var random = SystemRandomNumberGenerator()
        for _ in 0 ..< 60 {
            var data = original
            for _ in 0 ..< 8 {
                data[Int.random(in: 28 ..< data.count, using: &random)] = .random(in: 0 ... 255, using: &random)
            }
            _ = try? Self.decode(data, palette: Self.palette)
        }
    }
}
