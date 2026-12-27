import Compression
import Foundation
import Metal
import SpiceProtocol
import Testing
@testable import SpiceRenderer

/// Runs the commands of `Tests/Reference/drawings.c` and compares the pixels with the ones of the
/// software canvas of the SPICE project.
@Suite(.enabled(if: MTLCreateSystemDefaultDevice() != nil, "no GPU"))
struct ReferenceTests {
    static let width = 48
    static let height = 40

    struct Case {
        let category: String
        let message: Message
        let expected: [UInt32]
    }

    static func fixture() throws -> (background: [UInt32], cases: [Case]) {
        let url = try #require(Bundle.module.url(forResource: "Fixtures/drawings", withExtension: "gz"))
        // Ten bytes of header without a name, the raw stream, checksum and size.
        let packed = try Data(contentsOf: url)
        let size = packed.suffix(4).withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self)) }
        var data = Data(count: size)
        let decoded = data.withUnsafeMutableBytes { output in
            packed.dropFirst(10).withUnsafeBytes {
                compression_decode_buffer(output.baseAddress!, size, $0.baseAddress!, $0.count, nil, COMPRESSION_ZLIB)
            }
        }
        try #require(decoded == size)

        func take(_ count: Int) -> Data {
            defer { data = data.dropFirst(count) }
            return Data(data.prefix(count))
        }
        func word() -> Int { take(4).withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self)) } }
        func pixels() -> [UInt32] { take(width * height * 4).withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) } }
        let background = pixels()
        var cases: [Case] = []
        while !data.isEmpty {
            let category = String(decoding: take(4), as: UTF8.self)
            let type = UInt16(word())
            let body = take(word())
            cases.append(Case(category: category, message: Message(type: type, body: body), expected: pixels()))
        }
        return (background, cases)
    }

    /// Largest difference of a channel between two pictures, and where.
    static func difference(_ a: [UInt32], _ b: [UInt32]) -> (value: Int, count: Int, x: Int, y: Int) {
        var result = (value: 0, count: 0, x: 0, y: 0)
        for (index, (p, q)) in zip(a, b).enumerated() where (p ^ q) & 0xFFFFFF != 0 {
            result.count += 1
            let value = [0, 8, 16].map { abs(Int(p >> $0 & 0xFF) - Int(q >> $0 & 0xFF)) }.max()!
            if value > result.value { result = (value, result.count, index % width, index / width) }
        }
        return result
    }

    @Test func drawingsMatchTheReference() async throws {
        let (background, cases) = try Self.fixture()
        #expect(cases.count > 500)
        let renderer = try DisplayRenderer { _ in }
        try renderer.handle(.surfaceCreate(id: 0, width: Self.width, height: Self.height, primary: true))
        let whole = Rect(x: 0, y: 0, width: Self.width, height: Self.height)
        let bitmap = Bitmap(
            format: .rgb32, topDown: true, width: Self.width, height: Self.height, stride: Self.width * 4,
            palette: .none, pixels: background.withUnsafeBytes { Data($0) })
        let image = Image(id: 0, width: Self.width, height: Self.height, content: .bitmap(bitmap))

        var failures: [String: [String]] = [:]
        for (index, item) in cases.enumerated() {
            try renderer.handle(.copy(ImageCopy(base: DrawBase(surfaceID: 0, box: whole), image: image, source: whole)))
            try renderer.handle(#require(try DisplayMessage(item.message)))
            renderer.flush()
            let pixels = try #require(await renderer.snapshot()).pixels
            let difference = Self.difference(pixels, item.expected)
            if difference.value > Self.tolerance[item.category, default: 0] {
                failures[item.category, default: []].append("#\(index) \(difference)")
            }
        }
        for (category, list) in failures {
            Issue.record("\(category): \(list.count) cases, \(list.prefix(4).joined(separator: "; "))")
        }
    }

    /// Commands from a hostile server can fail, never crash.
    @Test func damagedCommandsDoNotCrash() throws {
        let renderer = try DisplayRenderer { _ in }
        try renderer.handle(.surfaceCreate(id: 0, width: Self.width, height: Self.height, primary: true))
        for item in try Self.fixture().cases {
            for _ in 0 ..< 10 {
                var body = item.message.body
                // The first bytes hold positions and types, the last ones are only colors.
                for _ in 0 ..< 2 { body[Int.random(in: 4 ..< min(body.count, 120))] = [0, 1, 0x7F, 0xFF].randomElement()! }
                guard let message = try? DisplayMessage(Message(type: item.message.type, body: body)) else { continue }
                do { try renderer.handle(message) } catch is MalformedData {}
            }
            renderer.flush()
        }
    }

    /// The reference interpolates with 7 bits, and draws the darkest of 16 levels of a character at 94%.
    static let tolerance = ["smth": 4, "txt4": 16]
}
