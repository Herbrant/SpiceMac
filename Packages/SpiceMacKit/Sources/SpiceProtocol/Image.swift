import Foundation

public struct Palette: Sendable, Equatable {
    public let id: UInt64
    /// Colors as 0x00RRGGBB.
    public let colors: [UInt32]

    public init(id: UInt64, colors: [UInt32]) {
        self.id = id
        self.colors = colors
    }

    init(from reader: inout ByteReader) throws {
        id = try reader.read()
        let count = Int(try reader.read(UInt16.self))
        colors = try reader.array(count: count, elementSize: 4) { try $0.read() }
    }
}

public enum PaletteReference: Sendable, Equatable {
    case none
    case inline(Palette, cache: Bool)
    case cached(UInt64)
}

public enum BitmapFormat: UInt8, Sendable {
    case mono1LE = 1, mono1BE, indexed4LE, indexed4BE, indexed8, rgb16, rgb24, rgb32, rgba, alpha8

    /// The pixels are positions in a palette.
    public var isIndexed: Bool { rawValue <= Self.indexed8.rawValue }

    public var bitsPerPixel: Int {
        switch self {
        case .mono1LE, .mono1BE: 1
        case .indexed4LE, .indexed4BE: 4
        case .indexed8, .alpha8: 8
        case .rgb16: 16
        case .rgb24: 24
        case .rgb32, .rgba: 32
        }
    }
}

public struct Bitmap: Sendable, Equatable {
    public let format: BitmapFormat
    public let topDown: Bool
    public let width: Int
    public let height: Int
    public let stride: Int
    public let palette: PaletteReference
    public let pixels: Data

    /// How `BitmapDecoder` arranges the pixels.
    public var layout: PixelLayout {
        get throws { try PixelLayout(width: width, height: height, rowPixels: width, topDown: topDown) }
    }

    public init(
        format: BitmapFormat, topDown: Bool, width: Int, height: Int, stride: Int,
        palette: PaletteReference, pixels: Data
    ) {
        self.format = format
        self.topDown = topDown
        self.width = width
        self.height = height
        self.stride = stride
        self.palette = palette
        self.pixels = pixels
    }
}

public struct Image: Sendable, Equatable {
    /// Largest accepted side: the limit of a Metal texture.
    public static let maximumSide = 16384
    /// Pixels of the past images that a GLZ image can refer to: the server is told at the start.
    public static let dictionaryPixels = 4 << 20
    /// Decoded images the server may ask to reuse: 128 MB. It is told so at the start.
    public static let cachePixels = 32 << 20

    public enum Content: Sendable, Equatable {
        case bitmap(Bitmap)
        case quic(Data)
        case lz(Data, PaletteReference)
        case glz(Data)
        /// A GLZ image compressed again, and its size.
        case zlibGLZ(Data, size: Int)
        case lz4(Data)
        case jpeg(Data)
        case jpegAlpha(jpeg: Data, alpha: Data)
        case fromCache
        case surface(UInt32)
    }

    public let id: UInt64
    public let width: Int
    public let height: Int
    public let cache: Bool
    public let content: Content

    public init(
        id: UInt64, width: Int, height: Int, cache: Bool = false, content: Content
    ) {
        self.id = id
        self.width = width
        self.height = height
        self.cache = cache
        self.content = content
    }

    /// Follows an image pointer: an offset from the start of the message, 0 for no image.
    static func optional(from reader: inout ByteReader) throws -> Image? {
        let offset = Int(try reader.read(UInt32.self))
        guard offset != 0 else { return nil }
        var target = try ByteReader(reader.data, at: offset)
        return try Image(from: &target)
    }

    static func required(from reader: inout ByteReader) throws -> Image {
        guard let image = try optional(from: &reader) else { throw MalformedData("missing image") }
        return image
    }

    private init(from reader: inout ByteReader) throws {
        id = try reader.read()
        let type = try reader.read(UInt8.self)
        let flags = try reader.read(UInt8.self)
        width = Int(try reader.read(UInt32.self))
        height = Int(try reader.read(UInt32.self))
        // Bit 2 replaces a lossy cached image with this lossless one.
        cache = flags & 0b101 != 0
        guard 1 ... Self.maximumSide ~= width, 1 ... Self.maximumSide ~= height else {
            throw MalformedData("image of \(width)×\(height)")
        }

        func binary() throws -> Data { try reader.bytes(Int(try reader.read(UInt32.self))) }

        switch type {
        case 0: content = .bitmap(try Self.bitmap(from: &reader))
        case 1: content = .quic(try binary())
        case 100:
            let flags = try reader.read(UInt8.self)
            let size = Int(try reader.read(UInt32.self))
            let palette = try Self.palette(flags: flags, from: &reader)
            content = .lz(try reader.bytes(size), palette)
        case 101: content = .lz(try binary(), .none)
        case 102: content = .glz(try binary())
        case 103, 106: content = .fromCache
        case 104: content = .surface(try reader.read())
        case 105: content = .jpeg(try binary())
        case 107:
            let size = Int(try reader.read(UInt32.self))
            content = .zlibGLZ(try binary(), size: size)
        case 108:
            _ = try reader.read(UInt8.self) // Orientation: the LZ header repeats it.
            let jpegSize = Int(try reader.read(UInt32.self))
            let size = Int(try reader.read(UInt32.self))
            guard jpegSize <= size else { throw MalformedData("JPEG of \(jpegSize) in \(size) bytes") }
            content = .jpegAlpha(jpeg: try reader.bytes(jpegSize), alpha: try reader.bytes(size - jpegSize))
        case 109: content = .lz4(try binary())
        default: throw MalformedData("image type \(type)")
        }
    }

    private static func palette(flags: UInt8, from reader: inout ByteReader) throws -> PaletteReference {
        if flags & 0b010 != 0 { return .cached(try reader.read()) }
        let offset = Int(try reader.read(UInt32.self))
        guard offset != 0 else { return .none }
        var target = try ByteReader(reader.data, at: offset)
        return .inline(try Palette(from: &target), cache: flags & 0b001 != 0)
    }

    private static func bitmap(from reader: inout ByteReader) throws -> Bitmap {
        let rawFormat = try reader.read(UInt8.self)
        guard let format = BitmapFormat(rawValue: rawFormat) else {
            throw MalformedData("bitmap format \(rawFormat)")
        }
        let flags = try reader.read(UInt8.self)
        let width = Int(try reader.read(UInt32.self))
        let height = Int(try reader.read(UInt32.self))
        let stride = Int(try reader.read(UInt32.self))
        let palette = try palette(flags: flags, from: &reader)
        guard 1 ... maximumSide ~= width, 1 ... maximumSide ~= height,
              stride >= (width * format.bitsPerPixel + 7) / 8 else {
            throw MalformedData("bitmap of \(width)×\(height) with stride \(stride)")
        }
        return Bitmap(
            format: format, topDown: flags & 0b100 != 0, width: width, height: height,
            stride: stride, palette: palette, pixels: try reader.bytes(stride * height))
    }
}
