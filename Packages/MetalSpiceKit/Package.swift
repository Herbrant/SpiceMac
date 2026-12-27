// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MetalSpiceKit",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "MetalSpiceKit", targets: ["SpiceProtocol", "SpiceTransport", "SpiceClient"]),
    ],
    targets: [
        .target(name: "SpiceProtocol"),
        .target(name: "SpiceTransport", dependencies: ["SpiceProtocol"]),
        .target(name: "SpiceClient", dependencies: ["SpiceProtocol", "SpiceTransport"]),
        .testTarget(name: "SpiceProtocolTests", dependencies: ["SpiceProtocol"], resources: [.copy("Fixtures")]),
        .testTarget(name: "SpiceTransportTests", dependencies: ["SpiceTransport"]),
        .testTarget(name: "SpiceClientTests", dependencies: ["SpiceClient"]),
    ],
    swiftLanguageModes: [.v6]
)
