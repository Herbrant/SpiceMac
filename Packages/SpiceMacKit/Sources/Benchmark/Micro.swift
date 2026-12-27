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
