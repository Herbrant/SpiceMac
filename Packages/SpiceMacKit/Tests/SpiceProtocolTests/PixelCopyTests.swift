import Foundation
import Testing
@testable import SpiceProtocol

struct PixelCopyTests {
    /// Inside the same picture, up to its last pixel.
    @Test(arguments: 1 ... 9) func repeatsWhatComesBefore(distance: Int) {
        for count in 1 ... 80 {
            for spare in 0 ... 5 {
                let memory = GuardedMemory(count: (distance + count + spare) * 4)
                let pixels = memory.pixels
                for index in pixels.indices { pixels[index] = UInt32(index) }
                let target = pixels.baseAddress! + distance
                PixelCopy.copy(
                    pixels.baseAddress!, readable: pixels.count, to: target, writable: count + spare, count: count,
                    distance: distance)
                #expect((0 ..< count).allSatisfy { target[$0] == UInt32($0 % distance) }, "\(count) pixels, \(spare) spare")
                withExtendedLifetime(memory) {}
            }
        }
    }

    /// From another picture, up to the last pixel of both.
    @Test func copiesFromAnotherPicture() {
        for count in 1 ... 80 {
            for (spareSource, spareTarget) in [(0, 0), (0, 9), (9, 0), (3, 3), (4, 4), (9, 9)] {
                let (source, target) = (GuardedMemory(count: (count + spareSource) * 4), GuardedMemory(count: (count + spareTarget) * 4))
                for index in source.pixels.indices { source.pixels[index] = UInt32(index + 7) }
                PixelCopy.copy(
                    source.pixels.baseAddress!, readable: source.pixels.count, to: target.pixels.baseAddress!,
                    writable: target.pixels.count, count: count, distance: nil)
                #expect((0 ..< count).allSatisfy { target.pixels[$0] == UInt32($0 + 7) })
                withExtendedLifetime((source, target)) {}
            }
        }
    }

    @Test func expandsUpToTheLastByte() {
        for count in 1 ... 32 {
            for spare in 0 ... 2 {
                let source = GuardedMemory(Data((0 ..< count * 3 + spare).map { UInt8($0) }))
                let target = GuardedMemory(count: count * 4)
                PixelCopy.expandBGR(
                    source.bytes.bindMemory(to: UInt8.self).baseAddress!, available: source.bytes.count,
                    to: target.pixels.baseAddress!, count: count)
                withExtendedLifetime(source) {}
                #expect((0 ..< count).allSatisfy { index in
                    let first = UInt32(index * 3)
                    return target.pixels[index] == 0xFF00_0000 | first | (first + 1) << 8 | (first + 2) << 16
                })
                withExtendedLifetime(target) {}
            }
        }
    }

    /// Whole images, cut and damaged ones, in memory of exactly their size.
    @Test(arguments: ["rgb32.lz", "rgba.lz", "rgb24.lz", "rgb16.lz", "plt8.lz", "plt4be.lz", "plt1be.lz", "rgb32.lz4", "rgba.lz4", "rgb24.lz4"])
    func decodersStayInTheirMemory(name: String) throws {
        let whole = try Pattern.fixture(name)
        let isLZ4 = name.hasSuffix("lz4")
        let palette = (0 ..< 256).map { UInt32($0) }
        func decode(_ data: Data) throws {
            let input = GuardedMemory(data)
            defer { withExtendedLifetime(input) {} }
            let layout = isLZ4
                ? try LZ4Decoder.layout(input.data, width: Pattern.width, height: Pattern.height)
                : try LZDecoder.layout(input.data, width: Pattern.width, height: Pattern.height)
            let output = GuardedMemory(count: layout.count * 4)
            defer { withExtendedLifetime(output) {} }
            if isLZ4 {
                try LZ4Decoder.decode(input.data, layout: layout, into: output.pixels)
            } else {
                try LZDecoder.decode(input.data, palette: palette, layout: layout, into: output.pixels)
            }
        }
        try decode(whole)
        for length in stride(from: 1, to: whole.count, by: 61) { _ = try? decode(whole.prefix(length)) }
        for data in Pattern.corrupted(whole, header: isLZ4 ? 6 : 32, count: 300) { _ = try? decode(data) }
    }

    @Test func sequencesStayInTheirMemory() throws {
        for round in 0 ..< 60 {
            let decoder = GLZDecoder<GuardedMemory>(window: 4 << 20)
            for image in try GLZDecoderTests.sequence() {
                for data in round == 0 ? [image] : Pattern.corrupted(image, header: 33, count: 3) {
                    let input = GuardedMemory(data)
                    defer { withExtendedLifetime(input) {} }
                    let decode = {
                        try decoder.decode(input.data, palette: LZDecoderTests.palette, width: Pattern.width, height: Pattern.height) { layout in
                            let output = GuardedMemory(count: layout.count * 4)
                            return (output, output.pixels)
                        }
                    }
                    if round == 0 { _ = try decode() } else { _ = try? decode() }
                }
            }
        }
    }
}
