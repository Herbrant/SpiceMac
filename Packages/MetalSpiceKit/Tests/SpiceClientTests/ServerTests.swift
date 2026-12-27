import Foundation
import SpiceProtocol
import SpiceTransport
import Synchronization
import Testing
@testable import SpiceClient

/// The connection files written by `TestServer/run.sh`.
enum TestServer {
    static let directory = URL(filePath: #filePath)
        .deletingLastPathComponent().appending(path: "../../../../TestServer/out").standardizedFileURL

    static var available: Bool {
        FileManager.default.fileExists(atPath: directory.appending(path: "proxy.vv").path)
    }

    static func info(_ name: String) throws -> ConnectionInfo {
        let url = directory.appending(path: "\(name).vv")
        return try ConnectionInfo(virtViewerFile: String(contentsOf: url, encoding: .utf8))
    }
}

/// Runs against the Docker server of `TestServer/run.sh`; skipped when it is not running.
@Suite(.enabled(if: TestServer.available, "TestServer/run.sh is not running"), .timeLimit(.minutes(1)), .serialized)
struct ServerTests {
    final class Recorder: DisplaySink {
        let messages = Mutex<[DisplayMessage]>([])
        let batches: AsyncStream<Void>
        private let next: AsyncStream<Void>.Continuation

        init() { (batches, next) = AsyncStream.makeStream() }
        func handle(_ message: DisplayMessage) { messages.withLock { $0.append(message) } }
        func flush() { next.yield() }
    }

    /// Runs a session until the first image arrives.
    static func firstImage(_ info: ConnectionInfo) async throws -> [DisplayMessage] {
        let recorder = Recorder()
        let session = SpiceSession(info: info, display: recorder)
        return try await withThrowingTaskGroup(of: [DisplayMessage].self) { group in
            group.addTask {
                try await session.run()
                return []
            }
            group.addTask {
                for await _ in recorder.batches {
                    let messages = recorder.messages.withLock { $0 }
                    if messages.contains(where: { if case .copy = $0 { true } else { false } }) { return messages }
                }
                throw CancellationError()
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    @Test(arguments: ["plain", "tls", "proxy"])
    func receivesPicture(file: String) async throws {
        let messages = try await Self.firstImage(TestServer.info(file))
        #expect(messages.contains { if case .surfaceCreate(_, _, _, primary: true) = $0 { true } else { false } })
        for case .copy(let copy) in messages {
            if case .unsupported(let format) = copy.image.content {
                Issue.record("the server ignored the preferred compression: \(format)")
            }
        }
    }

    @Test(arguments: ["plain", "tls", "proxy"])
    func wrongPassword(file: String) async throws {
        var info = try TestServer.info(file)
        info.password = "wrong"
        await #expect(throws: SessionError.authenticationFailed) { try await Self.firstImage(info) }
    }

    @Test func wrongAuthority() async throws {
        let error = await #expect(throws: TransportError.self) {
            try await Self.firstImage(TestServer.info("tls-wrong-ca"))
        }
        guard case .untrustedCertificate = error else {
            Issue.record("unexpected error \(String(describing: error))")
            return
        }
    }

    @Test func wrongSubject() async throws {
        var info = try TestServer.info("tls")
        info.hostSubject = "O=MetalSpice Test,CN=someone.else"
        let error = await #expect(throws: TransportError.self) { try await Self.firstImage(info) }
        guard case .untrustedCertificate = error else {
            Issue.record("unexpected error \(String(describing: error))")
            return
        }
    }

    @Test func expiredProxyToken() async throws {
        var info = try TestServer.info("proxy")
        info.host += "x"
        await #expect(throws: TransportError.proxyRefused(status: 401)) { try await Self.firstImage(info) }
    }
}
