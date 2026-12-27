import Foundation

// Values and layouts from spice/vd_agent.h of spice-protocol, BSD-3-Clause, Copyright (C) 2009
// Red Hat, Inc. See THIRD_PARTY_NOTICES.md.

public enum AgentCapability: Int, Sendable {
    case mouseState = 0, monitors, reply, clipboard, displayConfig, clipboardByDemand
    case clipboardSelection, sparseMonitorsConfig, guestLineEndLF, guestLineEndCRLF, maximumClipboard
    case audioVolumeSync, monitorsConfigPosition, fileTransferDisabled, fileTransferDetailedErrors
    case graphicsDeviceInfo, clipboardNoReleaseOnRegrab, clipboardGrabSerial
}

/// The formats in which a clipboard can travel.
public enum ClipboardFormat: UInt32, Sendable {
    case text = 1, png, bmp, tiff, jpeg
}

/// A message to or from the agent that runs in the guest.
public enum AgentMessage: Sendable, Equatable {
    /// How the clipboard messages are laid out depends on what both sides can do.
    public struct Layout: Sendable, Equatable {
        public var hasSelection = false
        public var hasSerial = false

        public init(hasSelection: Bool = false, hasSerial: Bool = false) {
            self.hasSelection = hasSelection
            self.hasSerial = hasSerial
        }
    }

    /// The guest supports up to one for each head; a nil one is off.
    case monitors([Rect?])
    case capabilities(CapabilitySet, isRequest: Bool)
    case clipboardGrab(serial: UInt32, [ClipboardFormat])
    case clipboardRequest(ClipboardFormat)
    /// Nil when the other side has nothing in the format requested.
    case clipboard(ClipboardFormat?, Data)
    case clipboardRelease

    static let headerSize = 20

    private enum Kind: UInt32 {
        case monitorsConfig = 2
        case clipboard = 4
        case announceCapabilities = 6, clipboardGrab, clipboardRequest, clipboardRelease
    }

    /// Nil for the messages that SpiceMac does not use, as those about the primary selection.
    init?(type: UInt32, body: Data, layout: Layout) throws {
        guard let kind = Kind(rawValue: type) else { return nil }
        var reader = try ByteReader(body)
        switch kind {
        case .clipboard, .clipboardGrab, .clipboardRequest, .clipboardRelease:
            guard layout.hasSelection else { break }
            // The clipboard, not the text selected with the mouse.
            guard try reader.read(UInt8.self) == 0 else { return nil }
            _ = try reader.bytes(3)
        default: break
        }
        switch kind {
        case .monitorsConfig: return nil
        case .announceCapabilities:
            let isRequest = try reader.read(UInt32.self) != 0
            let words = try reader.array(count: reader.remaining / 4, elementSize: 4) { try $0.read(UInt32.self) }
            self = .capabilities(CapabilitySet(words: words), isRequest: isRequest)
        case .clipboardGrab:
            let serial = layout.hasSerial ? try reader.read(UInt32.self) : 0
            let formats = try reader.array(count: reader.remaining / 4, elementSize: 4) { try $0.read(UInt32.self) }
            self = .clipboardGrab(serial: serial, formats.compactMap(ClipboardFormat.init))
        case .clipboardRequest:
            guard let format = ClipboardFormat(rawValue: try reader.read()) else { return nil }
            self = .clipboardRequest(format)
        case .clipboard:
            let format = ClipboardFormat(rawValue: try reader.read())
            self = .clipboard(format, reader.rest())
        case .clipboardRelease: self = .clipboardRelease
        }
    }

    public func encoded(layout: Layout = Layout()) -> Data {
        var body = ByteWriter()
        func select() {
            if layout.hasSelection { body.write(UInt32(0)) }
        }
        let kind: Kind
        switch self {
        case .monitors(let monitors):
            kind = .monitorsConfig
            body.write(UInt32(monitors.count))
            body.write(UInt32(1)) // The positions count.
            for monitor in monitors {
                body.write(UInt32(clamping: monitor?.height ?? 0))
                body.write(UInt32(clamping: monitor?.width ?? 0))
                body.write(UInt32(32))
                body.write(Int32(clamping: monitor?.left ?? 0))
                body.write(Int32(clamping: monitor?.top ?? 0))
            }
        case .capabilities(let capabilities, let isRequest):
            kind = .announceCapabilities
            body.write(UInt32(isRequest ? 1 : 0))
            for word in capabilities.words { body.write(word) }
        case .clipboardGrab(let serial, let formats):
            kind = .clipboardGrab
            select()
            if layout.hasSerial { body.write(serial) }
            for format in formats { body.write(format.rawValue) }
        case .clipboardRequest(let format):
            kind = .clipboardRequest
            select()
            body.write(format.rawValue)
        case .clipboard(let format, let data):
            kind = .clipboard
            select()
            body.write(format?.rawValue ?? 0)
            body.write(data)
        case .clipboardRelease:
            kind = .clipboardRelease
            select()
        }
        var message = ByteWriter()
        message.write(UInt32(1)) // Protocol version.
        message.write(kind.rawValue)
        message.write(UInt64(0))
        message.write(UInt32(body.data.count))
        message.write(body.data)
        return message.data
    }
}

/// Puts together the messages of the agent, which arrive cut in pieces.
public struct AgentMessageAssembler: Sendable {
    private let maximumSize: Int
    private var buffer = Data()
    private var consumed = 0
    /// What is left of a message too large to keep.
    private var skipping = 0

    public init(maximumSize: Int) {
        self.maximumSize = maximumSize
    }

    public mutating func append(_ data: Data) {
        let skipped = min(skipping, data.count)
        skipping -= skipped
        if consumed > 0 {
            buffer = Data(buffer.dropFirst(consumed))
            consumed = 0
        }
        buffer.append(data.dropFirst(skipped))
    }

    /// The next message that SpiceMac understands, or nil when more data is needed.
    public mutating func next(layout: AgentMessage.Layout) throws -> AgentMessage? {
        while buffer.count - consumed >= AgentMessage.headerSize {
            var reader = try ByteReader(buffer, at: consumed)
            let version = try reader.read(UInt32.self)
            guard version == 1 else { throw MalformedData("agent protocol \(version)") }
            let type = try reader.read(UInt32.self)
            _ = try reader.read(UInt64.self)
            let size = Int(try reader.read(UInt32.self))
            guard size <= maximumSize else {
                skipping = max(0, size - reader.remaining)
                consumed = min(buffer.count, reader.offset + size)
                continue
            }
            guard reader.remaining >= size else { return nil }
            let body = try reader.bytes(size)
            consumed = reader.offset
            // A clipboard can be large: do not keep it until the next one.
            if consumed == buffer.count {
                buffer = Data()
                consumed = 0
            }
            if let message = try AgentMessage(type: type, body: body, layout: layout) { return message }
        }
        return nil
    }
}
