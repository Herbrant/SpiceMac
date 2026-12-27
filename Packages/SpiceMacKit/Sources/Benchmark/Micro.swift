import Foundation
import AppKit
import SpiceClient
import SpiceProtocol
import SpiceRenderer

/// Parts of the client that a recording does not show.
enum Micro {
    @MainActor static func measure() throws -> [String: Double] {
        // The first renderer of a process also pays for loading Metal.
        let start = Clock.wall
        let first = try time { _ = try DisplayRenderer { _ in } }
        let passed = Clock.wall - start
        var values = [
            "renderer_first_ms": first * 1000,
            "renderer_next_ms": try best(of: 20) { _ = try DisplayRenderer { _ in } } * 1000,
        ]
        // Another process compiles the shaders: only the time that passes shows it.
        values["renderer_first_wall_ms"] = passed * 1000
        // Messages of a session in pieces as large as those of a socket.
        for (name, size, count) in [("small", 200, 20000), ("large", 4 << 20, 8)] {
            var encoder = MessageFramer(miniHeader: true)
            let stream = (0 ..< count).reduce(into: Data()) { data, _ in
                data.append(encoder.encode(type: 1, body: Data(count: size)))
            }
            let pieces = stride(from: 0, to: stream.count, by: 64 << 10).map {
                Data(stream[$0 ..< min($0 + 64 << 10, stream.count)])
            }
            values["framer_\(name)_ms"] = try best(of: 20) {
                var framer = MessageFramer(miniHeader: true)
                var found = 0
                for piece in pieces {
                    framer.append(piece)
                    while try framer.next() != nil { found += 1 }
                }
                precondition(found == count)
            } * 1000
        }
        try measureClipboard(&values)
        try measureUSB(&values)
        return values
    }

    /// 10 MB of text copied from a side to the other, with a pasteboard that nobody else sees.
    @MainActor private static func measureClipboard(_ values: inout [String: Double]) throws {
        let line = "A line of a log, with some accents: perché, così, più.\n"
        let unix = Data(String(repeating: line, count: (10 << 20) / line.utf8.count).utf8)
        let windows = LineEndings.windows(unix)
        values["text_to_windows_ms"] = best(of: 5) { precondition(LineEndings.windows(unix).count == windows.count) } * 1000
        values["text_to_unix_ms"] = best(of: 5) { precondition(LineEndings.unix(windows).count == unix.count) } * 1000
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let sharing = ClipboardSharing(agent: GuestAgent(), pasteboard: pasteboard)
        values["text_received_ms"] = best(of: 5) {
            sharing.handle(.clipboardOffered([.text]))
            sharing.handle(.clipboardReceived(.text, unix))
        } * 1000
        precondition(pasteboard.data(forType: .string) == unix)
        // As they arrive from the server, 2 kB at a time.
        let message = AgentMessage.clipboard(.text, unix).encoded()
        let pieces = stride(from: 0, to: message.count, by: 2048).map { Data(message[$0 ..< min($0 + 2048, message.count)]) }
        values["agent_received_ms"] = try best(of: 5) {
            var assembler = AgentMessageAssembler(maximumSize: message.count)
            var found = 0
            for piece in pieces {
                assembler.append(piece)
                while try assembler.next(layout: .init()) != nil { found += 1 }
            }
            precondition(found == 1)
        } * 1000
    }

    /// The data of a disk, 64 MB in transfers of 128 kB: all that the client does with it but the
    /// network and the device.
    private static func measureUSB(_ values: inout [String: Double]) throws {
        let size = 128 << 10, count = 512
        let data = Data(repeating: 1, count: size)
        var codec = USBMessageCodec()
        codec.append(codec.hello(version: "guest"))
        _ = try codec.next()
        var framer = MessageFramer(miniHeader: true)
        values["usb_read_ms"] = best(of: 5) {
            for id in 0 ..< count {
                let packet = USBBulkPacket(endpoint: 0x81, length: size)
                let answer = codec.encode(.bulk(packet, .success, transferred: size, data), id: UInt64(id))
                var body = ByteWriter()
                body.write(answer)
                _ = framer.encode(type: 101, body: body.data)
            }
        } * 1000
        // Same layout in both directions, but for the endpoint.
        let written = codec.encode(.bulk(USBBulkPacket(endpoint: 0x02, length: size), .success, transferred: size, data))
        let message = framer.encode(type: 101, body: written)
        let pieces = stride(from: 0, to: message.count, by: 64 << 10).map {
            Data(message[$0 ..< min($0 + 64 << 10, message.count)])
        }
        values["usb_write_ms"] = try best(of: 5) {
            var received = 0
            for _ in 0 ..< count {
                for piece in pieces {
                    framer.append(piece)
                    while let message = try framer.next() {
                        codec.append(message.body)
                        while case .bulk(_, let data)? = try codec.next()?.message { received += data.count }
                    }
                }
            }
            precondition(received == size * count)
        } * 1000
    }

    private static func time(_ work: () throws -> Void) rethrows -> Double {
        let start = Clock.thread
        try work()
        return Clock.thread - start
    }

    private static func best(of count: Int, _ work: () throws -> Void) rethrows -> Double {
        try (0 ..< count).map { _ in try time(work) }.min()!
    }
}
