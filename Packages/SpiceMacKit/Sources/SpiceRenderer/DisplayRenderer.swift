import CoreGraphics
import CoreVideo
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
    /// The monitors of the guest that this display shows, by identifier.
    case screens([UInt32: Rect])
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
    private static let log = Logger(subsystem: "SpiceMac", category: "renderer")
    private static let signposter = OSSignposter(subsystem: "SpiceMac", category: "renderer")

    /// Pixels of all the surfaces together: 1 GB of memory.
    private static let maximumSurfacePixels = 1 << 28

    /// Metal textures can be used from any thread; the order of the commands is what matters.
    private struct Surface: @unchecked Sendable {
        let texture: any MTLTexture
        /// The same memory as normalized colors.
        let view: any MTLTexture

        var bounds: Rect { Rect(x: 0, y: 0, width: texture.width, height: texture.height) }
    }

    private struct Video {
        let stream: VideoStream
        var clip: Clip
        /// Nil when it cannot be played.
        var decoder: VideoDecoder?
    }

    /// What is on screen, shared with the threads that present it.
    private struct Front {
        var surface: Surface?
        /// The part of the surface that each monitor shows.
        var screens: [UInt32: Rect] = [:]
    }

    public let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let pipelines: Pipelines
    private let filters: (nearest: any MTLSamplerState, linear: any MTLSamplerState)
    private let notify: @Sendable (RendererEvent) -> Void
    private let front = Mutex(Front())
    /// Called with the time in seconds that the GPU spent on each batch, to measure it.
    package var batchCompleted: (@Sendable (Double) -> Void)?
    /// Whether the next `flush` has commands for the GPU. For the display channel only.
    package var hasCommands: Bool { commands != nil }

    /// Bytes of the memory for images. For the display channel only.
    package struct MemoryUse: Sendable {
        /// Of the images that the server can use again.
        package let kept: Int
        /// Of all the blocks, with those that wait to be used again.
        package let allocated: Int
        package let idle: Int
    }

    package var memoryUse: MemoryUse {
        let blocks = staging.use
        return MemoryUse(kept: images.keptBytes, allocated: blocks.allocated, idle: blocks.idle)
    }

    // Confined to the display channel.
    private let staging: StagingMemory
    private let images: ImageStore
    private let videoTextures: CVMetalTextureCache
    /// Bound where a command has no image, because the shader names it anyway.
    private let nothing: any MTLBuffer
    private var surfaces: [UInt32: Surface] = [:]
    private var primaryID: UInt32?
    private var monitors: [Monitor] = []
    private var streams: [UInt32: Video] = [:]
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
        images = ImageStore(staging: staging)
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        guard let cache, let nothing = device.makeBuffer(length: 16, options: .storageModeShared) else {
            throw RendererError.outOfMemory
        }
        videoTextures = cache
        self.nothing = nothing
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
            images.forgetAllPalettes()
        case .mark: break

        case .fill(let base, let brush, let operation, let mask):
            guard let paint = try resolve(brush), let extent = try resolve(mask, base) else { return }
            draw(Drawing(paint: paint, extent: extent, operation: operation), on: base)
        case .copy(let copy):
            // The images first, always in this order: decoding one can need the ones before.
            let image = try resolve(copy.image, copy.source)
            guard let paint = try resolve(copy.brush), let extent = try resolve(copy.mask, copy.base),
                  let (image, source) = image else { return }
            if copy.operation.usesBrush || !extent.isEverywhere {
                draw(
                    Drawing(
                        image: (image, source), smooth: copy.smooth, paint: paint, extent: extent,
                        operation: copy.operation),
                    on: copy.base)
            } else {
                draw(
                    image, from: source, on: copy.base, mode: copy.operation == .source ? .put : .rop,
                    operation: copy.operation, smooth: copy.smooth)
            }
        case .transparent(let base, let image, let source, let key):
            guard let (pixels, source) = try resolve(image, source) else { return }
            draw(pixels, from: source, on: base, mode: .key, key: key)
        case .alphaBlend(let base, let image, let source, let alpha, let surfaceHasAlpha):
            guard let (pixels, source) = try resolve(image, source), alpha > 0 else { return }
            // A surface has something in place of the alpha even when it means nothing.
            let opaque = if case .surface = image.content { !surfaceHasAlpha } else { false }
            draw(pixels, from: source, on: base, mode: .blend, alpha: alpha, opaque: opaque)
        case .stroke(let stroke): try draw(stroke)
        case .text(let text): try draw(text)
        case .copyBits(let base, let source):
            try copyBits(base, from: source)

        case .streamCreate(let stream): try createVideo(stream)
        case .streamClip(let id, let clip): streams[id]?.clip = clip
        case .streamData(let id, _, let frame, let destination):
            try drawFrame(frame, stream: id, destination: destination)
        case .streamDestroy(let id): streams[id] = nil
        case .streamDestroyAll: streams = [:]
        case .streamReport: break // The session answers.

        case .monitors(let list):
            monitors = list
            updateFront()
        case .forgetImages(let ids): images.forget(ids)
        case .forgetAllImages: images.forgetAll()
        case .forgetPalette(let id): images.forgetPalette(id)
        case .forgetAllPalettes: images.forgetAllPalettes()
        case .unsupported(let feature): report(feature)
        }
    }

    public func flush() {
        if let commands {
            encoder?.endEncoding()
            staging.finish(commands)
            if let batchCompleted {
                commands.addCompletedHandler { batchCompleted($0.gpuEndTime - $0.gpuStartTime) }
            }
            commands.commit()
            self.commands = nil
            encoder = nil
            Self.signposter.emitEvent("commit")
        }
        if primaryChanged {
            primaryChanged = false
            notify(.frame)
        }
    }

    /// Frees everything but the surface on screen.
    public func end() {
        // What was not committed is not a whole batch.
        encoder?.endEncoding()
        encoder = nil
        commands = nil
        streams = [:]
        surfaces = [:]
        primaryID = nil
        images.end()
        staging.end()
        CVMetalTextureCacheFlush(videoTextures, 0)
    }

    private func report(_ feature: String) {
        guard reported.insert(feature).inserted else { return }
        Self.log.warning("not supported yet: \(feature, privacy: .public)")
        notify(.unsupported(feature))
    }

    // MARK: Surfaces

    private func createSurface(_ id: UInt32, width: Int, height: Int, primary: Bool) throws {
        surfaces[id] = nil
        let used = surfaces.values.reduce(0) { $0 + $1.texture.width * $1.texture.height }
        guard used + width * height <= Self.maximumSurfacePixels else { throw MalformedData("too many surfaces") }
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
            // The monitors stay: the guest can send them just before the surface that they are on.
            updateFront()
        }
    }

    private func clear(_ id: UInt32) {
        guard let bounds = surfaces[id]?.bounds else { return }
        draw(Drawing(paint: .color(0xFF00_0000), operation: .brush), on: DrawBase(surfaceID: id, box: bounds))
    }

    private func updateFront() {
        guard let primaryID, let surface = surfaces[primaryID] else { return }
        var screens: [UInt32: Rect] = [:]
        for monitor in monitors where monitor.surfaceID == primaryID {
            // The surface can be larger than the monitors.
            let visible = monitor.frame.intersection(surface.bounds)
            if !visible.isEmpty { screens[monitor.id] = visible }
        }
        if screens.isEmpty { screens = [0: surface.bounds] }
        let changed = front.withLock { front in
            defer { front = Front(surface: surface, screens: screens) }
            return front.screens != screens
        }
        primaryChanged = true
        if changed { notify(.screens(screens)) }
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

    /// Runs `pipeline` on the visible parts of `base`, one rectangle at a time.
    private func draw(
        with pipeline: any MTLComputePipelineState, on base: DrawBase,
        prepare: (any MTLComputeCommandEncoder) -> Void,
        eachRectangle: (any MTLComputeCommandEncoder, SIMD2<Int32>) -> Void
    ) {
        guard let surface = surfaces[base.surfaceID] else { return }
        let rectangles = base.clip.apply(to: base.box.intersection(surface.bounds))
        guard !rectangles.isEmpty, let encoder = compute() else { return }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(surface.texture, index: 0)
        prepare(encoder)
        for rect in rectangles {
            eachRectangle(encoder, vector(rect.left, rect.top))
            dispatch(pipeline, rect, on: encoder)
        }
        if base.surfaceID == primaryID { primaryChanged = true }
    }

    /// A copy without brush and mask, as nearly all of them are.
    private func draw(
        _ image: PixelBuffer, from source: Rect, on base: DrawBase, mode: CopyMode,
        operation: RasterOperation = .source, key: UInt32 = 0, alpha: UInt8 = 255, smooth: Bool = false,
        opaque: Bool = false
    ) {
        guard !source.isEmpty, !base.box.isEmpty else { return }
        let scaled = source.width != base.box.width || source.height != base.box.height
        var parameters = copyParameters(image, from: source, on: base, smooth: smooth)
        parameters.operation = UInt32(operation.rawValue)
        parameters.key = key
        parameters.alpha = UInt32(alpha)
        parameters.addedBits = opaque ? 0xFF00_0000 : 0
        draw(with: pipelines.copy(mode, scaled: scaled), on: base) { encoder in
            staging.use(image.block)
            encoder.setBuffer(image.block.buffer, offset: image.offset, index: 0)
        } eachRectangle: { encoder, origin in
            parameters.origin = origin
            encoder.setBytes(&parameters, length: MemoryLayout<CopyParameters>.stride, index: 1)
        }
    }

    private func copyParameters(_ image: PixelBuffer, from source: Rect, on base: DrawBase, smooth: Bool) -> CopyParameters {
        CopyParameters(
            boxOrigin: vector(base.box.left, base.box.top), sourceOrigin: vector(source.left, source.top),
            sourceStep: vector(source.width << 16 / base.box.width, source.height << 16 / base.box.height),
            image: ImageLayout(image.layout), smooth: smooth ? 1 : 0)
    }

    private enum Paint {
        case color(UInt32)
        case tile(PixelBuffer, origin: Point)
    }

    /// Which pixels to draw.
    private enum Extent {
        case everywhere
        /// Each one as many times as the coverage says.
        case count(Coverage, origin: Point, inverted: Bool)
        /// Mixed with what is below.
        case blend(Coverage, origin: Point)

        var isEverywhere: Bool { if case .everywhere = self { true } else { false } }
    }

    private struct Drawing {
        var image: (pixels: PixelBuffer, source: Rect)?
        var smooth = false
        var paint: Paint
        var extent = Extent.everywhere
        var operation: RasterOperation
    }

    /// Any drawing, in the general way unless it is a plain fill.
    private func draw(_ drawing: Drawing, on base: DrawBase) {
        guard !base.box.isEmpty else { return }
        if drawing.image == nil, drawing.extent.isEverywhere, case .color(let color) = drawing.paint {
            var parameters = FillParameters(
                origin: .zero, color: color, operation: UInt32(drawing.operation.rawValue))
            draw(with: pipelines.fill, on: base) { _ in } eachRectangle: { encoder, origin in
                parameters.origin = origin
                encoder.setBytes(&parameters, length: MemoryLayout<FillParameters>.stride, index: 0)
            }
            return
        }

        var parameters = CombineParameters()
        var buffers = [(nothing, 0), (nothing, 0), (nothing, 0)]
        func bind(_ block: MemoryBlock, _ offset: Int, at index: Int) {
            staging.use(block)
            buffers[index] = (block.buffer, offset)
        }
        if let (pixels, source) = drawing.image {
            guard !source.isEmpty else { return }
            parameters.copy = copyParameters(pixels, from: source, on: base, smooth: drawing.smooth)
            parameters.hasSource = 1
            bind(pixels.block, pixels.offset, at: 0)
        }
        parameters.copy.operation = UInt32(drawing.operation.rawValue)
        switch drawing.paint {
        case .color(let color): parameters.color = color
        case .tile(let pixels, let origin):
            parameters.tile = ImageLayout(pixels.layout)
            parameters.tileOrigin = vector(origin.x, origin.y)
            parameters.hasTile = 1
            bind(pixels.block, pixels.offset, at: 1)
        }
        func limit(_ coverage: Coverage, _ origin: Point, _ mode: CoverageMode) {
            parameters.coverageMode = mode.rawValue
            parameters.coverageOrigin = vector(origin.x, origin.y)
            parameters.coverageSize = vector(coverage.width, coverage.height)
            bind(coverage.block, coverage.offset, at: 2)
        }
        switch drawing.extent {
        case .everywhere: break
        case .count(let coverage, let origin, let inverted):
            limit(coverage, origin, .count)
            parameters.coverageInverted = inverted ? 1 : 0
        case .blend(let coverage, let origin): limit(coverage, origin, .blend)
        }
        draw(with: pipelines.combine, on: base) { encoder in
            for (index, buffer) in zip([0, 2, 3], buffers) {
                encoder.setBuffer(buffer.0, offset: buffer.1, index: index)
            }
        } eachRectangle: { encoder, origin in
            parameters.copy.origin = origin
            encoder.setBytes(&parameters, length: MemoryLayout<CombineParameters>.stride, index: 1)
        }
    }

    private func draw(_ stroke: Stroke) throws {
        guard let paint = try resolve(stroke.brush), let surface = surfaces[stroke.base.surfaceID] else { return }
        let points = stroke.lines.joined()
        guard let left = points.map(\.x).min(), let right = points.map(\.x).max(),
              let top = points.map(\.y).min(), let bottom = points.map(\.y).max() else { return }
        let area = Rect(left: left, top: top, right: right + 1, bottom: bottom + 1)
            .intersection(stroke.base.box).intersection(surface.bounds)
        guard !area.isEmpty else { return }
        let coverage = try staging.allocateCoverage(width: area.width, height: area.height)
        Rasterizer.draw(stroke, in: area, coverage.bytes)
        draw(
            Drawing(
                paint: paint, extent: .count(coverage, origin: Point(x: area.left, y: area.top), inverted: false),
                operation: stroke.operation),
            on: DrawBase(surfaceID: stroke.base.surfaceID, box: area, clip: stroke.base.clip))
    }

    private func draw(_ text: Text) throws {
        let (foreground, background) = (try resolve(text.foreground), try resolve(text.background))
        guard let surface = surfaces[text.base.surfaceID] else { return }
        let box = text.base.box.intersection(surface.bounds)
        func base(_ area: Rect) -> DrawBase {
            DrawBase(surfaceID: text.base.surfaceID, box: area, clip: text.base.clip)
        }
        if let background, text.background != .none {
            draw(Drawing(paint: background, operation: .brush), on: base(text.backgroundArea.intersection(box)))
        }
        let boxes = text.glyphs.map { $0.box.intersection(box) }.filter { !$0.isEmpty }
        guard let foreground, text.foreground != .none, let first = boxes.first else { return }
        let area = boxes.dropFirst().reduce(first) {
            Rect(
                left: min($0.left, $1.left), top: min($0.top, $1.top), right: max($0.right, $1.right),
                bottom: max($0.bottom, $1.bottom))
        }
        let coverage = try staging.allocateCoverage(width: area.width, height: area.height)
        Rasterizer.draw(text.glyphs, in: area, coverage.bytes)
        draw(
            Drawing(
                paint: foreground, extent: .blend(coverage, origin: Point(x: area.left, y: area.top)),
                operation: .brush),
            on: base(area))
    }

    private func vector(_ x: Int, _ y: Int) -> SIMD2<Int32> {
        SIMD2(Int32(clamping: x), Int32(clamping: y))
    }

    /// Reads back a part of a surface, on the GPU, after the commands encoded so far.
    private func capture(_ rect: Rect, of surface: Surface) throws -> PixelBuffer? {
        guard !rect.isEmpty, let encoder = compute() else { return nil }
        let result = try staging.allocate(PixelLayout(width: rect.width, height: rect.height))
        staging.use(result.block)
        var parameters = SIMD4<Int32>(Int32(rect.left), Int32(rect.top), Int32(rect.width), Int32(rect.height))
        encoder.setComputePipelineState(pipelines.capture)
        encoder.setTexture(surface.texture, index: 0)
        encoder.setBuffer(result.block.buffer, offset: result.offset, index: 0)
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

    /// The pixels of `source` in an image and its place among them, or nil when it cannot be drawn. Of a
    /// surface, which can be much larger, they are the only ones.
    private func resolve(_ image: Image, _ source: Rect) throws -> (PixelBuffer, Rect)? {
        guard case .surface(let id) = image.content, let surface = surfaces[id] else {
            return try resolve(image).map { ($0, source) }
        }
        // The interpolation looks at one more pixel on each side. Outside of the surface the nearest
        // pixel counts, which is still there if a part of the source is inside.
        let needed = Rect(left: source.left - 1, top: source.top - 1, right: source.right + 1, bottom: source.bottom + 1)
            .intersection(surface.bounds)
        let area = needed.isEmpty ? surface.bounds : needed
        return try capture(area, of: surface).map {
            ($0, Rect(x: source.left - area.left, y: source.top - area.top, width: source.width, height: source.height))
        }
    }

    /// The pixels of an image, or nil when it cannot be drawn.
    private func resolve(_ image: Image) throws -> PixelBuffer? {
        if case .surface(let id) = image.content {
            guard let surface = surfaces[id] else { return nil }
            return try capture(surface.bounds, of: surface)
        }
        do {
            return try images.pixels(of: image)
        } catch ImageStore.Failure.missingCachedImage {
            report("missing cached image")
            return nil
        }
    }

    private func resolve(_ brush: Brush) throws -> Paint? {
        switch brush {
        case .none: .color(0)
        case .solid(let color): .color(color)
        case .pattern(let image, let origin): try resolve(image).map { .tile($0, origin: origin) }
        }
    }

    private func resolve(_ mask: Mask?, _ base: DrawBase) throws -> Extent? {
        guard let mask else { return .everywhere }
        do {
            let origin = Point(x: base.box.left - mask.origin.x, y: base.box.top - mask.origin.y)
            return .count(try images.coverage(of: mask.image), origin: origin, inverted: mask.inverted)
        } catch ImageStore.Failure.missingCachedImage {
            report("missing cached image")
            return nil
        }
    }

    // MARK: Video

    private func createVideo(_ stream: VideoStream) throws {
        let supported = VideoDecoder.supports(stream.codec)
        streams[stream.id] = Video(
            stream: stream, clip: stream.clip, decoder: supported ? VideoDecoder(stream.codec) : nil)
        if !supported {
            report("\(stream.codec) video")
            throw UnplayableVideo(streamID: stream.id)
        }
    }

    private func drawFrame(_ frame: Data, stream id: UInt32, destination: Rect?) throws {
        guard let video = streams[id], let decoder = video.decoder else { return }
        let signpost = Self.signposter.beginInterval("video frame")
        defer { Self.signposter.endInterval("video frame", signpost) }
        do {
            guard let picture = try decoder.decode(frame) else { return }
            let box = destination ?? video.stream.destination
            try draw(
                picture, flipped: !video.stream.topDown,
                on: DrawBase(surfaceID: video.stream.surfaceID, box: box, clip: video.clip))
        } catch {
            // The picture stays as it is until the server draws it in another way.
            streams[id]?.decoder = nil
            Self.log.error("\(video.stream.codec.rawValue) video: \(error, privacy: .public)")
            throw UnplayableVideo(streamID: id)
        }
    }

    private func draw(_ picture: CVPixelBuffer, flipped: Bool, on base: DrawBase) throws {
        guard !base.box.isEmpty else { return }
        let planes = try [MTLPixelFormat.r8Unorm, .rg8Unorm].enumerated().map { plane, format in
            var texture: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(
                nil, videoTextures, picture, nil, format, CVPixelBufferGetWidthOfPlane(picture, plane),
                CVPixelBufferGetHeightOfPlane(picture, plane), plane, &texture)
            guard let texture, let metal = CVMetalTextureGetTexture(texture) else { throw RendererError.outOfMemory }
            staging.keep(texture)
            return metal
        }
        var parameters = VideoParameters(picture)
        parameters.boxOrigin = vector(base.box.left, base.box.top)
        parameters.boxSize = vector(base.box.width, base.box.height)
        parameters.flipped = flipped ? 1 : 0
        draw(with: pipelines.video, on: base) { encoder in
            encoder.setTextures(planes, range: 1 ..< 3)
        } eachRectangle: { encoder, origin in
            parameters.origin = origin
            encoder.setBytes(&parameters, length: MemoryLayout<VideoParameters>.stride, index: 0)
        }
    }

    // MARK: Presentation

    /// The monitors on this display, in the pixels of its surface. Empty before the first picture.
    public var screens: [UInt32: Rect] { front.withLock { $0.screens } }

    /// Draws a monitor on `target`, inside `viewport` and black around it. Returns the commands, not
    /// committed yet.
    public func present(
        _ screen: UInt32 = 0, on target: any MTLTexture, viewport: CGRect
    ) -> (any MTLCommandBuffer)? {
        let (surface, area) = front.withLock { ($0.surface, $0.screens[screen]) }
        guard let area else { return nil }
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

    /// A monitor as opaque BGRA pixels.
    public func snapshot(_ screen: UInt32 = 0) async -> (width: Int, height: Int, pixels: [UInt32])? {
        guard let size = screens[screen] else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: Self.pixelFormat, width: size.width, height: size.height, mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor),
              let commands = present(
                screen, on: texture, viewport: CGRect(x: 0, y: 0, width: size.width, height: size.height)) else { return nil }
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
