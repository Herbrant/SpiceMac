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
    /// Room already made in `buffer` for a message that has not arrived completely.
    private var reserved = 0
    private var serial: UInt64 = 0

    public init(miniHeader: Bool) {
        self.miniHeader = miniHeader
    }

    private var headerSize: Int { miniHeader ? 6 : 18 }

    public mutating func append(_ data: Data) {
        if consumed == buffer.count {
            buffer = data
            consumed = 0
            reserved = 0
            return
        }
        if consumed > 0 {
            buffer = Data(buffer[(buffer.startIndex + consumed)...])
            consumed = 0
            reserved = 0
        }
        buffer.append(data)
    }

    /// Type and size of the message at `consumed`. Apart from `next`, because a reader shares the
    /// buffer, and a shared buffer is copied when it changes.
    private func header() throws -> (type: UInt16, size: Int) {
        var reader = try ByteReader(buffer, at: consumed)
        if !miniHeader { _ = try reader.read(UInt64.self) }
        // Sub-messages, in the last field, are never sent by a server that supports the mini header, and
        // the main body stays valid without them.
        return (try reader.read(UInt16.self), Int(try reader.read(UInt32.self)))
    }

    /// The next complete message, or nil when more data is needed.
    public mutating func next() throws -> Message? {
        guard buffer.count - consumed >= headerSize else { return nil }
        let (type, size) = try header()
        guard size <= Self.maximumBodySize else { throw MalformedData("message of \(size) bytes") }
        let end = consumed + headerSize + size
        guard buffer.count >= end else {
            // Once for each message, not for each piece of it.
            if reserved < end {
                buffer.reserveCapacity(end)
                reserved = end
            }
            return nil
        }
        let start = buffer.startIndex + consumed + headerSize
        consumed = end
        return Message(type: type, body: buffer[start ..< start + size])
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
