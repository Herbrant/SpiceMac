import Foundation

/// Messages of the usbredir protocol, which carries the traffic of one USB device. The guest is the
/// virtual machine, the host is who has the device: this application.
///
/// Written from usb-redirection-protocol.md of usbredir 0.7.
public enum USBCapability: Int, Sendable, CaseIterable {
    case bulkStreams = 0, deviceVersion, filter, disconnectAck, maximumPacketSize, wideIDs, wideBulkLength
    case bulkReceiving
}

public enum USBTransferStatus: UInt8, Sendable {
    case success = 0, cancelled, invalid, failed, stalled, timedOut, overrun
}

public enum USBTransferType: UInt8, Sendable {
    case control = 0, isochronous, bulk, interrupt
}

public enum USBSpeed: UInt8, Sendable {
    case low = 0, full, high, `super`
    case unknown = 255
}

enum USBMessageType: UInt32 {
    case hello = 0, deviceConnect, deviceDisconnect, reset, interfaceInfo, endpointInfo
    case setConfiguration, getConfiguration, configurationStatus
    case setAlternate, getAlternate, alternateStatus
    case startIsochronous, stopIsochronous, isochronousStatus
    case startInterruptReceiving, stopInterruptReceiving, interruptReceivingStatus
    case allocateStreams, freeStreams, streamsStatus
    case cancel, filterReject, filter, disconnectAck
    case startBulkReceiving, stopBulkReceiving, bulkReceivingStatus
    case control = 100, bulk, isochronous, interrupt, bufferedBulk
}

/// A request on a control endpoint, with the fields of the USB setup packet.
public struct USBControlPacket: Sendable, Equatable {
    public var endpoint: UInt8
    public var request: UInt8
    public var requestType: UInt8
    public var value: UInt16
    public var index: UInt16
    /// What the guest sends, or the most that it wants to receive.
    public var length: UInt16

    public init(endpoint: UInt8, request: UInt8, requestType: UInt8, value: UInt16, index: UInt16, length: UInt16) {
        self.endpoint = endpoint
        self.request = request
        self.requestType = requestType
        self.value = value
        self.index = index
        self.length = length
    }
}

public struct USBBulkPacket: Sendable, Equatable {
    public var endpoint: UInt8
    public var stream: UInt32
    public var length: Int

    public init(endpoint: UInt8, stream: UInt32 = 0, length: Int) {
        self.endpoint = endpoint
        self.stream = stream
        self.length = length
    }
}

/// What the guest sends.
public enum USBGuestMessage: Sendable, Equatable {
    case hello(version: String)
    case reset
    case setConfiguration(UInt8)
    case getConfiguration
    case setAlternate(UInt8, interface: UInt8)
    case getAlternate(interface: UInt8)
    case startIsochronous(endpoint: UInt8)
    case stopIsochronous(endpoint: UInt8)
    case startInterruptReceiving(endpoint: UInt8)
    case stopInterruptReceiving(endpoint: UInt8)
    /// `endpoints` has a bit for each endpoint, at `USBEndpoint.index`.
    case allocateStreams(endpoints: UInt32, count: UInt32)
    case freeStreams(endpoints: UInt32)
    /// The host keeps `transfers` reads in progress, each of `length` bytes.
    case startBulkReceiving(endpoint: UInt8, stream: UInt32, length: UInt32, transfers: UInt8)
    case stopBulkReceiving(endpoint: UInt8, stream: UInt32)
    /// Cancels the data packet with the same identifier.
    case cancel
    /// The guest does not want this device.
    case filterReject
    case filter(String)
    case disconnectAck
    case control(USBControlPacket, Data)
    case bulk(USBBulkPacket, Data)
    case isochronous(endpoint: UInt8)
    case interrupt(endpoint: UInt8, Data)

    /// The bytes that the message keeps in memory, besides its fields.
    public var payloadSize: Int {
        switch self {
        case .control(_, let data), .bulk(_, let data), .interrupt(_, let data): data.count
        case .hello(let text), .filter(let text): text.utf8.count
        default: 0
        }
    }
}

/// What the host sends.
public enum USBHostMessage: Sendable, Equatable {
    case deviceConnect(USBDeviceDescriptor, USBSpeed)
    case deviceDisconnect
    case interfaceInfo([USBInterface])
    case endpointInfo([USBEndpoint])
    case configurationStatus(USBTransferStatus, configuration: UInt8)
    case alternateStatus(USBTransferStatus, interface: UInt8, alternate: UInt8)
    case isochronousStatus(USBTransferStatus, endpoint: UInt8)
    case interruptReceivingStatus(USBTransferStatus, endpoint: UInt8)
    case streamsStatus(USBTransferStatus, endpoints: UInt32, count: UInt32)
    case bulkReceivingStatus(USBTransferStatus, endpoint: UInt8, stream: UInt32)
    /// `transferred` counts the bytes in either direction, `data` holds those that were received.
    case control(USBControlPacket, USBTransferStatus, transferred: Int, Data)
    case bulk(USBBulkPacket, USBTransferStatus, transferred: Int, Data)
    case interrupt(endpoint: UInt8, USBTransferStatus, transferred: Int, Data)
    case bufferedBulk(endpoint: UInt8, stream: UInt32, USBTransferStatus, Data)
}

/// The host side of the conversation: splits what comes from the guest into messages and builds the
/// answers. The first message in both directions says what each side can do, and that changes the
/// layout of the following ones.
public struct USBMessageCodec: Sendable {
    /// More than any driver asks for at once.
    public static let maximumLength = 16 << 20
    private static let endpointCount = 32

    private let own: CapabilitySet
    /// Nil until the hello of the guest.
    private var guest: CapabilitySet?
    private var buffer = Data()
    private var consumed = 0

    public init(capabilities: [USBCapability] = USBCapability.allCases) {
        own = CapabilitySet(bits: capabilities.map(\.rawValue))
    }

    /// Whether both sides support a capability.
    public func supports(_ capability: USBCapability) -> Bool {
        own.contains(capability.rawValue) && guest?.contains(capability.rawValue) == true
    }

    public var isReady: Bool { guest != nil }

    // MARK: From the guest

    public mutating func append(_ data: Data) {
        if consumed > 0 {
            buffer = Data(buffer.dropFirst(consumed))
            consumed = 0
        }
        buffer.append(data)
    }

    /// The next complete message with its identifier, or nil when more data is needed.
    public mutating func next() throws -> (id: UInt64, message: USBGuestMessage)? {
        while true {
            // The hello comes before any agreement: its header is always the short one.
            let headerSize = supports(.wideIDs) ? 16 : 12
            guard buffer.count - consumed >= headerSize else { return nil }
            var reader = try ByteReader(buffer, at: consumed)
            let type = try reader.read(UInt32.self)
            let length = Int(try reader.read(UInt32.self))
            let id = supports(.wideIDs) ? try reader.read(UInt64.self) : UInt64(try reader.read(UInt32.self))
            guard length <= Self.maximumLength + 64 else { throw MalformedData("USB message of \(length) bytes") }
            guard reader.remaining >= length else { return nil }
            let body = try reader.bytes(length)
            consumed = reader.offset
            guard let type = USBMessageType(rawValue: type) else { throw MalformedData("USB message \(type)") }
            guard isReady != (type == .hello) else { throw MalformedData("USB message \(type) at the wrong time") }
            return (id, try parse(type, body))
        }
    }

    private mutating func parse(_ type: USBMessageType, _ body: Data) throws -> USBGuestMessage {
        var reader = try ByteReader(body)
        let message: USBGuestMessage
        switch type {
        case .hello:
            let version = String(decoding: try reader.bytes(64).prefix { $0 != 0 }, as: UTF8.self)
            var words: [UInt32] = []
            // One word today, more in the future.
            while reader.remaining >= 4, words.count < 8 { words.append(try reader.read()) }
            guest = CapabilitySet(words: words)
            return .hello(version: version)
        case .reset: message = .reset
        case .setConfiguration: message = .setConfiguration(try reader.read())
        case .getConfiguration: message = .getConfiguration
        case .setAlternate:
            let interface = try reader.read(UInt8.self)
            message = .setAlternate(try reader.read(), interface: interface)
        case .getAlternate: message = .getAlternate(interface: try reader.read())
        case .startIsochronous:
            message = .startIsochronous(endpoint: try reader.read())
            _ = try reader.bytes(2)
        case .stopIsochronous: message = .stopIsochronous(endpoint: try reader.read())
        case .startInterruptReceiving: message = .startInterruptReceiving(endpoint: try reader.read())
        case .stopInterruptReceiving: message = .stopInterruptReceiving(endpoint: try reader.read())
        case .allocateStreams:
            message = .allocateStreams(endpoints: try reader.read(), count: try reader.read())
        case .freeStreams: message = .freeStreams(endpoints: try reader.read())
        case .startBulkReceiving:
            let stream = try reader.read(UInt32.self), length = try reader.read(UInt32.self)
            message = .startBulkReceiving(
                endpoint: try reader.read(), stream: stream, length: length, transfers: try reader.read())
        case .stopBulkReceiving:
            let stream = try reader.read(UInt32.self)
            message = .stopBulkReceiving(endpoint: try reader.read(), stream: stream)
        case .cancel: message = .cancel
        case .filterReject: message = .filterReject
        case .filter: return .filter(String(decoding: reader.rest().prefix { $0 != 0 }, as: UTF8.self))
        case .disconnectAck: message = .disconnectAck
        case .control:
            let endpoint = try reader.read(UInt8.self), request = try reader.read(UInt8.self)
            let requestType = try reader.read(UInt8.self)
            _ = try reader.read(UInt8.self)
            let packet = USBControlPacket(
                endpoint: endpoint, request: request, requestType: requestType, value: try reader.read(),
                index: try reader.read(), length: try reader.read())
            message = .control(packet, try payload(&reader, endpoint, Int(packet.length)))
        case .bulk:
            let endpoint = try reader.read(UInt8.self)
            _ = try reader.read(UInt8.self)
            let low = try reader.read(UInt16.self), stream = try reader.read(UInt32.self)
            let high = supports(.wideBulkLength) ? try reader.read(UInt16.self) : 0
            let packet = USBBulkPacket(endpoint: endpoint, stream: stream, length: Int(high) << 16 | Int(low))
            guard packet.length <= Self.maximumLength else {
                throw MalformedData("USB transfer of \(packet.length) bytes")
            }
            message = .bulk(packet, try payload(&reader, endpoint, packet.length))
        case .isochronous:
            message = .isochronous(endpoint: try reader.read())
            _ = reader.rest()
        case .interrupt:
            let endpoint = try reader.read(UInt8.self)
            _ = try reader.read(UInt8.self)
            message = .interrupt(endpoint: endpoint, try payload(&reader, endpoint, Int(try reader.read(UInt16.self))))
        case .deviceConnect, .deviceDisconnect, .interfaceInfo, .endpointInfo, .configurationStatus, .alternateStatus,
             .isochronousStatus, .interruptReceivingStatus, .streamsStatus, .bulkReceivingStatus, .bufferedBulk:
            throw MalformedData("USB message \(type) from the guest")
        }
        guard reader.remaining == 0 else { throw MalformedData("USB message \(type) of \(body.count) bytes") }
        return message
    }

    /// Only what goes to the device has data.
    private func payload(_ reader: inout ByteReader, _ endpoint: UInt8, _ length: Int) throws -> Data {
        USBEndpoint.isInput(endpoint) ? Data() : try reader.bytes(length)
    }

    // MARK: To the guest

    /// The first thing to send, before knowing anything of the guest.
    public func hello(version: String) -> Data {
        var body = ByteWriter()
        let name = Data(version.utf8.prefix(63))
        body.write(name + Data(count: 64 - name.count))
        for word in own.words { body.write(word) }
        var writer = ByteWriter()
        writer.write(USBMessageType.hello.rawValue)
        writer.write(UInt32(body.data.count))
        writer.write(UInt32(0))
        writer.write(body.data)
        return writer.data
    }

    /// The other messages can be sent only when `isReady`.
    public func encode(_ message: USBHostMessage, id: UInt64 = 0) -> Data {
        var body = ByteWriter()
        let type = write(message, to: &body)
        var writer = ByteWriter()
        writer.write(type.rawValue)
        writer.write(UInt32(body.data.count))
        if supports(.wideIDs) { writer.write(id) } else { writer.write(UInt32(truncatingIfNeeded: id)) }
        writer.write(body.data)
        return writer.data
    }

    private func write(_ message: USBHostMessage, to body: inout ByteWriter) -> USBMessageType {
        switch message {
        case .deviceConnect(let device, let speed):
            body.write(speed.rawValue)
            body.write(device.deviceClass)
            body.write(device.deviceSubclass)
            body.write(device.deviceProtocol)
            body.write(device.vendorID)
            body.write(device.productID)
            if supports(.deviceVersion) { body.write(device.version) }
            return .deviceConnect
        case .deviceDisconnect: return .deviceDisconnect
        case .interfaceInfo(let list):
            let interfaces = list.prefix(32)
            body.write(UInt32(interfaces.count))
            for field in [\USBInterface.number, \.interfaceClass, \.interfaceSubclass, \.interfaceProtocol] {
                body.write(Data(interfaces.map { $0[keyPath: field] }) + Data(count: 32 - interfaces.count))
            }
            return .interfaceInfo
        case .endpointInfo(let list):
            var table = [USBEndpoint?](repeating: nil, count: Self.endpointCount)
            for endpoint in list { table[endpoint.index] = endpoint }
            for endpoint in table { body.write(endpoint?.type.rawValue ?? 255) }
            for endpoint in table { body.write(endpoint?.interval ?? 0) }
            for endpoint in table { body.write(endpoint?.interface ?? 0) }
            if supports(.maximumPacketSize) {
                for endpoint in table { body.write(UInt16(clamping: endpoint?.maximumPacketSize ?? 0)) }
            }
            if supports(.bulkStreams) {
                for endpoint in table { body.write(UInt32(endpoint?.maximumStreams ?? 0)) }
            }
            return .endpointInfo
        case .configurationStatus(let status, let configuration):
            body.write(status.rawValue)
            body.write(configuration)
            return .configurationStatus
        case .alternateStatus(let status, let interface, let alternate):
            body.write(status.rawValue)
            body.write(interface)
            body.write(alternate)
            return .alternateStatus
        case .isochronousStatus(let status, let endpoint):
            body.write(status.rawValue)
            body.write(endpoint)
            return .isochronousStatus
        case .interruptReceivingStatus(let status, let endpoint):
            body.write(status.rawValue)
            body.write(endpoint)
            return .interruptReceivingStatus
        case .streamsStatus(let status, let endpoints, let count):
            body.write(endpoints)
            body.write(count)
            body.write(status.rawValue)
            return .streamsStatus
        case .bulkReceivingStatus(let status, let endpoint, let stream):
            body.write(stream)
            body.write(endpoint)
            body.write(status.rawValue)
            return .bulkReceivingStatus
        case .control(let packet, let status, let transferred, let data):
            body.write(packet.endpoint)
            body.write(packet.request)
            body.write(packet.requestType)
            body.write(status.rawValue)
            body.write(packet.value)
            body.write(packet.index)
            body.write(UInt16(clamping: transferred))
            body.write(data)
            return .control
        case .bulk(let packet, let status, let transferred, let data):
            body.write(packet.endpoint)
            body.write(status.rawValue)
            body.write(UInt16(truncatingIfNeeded: transferred))
            body.write(packet.stream)
            if supports(.wideBulkLength) { body.write(UInt16(truncatingIfNeeded: transferred >> 16)) }
            body.write(data)
            return .bulk
        case .interrupt(let endpoint, let status, let transferred, let data):
            body.write(endpoint)
            body.write(status.rawValue)
            body.write(UInt16(clamping: transferred))
            body.write(data)
            return .interrupt
        case .bufferedBulk(let endpoint, let stream, let status, let data):
            body.write(stream)
            body.write(UInt32(data.count))
            body.write(endpoint)
            body.write(status.rawValue)
            body.write(data)
            return .bufferedBulk
        }
    }
}
