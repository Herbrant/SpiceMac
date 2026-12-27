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
       Benchmark replay recording [rounds]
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
        let hash = picture.pixels.reduce(0xCBF2_9CE4_8422_2325 as UInt64) { ($0 ^ UInt64($1)) &* 0x100_0000_01B3 }
        print("\(picture.width)×\(picture.height), picture \(String(hash, radix: 16)), written \(output)")
    }
}

func replay(_ path: String, rounds: Int) async throws {
    let recording = try Recording(contentsOf: URL(filePath: path))
    let messages = recording.batches.joined()
    var kinds: [String: Kind] = [:]
    var rows: [Round] = []
    for _ in 0 ..< rounds {
        let (round, details) = try await replay(recording)
        rows.append(round)
        for (name, kind) in details where kind.time < kinds[name]?.time ?? .infinity { kinds[name] = kind }
    }
    let size = messages.reduce(0) { $0 + $1.body.count }
    print("\(path): \(messages.count) messages in \(recording.batches.count) batches, \(size / 1024) kB")
    func line(_ name: String, _ value: (Round) -> Double) {
        let sorted = rows.map(value).sorted()
        print("  \(name) best \(milliseconds(sorted[0])), median \(milliseconds(sorted[sorted.count / 2]))")
    }
    line("display task") { $0.cpu }
    line("GPU") { $0.gpu }
    line("longest batch, display task") { $0.longest }
    for (name, kind) in kinds.sorted(by: { $0.value.time > $1.value.time }) {
        let speed = kind.pixels > 0 ? ", \(Int(Double(kind.pixels) / kind.time / 1e6)) Mpixel/s" : ""
        let ratio = kind.pixels > 0 ? ", \(String(format: "%.2f", Double(kind.bytes) / Double(kind.pixels))) bytes/pixel" : ""
        print("    \(name): \(kind.count) in \(milliseconds(kind.time))\(speed)\(ratio)")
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

func milliseconds(_ seconds: Double) -> String { String(format: "%.2f ms", seconds * 1000) }

struct Round {
    var cpu = 0.0
    var gpu = 0.0
    var longest = 0.0
}

struct Kind {
    var count = 0
    var time = 0.0
    var pixels = 0
    var bytes = 0
}

/// Every batch waits for the one before on the GPU, so that memory use is the one of a real session.
func replay(_ recording: Recording) async throws -> (Round, [String: Kind]) {
    let renderer = try DisplayRenderer { _ in }
    let gpu = Mutex(0.0)
    renderer.batchCompleted = { time in gpu.withLock { $0 += time } }
    var round = Round()
    var kinds: [String: Kind] = [:]
    for batch in recording.batches {
        var total = 0.0
        for message in batch {
            let start = ContinuousClock.now
            guard let parsed = try DisplayMessage(message) else { continue }
            do { try renderer.handle(parsed) } catch is UnplayableVideo {}
            let time = Double((ContinuousClock.now - start).components.attoseconds) / 1e18
            total += time
            let (name, pixels) = describe(parsed)
            kinds[name, default: Kind()].count += 1
            kinds[name]!.time += time
            kinds[name]!.pixels += pixels
            kinds[name]!.bytes += pixels > 0 ? message.body.count : 0
        }
        let start = ContinuousClock.now
        renderer.flush()
        total += Double((ContinuousClock.now - start).components.attoseconds) / 1e18
        round.cpu += total
        round.longest = max(round.longest, total)
    }
    // The queue runs in order: when the picture is ready, the rest is too.
    _ = await renderer.snapshot()
    round.gpu = gpu.withLock { $0 }
    return (round, kinds)
}

func describe(_ message: DisplayMessage) -> (String, Int) {
    func name(_ image: Image) -> (String, Int) {
        let pixels = image.width * image.height
        return switch image.content {
        case .bitmap: ("bitmap", pixels)
        case .quic: ("QUIC", pixels)
        case .lz: ("LZ", pixels)
        case .glz: ("GLZ", pixels)
        case .zlibGLZ: ("zlib GLZ", pixels)
        case .lz4: ("LZ4", pixels)
        case .jpeg: ("JPEG", pixels)
        case .jpegAlpha: ("JPEG with alpha", pixels)
        case .fromCache: ("cached image", 0)
        case .surface: ("surface", 0)
        }
    }
    return switch message {
    case .copy(let copy): name(copy.image)
    case .transparent(_, let image, _, _), .alphaBlend(_, let image, _, _, _): name(image)
    case .streamData: ("video frame", 0)
    default: (String(String(describing: message).prefix { $0.isLetter }), 0)
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "record" where arguments.count >= 3:
    guard let compression = ImageCompression(name: arguments.count > 4 ? arguments[4] : "lz") else { fatalError(usage) }
    try await record(
        arguments[1], to: arguments[2], seconds: arguments.count > 3 ? Double(arguments[3]) ?? 10 : 10,
        compression: compression, script: arguments.count > 5 ? arguments[5] : "")
case "replay" where arguments.count >= 2:
    try await replay(arguments[1], rounds: arguments.count > 2 ? Int(arguments[2]) ?? 10 : 10)
case "picture" where arguments.count == 3: try await picture(arguments[1], to: arguments[2])
default:
    print(usage)
    exit(2)
}
