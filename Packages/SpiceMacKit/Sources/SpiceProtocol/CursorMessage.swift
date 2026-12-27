import Foundation

public struct CursorShape: Sendable, Equatable {
    static let maximumSide = 1024

    public let id: UInt64
    public let width: Int
    public let height: Int
    public let hotSpot: Point
    /// Premultiplied BGRA rows, top to bottom.
    public let pixels: Data

    public init(id: UInt64, width: Int, height: Int, hotSpot: Point, pixels: Data) {
        self.id = id
        self.width = width
        self.height = height
        self.hotSpot = hotSpot
        self.pixels = pixels
    }
}

public enum CursorMessage: Sendable, Equatable {
    public enum Shape: Sendable, Equatable {
        case none
        case inline(CursorShape, cache: Bool)
        case cached(UInt64)
    }

    case set(position: Point, visible: Bool, Shape, resetCache: Bool)
    case move(Point)
    case hide
    case reset
    case forget(UInt64)
    case forgetAll

    public init?(_ message: Message) throws {
        guard let type = ServerMessage.Cursor(rawValue: message.type) else { return nil }
        var reader = try ByteReader(message.body)
        switch type {
        case .initialize:
            let position = try Point(from16: &reader)
            _ = try reader.read(UInt32.self) // Trail length and frequency.
            let visible = try reader.read(UInt8.self) != 0
            self = .set(position: position, visible: visible, try Self.shape(from: &reader), resetCache: true)
        case .set:
            let position = try Point(from16: &reader)
            let visible = try reader.read(UInt8.self) != 0
            self = .set(position: position, visible: visible, try Self.shape(from: &reader), resetCache: false)
        case .move: self = .move(try Point(from16: &reader))
        case .hide: self = .hide
        case .reset: self = .reset
        case .invalidateOne: self = .forget(try reader.read())
        case .invalidateAll: self = .forgetAll
        case .trail: return nil
        }
    }

    private static func shape(from reader: inout ByteReader) throws -> Shape {
        let flags = try reader.read(UInt16.self)
        guard flags & 1 == 0 else { return .none }
        let id = try reader.read(UInt64.self)
        let type = try reader.read(UInt8.self)
        let width = Int(try reader.read(UInt16.self))
        let height = Int(try reader.read(UInt16.self))
        let hotSpot = Point(x: Int(try reader.read(UInt16.self)), y: Int(try reader.read(UInt16.self)))
        if flags & 4 != 0 { return .cached(id) }
        guard width > 0, height > 0 else { return .none }
        guard width <= CursorShape.maximumSide, height <= CursorShape.maximumSide else {
            throw MalformedData("cursor of \(width)×\(height)")
        }
        let pixels = try decode(type: type, width: width, height: height, data: reader.rest())
        let shape = CursorShape(id: id, width: width, height: height, hotSpot: hotSpot, pixels: pixels)
        return .inline(shape, cache: flags & 2 != 0)
    }

    /// Converts to premultiplied BGRA. All formats but alpha end with a 1-bit AND mask.
    private static func decode(type: UInt8, width: Int, height: Int, data: Data) throws -> Data {
        let count = width * height
        let maskStride = (width + 7) / 8
        let bytes = [UInt8](data)
        func require(_ size: Int) throws {
            guard bytes.count >= size else {
                throw MalformedData("cursor data of \(bytes.count) bytes, \(size) needed")
            }
        }
        func bit(_ offset: Int, _ stride: Int, _ x: Int, _ y: Int) -> Bool {
            bytes[offset + y * stride + x / 8] & (0x80 >> UInt8(x % 8)) != 0
        }

        var pixels = [UInt32](repeating: 0, count: count)
        // `color` is 0x00RRGGBB. Pixels that would invert the screen become opaque black: macOS
        // cursors cannot invert.
        func masked(offset: Int, color: (Int, Int) -> UInt32) {
            for y in 0 ..< height {
                for x in 0 ..< width {
                    let value = color(x, y) & 0xFF_FFFF
                    if !bit(offset, maskStride, x, y) {
                        pixels[y * width + x] = 0xFF00_0000 | value
                    } else if value != 0 {
                        pixels[y * width + x] = 0xFF00_0000
                    }
                }
            }
        }
        func word(_ offset: Int) -> UInt32 {
            UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8
                | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
        }

        switch type {
        case 0:
            try require(count * 4)
            for index in 0 ..< count { pixels[index] = word(index * 4) }
            // X11 guests send premultiplied colors, Windows guests do not. A channel above its
            // alpha cannot be premultiplied.
            let straight = pixels.contains { pixel in
                let alpha = pixel >> 24
                return pixel >> 16 & 0xFF > alpha || pixel >> 8 & 0xFF > alpha || pixel & 0xFF > alpha
            }
            if straight { pixels = pixels.map(PixelFormat.premultiplied) }
        case 1: // Mono: AND mask, then XOR mask.
            try require(maskStride * height * 2)
            masked(offset: 0) { bit(maskStride * height, maskStride, $0, $1) ? 0xFF_FFFF : 0 }
        case 2: // 4 bits per pixel, then the palette.
            let stride = (width + 1) / 2
            try require(stride * height + 64 + maskStride * height)
            masked(offset: stride * height + 64) { x, y in
                let pair = bytes[y * stride + x / 2]
                let index = Int(x % 2 == 0 ? pair >> 4 : pair & 0xF)
                return word(stride * height + index * 4)
            }
        case 3:
            try require(count + 1024 + maskStride * height)
            masked(offset: count + 1024) { x, y in word(count + Int(bytes[y * width + x]) * 4) }
        case 4:
            try require(count * 2 + maskStride * height)
            masked(offset: count * 2) { x, y in
                let offset = (y * width + x) * 2
                return PixelFormat.rgb555(UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8)
            }
        case 5:
            try require(count * 3 + maskStride * height)
            masked(offset: count * 3) { x, y in
                let offset = (y * width + x) * 3
                return UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16
            }
        case 6:
            try require(count * 4 + maskStride * height)
            masked(offset: count * 4) { x, y in word((y * width + x) * 4) }
        default: throw MalformedData("cursor type \(type)")
        }
        return pixels.withUnsafeBytes { Data($0) }
    }
}

enum PixelFormat {
    /// Expands 5 bits per channel to 0x00RRGGBB.
    static func rgb555(_ value: UInt16) -> UInt32 {
        func expand(_ channel: UInt32) -> UInt32 { channel << 3 | channel >> 2 }
        let value = UInt32(value)
        return expand(value >> 10 & 31) << 16 | expand(value >> 5 & 31) << 8 | expand(value & 31)
    }

    static func premultiplied(_ pixel: UInt32) -> UInt32 {
        let alpha = pixel >> 24
        func scale(_ channel: UInt32) -> UInt32 { (channel * alpha + 127) / 255 }
        return alpha << 24 | scale(pixel >> 16 & 0xFF) << 16 | scale(pixel >> 8 & 0xFF) << 8
            | scale(pixel & 0xFF)
    }
}
