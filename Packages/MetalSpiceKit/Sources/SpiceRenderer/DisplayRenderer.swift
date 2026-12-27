import CoreGraphics
import Foundation
import Metal
import os
import SpiceProtocol
import Synchronization

public enum RendererError: Error, Sendable {
    case noGPU
    case outOfMemory
}

public enum RendererEvent: Sendable, Equatable {
    /// There is something new to present.
    case frame
    case resized(width: Int, height: Int)
    /// The guest used something that cannot be drawn yet; sent once for each feature.
    case unsupported(String)
}

/// Executes SPICE drawing commands on the GPU and presents the result.
///
/// `handle` and `flush` belong to the task of the display channel. `present`, `snapshot` and
/// `size` can be used from any thread.
public final class DisplayRenderer: DisplaySink, @unchecked Sendable {
    static let pixelFormat = MTLPixelFormat.bgra8Unorm
    private static let surfaceFormat = MTLPixelFormat.r32Uint
    private static let log = Logger(subsystem: "MetalSpice", category: "renderer")

    /// Metal textures can be used from any thread; the order of the commands is what matters.
    private struct Surface: @unchecked Sendable {
        let texture: any MTLTexture
        /// The same memory as normalized colors.
        let view: any MTLTexture

        var bounds: Rect { Rect(x: 0, y: 0, width: texture.width, height: texture.height) }
    }

    /// What is on screen, shared with the threads that present it.
    private struct Front {
        var surface: Surface?
        /// Part of the surface to show.
        var area = Rect(x: 0, y: 0, width: 0, height: 0)
    }

    public let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let pipelines: Pipelines
    private let filters: (nearest: any MTLSamplerState, linear: any MTLSamplerState)
    private let notify: @Sendable (RendererEvent) -> Void
    private let front = Mutex(Front())

    // Confined to the display channel.
    private let staging: StagingMemory
    private var surfaces: [UInt32: Surface] = [:]
    private var primaryID: UInt32?
    private var monitors: [Monitor] = []
    private var images: [UInt64: PixelBuffer] = [:]
    private var palettes: [UInt64: [UInt32]] = [:]
    private var streams: [UInt32: (stream: VideoStream, clip: Clip)] = [:]
    private var commands: (any MTLCommandBuffer)?
    private var encoder: (any MTLComputeCommandEncoder)?
    private var primaryChanged = false
    private var reported: Set<String> = []

    public init(notify: @escaping @Sendable (RendererEvent) -> Void) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw RendererError.noGPU
        }
        func filter(_ mode: MTLSamplerMinMagFilter) throws -> any MTLSamplerState {
            let descriptor = MTLSamplerDescriptor()
            descriptor.minFilter = mode
            descriptor.magFilter = mode
            guard let state = device.makeSamplerState(descriptor: descriptor) else { throw RendererError.noGPU }
            return state
        }
        self.device = device
        self.queue = queue
        self.notify = notify
        pipelines = try Pipelines(device: device)
        filters = (try filter(.nearest), try filter(.linear))
        staging = StagingMemory(device: device)
    }

    deinit {
        // A session can end in the middle of a batch.
        encoder?.endEncoding()
    }

    // MARK: Commands

    public func handle(_ message: DisplayMessage) throws {
        switch message {
        case .surfaceCreate(let id, let width, let height, let primary):
            try createSurface(id, width: width, height: height, primary: primary)
        case .surfaceDestroy(let id):
            surfaces[id] = nil
            // The last picture stays on screen: a new surface usually follows.
            if primaryID == id { primaryID = nil }
        case .reset:
            for id in surfaces.keys { clear(id) }
            palettes = [:]
        case .mark: break

        case .fill(let base, let brush, let operation, let hasMask):
            if hasMask { report("mask") }
            switch brush {
            case .pattern: report("pattern brush")
            case .solid(let color): fill(base, color: color, operation: operation)
            case .none: fill(base, color: 0, operation: operation)
            }
        case .copy(let copy):
            if copy.hasMask { report("mask") }
            guard let image = try resolve(copy.image) else { return }
            draw(
                image, from: copy.source, on: copy.base, mode: copy.operation == .put ? .put : .rop,
                operation: copy.operation, smooth: copy.smooth)
        case .transparent(let base, let image, let source, let key):
            guard let image = try resolve(image) else { return }
            draw(image, from: source, on: base, mode: .key, key: key)
        case .alphaBlend(let base, let image, let source, let alpha, _):
            guard alpha > 0, let image = try resolve(image) else { return }
            draw(image, from: source, on: base, mode: .blend, alpha: alpha)
        case .copyBits(let base, let source):
            try copyBits(base, from: source)

        case .streamCreate(let stream):
            streams[stream.id] = (stream, stream.clip)
            if stream.codec != 1 { report("video codec \(stream.codec)") }
        case .streamClip(let id, let clip): streams[id]?.clip = clip
        case .streamData(let id, let frame, let destination):
            try drawFrame(frame, stream: id, destination: destination)
        case .streamDestroy(let id): streams[id] = nil
        case .streamDestroyAll: streams = [:]

        case .monitors(let list):
            monitors = list
            updateFront()
        case .forgetImages(let ids): for id in ids { images[id] = nil }
        case .forgetAllImages: images = [:]
        case .forgetPalette(let id): palettes[id] = nil
        case .forgetAllPalettes: palettes = [:]
        case .unsupported(let feature): report(feature)
        }
    }

    public func flush() {
        if let commands {
            encoder?.endEncoding()
            staging.recycle(after: commands)
            commands.commit()
            self.commands = nil
            encoder = nil
        }
        if primaryChanged {
            primaryChanged = false
            notify(.frame)
        }
    }

    private func report(_ feature: String) {
        guard reported.insert(feature).inserted else { return }
        Self.log.warning("not supported yet: \(feature, privacy: .public)")
        notify(.unsupported(feature))
    }

    // MARK: Surfaces

    private func createSurface(_ id: UInt32, width: Int, height: Int, primary: Bool) throws {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: Self.surfaceFormat, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite, .pixelFormatView]
        descriptor.storageMode = .private
        guard let texture = device.makeTexture(descriptor: descriptor),
              let view = texture.makeTextureView(pixelFormat: Self.pixelFormat) else {
            throw RendererError.outOfMemory
        }
        surfaces[id] = Surface(texture: texture, view: view)
        clear(id)
        if primary {
            primaryID = id
            monitors = []
            updateFront()
        }
    }

    private func clear(_ id: UInt32) {
        guard let bounds = surfaces[id]?.bounds else { return }
        fill(DrawBase(surfaceID: id, box: bounds), color: 0xFF00_0000, operation: .put)
    }

    private func updateFront() {
        guard let primaryID, let surface = surfaces[primaryID] else { return }
        var area = surface.bounds
        // The surface can be larger than the only monitor.
        if monitors.count == 1, let monitor = monitors.first, monitor.surfaceID == primaryID {
            let visible = monitor.frame.intersection(area)
            if !visible.isEmpty { area = visible }
        }
        let resized = front.withLock { front in
            defer { front = Front(surface: surface, area: area) }
            return front.area.width != area.width || front.area.height != area.height
        }
        primaryChanged = true
        if resized { notify(.resized(width: area.width, height: area.height)) }
    }

    // MARK: Drawing

    /// One encoder for the whole batch: its dispatches run in order, as SPICE requires.
    private func compute() -> (any MTLComputeCommandEncoder)? {
        if encoder == nil {
            commands = queue.makeCommandBuffer()
            encoder = commands?.makeComputeCommandEncoder()
        }
        return encoder
    }

    private func dispatch(_ pipeline: any MTLComputePipelineState, _ size: Rect, on encoder: any MTLComputeCommandEncoder) {
        let width = pipeline.threadExecutionWidth
        encoder.dispatchThreads(
            MTLSize(width: size.width, height: size.height, depth: 1),
            threadsPerThreadgroup: MTLSize(
                width: width, height: pipeline.maxTotalThreadsPerThreadgroup / width, depth: 1))
    }

    private func fill(_ base: DrawBase, color: UInt32, operation: RasterOperation) {
        guard let surface = surfaces[base.surfaceID], let encoder = compute() else { return }
        encoder.setComputePipelineState(pipelines.fill)
        encoder.setTexture(surface.texture, index: 0)
        for rect in base.clip.apply(to: base.box.intersection(surface.bounds)) {
            var parameters = FillParameters(
                origin: [Int32(rect.left), Int32(rect.top)], color: color, operation: UInt32(operation.rawValue))
            encoder.setBytes(&parameters, length: MemoryLayout<FillParameters>.stride, index: 0)
            dispatch(pipelines.fill, rect, on: encoder)
        }
        if base.surfaceID == primaryID { primaryChanged = true }
    }

    private func draw(
        _ image: PixelBuffer, from source: Rect, on base: DrawBase, mode: CopyMode,
        operation: RasterOperation = .put, key: UInt32 = 0, alpha: UInt8 = 255, smooth: Bool = false
    ) {
        guard let surface = surfaces[base.surfaceID], !source.isEmpty, !base.box.isEmpty,
              let encoder = compute() else { return }
        let box = base.box
        let pipeline = pipelines.copy(mode, scaled: source.width != box.width || source.height != box.height)
        var parameters = CopyParameters(
            origin: .zero, boxOrigin: vector(box.left, box.top), boxSize: vector(box.width, box.height),
            sourceOrigin: vector(source.left, source.top), sourceSize: vector(source.width, source.height),
            imageSize: vector(image.width, image.height), operation: UInt32(operation.rawValue), key: key,
            alpha: UInt32(alpha), smooth: smooth ? 1 : 0)
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(surface.texture, index: 0)
        encoder.setBuffer(image.buffer, offset: image.offset, index: 0)
        for rect in base.clip.apply(to: box.intersection(surface.bounds)) {
            parameters.origin = vector(rect.left, rect.top)
            encoder.setBytes(&parameters, length: MemoryLayout<CopyParameters>.stride, index: 1)
            dispatch(pipeline, rect, on: encoder)
        }
        if base.surfaceID == primaryID { primaryChanged = true }
    }

    private func vector(_ x: Int, _ y: Int) -> SIMD2<Int32> {
        SIMD2(Int32(clamping: x), Int32(clamping: y))
    }

    /// Reads back a part of a surface, on the GPU, after the commands encoded so far.
    private func capture(_ rect: Rect, of surface: Surface) throws -> PixelBuffer? {
        guard !rect.isEmpty, let encoder = compute() else { return nil }
        let result = try staging.allocate(width: rect.width, height: rect.height)
        var parameters = SIMD4<Int32>(Int32(rect.left), Int32(rect.top), Int32(rect.width), Int32(rect.height))
        encoder.setComputePipelineState(pipelines.capture)
        encoder.setTexture(surface.texture, index: 0)
        encoder.setBuffer(result.buffer, offset: result.offset, index: 0)
        encoder.setBytes(&parameters, length: MemoryLayout<SIMD4<Int32>>.stride, index: 1)
        dispatch(pipelines.capture, rect, on: encoder)
        return result
    }

    /// Source and destination can overlap, as when scrolling, hence the intermediate copy.
    private func copyBits(_ base: DrawBase, from source: Point) throws {
        guard let surface = surfaces[base.surfaceID] else { return }
        let (dx, dy) = (base.box.left - source.x, base.box.top - source.y)
        let visible = Rect(x: source.x, y: source.y, width: base.box.width, height: base.box.height)
            .intersection(surface.bounds)
        guard let image = try capture(visible, of: surface) else { return }
        let target = Rect(x: visible.left + dx, y: visible.top + dy, width: visible.width, height: visible.height)
        draw(
            image, from: Rect(x: 0, y: 0, width: visible.width, height: visible.height),
            on: DrawBase(surfaceID: base.surfaceID, box: target, clip: base.clip), mode: .put)
    }

    // MARK: Images

    /// The pixels of an image, or nil when it cannot be drawn.
    private func resolve(_ image: Image) throws -> PixelBuffer? {
        func allocate() throws -> PixelBuffer {
            image.cache
                ? try staging.allocatePersistent(width: image.width, height: image.height)
                : try staging.allocate(width: image.width, height: image.height)
        }
        let result: PixelBuffer
        switch image.content {
        case .fromCache:
            guard let cached = images[image.id] else {
                report("missing cached image")
                return nil
            }
            return cached
        case .unsupported(let format):
            report("\(format) images")
            return nil
        case .surface(let id):
            guard let surface = surfaces[id] else { return nil }
            return try capture(surface.bounds, of: surface)
        case .bitmap(let bitmap):
            guard bitmap.width == image.width, bitmap.height == image.height else {
                throw MalformedData("bitmap size differs from its image")
            }
            result = try allocate()
            try BitmapDecoder.decode(bitmap, palette: palette(bitmap.palette), into: result.pixels)
        case .lz(let data, let reference):
            result = try allocate()
            try LZDecoder.decode(
                data, palette: palette(reference), width: image.width, height: image.height, into: result.pixels)
        case .jpeg(let data):
            result = try allocate()
            try JPEGDecoder.draw(JPEGDecoder.image(data), into: result)
        case .jpegAlpha(let jpeg, let alpha):
            result = try allocate()
            try JPEGDecoder.draw(JPEGDecoder.image(jpeg), into: result)
            try LZDecoder.decodeAlpha(alpha, width: image.width, height: image.height, into: result.pixels)
        }
        if image.cache { images[image.id] = result }
        return result
    }

    private func palette(_ reference: PaletteReference) -> [UInt32]? {
        switch reference {
        case .none: return nil
        case .cached(let id): return palettes[id]
        case .inline(let palette, let cache):
            if cache { palettes[palette.id] = palette.colors }
            return palette.colors
        }
    }

    private func drawFrame(_ frame: Data, stream id: UInt32, destination: Rect?) throws {
        guard let (stream, clip) = streams[id], stream.codec == 1 else { return }
        let decoded = try JPEGDecoder.image(frame)
        let image = try staging.allocate(width: decoded.width, height: decoded.height)
        try JPEGDecoder.draw(decoded, into: image, flipped: !stream.topDown)
        draw(
            image, from: Rect(x: 0, y: 0, width: image.width, height: image.height),
            on: DrawBase(surfaceID: stream.surfaceID, box: destination ?? stream.destination, clip: clip),
            mode: .put, smooth: true)
    }

    // MARK: Presentation

    /// Size of the visible picture in guest pixels, or nil before the first one.
    public var size: (width: Int, height: Int)? {
        front.withLock { $0.surface == nil ? nil : ($0.area.width, $0.area.height) }
    }

    /// Draws the picture on `target`, inside `viewport` and black around it. Returns the commands,
    /// not committed yet.
    public func present(on target: any MTLTexture, viewport: CGRect) -> (any MTLCommandBuffer)? {
        let (surface, area) = front.withLock { ($0.surface, $0.area) }
        guard let view = surface?.view, let commands = queue.makeCommandBuffer() else { return nil }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        // Whole multiples, as on a Retina display, stay sharp.
        let exact = Int(viewport.width) % area.width == 0 && Int(viewport.height) % area.height == 0
        var visible = SIMD4<Float>(
            Float(area.left) / Float(view.width), Float(area.top) / Float(view.height),
            Float(area.width) / Float(view.width), Float(area.height) / Float(view.height))
        encoder.setRenderPipelineState(pipelines.present)
        encoder.setViewport(MTLViewport(
            originX: viewport.minX, originY: viewport.minY, width: viewport.width, height: viewport.height,
            znear: 0, zfar: 1))
        encoder.setVertexBytes(&visible, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        encoder.setFragmentTexture(view, index: 0)
        encoder.setFragmentSamplerState(exact ? filters.nearest : filters.linear, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        return commands
    }

    /// The visible picture as opaque BGRA pixels.
    public func snapshot() async -> (width: Int, height: Int, pixels: [UInt32])? {
        guard let size else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: Self.pixelFormat, width: size.width, height: size.height, mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor),
              let commands = present(
                on: texture, viewport: CGRect(x: 0, y: 0, width: size.width, height: size.height)) else { return nil }
        await withCheckedContinuation { continuation in
            commands.addCompletedHandler { _ in continuation.resume() }
            commands.commit()
        }
        var pixels = [UInt32](repeating: 0, count: size.width * size.height)
        texture.getBytes(
            &pixels, bytesPerRow: size.width * 4,
            from: MTLRegionMake2D(0, 0, size.width, size.height), mipmapLevel: 0)
        return (size.width, size.height, pixels)
    }
}
