import Metal
import simd

/// Must match the structures and constants of Shaders.metal.
struct FillParameters {
    var origin: SIMD2<Int32>
    var color: UInt32
    var operation: UInt32
}

struct CopyParameters {
    var origin: SIMD2<Int32>
    var boxOrigin: SIMD2<Int32>
    var boxSize: SIMD2<Int32>
    var sourceOrigin: SIMD2<Int32>
    var sourceSize: SIMD2<Int32>
    var imageSize: SIMD2<Int32>
    var operation: UInt32 = 0
    var key: UInt32 = 0
    var alpha: UInt32 = 255
    var smooth: UInt32 = 0
}

enum CopyMode: UInt32, CaseIterable {
    case put, rop, key, blend
}

struct Pipelines {
    let fill: any MTLComputePipelineState
    let capture: any MTLComputePipelineState
    let present: any MTLRenderPipelineState
    private let copies: [any MTLComputePipelineState]

    init(device: any MTLDevice) throws {
        let library = try device.makeDefaultLibrary(bundle: .module)
        func compute(_ name: String, _ constants: MTLFunctionConstantValues? = nil) throws -> any MTLComputePipelineState {
            let function = try library.makeFunction(name: name, constantValues: constants ?? MTLFunctionConstantValues())
            return try device.makeComputePipelineState(function: function)
        }
        fill = try compute("spice_fill")
        capture = try compute("spice_capture")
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
