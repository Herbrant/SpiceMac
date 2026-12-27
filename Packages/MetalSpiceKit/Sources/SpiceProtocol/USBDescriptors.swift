import Foundation

/// What a USB device says of itself. It is not trusted more than the network.
public struct USBDeviceDescriptor: Sendable, Equatable {
    public var deviceClass: UInt8
    public var deviceSubclass: UInt8
    public var deviceProtocol: UInt8
    /// Of the control endpoint.
    public var maximumPacketSize: Int
    public var vendorID: UInt16
    public var productID: UInt16
    public var version: UInt16

    public init(parsing data: Data) throws {
        var reader = try ByteReader(data)
        guard try reader.read(UInt8.self) >= 18, try reader.read(UInt8.self) == 1 else {
            throw MalformedData("not a USB device descriptor")
        }
        let usbVersion = try reader.read(UInt16.self)
        deviceClass = try reader.read()
        deviceSubclass = try reader.read()
        deviceProtocol = try reader.read()
        // USB 3 gives the exponent.
        let size = try reader.read(UInt8.self)
        maximumPacketSize = usbVersion >= 0x300 ? 1 << Int(min(size, 9)) : Int(size)
        vendorID = try reader.read()
        productID = try reader.read()
        version = try reader.read()
    }
}

public struct USBEndpoint: Sendable, Equatable {
    /// With the direction in the highest bit.
    public var address: UInt8
    public var type: USBTransferType
    public var interval: UInt8
    public var interface: UInt8
    public var maximumPacketSize: Int
    /// 0 if it has no streams.
    public var maximumStreams: Int

    public init(
        address: UInt8, type: USBTransferType, interval: UInt8, interface: UInt8, maximumPacketSize: Int,
        maximumStreams: Int = 0
    ) {
        self.address = address
        self.type = type
        self.interval = interval
        self.interface = interface
        self.maximumPacketSize = maximumPacketSize
        self.maximumStreams = maximumStreams
    }

    /// The place in the tables of the protocol: outputs first, then inputs.
    public var index: Int { Self.index(address) }
    public var isInput: Bool { Self.isInput(address) }

    public static func index(_ address: UInt8) -> Int { Int(address & 0x80) >> 3 | Int(address & 0x0F) }
    public static func address(_ index: Int) -> UInt8 { UInt8((index & 0x10) << 3 | index & 0x0F) }
    public static func isInput(_ address: UInt8) -> Bool { address & 0x80 != 0 }
}

/// An interface with one of its alternate settings.
public struct USBInterface: Sendable, Equatable {
    public var number: UInt8
    public var alternate: UInt8
    public var interfaceClass: UInt8
    public var interfaceSubclass: UInt8
    public var interfaceProtocol: UInt8
    public var endpoints: [USBEndpoint] = []
}

public struct USBConfiguration: Sendable, Equatable {
    public let value: UInt8
    /// Every alternate setting of every interface.
    public let settings: [USBInterface]

    public init(parsing data: Data) throws {
        var reader = try ByteReader(data)
        guard data.count >= 9 else { throw MalformedData("truncated USB configuration") }
        var value: UInt8?
        var settings: [USBInterface] = []
        while reader.remaining >= 2 {
            let length = Int(try reader.read(UInt8.self))
            let type = try reader.read(UInt8.self)
            guard length >= 2 else { throw MalformedData("USB descriptor of \(length) bytes") }
            var body = try ByteReader(try reader.bytes(length - 2))
            switch type {
            case 2:
                guard value == nil else { throw MalformedData("two USB configurations") }
                _ = try body.bytes(3)
                value = try body.read()
            case 4:
                let number = try body.read(UInt8.self), alternate = try body.read(UInt8.self)
                _ = try body.read(UInt8.self)
                settings.append(USBInterface(
                    number: number, alternate: alternate, interfaceClass: try body.read(),
                    interfaceSubclass: try body.read(), interfaceProtocol: try body.read()))
            case 5:
                guard !settings.isEmpty else { throw MalformedData("USB endpoint without interface") }
                let address = try body.read(UInt8.self) & 0x8F
                let type = USBTransferType(rawValue: try body.read(UInt8.self) & 3)!
                let size = Int(try body.read(UInt16.self))
                // The other bits are the packets for each microframe, of isochronous endpoints only.
                let packets = type == .isochronous ? 1 + (size >> 11 & 3) : 1
                // QEMU refuses a device with an interval of 0 where it has a meaning.
                let interval = try body.read(UInt8.self)
                settings[settings.count - 1].endpoints.append(USBEndpoint(
                    address: address, type: type, interval: type == .bulk || type == .control ? interval : max(1, interval),
                    interface: settings.last!.number, maximumPacketSize: (size & 0x7FF) * packets))
            case 0x30:
                // USB 3: more about the endpoint before.
                guard let last = settings.last?.endpoints.indices.last, body.remaining >= 2 else { break }
                _ = try body.read(UInt8.self)
                let streams = Int(try body.read(UInt8.self) & 0x1F)
                if settings[settings.count - 1].endpoints[last].type == .bulk, (1 ... 16).contains(streams) {
                    settings[settings.count - 1].endpoints[last].maximumStreams = 1 << streams
                }
            default: break
            }
        }
        guard let value else { throw MalformedData("no USB configuration") }
        self.value = value
        self.settings = settings
    }

    /// The interfaces as they are now. `alternates` holds the settings that are not 0.
    public func interfaces(alternates: [UInt8: UInt8] = [:]) -> [USBInterface] {
        settings.filter { $0.alternate == alternates[$0.number] ?? 0 }
    }

    /// Audio and video devices, whose traffic cannot wait.
    public var isIsochronous: Bool {
        settings.contains { $0.endpoints.contains { $0.type == .isochronous } }
    }
}
