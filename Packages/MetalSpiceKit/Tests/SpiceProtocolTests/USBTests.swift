import Foundation
import Testing
@testable import SpiceProtocol

/// Bytes as the guest sends them.
private func message(_ type: UInt32, id: UInt64 = 0, wide: Bool = true, _ body: [UInt8] = []) -> Data {
    var writer = ByteWriter()
    writer.write(type)
    writer.write(UInt32(body.count))
    if wide { writer.write(id) } else { writer.write(UInt32(id)) }
    return writer.data + body
}

private func hello(_ capabilities: UInt32 = 0xFF) -> Data {
    message(0, wide: false, Array("qemu".utf8) + [UInt8](repeating: 0, count: 60) + withUnsafeBytes(of: capabilities.littleEndian, Array.init))
}

@Suite struct USBMessageTests {
    private func codec(_ capabilities: UInt32 = 0xFF) throws -> USBMessageCodec {
        var codec = USBMessageCodec()
        codec.append(hello(capabilities))
        #expect(try codec.next()?.message == .hello(version: "qemu"))
        return codec
    }

    @Test func helloIsTheSameForEveryone() {
        let data = USBMessageCodec().hello(version: "MetalSpice")
        #expect(data.count == 12 + 64 + 4)
        #expect(Array(data.prefix(12)) == [0, 0, 0, 0, 68, 0, 0, 0, 0, 0, 0, 0])
        #expect(Array(data.suffix(4)) == [0xFF, 0, 0, 0])
    }

    @Test func messagesOfTheGuest() throws {
        var codec = try codec()
        codec.append(message(100, id: 7, [0x80, 6, 0x80, 0, 0, 1, 0, 0, 18, 0]))
        codec.append(message(101, id: 1 << 40, [0x02, 0, 3, 0, 0, 0, 0, 0, 0, 0, 1, 2, 3]))
        codec.append(message(101, id: 9, [0x81, 0, 0, 0, 5, 0, 0, 0, 2, 0]))
        codec.append(message(21, id: 9))
        codec.append(message(9, id: 2, [1, 3]))
        let control = USBControlPacket(endpoint: 0x80, request: 6, requestType: 0x80, value: 0x100, index: 0, length: 18)
        var next = try codec.next()
        #expect(next?.id == 7 && next?.message == .control(control, Data()))
        next = try codec.next()
        #expect(next?.id == 1 << 40 && next?.message == .bulk(USBBulkPacket(endpoint: 2, length: 3), Data([1, 2, 3])))
        next = try codec.next()
        #expect(next?.message == .bulk(USBBulkPacket(endpoint: 0x81, stream: 5, length: 0x20000), Data()))
        next = try codec.next()
        #expect(next?.id == 9 && next?.message == .cancel)
        #expect(try codec.next()?.message == .setAlternate(3, interface: 1))
        #expect(try codec.next() == nil)
    }

    /// The layout depends on what both sides can do.
    @Test func layoutFollowsTheCapabilities() throws {
        let old = try codec(0), new = try codec()
        let device = try USBDeviceDescriptor(parsing: Data([18, 1, 0, 2, 9, 8, 7, 64, 1, 2, 3, 4, 5, 6, 0, 0, 0, 1]))
        #expect(Array(old.encode(.deviceConnect(device, .high))) == [1, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 0, 2, 9, 8, 7, 1, 2, 3, 4])
        #expect(new.encode(.deviceConnect(device, .high)).count == 16 + 10)
        #expect(old.encode(.endpointInfo([])).count == 12 + 96)
        #expect(new.encode(.endpointInfo([])).count == 16 + 96 + 64 + 128)
        #expect(new.encode(.interfaceInfo([])).count == 16 + 132)
        let packet = USBBulkPacket(endpoint: 0x81, length: 0x10002)
        #expect(Array(new.encode(.bulk(packet, .success, transferred: 0x10002, Data()), id: 3).suffix(10)) == [0x81, 0, 2, 0, 0, 0, 0, 0, 1, 0])
        #expect(Array(old.encode(.bulk(packet, .stalled, transferred: 0, Data()), id: 3).suffix(8)) == [0x81, 4, 0, 0, 0, 0, 0, 0])
    }

    @Test func refusesWhatIsWrong() throws {
        for data in [
            message(0, wide: false, [1, 2, 3]), message(3, wide: false), message(200, wide: false),
            message(0, wide: false, []) + Data(count: 4),
        ] {
            var codec = USBMessageCodec()
            codec.append(data)
            #expect(throws: MalformedData.self) { try codec.next() }
        }
        for data in [
            message(0, [UInt8](repeating: 0, count: 68)), message(200), message(1), message(3, [1]), message(6), message(100, [0x80, 6]),
            message(101, [0x02, 0, 4, 0, 0, 0, 0, 0, 0, 0, 1, 2, 3]), message(101, [0x81, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]),
            message(101, [0x81, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF]), Data([101, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0x7F]) + Data(count: 8),
        ] {
            var codec = try codec()
            codec.append(data)
            #expect(throws: MalformedData.self, "\(Array(data.prefix(40)))") { while try codec.next() != nil {} }
        }
    }

    @Test func splitAnywhere() throws {
        let stream = hello() + message(103, id: 4, [0x03, 0, 2, 0, 8, 9]) + message(3)
        var codec = USBMessageCodec()
        var messages: [USBGuestMessage] = []
        for byte in stream {
            codec.append(Data([byte]))
            while let next = try codec.next() { messages.append(next.message) }
        }
        #expect(messages == [.hello(version: "qemu"), .interrupt(endpoint: 3, Data([8, 9])), .reset])
    }
}

@Suite struct USBDescriptorTests {
    static let interfaces: [UInt8] = [
        9, 4, 0, 0, 1, 8, 6, 0x50, 0, 7, 5, 0x81, 2, 0, 4, 0, 6, 0x30, 15, 0, 0, 0,
        9, 4, 0, 1, 1, 8, 6, 0x62, 0, 7, 5, 0x81, 2, 0, 4, 0, 6, 0x30, 15, 5, 0, 0,
        9, 4, 1, 0, 1, 3, 1, 1, 0, 9, 0x21, 0x11, 1, 0, 1, 0x22, 45, 0, 7, 5, 0x83, 3, 8, 0, 0,
    ]
    static let configuration = Data([9, 2, UInt8(interfaces.count + 9), 0, 2, 1, 0, 0xC0, 50] + interfaces)

    @Test func configuration() throws {
        let configuration = try USBConfiguration(parsing: Self.configuration)
        #expect(configuration.value == 1)
        #expect(!configuration.isIsochronous)
        #expect(configuration.interfaces().map(\.interfaceProtocol) == [0x50, 1])
        let other = configuration.interfaces(alternates: [0: 1])
        #expect(other.map(\.interfaceProtocol) == [0x62, 1])
        #expect(other[0].endpoints == [USBEndpoint(address: 0x81, type: .bulk, interval: 0, interface: 0, maximumPacketSize: 1024, maximumStreams: 32)])
        // QEMU refuses an interval of 0.
        #expect(other[1].endpoints[0].interval == 1)
        #expect(other[1].endpoints[0].index == 0x13)
        #expect((0 ..< 32).allSatisfy { USBEndpoint.index(USBEndpoint.address($0)) == $0 })
    }

    @Test func damaged() throws {
        #expect(throws: MalformedData.self) { try USBConfiguration(parsing: Data()) }
        #expect(throws: MalformedData.self) { try USBConfiguration(parsing: Data(Self.interfaces)) }
        for _ in 0 ..< 20_000 {
            var data = Self.configuration
            for _ in 0 ..< 3 { data[.random(in: 0 ..< data.count)] = .random(in: 0 ... 255) }
            _ = try? USBConfiguration(parsing: data.prefix(.random(in: 0 ... data.count)))
        }
    }
}
