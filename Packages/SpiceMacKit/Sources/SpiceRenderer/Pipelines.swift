import Metal
import simd
import SpiceProtocol

/// Must match the structures and constants of Shaders.metal.
struct FillParameters {
    var origin: SIMD2<Int32>
    var color: UInt32
    var operation: UInt32
}

struct ImageLayout {
    var size = SIMD2<Int32>(1, 1)
    var first: Int32 = 0
    var stride: Int32 = 1

    init() {}

    init(_ layout: PixelLayout) {
        size = [Int32(layout.width), Int32(layout.height)]
        first = layout.topDown ? 0 : Int32((layout.height - 1) * layout.rowPixels)
        stride = Int32(layout.topDown ? layout.rowPixels : -layout.rowPixels)
    }
}

struct CopyParameters {
    var origin = SIMD2<Int32>.zero
    var boxOrigin = SIMD2<Int32>.zero
    var sourceOrigin = SIMD2<Int32>.zero
    var sourceStep = SIMD2<Int32>.zero
    var image = ImageLayout()
    var operation: UInt32 = 0
    var key: UInt32 = 0
    var alpha: UInt32 = 255
    var smooth: UInt32 = 0
    var addedBits: UInt32 = 0
}

enum CoverageMode: UInt32 {
    case none, count, blend
}

struct CombineParameters {
    var copy = CopyParameters()
    var tile = ImageLayout()
    var tileOrigin = SIMD2<Int32>.zero
    var coverageOrigin = SIMD2<Int32>.zero
    var coverageSize = SIMD2<Int32>.zero
    var color: UInt32 = 0
    var hasSource: UInt32 = 0
    var hasTile: UInt32 = 0
    var coverageMode = CoverageMode.none.rawValue
    var coverageInverted: UInt32 = 0
}

struct VideoParameters {
    var origin = SIMD2<Int32>.zero
    var boxOrigin = SIMD2<Int32>.zero
    var boxSize = SIMD2<Int32>.zero
    var lumaScale: Float = 1
    var lumaOffset: Float = 0
    var chroma = SIMD4<Float>.zero
    var flipped: UInt32 = 0
}

enum CopyMode: UInt32, CaseIterable {
    case put, rop, key, blend
}

/// What all the renderers share: making it takes much longer than the rest of a renderer.
struct Pipelines {
    /// Made by the first who needs it, while the others wait.
    static let shared = Result { try Pipelines() }

    let device: any MTLDevice
    let nearest: any MTLSamplerState
    let linear: any MTLSamplerState
    let fill: any MTLComputePipelineState
    let capture: any MTLComputePipelineState
    let combine: any MTLComputePipelineState
    let video: any MTLComputePipelineState
    let present: any MTLRenderPipelineState
    private let copies: [any MTLComputePipelineState]

    private init() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw RendererError.noGPU }
        func filter(_ mode: MTLSamplerMinMagFilter) throws -> any MTLSamplerState {
            let descriptor = MTLSamplerDescriptor()
            descriptor.minFilter = mode
            descriptor.magFilter = mode
            guard let state = device.makeSamplerState(descriptor: descriptor) else { throw RendererError.noGPU }
            return state
        }
        self.device = device
        nearest = try filter(.nearest)
        linear = try filter(.linear)
        let library = try device.makeDefaultLibrary(bundle: .module)
        func compute(_ name: String, _ constants: MTLFunctionConstantValues? = nil) throws -> any MTLComputePipelineState {
            let function = try library.makeFunction(name: name, constantValues: constants ?? MTLFunctionConstantValues())
            return try device.makeComputePipelineState(function: function)
        }
        fill = try compute("spice_fill")
        capture = try compute("spice_capture")
        combine = try compute("spice_combine")
        video = try compute("spice_video")
        copies = try CopyMode.allCases.flatMap { mode in
            try [false, true].map { scaled in
                let constants = MTLFunctionConstantValues()
                withUnsafePointer(to: mode.rawValue) { constants.setConstantValue($0, type: .uint, index: 0) }
                withUnsafePointer(to: scaled) { constants.setConstantValue($0, type: .bool, index: 1) }
                return try compute("spice_copy", constants)
            }
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "spice_present_vertex")
        descriptor.fragmentFunction = library.makeFunction(name: "spice_present_fragment")
        descriptor.colorAttachments[0].pixelFormat = DisplayRenderer.pixelFormat
        present = try device.makeRenderPipelineState(descriptor: descriptor)
    }

    func copy(_ mode: CopyMode, scaled: Bool) -> any MTLComputePipelineState {
        copies[Int(mode.rawValue) * 2 + (scaled ? 1 : 0)]
    }
}
