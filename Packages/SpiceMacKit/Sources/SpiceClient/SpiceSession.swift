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
    /// The pointer of one display channel, with its position on the surface of that channel.
    case pointer(PointerState, channel: UInt8)
    case keyboardLocks(KeyboardLocks)
    case agent(GuestAgent.Event)
    /// How many USB devices the guest can have at the same time.
    case usbPorts(Int)
}

/// A connection to a virtual machine. Create a new one to reconnect.
public final class SpiceSession: Sendable {
    private static let log = Logger(subsystem: "SpiceMac", category: "session")
    /// Decoded images the server may ask to reuse: 128 MB.
    private static let imageCachePixels: Int64 = 32 << 20
    /// The best first. The others need a decoder that macOS does not have.
    private static let videoCodecs: [VideoCodec] = [.h265, .h264, .motionJPEG]
    /// Graphics cards of a guest: more than anyone has, few enough to open them all.
    private static let maximumDisplays = 16
    private static let maximumUSBPorts = 16

    public let input = InputSender()
    public let agent = GuestAgent()
    public let usb = USBRedirection()
    public let events: AsyncStream<SessionEvent>

    private let info: ConnectionInfo
    private let makeDisplay: @Sendable (UInt8) throws -> (any DisplaySink)?
    private let compression: ImageCompression?
    /// Sees every message of the display channel, and nil at the end of each batch.
    private let record: (@Sendable (Message?) -> Void)?
    private let clock = MultimediaClock()
    private let emit: AsyncStream<SessionEvent>.Continuation

    /// `makeDisplay` gives what draws a display channel. There is one channel for each graphics card
    /// of the guest, usually only number 0.
    public convenience init(info: ConnectionInfo, makeDisplay: @escaping @Sendable (UInt8) throws -> any DisplaySink) {
        self.init(info: info, compression: nil, record: nil, makeDisplay: makeDisplay)
    }

    /// Shows only the first graphics card. `compression` is what to ask for the images. Nil leaves the
    /// choice to the server, which by default uses QUIC for photographs and GLZ for the rest: less
    /// data than LZ, as fast to decode.
    package convenience init(
        info: ConnectionInfo, display: any DisplaySink, compression: ImageCompression? = nil,
        record: (@Sendable (Message?) -> Void)? = nil
    ) {
        self.init(info: info, compression: compression, record: record) { $0 == 0 ? display : nil }
    }

    private init(
        info: ConnectionInfo, compression: ImageCompression?, record: (@Sendable (Message?) -> Void)?,
        makeDisplay: @escaping @Sendable (UInt8) throws -> (any DisplaySink)?
    ) {
        self.record = record
        self.info = info
        self.makeDisplay = makeDisplay
        self.compression = compression
        (events, emit) = AsyncStream.makeStream()
    }

    private struct ChannelList: Sendable {
        let connectionID: UInt32
        let channels: [ChannelType: Set<UInt8>]
    }

    /// Runs the session until it fails, the server closes it or the task is cancelled.
    public func run() async throws {
        defer {
            input.attach(nil)
            agent.detach()
            emit.finish()
        }
        guard let tunnel = try await SSHTunnel.open(for: info) else { return try await run(info) }
        defer { tunnel.close() }
        do {
            try await run(tunnel.info)
        } catch TransportError.closed {
            // `ssh` says why a moment after it has closed the connection.
            try await Task.sleep(for: .milliseconds(100))
            throw tunnel.refusal.map(TransportError.unreachable) ?? .closed
        }
    }

    private func run(_ info: ConnectionInfo) async throws {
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
                try await self.runChannels(list, info)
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
                let hasAgent = try reader.read(UInt32.self) != 0
                agent.attach(link, tokens: try reader.read())
                clock.set(try reader.read())
                if hasAgent { agent.start() }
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
                var ids: [ChannelType: Set<UInt8>] = [:]
                for (type, id) in entries {
                    guard let type = ChannelType(rawValue: type) else { continue }
                    ids[type, default: []].insert(id)
                }
                channels(ChannelList(connectionID: connectionID, channels: ids))
            case .name:
                let size = Int(try reader.read(UInt32.self))
                let name = String(decoding: try reader.bytes(size).prefix { $0 != 0 }, as: UTF8.self)
                if !name.isEmpty { emit.yield(.name(name)) }
            case .agentConnected: agent.start()
            case .agentConnectedTokens: agent.start(tokens: try reader.read())
            case .agentDisconnected:
                agent.stop()
                emit.yield(.agent(.stopped))
            case .agentToken: agent.addTokens(try reader.read())
            case .agentData:
                do {
                    try agent.receive(message.body) { emit.yield(.agent($0)) }
                } catch let error as MalformedData {
                    // The guest writes these messages, not the server: the rest of the session is sound.
                    Self.log.error("the agent is ignored: \(error)")
                    agent.stop()
                    emit.yield(.agent(.stopped))
                }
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

    private func runChannels(_ list: ChannelList, _ info: ConnectionInfo) async throws {
        var displays: [UInt8: any DisplaySink] = [:]
        for id in (list.channels[.display] ?? []).sorted().prefix(Self.maximumDisplays) {
            displays[id] = try makeDisplay(id)
        }
        guard !displays.isEmpty else { throw SessionError.noDisplay }
        // At the same time: each one costs several round trips.
        let links: [ChannelLink]
        do {
            links = try await withThrowingTaskGroup(of: ChannelLink.self) { group in
                func open(_ type: ChannelType, _ id: UInt8, _ capabilities: [DisplayCapability] = []) {
                    group.addTask {
                        let link = try await ChannelLink.open(
                            type, id: id, connectionID: list.connectionID, capabilities: capabilities.map(\.rawValue),
                            info: info)
                        // The server does nothing else until this arrives.
                        if type == .display { Self.initializeDisplay(link) }
                        return link
                    }
                }
                for id in displays.keys {
                    open(.display, id, [
                        .sizedStream, .monitorsConfig, .streamReport, .lz4Compression, .multiCodec, .codecMJPEG,
                        .codecH264, .codecH265,
                    ])
                    // Each graphics card has its own pointer.
                    if list.channels[.cursor]?.contains(id) == true { open(.cursor, id) }
                }
                if let id = list.channels[.inputs]?.min() { open(.inputs, id) }
                return try await group.reduce(into: []) { $0.append($1) }
            }
        } catch {
            // Some of the displays can have started anyway.
            await ChannelLink.waitForClosing()
            throw error
        }
        emit.yield(.connected)

        // Each task tells whether the session needs it.
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for link in links {
                switch link.type {
                case .display:
                    guard let display = displays[link.id] else { continue }
                    group.addTask { try await self.runDisplay(link, display); return true }
                case .cursor: group.addTask { try await self.runCursor(link); return true }
                default: group.addTask { try await self.runInputs(link); return true }
                }
            }
            for id in (list.channels[.usbredir] ?? []).sorted().prefix(Self.maximumUSBPorts) {
                group.addTask { await self.runUSB(id, list.connectionID, info); return false }
            }
            defer { group.cancelAll() }
            while try await group.next() == false {}
        }
    }

    /// Opened at the start even if no device is there: later the password can have expired.
    private func runUSB(_ id: UInt8, _ connectionID: UInt32, _ info: ConnectionInfo) async {
        do {
            let link = try await ChannelLink.open(.usbredir, id: id, connectionID: connectionID, capabilities: [], info: info)
            let port = USBPort(id: id) { data in
                link.send(ClientMessage.USB.data) { $0.write(data) }
            } close: {
                link.close()
            }
            usb.add(port)
            emit.yield(.usbPorts(usb.portCount))
            defer {
                usb.remove(port)
                emit.yield(.usbPorts(usb.portCount))
            }
            try await port.run(link)
        } catch {
            if !Task.isCancelled { Self.log.error("USB port \(id): \(error)") }
        }
    }

    private static func initializeDisplay(_ link: ChannelLink) {
        link.send(ClientMessage.Display.initialize) { writeInitialization(of: link.id, to: &$0) }
    }

    /// The server shares the images and the GLZ dictionary between the channels that ask for the same
    /// identifier, but here each channel decodes its own: they must all be different.
    static func writeInitialization(of channel: UInt8, to writer: inout ByteWriter) {
        let cache = channel &+ 1
        writer.write(cache)
        writer.write(imageCachePixels)
        writer.write(cache)
        writer.write(Int32(Image.dictionaryPixels))
    }

    private func runDisplay(_ link: ChannelLink, _ display: any DisplaySink) async throws {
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
            emit.yield(.pointer(pointer, channel: link.id))
        }
    }
}
