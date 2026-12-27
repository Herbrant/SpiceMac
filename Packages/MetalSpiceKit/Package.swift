// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MetalSpiceKit",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "MetalSpiceKit", targets: ["SpiceProtocol"]),
    ],
    targets: [
        .target(name: "SpiceProtocol"),
        .testTarget(name: "SpiceProtocolTests", dependencies: ["SpiceProtocol"], resources: [.copy("Fixtures")]),
    ],
    swiftLanguageModes: [.v6]
)
