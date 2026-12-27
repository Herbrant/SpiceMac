import Foundation

public struct Message: Sendable, Equatable {
    public let type: UInt16
    public let body: Data

    public init(type: UInt16, body: Data) {
        self.type = type
        self.body = body
    }
}

/// Splits the byte stream of a channel into messages and builds outgoing ones.
public struct MessageFramer: Sendable {
    /// Largest accepted message: an uncompressed 8K frame fits.
    static let maximumBodySize = 256 << 20

    private let miniHeader: Bool
    private var buffer = Data()
    private var consumed = 0
    private var serial: UInt64 = 0

    public init(miniHeader: Bool) {
        self.miniHeader = miniHeader
    }

    private var headerSize: Int { miniHeader ? 6 : 18 }

    public mutating func append(_ data: Data) {
        if consumed == buffer.count {
            buffer = data
            consumed = 0
            return
        }
        if consumed > 0 {
            buffer = Data(buffer[(buffer.startIndex + consumed)...])
            consumed = 0
        }
        buffer.append(data)
    }

    /// The next complete message, or nil when more data is needed.
    public mutating func next() throws -> Message? {
        guard buffer.count - consumed >= headerSize else { return nil }
        var reader = try ByteReader(buffer, at: consumed)
        if !miniHeader { _ = try reader.read(UInt64.self) }
        let type = try reader.read(UInt16.self)
        let size = Int(try reader.read(UInt32.self))
        // Sub-messages are never sent by a server that supports the mini header, and the main
        // body stays valid without them.
        if !miniHeader { _ = try reader.read(UInt32.self) }
        guard size <= Self.maximumBodySize else { throw MalformedData("message of \(size) bytes") }
        guard reader.remaining >= size else {
            let needed = headerSize + size
            if buffer.count < needed { buffer.reserveCapacity(consumed + needed) }
            return nil
        }
        let body = try reader.bytes(size)
        consumed = reader.offset
        return Message(type: type, body: body)
    }

    public mutating func encode(type: UInt16, body: Data = Data()) -> Data {
        var writer = ByteWriter()
        if !miniHeader {
            serial += 1
            writer.write(serial)
        }
        writer.write(type)
        writer.write(UInt32(body.count))
        if !miniHeader { writer.write(UInt32(0)) }
        writer.write(body)
        return writer.data
    }
}
