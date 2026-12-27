public struct Point: Sendable, Equatable {
    public var x: Int
    public var y: Int

    public init(x: Int, y: Int) {
        self.x = x
        self.y = y
    }

    init(from reader: inout ByteReader) throws {
        x = Int(try reader.read(Int32.self))
        y = Int(try reader.read(Int32.self))
    }

    init(from16 reader: inout ByteReader) throws {
        x = Int(try reader.read(Int16.self))
        y = Int(try reader.read(Int16.self))
    }
}

public struct Rect: Sendable, Equatable {
    static let encodedSize = 16

    public var left: Int
    public var top: Int
    public var right: Int
    public var bottom: Int

    public init(left: Int, top: Int, right: Int, bottom: Int) {
        self.left = left
        self.top = top
        self.right = right
        self.bottom = bottom
    }

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.init(left: x, top: y, right: x + width, bottom: y + height)
    }

    init(from reader: inout ByteReader) throws {
        top = Int(try reader.read(Int32.self))
        left = Int(try reader.read(Int32.self))
        bottom = Int(try reader.read(Int32.self))
        right = Int(try reader.read(Int32.self))
    }

    public var width: Int { right - left }
    public var height: Int { bottom - top }
    public var isEmpty: Bool { right <= left || bottom <= top }

    public func intersection(_ other: Rect) -> Rect {
        Rect(
            left: max(left, other.left), top: max(top, other.top),
            right: min(right, other.right), bottom: min(bottom, other.bottom))
    }

    /// The smallest one that holds both. Neither can be empty.
    public func union(_ other: Rect) -> Rect {
        Rect(
            left: min(left, other.left), top: min(top, other.top),
            right: max(right, other.right), bottom: max(bottom, other.bottom))
    }
}

public enum Clip: Sendable, Equatable {
    case none
    case rects([Rect])

    init(from reader: inout ByteReader) throws {
        switch try reader.read(UInt8.self) {
        case 0: self = .none
        case 1:
            let count = Int(try reader.read(UInt32.self))
            self = .rects(try reader.array(count: count, elementSize: Rect.encodedSize) { try Rect(from: &$0) })
        case let type: throw MalformedData("clip type \(type)")
        }
    }

    /// The visible parts of `rect`.
    public func apply(to rect: Rect) -> [Rect] {
        switch self {
        case .none: rect.isEmpty ? [] : [rect]
        case .rects(let rects): rects.map { $0.intersection(rect) }.filter { !$0.isEmpty }
        }
    }
}
