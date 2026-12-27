// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MetalSpiceKit",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "MetalSpiceKit", targets: ["SpiceProtocol", "SpiceTransport", "SpiceClient", "SpiceRenderer"]),
    ],
    targets: [
        .target(name: "SpiceProtocol"),
        .target(name: "SpiceTransport", dependencies: ["SpiceProtocol"]),
        .target(name: "SpiceClient", dependencies: ["SpiceProtocol", "SpiceTransport"]),
        .target(name: "SpiceRenderer", dependencies: ["SpiceProtocol"], resources: [.process("Shaders.metal")]),
        .executableTarget(name: "Benchmark", dependencies: ["SpiceProtocol", "SpiceClient", "SpiceRenderer"]),
        .testTarget(name: "SpiceProtocolTests", dependencies: ["SpiceProtocol"], resources: [.copy("Fixtures")]),
        .testTarget(name: "SpiceTransportTests", dependencies: ["SpiceTransport"]),
        .testTarget(name: "SpiceClientTests", dependencies: ["SpiceClient", "SpiceRenderer"]),
        .testTarget(name: "SpiceRendererTests", dependencies: ["SpiceRenderer"], resources: [.copy("Fixtures")]),
    ],
    swiftLanguageModes: [.v6]
)
