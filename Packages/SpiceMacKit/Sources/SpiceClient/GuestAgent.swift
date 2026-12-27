import Foundation
import SpiceProtocol
import Synchronization

/// The SPICE agent installed in the guest: it shares the clipboard and changes the resolution.
/// Calls are thread-safe and ignored when there is no agent.
public final class GuestAgent: Sendable {
    public struct Features: Sendable, Equatable {
        public var clipboard = false
        public var resolution = false
    }

    public enum Event: Sendable, Equatable {
        /// The agent answers. It starts again when the guest does, and at the login on Linux.
        case started(Features)
        case stopped
        /// Something was copied in the guest. Ask for it with `requestClipboard`.
        case clipboardOffered([ClipboardFormat])
        /// Answer with `sendClipboard`, even when there is nothing.
        case clipboardRequested(ClipboardFormat)
        case clipboardReceived(ClipboardFormat, Data)
    }

    /// Larger contents are neither sent nor received.
    public static let maximumClipboardSize = 100 << 20
    /// VD_AGENT_MAX_DATA_SIZE, the most that a message to the server can carry.
    private static let pieceSize = 2048
    private static let capabilities = CapabilitySet(bits: ([
        .monitors, .clipboardByDemand, .clipboardSelection, .monitorsConfigPosition,
        .clipboardNoReleaseOnRegrab, .clipboardGrabSerial,
    ] as [AgentCapability]).map(\.rawValue))

    private struct State {
        var link: ChannelLink?
        /// Pieces that the server accepts for now.
        var tokens = 0
        var isRunning = false
        /// Nil until the agent says what it can do.
        var capabilities: CapabilitySet?
        var assembler = GuestAgent.assembler
        var pieces: [Data] = []
        /// Pieces of the list already sent.
        var sent = 0
        /// Counts the grabs of both sides, to find those that crossed on the way.
        var serial: UInt32 = 0

        var layout: AgentMessage.Layout {
            AgentMessage.Layout(
                hasSelection: capabilities?.contains(.clipboardSelection) == true,
                hasSerial: capabilities?.contains(.clipboardGrabSerial) == true)
        }
    }

    private let state = Mutex(State())

    private static var assembler: AgentMessageAssembler {
        AgentMessageAssembler(maximumSize: maximumClipboardSize + 64)
    }

    package init() {}

    // MARK: Requests

    /// Sets the monitors of the guest, by position in the list. The nil ones are turned off.
    public func setMonitors(_ monitors: [Rect?]) {
        state.withLock { state in
            guard let capabilities = state.capabilities, capabilities.contains(.monitors) else { return }
            let sparse = capabilities.contains(.sparseMonitorsConfig)
            Self.send(.monitors(sparse ? monitors : monitors.filter { $0 != nil }), &state)
        }
    }

    /// Tells the guest what can be pasted, without sending it. Empty when there is nothing.
    public func offerClipboard(_ formats: [ClipboardFormat]) {
        state.withLock { state in
            guard state.capabilities?.contains(.clipboardByDemand) == true else { return }
            if formats.isEmpty { return Self.send(.clipboardRelease, &state) }
            Self.send(.clipboardGrab(serial: state.serial, formats), &state)
            state.serial &+= 1
        }
    }

    public func requestClipboard(_ format: ClipboardFormat) {
        state.withLock { state in
            guard state.capabilities?.contains(.clipboardByDemand) == true else { return }
            Self.send(.clipboardRequest(format), &state)
        }
    }

    /// Answers a request; nil when there is nothing in that format.
    public func sendClipboard(_ format: ClipboardFormat, _ data: Data?) {
        let data = data.flatMap { $0.count <= Self.maximumClipboardSize ? $0 : nil }
        state.withLock { state in
            guard let capabilities = state.capabilities else { return }
            guard let data else { return Self.send(.clipboard(nil, Data()), &state) }
            let windows = format == .text && capabilities.contains(.guestLineEndCRLF)
            Self.send(.clipboard(format, windows ? LineEndings.windows(data) : data), &state)
        }
    }

    // MARK: Connection

    func attach(_ link: ChannelLink, tokens: UInt32) {
        state.withLock { $0 = State(link: link, tokens: Int(tokens)) }
    }

    func detach() {
        state.withLock { $0 = State() }
    }

    /// The agent has connected to the server: says hello.
    func start(tokens: UInt32? = nil) {
        state.withLock { state in
            guard let link = state.link else { return }
            state = State(link: link, tokens: tokens.map(Int.init) ?? state.tokens, isRunning: true)
            // The server can send as much as it wants: all of it is consumed at once.
            link.send(ClientMessage.Main.agentStart) { $0.write(UInt32.max) }
            Self.send(.capabilities(Self.capabilities, isRequest: true), &state)
        }
    }

    func stop() {
        state.withLock { $0 = State(link: $0.link, tokens: $0.tokens) }
    }

    func addTokens(_ count: UInt32) {
        state.withLock { state in
            state.tokens += Int(count)
            Self.flush(&state)
        }
    }

    func receive(_ data: Data, _ emit: (Event) -> Void) throws {
        try state.withLock { state in
            guard state.isRunning else { return }
            state.assembler.append(data)
            while let message = try state.assembler.next(layout: state.layout) {
                switch message {
                case .capabilities(let capabilities, let isRequest):
                    let isNew = state.capabilities == nil
                    state.capabilities = capabilities
                    if isRequest { Self.send(.capabilities(Self.capabilities, isRequest: false), &state) }
                    if isNew {
                        emit(.started(Features(
                            clipboard: capabilities.contains(.clipboardByDemand),
                            resolution: capabilities.contains(.monitors))))
                    }
                case .clipboardGrab(let serial, let formats):
                    if state.layout.hasSerial {
                        // Both sides copied at the same time: the Mac wins, and the guest knows it.
                        guard serial == state.serial else { continue }
                        state.serial &+= 1
                    }
                    if !formats.isEmpty { emit(.clipboardOffered(formats)) }
                case .clipboardRequest(let format): emit(.clipboardRequested(format))
                case .clipboard(let format?, let data):
                    emit(.clipboardReceived(format, format == .text ? LineEndings.unix(data) : data))
                case .clipboard(nil, _), .clipboardRelease, .monitors: break
                }
            }
        }
    }

    // MARK: Sending

    private static func send(_ message: AgentMessage, _ state: inout State) {
        guard state.isRunning else { return }
        let data = message.encoded(layout: state.layout)
        for start in stride(from: 0, to: data.count, by: pieceSize) {
            state.pieces.append(data[start ..< min(start + pieceSize, data.count)])
        }
        flush(&state)
    }

    private static func flush(_ state: inout State) {
        guard let link = state.link else { return }
        while state.tokens > 0, state.sent < state.pieces.count {
            let piece = state.pieces[state.sent]
            link.send(ClientMessage.Main.agentData) { $0.write(piece) }
            state.sent += 1
            state.tokens -= 1
        }
        if state.sent == state.pieces.count {
            state.pieces = []
            state.sent = 0
        }
    }
}

/// Text goes with the line endings of the system that reads it.
package enum LineEndings {
    package static func windows(_ text: Data) -> Data {
        text.withUnsafeBytes { text in
            var previous: UInt8 = 0
            var added = 0
            for byte in text {
                if byte == 0x0A, previous != 0x0D { added += 1 }
                previous = byte
            }
            return Data(count: text.count + added) { result in
                var written = 0
                previous = 0
                for byte in text {
                    if byte == 0x0A, previous != 0x0D {
                        result[written] = 0x0D
                        written += 1
                    }
                    result[written] = byte
                    written += 1
                    previous = byte
                }
            }
        }
    }

    package static func unix(_ text: Data) -> Data {
        text.withUnsafeBytes { text in
            func isRemoved(_ index: Int) -> Bool {
                text[index] == 0x0D && index + 1 < text.count && text[index + 1] == 0x0A
            }
            let removed = text.indices.count { isRemoved($0) }
            return Data(count: text.count - removed) { result in
                var written = 0
                for index in text.indices where !isRemoved(index) {
                    result[written] = text[index]
                    written += 1
                }
            }
        }
    }
}

private extension Data {
    init(count: Int, fill: (UnsafeMutableRawBufferPointer) -> Void) {
        self.init(count: count)
        withUnsafeMutableBytes(fill)
    }
}
