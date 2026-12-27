import Metal
import Synchronization

/// A piece of memory shared by CPU and GPU, holding pixels without padding between the rows.
struct PixelBuffer {
    let buffer: any MTLBuffer
    let offset: Int
    let width: Int
    let height: Int

    var pixels: UnsafeMutableBufferPointer<UInt32> {
        let start = (buffer.contents() + offset).assumingMemoryBound(to: UInt32.self)
        return UnsafeMutableBufferPointer(start: start, count: width * height)
    }
}

/// Decoded images on their way to the GPU. Blocks are reused once the GPU is done with them, so
/// drawing does not allocate memory at regime.
final class StagingMemory {
    private static let blockSize = 4 << 20
    /// Idle memory kept for later.
    private static let maximumIdleBlocks = 8

    /// Metal buffers are thread-safe; their contents are touched only between `allocate` and
    /// `recycle`.
    private struct Block: @unchecked Sendable {
        let buffer: any MTLBuffer
    }

    private final class Pool: Sendable {
        let idle = Mutex<[Block]>([])
    }

    private let device: any MTLDevice
    private let pool = Pool()
    private var used: [Block] = []
    private var current: Block?
    private var position = 0

    init(device: any MTLDevice) {
        self.device = device
    }

    func allocate(width: Int, height: Int) throws -> PixelBuffer {
        let size = width * height * 4
        if size > Self.blockSize / 2 {
            return PixelBuffer(buffer: try makeBuffer(size), offset: 0, width: width, height: height)
        }
        if current == nil || position + size > Self.blockSize {
            let block = try pool.idle.withLock { $0.popLast() } ?? Block(buffer: makeBuffer(Self.blockSize))
            used.append(block)
            current = block
            position = 0
        }
        defer { position += (size + 255) & ~255 }
        return PixelBuffer(buffer: current!.buffer, offset: position, width: width, height: height)
    }

    /// Memory that outlives the current command buffer.
    func allocatePersistent(width: Int, height: Int) throws -> PixelBuffer {
        PixelBuffer(buffer: try makeBuffer(width * height * 4), offset: 0, width: width, height: height)
    }

    /// Gives back the blocks used so far when `commands` completes.
    func recycle(after commands: any MTLCommandBuffer) {
        guard !used.isEmpty else { return }
        let blocks = used
        let pool = pool
        commands.addCompletedHandler { _ in
            pool.idle.withLock { idle in
                idle.append(contentsOf: blocks.prefix(max(0, Self.maximumIdleBlocks - idle.count)))
            }
        }
        used = []
        current = nil
        position = 0
    }

    private func makeBuffer(_ size: Int) throws -> any MTLBuffer {
        guard let buffer = device.makeBuffer(length: size, options: .storageModeShared) else {
            throw RendererError.outOfMemory
        }
        return buffer
    }
}
