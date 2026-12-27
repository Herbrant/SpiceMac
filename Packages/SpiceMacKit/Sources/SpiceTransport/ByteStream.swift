import Foundation
import Network
import SpiceProtocol
import Synchronization

/// An established TCP or TLS connection to a SPICE server, direct or through a proxy.
public final class ByteStream: Sendable {
    /// Enough for a burst of drawing commands without waking up for each packet.
    private static let receiveSize = 1 << 20

    private let connection: NWConnection

    private init(_ connection: NWConnection) {
        self.connection = connection
    }

    /// Network.framework keeps a connection open, even one the server has closed, until it is cancelled.
    deinit {
        connection.cancel()
    }

    /// Connects to `info`. Callbacks run on `queue`.
    public static func connect(
        to info: ConnectionInfo, secure: Bool, queue: DispatchQueue, timeout: Duration = .seconds(20)
    ) async throws -> ByteStream {
        guard let port = secure ? info.tlsPort : info.port else {
            throw TransportError.unreachable(secure ? "no TLS port" : "no plain port")
        }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30

        var tls: NWProtocolTLS.Options?
        var verifier: CertificateVerifier?
        if secure {
            let options = NWProtocolTLS.Options()
            let check = try CertificateVerifier(
                host: info.host, authority: info.certificateAuthority, subject: info.hostSubject)
            sec_protocol_options_set_min_tls_protocol_version(options.securityProtocolOptions, .TLSv12)
            // A resumed session would skip the check of the certificate.
            sec_protocol_options_set_tls_resumption_enabled(options.securityProtocolOptions, false)
            sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, trust, complete in
                complete(check.verify(sec_trust_copy_ref(trust).takeRetainedValue()))
            }, queue)
            tls = options
            verifier = check
        }

        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.serviceClass = .responsiveData
        var tunnel: ConnectFramer.Tunnel?
        let socket = info.tunnel[port]
        if socket == nil, let proxy = info.proxy {
            let request = ConnectFramer.Tunnel(host: info.host, port: port, proxy: proxy)
            // The list goes from the application down, so this is below TLS.
            parameters.defaultProtocolStack.applicationProtocols.append(ConnectFramer.options(for: request))
            tunnel = request
        }
        let endpoint = socket.map(NWEndpoint.unix) ?? .hostPort(
            host: NWEndpoint.Host(info.proxy?.host ?? info.host),
            port: NWEndpoint.Port(rawValue: info.proxy?.port ?? port)!)
        let connection = NWConnection(to: endpoint, using: parameters)

        do {
            try await start(connection, queue: queue, timeout: timeout)
        } catch let error as NWError {
            if let status = tunnel?.refusal { throw TransportError.proxyRefused(status: status) }
            if let reason = verifier?.failureReason { throw TransportError.untrustedCertificate(reason) }
            if case .tls = error { throw TransportError.tlsFailed(error.localizedDescription) }
            throw TransportError.unreachable(error.localizedDescription)
        }
        return ByteStream(connection)
    }

    private static func start(_ connection: NWConnection, queue: DispatchQueue, timeout: Duration) async throws {
        let pending = Mutex<CheckedContinuation<Void, any Error>?>(nil)
        @Sendable func finish(_ result: Result<Void, any Error>) {
            let continuation = pending.withLock { value in
                defer { value = nil }
                return value
            }
            guard let continuation else { return }
            if case .failure = result { connection.cancel() }
            continuation.resume(with: result)
        }

        let deadline = Task {
            try await Task.sleep(for: timeout)
            let denied = connection.currentPath?.unsatisfiedReason == .localNetworkDenied
            finish(.failure(denied ? TransportError.localNetworkDenied : TransportError.timedOut))
        }
        defer { deadline.cancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending.withLock { $0 = continuation }
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: finish(.success(()))
                    case .failed(let error): finish(.failure(error))
                    case .waiting(let error):
                        // macOS may be asking the user for access: keep trying until the timeout.
                        if connection.currentPath?.unsatisfiedReason != .localNetworkDenied {
                            finish(.failure(error))
                        }
                    case .cancelled: finish(.failure(CancellationError()))
                    default: break
                    }
                }
                connection.start(queue: queue)
            }
        } onCancel: {
            connection.cancel()
        }
    }

    /// The next bytes, at least one.
    public func receive() async throws -> Data {
        try await receive(minimum: 1, maximum: Self.receiveSize)
    }

    public func receive(exactly count: Int) async throws -> Data {
        count == 0 ? Data() : try await receive(minimum: count, maximum: count)
    }

    private func receive(minimum: Int, maximum: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: minimum, maximumLength: maximum) { data, _, _, _ in
                if let data, data.count >= minimum {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: TransportError.closed)
                }
            }
        }
    }

    /// Queues `data`. A failure shows up in the next `receive`.
    public func send(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    public func close() {
        connection.cancel()
    }
}
