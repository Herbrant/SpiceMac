import Foundation

/// Capability bits, stored as the array of 32-bit words used on the wire.
public struct CapabilitySet: Sendable, Equatable {
    public private(set) var words: [UInt32]

    public init(words: [UInt32] = []) {
        self.words = words
    }

    public init(bits: [Int]) {
        words = []
        for bit in bits {
            while words.count <= bit / 32 { words.append(0) }
            words[bit / 32] |= 1 << UInt32(bit % 32)
        }
    }

    public func contains(_ bit: Int) -> Bool {
        bit / 32 < words.count && words[bit / 32] & (1 << UInt32(bit % 32)) != 0
    }

    public func contains(_ capability: CommonCapability) -> Bool { contains(capability.rawValue) }
    public func contains(_ capability: DisplayCapability) -> Bool { contains(capability.rawValue) }
    public func contains(_ capability: AgentCapability) -> Bool { contains(capability.rawValue) }
}

/// First bytes in both directions on every channel.
public struct LinkHeader: Sendable, Equatable {
    public static let size = 16
    static let magic: UInt32 = 0x5144_4552 // "REDQ"
    static let major: UInt32 = 2
    static let minor: UInt32 = 2
    /// Far more than any real link message.
    static let maximumBodySize = 4096

    public let bodySize: Int

    public init(parsing data: Data) throws {
        var reader = try ByteReader(data)
        guard try reader.read(UInt32.self) == Self.magic else {
            throw MalformedData("not a SPICE server")
        }
        let major = try reader.read(UInt32.self)
        guard major == Self.major else { throw MalformedData("unsupported SPICE version \(major)") }
        _ = try reader.read(UInt32.self)
        let size = Int(try reader.read(UInt32.self))
        guard size <= Self.maximumBodySize else { throw MalformedData("link message of \(size) bytes") }
        bodySize = size
    }
}

public struct LinkRequest: Sendable {
    static let fixedSize = 18

    public let connectionID: UInt32
    public let channel: ChannelType
    public let channelID: UInt8
    public let commonCapabilities: CapabilitySet
    public let channelCapabilities: CapabilitySet

    public init(
        connectionID: UInt32, channel: ChannelType, channelID: UInt8,
        commonCapabilities: CapabilitySet, channelCapabilities: CapabilitySet
    ) {
        self.connectionID = connectionID
        self.channel = channel
        self.channelID = channelID
        self.commonCapabilities = commonCapabilities
        self.channelCapabilities = channelCapabilities
    }

    public func encoded() -> Data {
        let capabilities = commonCapabilities.words + channelCapabilities.words
        var writer = ByteWriter()
        writer.write(LinkHeader.magic)
        writer.write(LinkHeader.major)
        writer.write(LinkHeader.minor)
        writer.write(UInt32(Self.fixedSize + capabilities.count * 4))
        writer.write(connectionID)
        writer.write(channel.rawValue)
        writer.write(channelID)
        writer.write(UInt32(commonCapabilities.words.count))
        writer.write(UInt32(channelCapabilities.words.count))
        writer.write(UInt32(Self.fixedSize))
        for word in capabilities { writer.write(word) }
        return writer.data
    }
}

public struct LinkReply: Sendable {
    static let publicKeySize = 162

    public let error: LinkError
    /// RSA key as a DER SubjectPublicKeyInfo.
    public let publicKey: Data
    public let commonCapabilities: CapabilitySet
    public let channelCapabilities: CapabilitySet

    public init(parsing data: Data) throws {
        var reader = try ByteReader(data)
        error = LinkError(rawValue: try reader.read()) ?? .error
        publicKey = try reader.bytes(Self.publicKeySize)
        let commonCount = Int(try reader.read(UInt32.self))
        let channelCount = Int(try reader.read(UInt32.self))
        var capabilities = try ByteReader(data, at: Int(try reader.read(UInt32.self)))
        commonCapabilities = CapabilitySet(
            words: try capabilities.array(count: commonCount, elementSize: 4) { try $0.read() })
        channelCapabilities = CapabilitySet(
            words: try capabilities.array(count: channelCount, elementSize: 4) { try $0.read() })
    }
}
