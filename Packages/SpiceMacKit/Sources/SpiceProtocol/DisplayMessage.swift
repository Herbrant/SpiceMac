import Foundation

public enum VideoCodec: UInt8, Sendable {
    case motionJPEG = 1, vp8, h264, vp9, h265
}

public struct VideoStream: Sendable, Equatable {
    public let id: UInt32
    public let surfaceID: UInt32
    public let codec: VideoCodec
    public let topDown: Bool
    public let destination: Rect
    public let clip: Clip

    public init(id: UInt32, surfaceID: UInt32, codec: VideoCodec, topDown: Bool, destination: Rect, clip: Clip) {
        self.id = id
        self.surfaceID = surfaceID
        self.codec = codec
        self.topDown = topDown
        self.destination = destination
        self.clip = clip
    }
}

public struct StreamReportRequest: Sendable, Equatable {
    public let streamID: UInt32
    public let reportID: UInt32
    /// Send a report after this number of frames…
    public let maximumFrames: UInt32
    /// …or after these milliseconds.
    public let timeout: UInt32

    public init(streamID: UInt32, reportID: UInt32, maximumFrames: UInt32, timeout: UInt32) {
        self.streamID = streamID
        self.reportID = reportID
        self.maximumFrames = maximumFrames
        self.timeout = timeout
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
    case fill(DrawBase, Brush, RasterOperation, Mask?)
    case copy(ImageCopy)
    case stroke(Stroke)
    case text(Text)
    case copyBits(DrawBase, source: Point)
    case transparent(DrawBase, Image, source: Rect, key: UInt32)
    case alphaBlend(DrawBase, Image, source: Rect, alpha: UInt8, surfaceHasAlpha: Bool)
    case streamCreate(VideoStream)
    /// `time` is when to show the frame, in milliseconds of the clock of the server.
    case streamData(id: UInt32, time: UInt32, frame: Data, destination: Rect?)
    case streamClip(id: UInt32, Clip)
    case streamDestroy(id: UInt32)
    case streamDestroyAll
    /// The server wants to know how the frames of a stream arrive.
    case streamReport(StreamReportRequest)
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
            let operation = try RasterOperation(from: &reader, .brush, .destination)
            self = .fill(base, brush, operation, try Mask.optional(from: &reader))
        case .drawBlackness: self = try Self.constantFill(.blackness, from: &reader)
        case .drawWhiteness: self = try Self.constantFill(~.blackness, from: &reader)
        case .drawInvers: self = try Self.constantFill(~.destination, from: &reader)

        case .drawCopy, .drawBlend, .drawOpaque, .drawRop3:
            let base = try DrawBase(from: &reader)
            let image = try Image.required(from: &reader)
            let source = try Rect(from: &reader)
            let brush: Brush
            let operation: RasterOperation
            switch type {
            case .drawOpaque:
                brush = try Brush(from: &reader)
                operation = try RasterOperation(from: &reader, .brush, .source)
            case .drawRop3:
                brush = try Brush(from: &reader)
                operation = RasterOperation(rawValue: try reader.read())
            default:
                brush = .none
                operation = try RasterOperation(from: &reader, .source, .destination)
            }
            let smooth = try reader.read(UInt8.self) == 0
            self = .copy(ImageCopy(
                base: base, image: image, source: source, brush: brush, operation: operation, smooth: smooth,
                mask: try Mask.optional(from: &reader)))
        case .drawStroke: self = .stroke(try Stroke(from: &reader))
        case .drawText: self = .text(try Text(from: &reader))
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
                surfaceHasAlpha: flags & 2 != 0)

        case .streamCreate:
            let surfaceID = try reader.read(UInt32.self)
            let id = try reader.read(UInt32.self)
            let flags = try reader.read(UInt8.self)
            let rawCodec = try reader.read(UInt8.self)
            guard let codec = VideoCodec(rawValue: rawCodec) else { throw MalformedData("video codec \(rawCodec)") }
            _ = try reader.bytes(8 + 4 * 4) // Time stamp, stream size and source size.
            let destination = try Rect(from: &reader)
            self = .streamCreate(VideoStream(
                id: id, surfaceID: surfaceID, codec: codec, topDown: flags & 1 != 0,
                destination: destination, clip: try Clip(from: &reader)))
        case .streamData, .streamDataSized:
            let id = try reader.read(UInt32.self)
            let time = try reader.read(UInt32.self)
            var destination: Rect?
            if type == .streamDataSized {
                _ = try reader.bytes(8)
                destination = try Rect(from: &reader)
            }
            let size = Int(try reader.read(UInt32.self))
            self = .streamData(id: id, time: time, frame: try reader.bytes(size), destination: destination)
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

        case .drawComposite, .glScanoutUnix, .glDraw, .glScanout2Unix, .mode:
            self = .unsupported("\(type)")
        case .streamActivateReport:
            self = .streamReport(StreamReportRequest(
                streamID: try reader.read(), reportID: try reader.read(), maximumFrames: try reader.read(),
                timeout: try reader.read()))
        case .qualityIndicator: return nil
        }
    }

    private static func constantFill(
        _ operation: RasterOperation, from reader: inout ByteReader
    ) throws -> DisplayMessage {
        let base = try DrawBase(from: &reader)
        return .fill(base, .none, operation, try Mask.optional(from: &reader))
    }
}
