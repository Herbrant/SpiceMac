import Foundation

/// The data does not follow the protocol: truncated, out of range or inconsistent.
public struct MalformedData: Error, Equatable, CustomStringConvertible {
    public let description: String

    public init(_ description: String) {
        self.description = description
    }
}

/// Bounds-checked little-endian reader. Every value comes from the network, so nothing here traps.
public struct ByteReader {
    public let data: Data
    /// Position relative to the start of `data`.
    public private(set) var offset: Int

    public init(_ data: Data, at offset: Int = 0) throws {
        guard offset >= 0, offset <= data.count else {
            throw MalformedData("offset \(offset) outside of \(data.count) bytes")
        }
        self.data = data
        self.offset = offset
    }

    public var remaining: Int { data.count - offset }

    public mutating func read<T: FixedWidthInteger & BitwiseCopyable>(_: T.Type = T.self) throws -> T {
        let size = MemoryLayout<T>.size
        guard remaining >= size else {
            throw MalformedData("\(size) bytes needed at \(offset), \(remaining) left")
        }
        let value = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) }
        offset += size
        return T(littleEndian: value)
    }

    /// A slice sharing the storage of `data`.
    public mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, remaining >= count else {
            throw MalformedData("\(count) bytes needed at \(offset), \(remaining) left")
        }
        let start = data.startIndex + offset
        offset += count
        return data[start ..< start + count]
    }

    public mutating func rest() -> Data {
        let start = data.startIndex + offset
        offset = data.count
        return data[start...]
    }

    /// Reads `count` elements, checking first that they can fit so that a hostile count cannot
    /// cause a huge allocation.
    public mutating func array<T>(
        count: Int, elementSize: Int, _ element: (inout ByteReader) throws -> T
    ) throws -> [T] {
        guard count >= 0, count <= remaining / elementSize else {
            throw MalformedData("\(count) elements of \(elementSize) bytes do not fit in \(remaining)")
        }
        var result: [T] = []
        result.reserveCapacity(count)
        for _ in 0 ..< count { result.append(try element(&self)) }
        return result
    }
}

/// Little-endian message builder.
public struct ByteWriter {
    public private(set) var data = Data()

    public init() {}

    public mutating func write(_ value: some FixedWidthInteger) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    public mutating func write(_ bytes: Data) {
        data.append(bytes)
    }
}
