import Foundation
import SpiceProtocol
import SpiceRenderer
import Synchronization

/// Draws recordings and measures the work.
struct Replay {
    struct Kind {
        var count = 0
        var time = 0.0
        var pixels = 0
        var bytes = 0
    }

    struct Round {
        /// Of the display task: time that passes, and time of the CPU.
        var wall = 0.0
        var cpu = 0.0
        var gpu = 0.0
        var instructions = 0.0
        /// Time that passes for each batch.
        var batches: [Double] = []
        var kinds: [String: Kind] = [:]
    }

    let recording: Recording
    /// What each message is, found before measuring because it takes longer than drawing some of them.
    private let names: [[(name: String, pixels: Int)?]]

    init(recording: Recording) throws {
        self.recording = recording
        names = try recording.batches.map { try $0.map { try DisplayMessage($0).map(describe) } }
    }

    /// How long the client is left alone before measuring the memory of an idle session.
    static let idleTime: Duration = .seconds(3)

    /// Every batch waits for the one before on the GPU, so that memory use is the one of a real session.
    func round(_ renderer: DisplayRenderer) async throws -> Round {
        let (completed, signal) = AsyncStream<Double>.makeStream()
        renderer.batchCompleted = { signal.yield($0) }
        defer { renderer.batchCompleted = nil }
        var iterator = completed.makeAsyncIterator()
        var round = Round()
        let before = Resources.now.instructions
        for index in recording.batches.indices {
            let waits = try draw(index, on: renderer, &round)
            if waits { round.gpu += await iterator.next() ?? 0 }
        }
        round.instructions = Double(Resources.now.instructions - before)
        return round
    }

    /// Returns whether the GPU has something to do.
    private func draw(_ index: Int, on renderer: DisplayRenderer, _ round: inout Round) throws -> Bool {
        let batch = recording.batches[index]
        var times: [Double] = []
        times.reserveCapacity(batch.count + 1)
        let (wall, cpu) = (Clock.wall, Clock.thread)
        times.append(wall)
        for message in batch {
            if let parsed = try DisplayMessage(message) {
                do { try renderer.handle(parsed) } catch is UnplayableVideo {}
            }
            times.append(Clock.wall)
        }
        let hasCommands = renderer.hasCommands
        renderer.flush()
        round.cpu += Clock.thread - cpu
        round.batches.append(Clock.wall - wall)
        round.wall += round.batches.last!
        for (position, message) in batch.enumerated() {
            guard let (name, pixels) = names[index][position] else { continue }
            round.kinds[name, default: Kind()].count += 1
            round.kinds[name]!.time += times[position + 1] - times[position]
            round.kinds[name]!.pixels += pixels
            round.kinds[name]!.bytes += pixels > 0 ? message.body.count : 0
        }
        return hasCommands
    }

    /// Everything about `rounds` replays, by name. Times are in milliseconds and memory in megabytes.
    /// Without `idle` it leaves out what is measured after a pause.
    func measure(rounds count: Int, idle measuresIdle: Bool) async throws -> (values: [String: Double], kinds: [String: Kind]) {
        var rounds: [Round] = []
        var use: DisplayRenderer.MemoryUse?
        var gpuMemory = 0
        var idle = 0.0
        var afterIdle = 0.0
        var ended = 0.0
        var idleUse: DisplayRenderer.MemoryUse?
        for index in 0 ..< count {
            let renderer = try DisplayRenderer { _ in }
            rounds.append(try await round(renderer))
            guard index == count - 1 else { continue }
            use = renderer.memoryUse
            gpuMemory = renderer.device.currentAllocatedSize
            guard measuresIdle else { continue }
            try await Task.sleep(for: Self.idleTime)
            idle = Double(Resources.now.footprint)
            idleUse = renderer.memoryUse
            // The first batches again: the memory given back must not make them slow.
            var again = Round()
            for index in recording.batches.indices.prefix(10) { _ = try draw(index, on: renderer, &again) }
            afterIdle = again.batches.max() ?? 0
            _ = await renderer.snapshot()
            ended = try await Self.footprintAfterEnd(of: renderer)
        }
        let batches = rounds.map(\.batches)
        let megabyte = Double(1 << 20)
        var values = [
            "wall_ms": rounds.map(\.wall).median * 1000,
            "cpu_ms": rounds.map(\.cpu).median * 1000,
            "gpu_ms": rounds.map(\.gpu).median * 1000,
            "instructions_M": rounds.map(\.instructions).median / 1e6,
            "batch_p50_ms": batches.map { $0.percentile(0.5) }.median * 1000,
            "batch_p95_ms": batches.map { $0.percentile(0.95) }.median * 1000,
            "batch_p99_ms": batches.map { $0.percentile(0.99) }.median * 1000,
            "batch_max_ms": batches.map { $0.max() ?? 0 }.median * 1000,
            "footprint_peak_MB": Double(Resources.now.peakFootprint) / megabyte,
            "gpu_memory_MB": Double(gpuMemory) / megabyte,
        ]
        if let use {
            values["images_kept_MB"] = Double(use.kept) / megabyte
            values["images_allocated_MB"] = Double(use.allocated) / megabyte
        }
        if let idleUse {
            values["after_idle_max_ms"] = afterIdle * 1000
            values["footprint_idle_MB"] = idle / megabyte
            values["footprint_ended_MB"] = ended / megabyte
            values["images_idle_MB"] = Double(idleUse.idle) / megabyte
        }
        var kinds: [String: Kind] = [:]
        for (name, kind) in rounds.flatMap(\.kinds) where kind.time < kinds[name]?.time ?? .infinity { kinds[name] = kind }
        return (values, kinds)
    }

    /// When the session has ended, but its last picture is still on screen.
    private static func footprintAfterEnd(of renderer: DisplayRenderer) async throws -> Double {
        renderer.end()
        try await Task.sleep(for: .milliseconds(300))
        defer { withExtendedLifetime(renderer) {} }
        return Double(Resources.now.footprint)
    }

    /// Depends on every pixel of the picture after each batch.
    func hash() async throws -> UInt64 {
        let renderer = try DisplayRenderer { _ in }
        var hash = Self.emptyHash
        var ignored = Round()
        for index in recording.batches.indices where !recording.batches[index].isEmpty {
            _ = try draw(index, on: renderer, &ignored)
            if let picture = await renderer.snapshot() { hash = Self.hash(picture.pixels, after: hash) }
        }
        return hash
    }

    static let emptyHash: UInt64 = 0xCBF2_9CE4_8422_2325

    static func hash(_ pixels: [UInt32], after start: UInt64 = emptyHash) -> UInt64 {
        pixels.withUnsafeBufferPointer { $0.reduce(start) { ($0 ^ UInt64($1)) &* 0x100_0000_01B3 } }
    }
}

private func describe(_ message: DisplayMessage) -> (name: String, pixels: Int) {
    func name(_ image: Image) -> (name: String, pixels: Int) {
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
