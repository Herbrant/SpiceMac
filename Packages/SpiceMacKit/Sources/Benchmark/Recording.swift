import Foundation
import SpiceProtocol

/// The messages of a display channel as they arrived. A file is a sequence of type, size and body,
/// little-endian; type 0 ends a batch.
///
/// It contains what was on the screen: do not share it.
struct Recording {
    var batches: [[Message]] = [[]]

    init() {}

    mutating func append(_ message: Message?) {
        if let message {
            batches[batches.count - 1].append(message)
        } else if batches.last?.isEmpty == false {
            batches.append([])
        }
    }

    init(contentsOf url: URL) throws {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        var position = 0
        func read<T: FixedWidthInteger>(_: T.Type) throws -> T {
            guard position + MemoryLayout<T>.size <= data.count else { throw MalformedData("truncated recording") }
            defer { position += MemoryLayout<T>.size }
            return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: position, as: T.self) }
        }
        // The messages stay in the file, so that they do not count as memory of the client.
        while position < data.count {
            let type = try read(UInt16.self)
            let size = Int(try read(UInt32.self))
            guard size <= data.count - position else { throw MalformedData("truncated recording") }
            append(type == 0 ? nil : Message(type: type, body: data[position ..< position + size]))
            position += size
        }
    }

    func write(to url: URL) throws {
        var data = Data()
        func write(_ type: UInt16, _ body: Data) {
            withUnsafeBytes(of: type.littleEndian) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt32(body.count).littleEndian) { data.append(contentsOf: $0) }
            data.append(body)
        }
        for batch in batches {
            for message in batch { write(message.type, message.body) }
            write(0, Data())
        }
        try data.write(to: url)
    }
}
