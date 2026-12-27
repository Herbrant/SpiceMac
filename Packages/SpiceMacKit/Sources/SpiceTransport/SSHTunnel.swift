import Foundation
import SpiceProtocol
import Synchronization

/// Reaches a server through SSH, with the keys and the configuration of the user: the job is done by
/// the `ssh` of macOS. The local ends are sockets in a private directory, not ports that any program
/// on this Mac could use.
public final class SSHTunnel: Sendable {
    private static let timeout: Duration = .seconds(30)
    /// Checks how long the sockets take to appear, which is after the login.
    private static let interval: Duration = .milliseconds(50)

    /// `info`, going through the tunnel.
    public let info: ConnectionInfo
    private let directory: URL
    private let process: Process
    private let messages: Messages

    /// The last things that `ssh` said.
    private final class Messages: Sendable {
        private let text = Mutex("")

        func append(_ data: Data) {
            text.withLock { $0 = String(($0 + String(decoding: data, as: UTF8.self)).suffix(4096)) }
        }

        var error: SSHError { SSHTunnel.error(from: text.withLock { $0 }) }
        var refusal: String? { SSHTunnel.refusal(in: text.withLock { $0 }) }
    }

    /// Opens the tunnel that `info` asks for, or returns nil when it asks for none.
    public static func open(for info: ConnectionInfo) async throws -> SSHTunnel? {
        guard let server = info.sshServer else { return nil }
        let tunnel = try SSHTunnel(info, server: server)
        // The tunnel closes when nobody has it, so this covers errors and cancellation.
        try await tunnel.waitUntilReady()
        return tunnel
    }

    private init(_ info: ConnectionInfo, server: String) throws {
        // Short, because the path of a socket cannot exceed 103 bytes.
        directory = FileManager.default.temporaryDirectory
            .appending(path: "ms-\(String(UInt64.random(in: 0 ... .max), radix: 36))")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var info = info
        for port in Set([info.port, info.tlsPort].compactMap(\.self)) {
            info.tunnel[port] = directory.appending(path: "\(port)").path(percentEncoded: false)
        }
        self.info = info

        let messages = Messages()
        self.messages = messages
        process = Process()
        process.executableURL = URL(filePath: "/usr/bin/ssh")
        process.arguments = info.sshOptions + Self.arguments(server: server, host: info.host, sockets: info.tunnel)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { messages.append(data) }
        }
        do {
            try process.run()
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw TransportError.ssh(.failed(error.localizedDescription))
        }
    }

    deinit { close() }

    public func close() {
        if process.isRunning { process.terminate() }
        try? FileManager.default.removeItem(at: directory)
    }

    /// Why the SSH server could not reach the address, if it said so. For the connection it looks as
    /// if the other side had closed it.
    public var refusal: String? { messages.refusal }

    private func waitUntilReady() async throws {
        let deadline = ContinuousClock.now + Self.timeout
        while !info.tunnel.values.allSatisfy(FileManager.default.fileExists(atPath:)) {
            guard process.isRunning else {
                // The last words can arrive after the end.
                try await Task.sleep(for: Self.interval)
                throw TransportError.ssh(messages.error)
            }
            guard ContinuousClock.now < deadline else { throw TransportError.timedOut }
            try await Task.sleep(for: Self.interval)
        }
    }

    // MARK: Talking to ssh

    static func arguments(server: String, host: String, sockets: [UInt16: String]) -> [String] {
        var arguments = [
            "-N", "-T",
            // There is no terminal to ask for a password in.
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=15", "-o", "ServerAliveInterval=15",
            // The tunnel must live and die with this process, whatever the configuration says.
            "-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "ForkAfterAuthentication=no",
            "-o", "RemoteCommand=none", "-o", "PermitLocalCommand=no", "-o", "StreamLocalBindMask=0177",
        ]
        let address = host.contains(":") ? "[\(host)]" : host
        for (port, path) in sockets.sorted(by: { $0.key < $1.key }) {
            arguments += ["-L", "\(path):\(address):\(port)"]
        }
        // What follows is never an option, even if it starts with a dash.
        return arguments + ["--", server]
    }

    static func error(from messages: String) -> SSHError {
        if messages.contains("Host key verification failed") { return .unknownHost }
        if messages.contains("Permission denied (") || messages.contains("Too many authentication failures") {
            return .accessDenied
        }
        let lines = messages.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        return .failed(lines.last { !$0.isEmpty } ?? "ssh")
    }

    static func refusal(in messages: String) -> String? {
        let marker = "open failed: "
        return messages.split(whereSeparator: \.isNewline).last { $0.contains(marker) }
            .map { String($0[$0.range(of: marker)!.upperBound...]) }
    }
}
