import Foundation
import Network
import SpiceProtocol
import Testing
@testable import SpiceTransport

struct CertificateSubjectTests {
    @Test func parsing() throws {
        let subject = try #require(CertificateSubject(parsing: "OU=PVE Cluster Node,O=Acme\\, Inc.,CN=pve.local"))
        #expect(subject.attributes == [
            .init(oid: "2.5.4.11", value: "PVE Cluster Node"),
            .init(oid: "2.5.4.10", value: "Acme, Inc."),
            .init(oid: "2.5.4.3", value: "pve.local"),
        ])
        #expect(CertificateSubject(parsing: "nonsense") == nil)
        #expect(CertificateSubject(parsing: "XYZ=1") == nil)
    }

    @Test func invalidAuthority() {
        #expect(throws: TransportError.invalidCertificateAuthority) {
            try CertificateVerifier(host: "a", authority: "not a certificate", subject: nil)
        }
    }
}

/// Runs against a scripted server on the loopback interface.
@Suite(.timeLimit(.minutes(1)))
struct ByteStreamTests {
    /// Accepts one connection, waits for `expected` bytes, answers and hands over what it got.
    static func serve(_ response: String, until terminator: String) async throws -> (UInt16, Task<String, any Error>) {
        let queue = DispatchQueue(label: "test server")
        let listener = try NWListener(using: .tcp, on: .any)
        let (connections, sink) = AsyncStream<NWConnection>.makeStream()
        listener.newConnectionHandler = { sink.yield($0) }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: continuation.resume(returning: listener.port!.rawValue)
                case .failed(let error): continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
        let task = Task {
            defer { listener.cancel() }
            var iterator = connections.makeAsyncIterator()
            let connection = await iterator.next()!
            connection.start(queue: queue)
            var received = Data()
            while received.range(of: Data(terminator.utf8)) == nil {
                received += try await withCheckedThrowingContinuation { continuation in
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, error in
                        if let data { continuation.resume(returning: data) }
                        else { continuation.resume(throwing: error ?? NWError.posix(.ECONNRESET)) }
                    }
                }
            }
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in })
            return String(decoding: received, as: UTF8.self)
        }
        return (port, task)
    }

    static func info(proxyPort: UInt16) -> ConnectionInfo {
        var info = ConnectionInfo(host: "pvespiceproxy:65A1:100:pve::c2ln/+=", port: 61000)
        info.proxy = .init(host: "127.0.0.1", port: proxyPort, user: "me", password: "pw")
        return info
    }

    /// Whoever forgets `close` must not leave the connection open.
    @Test func closesWhenReleased() async throws {
        let (port, received) = try await Self.serve("", until: "never sent")
        var stream: ByteStream? = try await ByteStream.connect(
            to: ConnectionInfo(host: "127.0.0.1", port: port), secure: false, queue: DispatchQueue(label: "client"))
        stream?.send(Data("last words".utf8))
        stream = nil
        await #expect(throws: NWError.self) { try await received.value }
    }

    @Test func proxyTokenArrivesUnchanged() async throws {
        let (port, request) = try await Self.serve("HTTP/1.0 200 OK\r\nX: y\r\n\r\nREDQ", until: "\r\n\r\n")
        let stream = try await ByteStream.connect(
            to: Self.info(proxyPort: port), secure: false, queue: DispatchQueue(label: "client"))
        #expect(try await stream.receive(exactly: 4) == Data("REDQ".utf8))
        let text = try await request.value
        #expect(text.hasPrefix("CONNECT pvespiceproxy:65A1:100:pve::c2ln/+=:61000 HTTP/1.0\r\n"))
        #expect(text.contains("Proxy-Authorization: Basic bWU6cHc=\r\n"))
        stream.close()
    }

    @Test func proxyRefusal() async throws {
        let (port, _) = try await Self.serve("HTTP/1.0 401 invalid ticket\r\n\r\n", until: "\r\n\r\n")
        await #expect(throws: TransportError.proxyRefused(status: 401)) {
            try await ByteStream.connect(
                to: Self.info(proxyPort: port), secure: false, queue: DispatchQueue(label: "client"))
        }
    }

    @Test func refusedConnection() async throws {
        let error = await #expect(throws: TransportError.self) {
            try await ByteStream.connect(
                to: ConnectionInfo(host: "127.0.0.1", port: 1), secure: false, queue: DispatchQueue(label: "client"))
        }
        guard case .unreachable = error else {
            Issue.record("unexpected error \(String(describing: error))")
            return
        }
    }
}

struct SSHTunnelTests {
    @Test func arguments() {
        let arguments = SSHTunnel.arguments(
            server: "-oProxyCommand=evil", host: "::1", sockets: [5900: "/t/a", 5901: "/t/b"])
        #expect(arguments.suffix(6) == ["-L", "/t/a:[::1]:5900", "-L", "/t/b:[::1]:5901", "--", "-oProxyCommand=evil"])
    }

    @Test(arguments: [
        ("Host key verification failed.\r\n", SSHError.unknownHost),
        ("me@vm: Permission denied (publickey,password).\r\n", .accessDenied),
        ("Warning\nssh: Could not resolve hostname x: nodename nor servname provided\n",
         .failed("ssh: Could not resolve hostname x: nodename nor servname provided")),
        ("", .failed("ssh")),
    ])
    func errors(messages: String, expected: SSHError) {
        #expect(SSHTunnel.error(from: messages) == expected)
    }

    @Test func refusal() {
        #expect(SSHTunnel.refusal(in: "channel 2: open failed: connect failed: Connection refused\r\n") == "connect failed: Connection refused")
        #expect(SSHTunnel.refusal(in: "Warning: something else\n") == nil)
    }
}
