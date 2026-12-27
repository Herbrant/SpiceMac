import Foundation
import os
import SpiceProtocol
import SpiceTransport
import Synchronization

/// One authenticated channel. Sending is thread-safe and keeps the order of the calls.
final class ChannelLink: Sendable {
    static let log = Logger(subsystem: "SpiceMac", category: "channel")
    private static let handshakeTimeout: Duration = .seconds(20)
    /// How long a display channel that is starting stays open after `close`.
    private static let closingDelay: TimeInterval = 1
    private static let commonCapabilities = CapabilitySet(bits: [
        CommonCapability.authSelection.rawValue, CommonCapability.authSpice.rawValue,
        CommonCapability.miniHeader.rawValue,
    ])

    let type: ChannelType
    let id: UInt8
    let serverCapabilities: CapabilitySet
    private let stream: ByteStream
    private let miniHeader: Bool
    private let encoder: Mutex<MessageFramer>
    /// Whether something has arrived after the handshake.
    private let isInUse = Atomic(false)

    private init(type: ChannelType, id: UInt8, stream: ByteStream, reply: LinkReply) {
        self.type = type
        self.id = id
        self.stream = stream
        serverCapabilities = reply.channelCapabilities
        miniHeader = reply.commonCapabilities.contains(.miniHeader)
        encoder = Mutex(MessageFramer(miniHeader: miniHeader))
    }

    deinit { close() }

    // MARK: Handshake

    static func open(
        _ type: ChannelType, id: UInt8, connectionID: UInt32, capabilities: [Int], info: ConnectionInfo
    ) async throws -> ChannelLink {
        let request = LinkRequest(
            connectionID: connectionID, channel: type, channelID: id,
            commonCapabilities: commonCapabilities, channelCapabilities: CapabilitySet(bits: capabilities))
        let secure = try usesTLS(type, info)
        do {
            return try await open(type, request, info: info, secure: secure)
        } catch SessionError.refused(.needSecured) where !secure && info.tlsPort != nil {
            return try await open(type, request, info: info, secure: true)
        }
    }

    /// Never in the clear when the connection asks for TLS, even if it does not say on which port.
    static func usesTLS(_ type: ChannelType, _ info: ConnectionInfo) throws -> Bool {
        if info.secureChannels.contains(type), info.tlsPort == nil { throw SessionError.refused(.needSecured) }
        return info.port == nil || info.secureChannels.contains(type)
    }

    private static func open(
        _ type: ChannelType, _ request: LinkRequest, info: ConnectionInfo, secure: Bool
    ) async throws -> ChannelLink {
        let queue = DispatchQueue(label: "SpiceMac.\(type)", qos: .userInteractive)
        let stream = try await ByteStream.connect(to: info, secure: secure, queue: queue)
        do {
            // A display channel starts on the server as soon as the password is accepted: from here on
            // only the deadline can interrupt it. See `close`.
            let reply = try await withDeadline(closing: stream, isCancellable: type != .display) {
                try await handshake(stream, request, password: info.password ?? "")
            }
            return ChannelLink(type: type, id: request.channelID, stream: stream, reply: reply)
        } catch {
            stream.close()
            throw error
        }
    }

    private static func handshake(
        _ stream: ByteStream, _ request: LinkRequest, password: String
    ) async throws -> LinkReply {
        stream.send(request.encoded())
        let header = try LinkHeader(parsing: await stream.receive(exactly: LinkHeader.size))
        let reply = try LinkReply(parsing: await stream.receive(exactly: header.bodySize))
        guard reply.error == .ok else { throw SessionError.refused(reply.error) }

        if reply.commonCapabilities.contains(.authSelection) {
            guard reply.commonCapabilities.contains(.authSpice) else {
                throw SessionError.unsupportedAuthentication
            }
            var mechanism = ByteWriter()
            mechanism.write(UInt32(CommonCapability.authSpice.rawValue))
            stream.send(mechanism.data)
        }
        stream.send(try Ticket.encrypt(password: password, publicKey: reply.publicKey))

        var result = try ByteReader(await stream.receive(exactly: 4))
        switch LinkError(rawValue: try result.read()) ?? .error {
        case .ok: return reply
        case .permissionDenied: throw SessionError.authenticationFailed
        case let error: throw SessionError.refused(error)
        }
    }

    /// Closing the stream is what interrupts a pending receive.
    private static func withDeadline<T: Sendable>(
        closing stream: ByteStream, isCancellable: Bool, _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        let expired = Mutex(false)
        let deadline = Task {
            try await Task.sleep(for: handshakeTimeout)
            expired.withLock { $0 = true }
            stream.close()
        }
        defer { deadline.cancel() }
        do {
            return try await withTaskCancellationHandler(operation: operation) {
                if isCancellable { stream.close() }
            }
        } catch {
            throw expired.withLock { $0 } ? SessionError.handshakeTimedOut : error
        }
    }

    // MARK: Messages

    func send(_ type: UInt16, _ build: (inout ByteWriter) -> Void = { _ in }) {
        var writer = ByteWriter()
        build(&writer)
        encoder.withLock { stream.send($0.encode(type: type, body: writer.data)) }
    }

    /// Receives until the connection ends, which always throws. `handle` gets the messages of the
    /// channel, `endOfBatch` runs when all the data received so far has been handled.
    func run(
        isolation: isolated (any Actor)? = #isolation, handle: (Message) throws -> Void, endOfBatch: () throws -> Void = {}
    ) async throws {
        var framer = MessageFramer(miniHeader: miniHeader)
        var ackWindow: UInt32 = 0
        var untilAck: UInt32 = 0
        try await withTaskCancellationHandler {
            while true {
                framer.append(try await stream.receive())
                isInUse.store(true, ordering: .relaxed)
                try Task.checkCancellation()
                while let message = try framer.next() {
                    if untilAck > 0 {
                        untilAck -= 1
                        if untilAck == 0 {
                            send(ClientMessage.Common.ack)
                            untilAck = ackWindow
                        }
                    }
                    switch ServerMessage.Common(rawValue: message.type) {
                    case .setAck:
                        var reader = try ByteReader(message.body)
                        let generation = try reader.read(UInt32.self)
                        ackWindow = try reader.read()
                        untilAck = ackWindow
                        send(ClientMessage.Common.ackSync) { $0.write(generation) }
                    case .ping:
                        var reader = try ByteReader(message.body)
                        let id = try reader.read(UInt32.self)
                        let time = try reader.read(UInt64.self)
                        send(ClientMessage.Common.pong) { $0.write(id); $0.write(time) }
                    case .notify:
                        let text = String(decoding: message.body.dropFirst(24), as: UTF8.self)
                        Self.log.notice("server message on \(self.type.rawValue): \(text, privacy: .public)")
                    case .disconnecting: throw TransportError.closed
                    case .migrate: throw SessionError.migrated
                    case .migrateData, .waitForChannels, .list: break
                    case nil: try handle(message)
                    }
                }
                try endOfBatch()
            }
        } onCancel: {
            close()
        }
    }

    /// The SPICE server crashes, and the virtual machine with it, if a display channel closes while
    /// it is starting: see `display_channel_client_wait_for_init`. Its first message means that it
    /// has finished, thus before that the connection stays open for another moment.
    func close() {
        if type == .display, !isInUse.load(ordering: .relaxed) {
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.closingDelay) { [stream] in stream.close() }
        } else {
            stream.close()
        }
    }

    /// Returns when the display channels closed until now are really closed. It does not end before,
    /// not even in a cancelled task: closing an SSH tunnel or the application would close them too.
    static func waitForClosing() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().asyncAfter(deadline: .now() + closingDelay + 0.1) { continuation.resume() }
        }
    }
}
