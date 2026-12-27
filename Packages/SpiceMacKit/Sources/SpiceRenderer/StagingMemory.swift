import Dispatch
import Metal
import SpiceProtocol
import Synchronization

/// Memory shared by CPU and GPU. It goes back to its pool when nothing uses it any more: neither an
/// image, nor the commands on the GPU.
final class MemoryBlock: Sendable {
    /// Metal buffers are thread-safe. The contents are written only before the GPU reads them.
    fileprivate struct Memory: @unchecked Sendable {
        let buffer: any MTLBuffer
    }

    /// Blocks ready to be used again. New memory costs more than decoding a small image.
    fileprivate final class Pool: Sendable {
        /// Idle memory kept for later while the guest is drawing…
        private static let maximumIdleSize = 64 << 20
        /// …and after some seconds without drawing: enough for an image as large as the screen, because
        /// taking new memory for it would delay the first picture by some milliseconds.
        private static let restingSize = 16 << 20
        private static let restingDelay = 2.0

        private struct State {
            var idle: [Int: [Memory]] = [:]
            var size = 0
            /// Idle or not.
            var allocated = 0
            var lastUse = DispatchTime.now()
            var isWatching = false
            /// Nothing will use the memory again.
            var hasEnded = false

            /// Gives back the largest blocks first.
            mutating func trim(to limit: Int) {
                for size in idle.keys.sorted(by: >) {
                    while self.size > limit, idle[size]?.popLast() != nil {
                        self.size -= size
                        allocated -= size
                    }
                    if idle[size]?.isEmpty == true { idle[size] = nil }
                }
            }
        }

        private let state = Mutex(State())

        func take(_ size: Int) -> Memory? {
            state.withLock { state in
                state.lastUse = .now()
                guard let memory = state.idle[size]?.popLast() else { return nil }
                state.size -= size
                return memory
            }
        }

        func give(_ memory: Memory) {
            let size = memory.buffer.length
            let mustWatch = state.withLock { state in
                state.lastUse = .now()
                guard !state.hasEnded, state.size + size <= Self.maximumIdleSize else {
                    state.allocated -= size
                    return false
                }
                state.size += size
                state.idle[size, default: []].append(memory)
                guard state.size > Self.restingSize, !state.isWatching else { return false }
                state.isWatching = true
                return true
            }
            if mustWatch { watch(until: .now() + Self.restingDelay) }
        }

        /// Runs only until the pool rests, so that an idle guest costs nothing.
        private func watch(until time: DispatchTime) {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: time) { [weak self] in
                guard let self else { return }
                let next: DispatchTime? = state.withLock { state in
                    let rest = state.lastUse + Self.restingDelay
                    if rest > .now() { return rest }
                    state.trim(to: Self.restingSize)
                    state.isWatching = false
                    return nil
                }
                if let next { watch(until: next) }
            }
        }

        func end() {
            state.withLock { state in
                state.hasEnded = true
                state.trim(to: 0)
            }
        }

        func created(_ size: Int) { state.withLock { $0.allocated += size } }

        var use: (allocated: Int, idle: Int) { state.withLock { ($0.allocated, $0.size) } }
    }

    private let memory: Memory
    private let pool: Pool

    var buffer: any MTLBuffer { memory.buffer }

    fileprivate init(_ size: Int, _ pool: Pool, _ device: any MTLDevice) throws {
        if let idle = pool.take(size) {
            memory = idle
        } else {
            guard let buffer = device.makeBuffer(length: size, options: .storageModeShared) else {
                throw RendererError.outOfMemory
            }
            memory = Memory(buffer: buffer)
            pool.created(buffer.length)
        }
        self.pool = pool
    }

    deinit { pool.give(memory) }
}

/// The pixels of an image.
struct PixelBuffer {
    let block: MemoryBlock
    let offset: Int
    let layout: PixelLayout

    var width: Int { layout.width }
    var height: Int { layout.height }

    var pixels: UnsafeMutableBufferPointer<UInt32> {
        let start = (block.buffer.contents() + offset).assumingMemoryBound(to: UInt32.self)
        return UnsafeMutableBufferPointer(start: start, count: layout.count)
    }
}

/// One byte for each pixel: how much, or how many times, it is drawn.
struct Coverage {
    let block: MemoryBlock
    let offset: Int
    let width: Int
    let height: Int

    var bytes: UnsafeMutableBufferPointer<UInt8> {
        let start = (block.buffer.contents() + offset).assumingMemoryBound(to: UInt8.self)
        return UnsafeMutableBufferPointer(start: start, count: width * height)
    }
}

/// Memory for the images on their way to the GPU.
final class StagingMemory {
    /// How long an image is needed.
    enum Lifetime {
        /// Until the commands of the batch complete.
        case batch
        /// Until the server has compressed some millions of other pixels.
        case dictionary
        /// Until the server says so, which can be never.
        case cache
    }

    /// Small images share a block with those that last as long, because a single one keeps the whole
    /// block alive.
    private struct Arena {
        let blockSize: Int
        var block: MemoryBlock?
        var position = 0
    }

    private let device: any MTLDevice
    private let pool = MemoryBlock.Pool()
    private var transient = Arena(blockSize: 4 << 20)
    private var dictionary = Arena(blockSize: 1 << 20)
    private var cache = Arena(blockSize: 1 << 20)
    /// What the commands encoded so far read.
    private struct Used: @unchecked Sendable {
        var blocks: [MemoryBlock] = []
        var others: [AnyObject] = []
    }

    private var used = Used()

    init(device: any MTLDevice) {
        self.device = device
    }

    /// Bytes of the blocks, and of those that nothing uses.
    var use: (allocated: Int, idle: Int) { pool.use }

    func allocate(_ layout: PixelLayout, for lifetime: Lifetime = .batch) throws -> PixelBuffer {
        let (block, offset) = try allocate(bytes: layout.count * 4, for: lifetime)
        return PixelBuffer(block: block, offset: offset, layout: layout)
    }

    /// Zeroed memory.
    func allocateCoverage(width: Int, height: Int, for lifetime: Lifetime = .batch) throws -> Coverage {
        let (block, offset) = try allocate(bytes: width * height, for: lifetime)
        let result = Coverage(block: block, offset: offset, width: width, height: height)
        result.bytes.initialize(repeating: 0)
        return result
    }

    private func allocate(bytes: Int, for lifetime: Lifetime) throws -> (MemoryBlock, Int) {
        switch lifetime {
        case .batch: try allocate(bytes, in: &transient)
        case .dictionary: try allocate(bytes, in: &dictionary)
        case .cache: try allocate(bytes, in: &cache)
        }
    }

    private func allocate(_ bytes: Int, in arena: inout Arena) throws -> (MemoryBlock, Int) {
        guard bytes <= arena.blockSize / 8 else {
            // Few sizes, so that a block fits the next image too.
            let step = max(1 << (Int.bitWidth - 1 - bytes.leadingZeroBitCount) / 4, 1 << 14)
            return (try MemoryBlock((bytes + step - 1) / step * step, pool, device), 0)
        }
        if arena.block == nil || arena.position + bytes > arena.blockSize {
            arena.block = try MemoryBlock(arena.blockSize, pool, device)
            arena.position = 0
        }
        defer { arena.position += (bytes + 255) & ~255 }
        return (arena.block!, arena.position)
    }

    /// Gives back all the memory, except for what the GPU is still reading: that follows by itself.
    func end() {
        used = Used()
        for arena in [\StagingMemory.transient, \.dictionary, \.cache] { self[keyPath: arena].block = nil }
        pool.end()
    }

    /// Keeps `block` alive until the commands of this batch complete.
    func use(_ block: MemoryBlock) {
        if used.blocks.last !== block { used.blocks.append(block) }
    }

    /// The same for an object that owns other memory.
    func keep(_ object: AnyObject) { used.others.append(object) }

    /// Ends the batch that `commands` draws.
    func finish(_ commands: any MTLCommandBuffer) {
        guard !used.blocks.isEmpty || !used.others.isEmpty else { return }
        let finished = used
        commands.addCompletedHandler { _ in withExtendedLifetime(finished) {} }
        used = Used()
        transient.block = nil
    }
}
