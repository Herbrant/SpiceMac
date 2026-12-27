import Foundation
import Network
import SpiceProtocol
import Synchronization

/// Opens an HTTP `CONNECT` tunnel below TLS.
///
/// The system proxy support is not used because it may normalize the target, and Proxmox puts an
/// access token there that must arrive unchanged.
final class ConnectFramer: NWProtocolFramerImplementation {
    /// Request and outcome, shared between the connection and the framer it creates.
    final class Tunnel: Sendable {
        let request: Data
        private let status = Mutex<Int?>(nil)

        init(host: String, port: UInt16, proxy: ConnectionInfo.Proxy) {
            // IPv6 addresses need brackets; a token has colons too, so check for a real address.
            let target = IPv6Address(host) == nil ? "\(host):\(port)" : "[\(host)]:\(port)"
            var text = "CONNECT \(target) HTTP/1.0\r\nHost: \(target)\r\n"
            if let user = proxy.user {
                let credentials = Data("\(user):\(proxy.password ?? "")".utf8).base64EncodedString()
                text += "Proxy-Authorization: Basic \(credentials)\r\n"
            }
            request = Data((text + "\r\n").utf8)
        }

        /// HTTP status of a refused request.
        var refusal: Int? { status.withLock { $0 } }
        fileprivate func refuse(_ code: Int) { status.withLock { $0 = code } }
    }

    static let label = "HTTP CONNECT"
    private static let definition = NWProtocolFramer.Definition(implementation: ConnectFramer.self)
    private static let tunnelKey = "tunnel"
    private static let maximumResponseSize = 16384

    static func options(for tunnel: Tunnel) -> NWProtocolFramer.Options {
        let options = NWProtocolFramer.Options(definition: definition)
        options[tunnelKey] = tunnel
        return options
    }

    private let tunnel: Tunnel?

    init(framer: NWProtocolFramer.Instance) {
        tunnel = framer.options[Self.tunnelKey] as? Tunnel
    }

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        guard let tunnel else {
            framer.markFailed(error: .posix(.EINVAL))
            return .willMarkReady
        }
        framer.writeOutput(data: tunnel.request)
        return .willMarkReady
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        var status: Int?
        var received = 0
        var headerSize = 0
        _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: Self.maximumResponseSize) { buffer, _ in
            guard let buffer else { return 0 }
            received = buffer.count
            // What follows the headers belongs to TLS: consume only up to the empty line.
            guard let end = Data(buffer).range(of: Data("\r\n\r\n".utf8)) else { return 0 }
            status = Self.status(of: buffer[..<end.lowerBound])
            headerSize = end.upperBound
            return headerSize
        }
        guard let status else {
            if received >= Self.maximumResponseSize { framer.markFailed(error: .posix(.EPROTO)) }
            return received + 1
        }
        guard 200 ..< 300 ~= status else {
            tunnel?.refuse(status)
            framer.markFailed(error: .posix(.ECONNREFUSED))
            return 0
        }
        framer.markReady()
        // Bytes that came along with the response are not part of what passes through later.
        if received > headerSize {
            _ = framer.deliverInputNoCopy(
                length: received - headerSize, message: .init(instance: framer), isComplete: false)
        }
        framer.passThroughInput()
        framer.passThroughOutput()
        return 0
    }

    /// The code in `HTTP/1.0 200 OK`, or 0 when the response is not HTTP.
    private static func status(of headers: Slice<UnsafeMutableRawBufferPointer>) -> Int {
        let line = String(decoding: headers.prefix { $0 != 13 }, as: UTF8.self)
        let parts = line.split(separator: " ")
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/") else { return 0 }
        return Int(parts[1]) ?? 0
    }

    func handleOutput(
        framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool
    ) {
        try? framer.writeOutputNoCopy(length: messageLength)
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
}
