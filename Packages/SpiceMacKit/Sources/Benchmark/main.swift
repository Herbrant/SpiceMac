import CoreGraphics
import Foundation
import ImageIO
import SpiceClient
import SpiceProtocol
import SpiceRenderer
import Synchronization

// Measures the client on recorded sessions, always the same, without network and server.

let usage = """
usage: Benchmark record connection.vv output [seconds] [quic|glz|lz|lz4|auto|off] [script]
       Benchmark replay recording [rounds] [json] [quick]
       Benchmark hash recording
       Benchmark synthesize directory
       Benchmark micro [json]
       Benchmark picture recording output.png

A script types in the guest: "wait 5;keys 0x1C;move 40,700;click;text ls -l".
"""

extension ImageCompression {
    init?(name: String) {
        switch name {
        case "quic": self = .quic
        case "glz": self = .glz
        case "lz": self = .lz
        case "lz4": self = .lz4
        case "auto": self = .autoGLZ
        case "off": self = .off
        default: return nil
        }
    }
}

func record(_ connection: String, to output: String, seconds: Double, compression: ImageCompression, script: String) async throws {
    let info = try ConnectionInfo(virtViewerFile: String(contentsOfFile: connection, encoding: .utf8))
    let recording = Mutex(Recording())
    let renderer = try DisplayRenderer { if case .unsupported(let feature) = $0 { print("not supported: \(feature)") } }
    let session = SpiceSession(info: info, display: renderer, compression: compression) { message in
        recording.withLock { $0.append(message) }
    }
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask { try await session.run() }
        group.addTask {
            try await Task.sleep(for: .seconds(1))
            try await play(script, on: session.input)
            try await Task.sleep(for: .seconds(seconds))
        }
        defer { group.cancelAll() }
        try await group.next()
    }
    try recording.withLock { $0 }.write(to: URL(filePath: output))
    if let picture = await renderer.snapshot() {
        // To compare what different compressions draw.
        let hash = Replay.hash(picture.pixels)
        print("\(picture.width)×\(picture.height), picture \(String(hash, radix: 16)), written \(output)")
    }
}

func replay(_ path: String, rounds: Int, json: Bool, quick: Bool) async throws {
    let recording = try Recording(contentsOf: URL(filePath: path))
    let (values, kinds) = try await Replay(recording: recording).measure(rounds: rounds, idle: !quick)
    if json { return try printJSON(values) }
    let messages = recording.batches.joined()
    let size = messages.reduce(0) { $0 + $1.body.count }
    print("\(path): \(messages.count) messages in \(recording.batches.count) batches, \(size / 1024) kB")
    for (name, value) in values.sorted(by: { $0.key < $1.key }) { print("  \(name): \(String(format: "%.3f", value))") }
    for (name, kind) in kinds.sorted(by: { $0.value.time > $1.value.time }) {
        let speed = kind.pixels > 0 ? ", \(Int(Double(kind.pixels) / kind.time / 1e6)) Mpixel/s" : ""
        let ratio = kind.pixels > 0 ? ", \(String(format: "%.2f", Double(kind.bytes) / Double(kind.pixels))) bytes/pixel" : ""
        print("    \(name): \(kind.count) in \(String(format: "%.2f", kind.time * 1000)) ms\(speed)\(ratio)")
    }
}

func printJSON(_ values: [String: Double]) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    print(String(decoding: try encoder.encode(values), as: UTF8.self))
}

/// Writes the recordings of `Synthesis`, and two pictures for `Tests/Reference/build.sh`.
func synthesize(in directory: String) throws {
    let directory = URL(filePath: directory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    for (name, make) in Synthesis.scenarios { try make().write(to: directory.appending(path: "\(name).rec")) }
    for (name, photograph) in [("photograph", true), ("desktop", false)] {
        try Synthesis.picture(photograph: photograph).withUnsafeBytes { Data($0) }
            .write(to: directory.appending(path: "\(name).bgra"))
    }
}

/// Saves what is on screen at the end of a recording.
func picture(_ path: String, to output: String) async throws {
    let renderer = try DisplayRenderer { _ in }
    for batch in try Recording(contentsOf: URL(filePath: path)).batches {
        for message in batch {
            guard let message = try DisplayMessage(message) else { continue }
            do { try renderer.handle(message) } catch is UnplayableVideo {}
        }
        renderer.flush()
    }
    guard let picture = await renderer.snapshot(),
          let context = CGContext(
            data: nil, width: picture.width, height: picture.height, bitsPerComponent: 8, bytesPerRow: picture.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
          let target = CGImageDestinationCreateWithURL(URL(filePath: output) as CFURL, "public.png" as CFString, 1, nil)
    else { return }
    _ = picture.pixels.withUnsafeBytes { memcpy(context.data!, $0.baseAddress!, $0.count) }
    CGImageDestinationAddImage(target, context.makeImage()!, nil)
    CGImageDestinationFinalize(target)
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "record" where arguments.count >= 3:
    guard let compression = ImageCompression(name: arguments.count > 4 ? arguments[4] : "lz") else { fatalError(usage) }
    try await record(
        arguments[1], to: arguments[2], seconds: arguments.count > 3 ? Double(arguments[3]) ?? 10 : 10,
        compression: compression, script: arguments.count > 5 ? arguments[5] : "")
case "replay" where arguments.count >= 2:
    try await replay(
        arguments[1], rounds: arguments.count > 2 ? Int(arguments[2]) ?? 10 : 10, json: arguments.contains("json"),
        quick: arguments.contains("quick"))
case "hash" where arguments.count == 2:
    print(String(try await Replay(recording: Recording(contentsOf: URL(filePath: arguments[1]))).hash(), radix: 16))
case "synthesize" where arguments.count == 2: try synthesize(in: arguments[1])
case "micro":
    let values = try Micro.measure()
    if arguments.last == "json" { try printJSON(values) } else {
        for (name, value) in values.sorted(by: { $0.key < $1.key }) { print("\(name): \(String(format: "%.3f", value))") }
    }
case "picture" where arguments.count == 3: try await picture(arguments[1], to: arguments[2])
default:
    print(usage)
    exit(2)
}
