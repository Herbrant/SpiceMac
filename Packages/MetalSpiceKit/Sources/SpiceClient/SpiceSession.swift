import Foundation
import os
import SpiceProtocol
import SpiceTransport

/// The pointer as the guest wants it.
public struct PointerState: Sendable, Equatable {
    /// Nil until the guest defines one.
    public var shape: CursorShape?
    public var visible = true
    /// Position of the hot spot; meaningful in server mouse mode.
    public var position = Point(x: 0, y: 0)

    public init() {}
}

public enum SessionEvent: Sendable {
    /// The channels are open and the picture is on its way.
    case connected
    case name(String)
    case mouseMode(MouseMode)
    case pointer(PointerState)
    case keyboardLocks(KeyboardLocks)
}

/// A connection to a virtual machine. Create a new one to reconnect.
public final class SpiceSession: Sendable {
    private static let log = Logger(subsystem: "MetalSpice", category: "session")
    /// Decoded images the server may ask to reuse: 128 MB.
    private static let imageCachePixels: Int64 = 32 << 20
    /// The best first. The others need a decoder that macOS does not have.
    private static let videoCodecs: [VideoCodec] = [.h265, .h264, .motionJPEG]

    public let input = InputSender()
    public let events: AsyncStream<SessionEvent>

    private let info: ConnectionInfo
    private let display: any DisplaySink
    private let compression: ImageCompression?
    /// Sees every message of the display channel, and nil at the end of each batch.
    private let record: (@Sendable (Message?) -> Void)?
    private let clock = MultimediaClock()
    private let emit: AsyncStream<SessionEvent>.Continuation

    public convenience init(info: ConnectionInfo, display: any DisplaySink) {
        self.init(info: info, display: display, compression: nil)
    }

    /// `compression` is what to ask for the images. Nil leaves the choice to the server, which by
    /// default uses QUIC for photographs and GLZ for the rest: less data than LZ, as fast to decode.
    package init(
        info: ConnectionInfo, display: any DisplaySink, compression: ImageCompression?,
        record: (@Sendable (Message?) -> Void)? = nil
    ) {
        self.record = record
        self.info = info
        self.display = display
        self.compression = compression
        (events, emit) = AsyncStream.makeStream()
    }

    private struct ChannelList: Sendable {
        let connectionID: UInt32
        let channels: [ChannelType: UInt8]
    }

    /// Runs the session until it fails, the server closes it or the task is cancelled.
    public func run() async throws {
        defer {
            input.attach(nil)
            emit.finish()
        }
        let main = try await ChannelLink.open(
            .main, id: 0, connectionID: 0,
            capabilities: [MainCapability.nameAndUUID.rawValue, MainCapability.agentConnectedTokens.rawValue],
            info: info)
        defer { main.close() }

        let (lists, announce) = AsyncStream<ChannelList>.makeStream()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await self.runMain(main) { announce.yield($0) } }
            group.addTask {
                var iterator = lists.makeAsyncIterator()
                guard let list = await iterator.next() else { return }
                try await self.runChannels(list)
            }
            // The first channel that ends takes the session with it.
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    // MARK: Main channel

    private func runMain(_ link: ChannelLink, channels: (ChannelList) -> Void) async throws {
        var connectionID: UInt32 = 0
        try await link.run { message in
            var reader = try ByteReader(message.body)
            switch ServerMessage.Main(rawValue: message.type) {
            case .initialize:
                connectionID = try reader.read()
                _ = try reader.read(UInt32.self)
                let supported = MouseMode(rawValue: UInt16(truncatingIfNeeded: try reader.read(UInt32.self)))
                let current = MouseMode(rawValue: UInt16(truncatingIfNeeded: try reader.read(UInt32.self)))
                updateMouseMode(link, supported: supported, current: current)
                _ = try reader.bytes(8) // State of the guest agent.
                clock.set(try reader.read())
                link.send(ClientMessage.Main.attachChannels)
            case .multiMediaTime: clock.set(try reader.read())
            case .mouseMode:
                let supported = MouseMode(rawValue: try reader.read())
                let current = MouseMode(rawValue: try reader.read())
                updateMouseMode(link, supported: supported, current: current)
            case .channelsList:
                let count = Int(try reader.read(UInt32.self))
                let entries = try reader.array(count: count, elementSize: 2) {
                    (try $0.read(UInt8.self), try $0.read(UInt8.self))
                }
                var ids: [ChannelType: UInt8] = [:]
                for (type, id) in entries {
                    guard let type = ChannelType(rawValue: type) else { continue }
                    ids[type] = min(ids[type] ?? .max, id)
                }
                channels(ChannelList(connectionID: connectionID, channels: ids))
            case .name:
                let size = Int(try reader.read(UInt32.self))
                let name = String(decoding: try reader.bytes(size).prefix { $0 != 0 }, as: UTF8.self)
                if !name.isEmpty { emit.yield(.name(name)) }
            case .migrateBegin, .migrateSwitchHost: throw SessionError.migrated
            default: break
            }
        }
    }

    /// An absolute pointer is better in every way, so ask for it as soon as the guest allows it.
    private func updateMouseMode(_ link: ChannelLink, supported: MouseMode, current: MouseMode) {
        emit.yield(.mouseMode(current))
        if supported.contains(.client), current != .client {
            link.send(ClientMessage.Main.mouseModeRequest) { $0.write(MouseMode.client.rawValue) }
        }
    }

    // MARK: Other channels

    private func runChannels(_ list: ChannelList) async throws {
        func open(_ type: ChannelType, _ capabilities: [Int] = []) async throws -> ChannelLink? {
            guard let id = list.channels[type] else { return nil }
            return try await ChannelLink.open(
                type, id: id, connectionID: list.connectionID, capabilities: capabilities, info: info)
        }
        // At the same time: each one costs several round trips.
        async let displayLink = open(.display, ([
            .sizedStream, .monitorsConfig, .streamReport, .lz4Compression, .multiCodec, .codecMJPEG, .codecH264,
            .codecH265,
        ] as [DisplayCapability]).map(\.rawValue))
        async let inputsLink = open(.inputs)
        async let cursorLink = open(.cursor)
        let links = try await (display: displayLink, inputs: inputsLink, cursor: cursorLink)
        emit.yield(.connected)

        try await withThrowingTaskGroup(of: Void.self) { group in
            if let link = links.display { group.addTask { try await self.runDisplay(link) } }
            if let link = links.inputs { group.addTask { try await self.runInputs(link) } }
            if let link = links.cursor { group.addTask { try await self.runCursor(link) } }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    private func runDisplay(_ link: ChannelLink) async throws {
        link.send(ClientMessage.Display.initialize) {
            $0.write(UInt8(1))
            $0.write(Self.imageCachePixels)
            $0.write(UInt8(1))
            $0.write(Int32(Image.dictionaryPixels))
        }
        let supported = link.serverCapabilities
        if let compression, supported.contains(.preferredCompression) {
            link.send(ClientMessage.Display.preferredCompression) { $0.write(compression.rawValue) }
        }
        if supported.contains(.preferredVideoCodec) {
            link.send(ClientMessage.Display.preferredVideoCodecs) {
                $0.write(UInt8(Self.videoCodecs.count))
                for codec in Self.videoCodecs { $0.write(codec.rawValue) }
            }
        }
        var reporter = StreamReporter()
        func send(_ report: StreamReport) {
            guard supported.contains(.streamReport) else { return }
            link.send(ClientMessage.Display.streamReport) { report.write(to: &$0) }
        }
        try await link.run { message in
            record?(message)
            guard let message = try DisplayMessage(message) else { return }
            do {
                try display.handle(message)
            } catch let error as UnplayableVideo {
                Self.log.warning("the video of stream \(error.streamID) cannot be played")
                reporter.stop(error.streamID)
                send(.unplayable(error.streamID))
                return
            }
            switch message {
            case .streamReport(let request): reporter.start(request)
            case .streamData(let id, let time, _, _):
                if let report = reporter.frame(of: id, time: time, margin: clock.remaining(until: time)) {
                    send(report)
                }
            case .streamDestroy(let id): reporter.stop(id)
            case .streamDestroyAll: reporter.stopAll()
            default: break
            }
        } endOfBatch: {
            record?(nil)
            display.flush()
        }
    }

    private func runInputs(_ link: ChannelLink) async throws {
        input.attach(link)
        try await link.run { message in
            var reader = try ByteReader(message.body)
            switch ServerMessage.Inputs(rawValue: message.type) {
            case .initialize, .keyModifiers: emit.yield(.keyboardLocks(KeyboardLocks(rawValue: try reader.read())))
            case .mouseMotionAck: input.motionAcknowledged()
            case nil: break
            }
        }
    }

    private func runCursor(_ link: ChannelLink) async throws {
        var pointer = PointerState()
        var cache: [UInt64: CursorShape] = [:]
        try await link.run { message in
            guard let message = try CursorMessage(message) else { return }
            switch message {
            case .set(let position, let visible, let shape, let resetCache):
                if resetCache { cache = [:] }
                pointer.position = position
                pointer.visible = visible
                switch shape {
                case .none: pointer.visible = false
                case .inline(let shape, let keep):
                    pointer.shape = shape
                    if keep { cache[shape.id] = shape }
                case .cached(let id): pointer.shape = cache[id]
                }
            case .move(let position):
                pointer.position = position
                pointer.visible = true
            case .hide: pointer.visible = false
            case .reset:
                pointer = PointerState()
                cache = [:]
            case .forget(let id):
                cache[id] = nil
                return
            case .forgetAll:
                cache = [:]
                return
            }
            emit.yield(.pointer(pointer))
        }
    }
}
