import Foundation

public struct DrawBase: Sendable, Equatable {
    public let surfaceID: UInt32
    public let box: Rect
    public let clip: Clip

    public init(surfaceID: UInt32, box: Rect, clip: Clip = .none) {
        self.surfaceID = surfaceID
        self.box = box
        self.clip = clip
    }

    init(from reader: inout ByteReader) throws {
        surfaceID = try reader.read()
        box = try Rect(from: &reader)
        clip = try Clip(from: &reader)
    }
}

/// How source, brush and destination combine.
public struct RasterOperation: OptionSet, Sendable {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }

    public static let inverseSource = RasterOperation(rawValue: 1 << 0)
    public static let inverseBrush = RasterOperation(rawValue: 1 << 1)
    public static let inverseDestination = RasterOperation(rawValue: 1 << 2)
    public static let put = RasterOperation(rawValue: 1 << 3)
    public static let or = RasterOperation(rawValue: 1 << 4)
    public static let and = RasterOperation(rawValue: 1 << 5)
    public static let xor = RasterOperation(rawValue: 1 << 6)
    public static let blackness = RasterOperation(rawValue: 1 << 7)
    public static let whiteness = RasterOperation(rawValue: 1 << 8)
    public static let inverse = RasterOperation(rawValue: 1 << 9)
    public static let inverseResult = RasterOperation(rawValue: 1 << 10)
}

public enum Brush: Sendable, Equatable {
    case none
    case solid(UInt32)
    case pattern(Image, origin: Point)

    init(from reader: inout ByteReader) throws {
        switch try reader.read(UInt8.self) {
        case 0: self = .none
        case 1: self = .solid(try reader.read())
        case 2:
            let image = try Image.required(from: &reader)
            self = .pattern(image, origin: try Point(from: &reader))
        case let type: throw MalformedData("brush type \(type)")
        }
    }
}

public struct ImageCopy: Sendable, Equatable {
    public let base: DrawBase
    public let image: Image
    public let source: Rect
    public let operation: RasterOperation
    public let smooth: Bool
    public let hasMask: Bool

    public init(
        base: DrawBase, image: Image, source: Rect, operation: RasterOperation = .put,
        smooth: Bool = false, hasMask: Bool = false
    ) {
        self.base = base
        self.image = image
        self.source = source
        self.operation = operation
        self.smooth = smooth
        self.hasMask = hasMask
    }
}

public struct VideoStream: Sendable, Equatable {
    public let id: UInt32
    public let surfaceID: UInt32
    public let codec: UInt8
    public let topDown: Bool
    public let destination: Rect
    public let clip: Clip

    public init(id: UInt32, surfaceID: UInt32, codec: UInt8, topDown: Bool, destination: Rect, clip: Clip) {
        self.id = id
        self.surfaceID = surfaceID
        self.codec = codec
        self.topDown = topDown
        self.destination = destination
        self.clip = clip
    }
}

public struct Monitor: Sendable, Equatable {
    public let id: UInt32
    public let surfaceID: UInt32
    public let frame: Rect

    public init(id: UInt32, surfaceID: UInt32, frame: Rect) {
        self.id = id
        self.surfaceID = surfaceID
        self.frame = frame
    }
}

public enum DisplayMessage: Sendable, Equatable {
    case surfaceCreate(id: UInt32, width: Int, height: Int, primary: Bool)
    case surfaceDestroy(id: UInt32)
    case reset
    case mark
    case fill(DrawBase, Brush, RasterOperation, hasMask: Bool)
    case copy(ImageCopy)
    case copyBits(DrawBase, source: Point)
    case transparent(DrawBase, Image, source: Rect, key: UInt32)
    case alphaBlend(DrawBase, Image, source: Rect, alpha: UInt8, destinationHasAlpha: Bool)
    case streamCreate(VideoStream)
    case streamData(id: UInt32, frame: Data, destination: Rect?)
    case streamClip(id: UInt32, Clip)
    case streamDestroy(id: UInt32)
    case streamDestroyAll
    case monitors([Monitor])
    case forgetImages([UInt64])
    case forgetAllImages
    case forgetPalette(UInt64)
    case forgetAllPalettes
    /// A valid message this client cannot draw yet.
    case unsupported(String)

    /// Returns nil for messages that do not concern the picture.
    public init?(_ message: Message) throws {
        guard let type = ServerMessage.Display(rawValue: message.type) else { return nil }
        var reader = try ByteReader(message.body)
        switch type {
        case .surfaceCreate:
            let id = try reader.read(UInt32.self)
            let width = Int(try reader.read(UInt32.self))
            let height = Int(try reader.read(UInt32.self))
            _ = try reader.read(UInt32.self) // Every surface is kept in 32 bits per pixel.
            guard 1 ... Image.maximumSide ~= width, 1 ... Image.maximumSide ~= height else {
                throw MalformedData("surface of \(width)×\(height)")
            }
            self = .surfaceCreate(
                id: id, width: width, height: height, primary: try reader.read(UInt32.self) & 1 != 0)
        case .surfaceDestroy: self = .surfaceDestroy(id: try reader.read())
        case .reset: self = .reset
        case .mark: self = .mark

        case .drawFill:
            let base = try DrawBase(from: &reader)
            let brush = try Brush(from: &reader)
            let operation = RasterOperation(rawValue: try reader.read())
            self = .fill(base, brush, operation, hasMask: try Self.mask(from: &reader))
        case .drawBlackness: self = try Self.constantFill(.blackness, from: &reader)
        case .drawWhiteness: self = try Self.constantFill(.whiteness, from: &reader)
        case .drawInvers: self = try Self.constantFill(.inverse, from: &reader)

        case .drawCopy, .drawBlend:
            let base = try DrawBase(from: &reader)
            let image = try Image.required(from: &reader)
            let source = try Rect(from: &reader)
            let operation = RasterOperation(rawValue: try reader.read())
            let smooth = try reader.read(UInt8.self) == 0
            self = .copy(ImageCopy(
                base: base, image: image, source: source, operation: operation, smooth: smooth,
                hasMask: try Self.mask(from: &reader)))
        case .copyBits:
            let base = try DrawBase(from: &reader)
            self = .copyBits(base, source: try Point(from: &reader))
        case .drawTransparent:
            let base = try DrawBase(from: &reader)
            let image = try Image.required(from: &reader)
            let source = try Rect(from: &reader)
            _ = try reader.read(UInt32.self) // Key in the format of the source.
            self = .transparent(base, image, source: source, key: try reader.read())
        case .drawAlphaBlend:
            let base = try DrawBase(from: &reader)
            let flags = try reader.read(UInt8.self)
            let alpha = try reader.read(UInt8.self)
            let image = try Image.required(from: &reader)
            self = .alphaBlend(
                base, image, source: try Rect(from: &reader), alpha: alpha,
                destinationHasAlpha: flags & 1 != 0)

        case .streamCreate:
            let surfaceID = try reader.read(UInt32.self)
            let id = try reader.read(UInt32.self)
            let flags = try reader.read(UInt8.self)
            let codec = try reader.read(UInt8.self)
            _ = try reader.bytes(8 + 4 * 4) // Time stamp, stream size and source size.
            let destination = try Rect(from: &reader)
            self = .streamCreate(VideoStream(
                id: id, surfaceID: surfaceID, codec: codec, topDown: flags & 1 != 0,
                destination: destination, clip: try Clip(from: &reader)))
        case .streamData, .streamDataSized:
            let id = try reader.read(UInt32.self)
            _ = try reader.read(UInt32.self) // Multimedia time: frames are shown on arrival.
            var destination: Rect?
            if type == .streamDataSized {
                _ = try reader.bytes(8)
                destination = try Rect(from: &reader)
            }
            let size = Int(try reader.read(UInt32.self))
            self = .streamData(id: id, frame: try reader.bytes(size), destination: destination)
        case .streamClip:
            let id = try reader.read(UInt32.self)
            self = .streamClip(id: id, try Clip(from: &reader))
        case .streamDestroy: self = .streamDestroy(id: try reader.read())
        case .streamDestroyAll: self = .streamDestroyAll

        case .monitorsConfig:
            let count = Int(try reader.read(UInt16.self))
            _ = try reader.read(UInt16.self)
            self = .monitors(try reader.array(count: count, elementSize: 28) { reader in
                let id = try reader.read(UInt32.self)
                let surfaceID = try reader.read(UInt32.self)
                let width = Int(try reader.read(UInt32.self))
                let height = Int(try reader.read(UInt32.self))
                let x = Int(try reader.read(UInt32.self))
                let y = Int(try reader.read(UInt32.self))
                _ = try reader.read(UInt32.self)
                return Monitor(
                    id: id, surfaceID: surfaceID, frame: Rect(x: x, y: y, width: width, height: height))
            })
        case .invalidateList:
            let count = Int(try reader.read(UInt16.self))
            self = .forgetImages(try reader.array(count: count, elementSize: 9) { reader in
                _ = try reader.read(UInt8.self)
                return try reader.read(UInt64.self)
            })
        case .invalidateAllPixmaps: self = .forgetAllImages
        case .invalidatePalette: self = .forgetPalette(try reader.read())
        case .invalidateAllPalettes: self = .forgetAllPalettes

        case .drawOpaque, .drawRop3, .drawStroke, .drawText, .drawComposite,
             .glScanoutUnix, .glDraw, .glScanout2Unix, .mode:
            self = .unsupported("\(type)")
        case .streamActivateReport, .qualityIndicator: return nil
        }
    }

    private static func constantFill(
        _ operation: RasterOperation, from reader: inout ByteReader
    ) throws -> DisplayMessage {
        let base = try DrawBase(from: &reader)
        return .fill(base, .none, operation, hasMask: try mask(from: &reader))
    }

    private static func mask(from reader: inout ByteReader) throws -> Bool {
        _ = try reader.bytes(1 + 8)
        return try reader.read(UInt32.self) != 0
    }
}
