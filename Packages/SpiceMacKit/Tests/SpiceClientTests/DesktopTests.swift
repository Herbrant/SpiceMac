import AppKit
import Foundation
import SpiceProtocol
import SpiceRenderer
import SpiceTransport
import Synchronization
import Testing
@testable import SpiceClient

extension TestServer {
    static var hasDesktop: Bool {
        FileManager.default.fileExists(atPath: directory.appending(path: "desktop.vv").path)
    }

    /// Runs a command in the guest of `TestServer/run.sh desktop` and returns what it prints.
    static func shell(_ command: String) async throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/nc")
        process.arguments = ["127.0.0.1", "5941"]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        defer { process.terminate() }
        try input.fileHandleForWriting.write(contentsOf: Data((command + "\n").utf8))
        var lines: [String] = []
        for try await line in output.fileHandleForReading.bytes.lines {
            if line == "." { break }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }
}

/// Needs `TestServer/run.sh desktop`, a guest with X11 and spice-vdagent.
@Suite(.enabled(if: TestServer.hasDesktop, "TestServer/run.sh desktop is not running"), .timeLimit(.minutes(1)), .serialized)
struct DesktopTests {
    /// A session with the renderer, and what the agent said until now.
    final class Client: Sendable {
        let renderer: DisplayRenderer
        let session: SpiceSession
        let events = Mutex<[GuestAgent.Event]>([])
        private let tasks = Mutex<[Task<Void, any Error>]>([])

        init(_ info: ConnectionInfo) async throws {
            renderer = try DisplayRenderer { _ in }
            session = SpiceSession(info: info, display: renderer)
            let session = session
            let run = Task { try await session.run() }
            let listen = Task<Void, any Error> { [weak self] in
                for await case .agent(let event) in session.events { self?.events.withLock { $0.append(event) } }
            }
            tasks.withLock { $0 = [run, listen] }
            _ = try await waitFor("the agent") { if case .started = $0 { true } else { nil } }
        }

        deinit { tasks.withLock { $0.forEach { $0.cancel() } } }

        /// The first event that `match` accepts, after removing it and those before.
        func waitFor<T>(_ what: String, _ match: (GuestAgent.Event) -> T?) async throws -> T {
            for _ in 0 ..< 200 {
                let found: T? = events.withLock { events in
                    for (index, event) in events.enumerated() {
                        if let result = match(event) {
                            events.removeFirst(index + 1)
                            return result
                        }
                    }
                    return nil
                }
                if let found { return found }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw MalformedData("no answer: \(what)")
        }

        /// Asks for monitors side by side. Where they are on the surface is up to the guest.
        func show(_ sizes: [CGSize]) async throws {
            var x = 0
            session.agent.setMonitors(sizes.map { size in
                defer { x += Int(size.width) }
                return Rect(x: x, y: 0, width: Int(size.width), height: Int(size.height))
            })
            func matches() -> Bool {
                let screens = renderer.screens
                return screens.count == sizes.count && sizes.enumerated().allSatisfy { index, size in
                    screens[UInt32(index)].map { CGSize(width: $0.width, height: $0.height) } == size
                }
            }
            for _ in 0 ..< 200 where !matches() { try await Task.sleep(for: .milliseconds(50)) }
            #expect(matches(), "\(renderer.screens)")
        }
    }

    @Test func resolutionFollowsTheRequest() async throws {
        let client = try await Client(TestServer.info("desktop"))
        for (width, height) in [(1000, 700), (1280, 801)] {
            try await client.show([CGSize(width: width, height: height)])
            #expect(try await TestServer.shell("xrandr").contains("current \(width) x \(height)"))
        }
    }

    /// A SPICE server crashes if its display channel closes while it starts.
    @Test func leavesAtOnce() async throws {
        for _ in 0 ..< 40 {
            let session = SpiceSession(info: try TestServer.info("desktop"), display: try DisplayRenderer { _ in })
            let run = Task { try await session.run() }
            for await case .connected in session.events { break }
            try await Task.sleep(for: .milliseconds(.random(in: 0 ... 20)))
            run.cancel()
            _ = await run.result
        }
        _ = try await Client(TestServer.info("desktop"))
    }

    /// The same, before the channels are open. The delays cover the whole connection.
    @Test(arguments: [false, true]) func leavesWhileConnecting(throughSSH: Bool) async throws {
        let info = try throughSSH ? Self.throughSSH("desktop") : TestServer.info("desktop")
        let clock = ContinuousClock()
        let start = clock.now
        let first = SpiceSession(info: info, display: ServerTests.Recorder())
        let run = Task { try await first.run() }
        for await event in first.events { if case .connected = event { break } }
        let duration = clock.now - start
        run.cancel()
        _ = await run.result
        for step in 0 ..< 20 {
            let session = SpiceSession(info: info, display: ServerTests.Recorder())
            let run = Task { try await session.run() }
            try await Task.sleep(for: duration * step / 20)
            run.cancel()
            _ = await run.result
        }
        _ = try await Client(info)
    }

    @Test func severalMonitors() async throws {
        let client = try await Client(TestServer.info("desktop"))
        try await client.show([CGSize(width: 800, height: 600), CGSize(width: 1024, height: 700)])
        try await client.show([CGSize(width: 800, height: 600)])
    }

    @Test func clipboardFromTheGuest() async throws {
        let client = try await Client(TestServer.info("desktop"))
        _ = try await TestServer.shell("printf 'dal guest: però\\nfine' | xclip -selection clipboard")
        let formats = try await client.waitFor("offer") { if case .clipboardOffered(let list) = $0 { list } else { nil } }
        #expect(formats.contains(.text))
        client.session.agent.requestClipboard(.text)
        let text = try await client.waitFor("data") { if case .clipboardReceived(.text, let data) = $0 { data } else { nil } }
        #expect(String(decoding: text, as: UTF8.self) == "dal guest: però\nfine")
    }

    /// Enough to use up what the server accepts at once.
    @Test func clipboardFromTheMac() async throws {
        let client = try await Client(TestServer.info("desktop"))
        let text = String(repeating: "riga di prova €\n", count: 20_000)
        client.session.agent.offerClipboard([.text])
        async let sum = TestServer.shell("sleep 1; xclip -selection clipboard -o | md5sum; xclip -selection clipboard -o | wc -c")
        let format = try await client.waitFor("request") { if case .clipboardRequested(let format) = $0 { format } else { nil } }
        #expect(format == .text)
        client.session.agent.sendClipboard(.text, Data(text.utf8))
        // The second read asks again.
        _ = try await client.waitFor("request") { if case .clipboardRequested(let format) = $0 { format } else { nil } }
        client.session.agent.sendClipboard(.text, Data(text.utf8))
        #expect(try await sum.contains("\(text.utf8.count)"))
    }

    /// Both sides take the clipboard in turn: the counter of the grabs must stay the same on both.
    @Test func clipboardInTurns() async throws {
        let client = try await Client(TestServer.info("desktop"))
        for turn in 0 ..< 3 {
            client.session.agent.offerClipboard([.text])
            try await Task.sleep(for: .milliseconds(300))
            _ = try await TestServer.shell("printf turn\(turn) | xclip -selection clipboard")
            _ = try await client.waitFor("offer") { if case .clipboardOffered = $0 { true } else { nil } }
            client.session.agent.requestClipboard(.text)
            let text = try await client.waitFor("data") { if case .clipboardReceived(_, let data) = $0 { data } else { nil } }
            #expect(String(decoding: text, as: UTF8.self) == "turn\(turn)")
        }
    }

    /// The whole way, with a clipboard of its own instead of the one of who runs the tests.
    @MainActor @Test func sharesTheClipboard() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let session = SpiceSession(info: try TestServer.info("desktop"), display: ServerTests.Recorder())
        let sharing = ClipboardSharing(agent: session.agent, pasteboard: pasteboard)
        let run = Task { try await session.run() }
        let (started, start) = AsyncStream<Void>.makeStream()
        let listen = Task {
            for await case .agent(let event) in session.events {
                sharing.handle(event)
                if case .started = event { start.yield() }
            }
        }
        defer { run.cancel(); listen.cancel() }
        for await _ in started { break }

        func copyInTheGuest(_ command: String, _ type: NSPasteboard.PasteboardType) async throws -> Data? {
            let count = pasteboard.changeCount
            _ = try await TestServer.shell(command)
            for _ in 0 ..< 40 where pasteboard.changeCount == count { try await Task.sleep(for: .milliseconds(50)) }
            return pasteboard.data(forType: type)
        }
        func pasteInTheGuest(_ type: String) async throws -> String {
            try await Task.sleep(for: .milliseconds(200))
            return try await TestServer.shell("xclip -selection clipboard -t \(type) -o 2>&1 | base64 -w 0")
        }

        pasteboard.clearContents()
        pasteboard.setString("dal Mac: è\ncosì", forType: .string)
        sharing.offer()
        #expect(try await pasteInTheGuest("UTF8_STRING") == Data("dal Mac: è\ncosì".utf8).base64EncodedString())

        #expect(try await copyInTheGuest("printf 'dal guest' | xclip -selection clipboard", .string) == Data("dal guest".utf8))
        // What comes from the guest does not go back to it.
        sharing.offer()
        #expect(try await TestServer.shell("xclip -selection clipboard -o") == "dal guest")

        // While the user is elsewhere the guest gets nothing, and it can ask again later.
        var isActive = false
        sharing.canAnswer = { isActive }
        pasteboard.clearContents()
        pasteboard.setString("password", forType: .string)
        sharing.offer()
        #expect(try await !pasteInTheGuest("UTF8_STRING").contains(Data("password".utf8).base64EncodedString()))
        isActive = true
        sharing.offer()
        #expect(try await pasteInTheGuest("UTF8_STRING") == Data("password".utf8).base64EncodedString())

        // Images: macOS offers TIFF, the guest wants PNG.
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 30, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        pasteboard.clearContents()
        pasteboard.setData(bitmap.tiffRepresentation, forType: .tiff)
        sharing.offer()
        let png = try #require(Data(base64Encoded: try await pasteInTheGuest("image/png")))
        #expect(NSBitmapImageRep(data: png)?.pixelsWide == 40)
        let command = "echo \(png.base64EncodedString()) | base64 -d | xclip -selection clipboard -t image/png"
        #expect(try await copyInTheGuest(command, .png) == png)

        // Turned off, nothing passes.
        sharing.isEnabled = false
        #expect(try await copyInTheGuest("printf secret | xclip -selection clipboard", .string) == nil)
        pasteboard.clearContents()
        pasteboard.setString("also secret", forType: .string)
        sharing.offer()
        #expect(try await TestServer.shell("xclip -selection clipboard -o") == "secret")
    }

    @Test func pointerOnTheSecondMonitor() async throws {
        let client = try await Client(TestServer.info("desktop"))
        try await client.show([CGSize(width: 800, height: 600), CGSize(width: 800, height: 600)])
        // The agent replaces its pointing device: what arrives in the meantime is lost, and the new one
        // hears only of the coordinate that changes.
        var position = ""
        for _ in 0 ..< 10 where !position.contains("x:1200 y:300") {
            client.session.input.move(to: Point(x: 100, y: 100), display: 1)
            try await Task.sleep(for: .milliseconds(50))
            client.session.input.move(to: Point(x: 400, y: 300), display: 1)
            position = try await TestServer.shell("sleep 0.2; xdotool getmouselocation")
        }
        #expect(position.contains("x:1200 y:300"), "\(position)")
    }

    // MARK: SSH

    static func throughSSH(_ file: String, key: String = "key", hosts: String = "known_hosts") throws -> ConnectionInfo {
        var info = try TestServer.info(file)
        let directory = TestServer.directory.appending(path: "ssh").path
        info.sshServer = "root@127.0.0.1"
        info.sshOptions = [
            "-F", "none", "-p", "5942", "-i", "\(directory)/\(key)", "-o", "IdentitiesOnly=yes", "-o", "IdentityAgent=none",
            "-o", "UserKnownHostsFile=\(directory)/\(hosts)", "-o", "GlobalKnownHostsFile=none",
        ]
        return info
    }

    /// The port with TLS can be reached only through SSH.
    @Test(arguments: ["desktop", "desktop-tls"])
    func tunnel(file: String) async throws {
        let client = try await Client(Self.throughSSH(file))
        try await client.show([CGSize(width: 1024, height: 768)])
    }

    @Test func tunnelErrors() async throws {
        func error(_ change: (inout ConnectionInfo) -> Void = { _ in }, key: String = "key", hosts: String = "known_hosts") async throws -> TransportError? {
            var info = try Self.throughSSH("desktop", key: key, hosts: hosts)
            change(&info)
            let session = SpiceSession(info: info, display: ServerTests.Recorder())
            return await #expect(throws: TransportError.self) { try await session.run() }
        }
        #expect(try await error(key: "missing") == .ssh(.accessDenied))
        #expect(try await error(hosts: "missing") == .ssh(.unknownHost))
        #expect(try await error { $0.port = 1 } == .unreachable("connect failed: Connection refused"))
    }

    @Test func tunnelClosesWithTheSession() async throws {
        func count() throws -> Int {
            try FileManager.default.contentsOfDirectory(atPath: NSTemporaryDirectory()).count { $0.hasPrefix("ms-") }
        }
        let before = try count()
        let session = SpiceSession(info: try Self.throughSSH("desktop"), display: ServerTests.Recorder())
        let run = Task { try await session.run() }
        for await event in session.events { if case .connected = event { break } }
        #expect(try count() == before + 1)
        run.cancel()
        _ = await run.result
        #expect(try count() == before)
    }
}
