import Foundation
import Testing
@testable import SpiceProtocol

struct MessageTests {
    static func body(_ build: (inout ByteWriter) -> Void) -> Data {
        var writer = ByteWriter()
        build(&writer)
        return writer.data
    }

    static func write(_ rect: Rect, to writer: inout ByteWriter) {
        for value in [rect.top, rect.left, rect.bottom, rect.right] { writer.write(Int32(value)) }
    }

    /// A DRAW_COPY of a 2×2 raw bitmap, clipped to one rectangle.
    static let drawCopy = body { writer in
        writer.write(UInt32(7)) // Surface.
        write(Rect(x: 10, y: 20, width: 2, height: 2), to: &writer)
        writer.write(UInt8(1))
        writer.write(UInt32(1))
        write(Rect(x: 10, y: 20, width: 1, height: 2), to: &writer)
        let imagePointer = writer.data.count
        let imageOffset = imagePointer + 4 + 16 + 2 + 1 + 13
        writer.write(UInt32(imageOffset))
        write(Rect(x: 0, y: 0, width: 2, height: 2), to: &writer)
        writer.write(UInt16(8)) // Put.
        writer.write(UInt8(1)) // Nearest.
        writer.write(UInt8(0)); writer.write(Int32(0)); writer.write(Int32(0)); writer.write(UInt32(0)) // No mask.
        writer.write(UInt64(99))
        writer.write(UInt8(0)) // Bitmap.
        writer.write(UInt8(1)) // Cache.
        writer.write(UInt32(2)); writer.write(UInt32(2))
        writer.write(BitmapFormat.rgb32.rawValue)
        writer.write(UInt8(4)) // Top-down.
        writer.write(UInt32(2)); writer.write(UInt32(2)); writer.write(UInt32(8))
        writer.write(UInt32(0)) // No palette.
        for pixel in 1 ... 4 as ClosedRange<UInt32> { writer.write(pixel) }
    }

    @Test func parsesDrawCopy() throws {
        let message = Message(type: ServerMessage.Display.drawCopy.rawValue, body: Self.drawCopy)
        guard case .copy(let copy) = try DisplayMessage(message) else {
            Issue.record("not a copy")
            return
        }
        #expect(copy.base.surfaceID == 7)
        #expect(copy.base.box == Rect(x: 10, y: 20, width: 2, height: 2))
        #expect(copy.base.clip.apply(to: copy.base.box) == [Rect(x: 10, y: 20, width: 1, height: 2)])
        #expect(!copy.smooth)
        #expect(copy.mask == nil)
        #expect(copy.operation == .source)
        #expect(copy.image.id == 99)
        #expect(copy.image.cache)
        guard case .bitmap(let bitmap) = copy.image.content else {
            Issue.record("not a bitmap")
            return
        }
        var pixels = [UInt32](repeating: 0, count: 4)
        try pixels.withUnsafeMutableBufferPointer { try BitmapDecoder.decode(bitmap, palette: nil, into: $0) }
        #expect(pixels == [0xFF00_0001, 0xFF00_0002, 0xFF00_0003, 0xFF00_0004])
    }

    @Test func truncatedMessagesFail() {
        for length in 0 ..< Self.drawCopy.count {
            let message = Message(type: ServerMessage.Display.drawCopy.rawValue, body: Self.drawCopy.prefix(length))
            #expect(throws: MalformedData.self) { try DisplayMessage(message) }
        }
    }

    @Test func randomBodiesDoNotCrash() {
        for type in 101 ... 330 as ClosedRange<UInt16> {
            for _ in 0 ..< 20 {
                let body = Data((0 ..< Int.random(in: 0 ... 160)).map { _ in
                    Bool.random() ? 0 : UInt8.random(in: 0 ... 255)
                })
                _ = try? DisplayMessage(Message(type: type, body: body))
                _ = try? CursorMessage(Message(type: type, body: body))
            }
        }
    }

    @Test func hostileCountsDoNotAllocate() {
        let body = Self.body { writer in
            writer.write(UInt32(0))
            Self.write(Rect(x: 0, y: 0, width: 1, height: 1), to: &writer)
            writer.write(UInt8(1))
            writer.write(UInt32.max)
        }
        #expect(throws: MalformedData.self) {
            try DisplayMessage(Message(type: ServerMessage.Display.copyBits.rawValue, body: body))
        }
    }

    @Test(arguments: [true, false])
    func framingSurvivesAnySplit(miniHeader: Bool) throws {
        var encoder = MessageFramer(miniHeader: miniHeader)
        let messages = [
            Message(type: 1, body: Data()), Message(type: 304, body: Data(repeating: 7, count: 300)),
            Message(type: 4, body: Data([1, 2, 3])),
        ]
        let stream = messages.reduce(into: Data()) { $0 += encoder.encode(type: $1.type, body: $1.body) }
        for size in [1, 5, 7, 19, 1000] {
            var framer = MessageFramer(miniHeader: miniHeader)
            var received: [Message] = []
            for start in Swift.stride(from: 0, to: stream.count, by: size) {
                framer.append(stream[start ..< min(start + size, stream.count)])
                while let message = try framer.next() { received.append(message) }
            }
            #expect(received == messages)
        }
    }

    @Test func oversizedMessageFails() {
        var framer = MessageFramer(miniHeader: true)
        framer.append(Data([1, 0, 0xFF, 0xFF, 0xFF, 0xFF]))
        #expect(throws: MalformedData.self) { try framer.next() }
    }

    @Test func linkRequestLayout() {
        let request = LinkRequest(
            connectionID: 5, channel: .display, channelID: 1,
            commonCapabilities: CapabilitySet(bits: [0, 1, 3]), channelCapabilities: CapabilitySet(bits: [1, 33]))
        let data = request.encoded()
        #expect(data.prefix(4) == Data("REDQ".utf8))
        #expect(data.count == 16 + 18 + 12)
        #expect(data[12] == 30)
        #expect(data[20] == 2 && data[21] == 1)
        #expect(Array(data.suffix(12)) == [0b1011, 0, 0, 0, 0b10, 0, 0, 0, 0b10, 0, 0, 0])
    }

    @Test func monoCursor() throws {
        let body = Self.body { writer in
            writer.write(Int16(3)); writer.write(Int16(-4))
            writer.write(UInt8(1))
            writer.write(UInt16(2)) // Cache.
            writer.write(UInt64(42))
            writer.write(UInt8(1)) // Mono.
            for value in [8, 1, 2, 0] as [UInt16] { writer.write(value) }
            writer.write(UInt8(0b0011_0000)) // AND: transparent or inverting.
            writer.write(UInt8(0b0101_0000)) // XOR.
        }
        guard case .set(let position, true, .inline(let shape, cache: true), false) =
            try CursorMessage(Message(type: ServerMessage.Cursor.set.rawValue, body: body)) else {
            Issue.record("unexpected message")
            return
        }
        #expect(position == Point(x: 3, y: -4))
        #expect(shape.hotSpot == Point(x: 2, y: 0))
        let pixels = shape.pixels.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self).prefix(4)) }
        #expect(pixels == [0xFF00_0000, 0xFFFF_FFFF, 0, 0xFF00_0000])
    }
}
