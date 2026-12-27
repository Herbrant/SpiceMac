import CoreGraphics
import Foundation
import ImageIO
import SpiceProtocol
import SpiceRenderer
import Testing
@testable import SpiceClient

/// Draws the guest of the test server with the real renderer. An extension, so that it does not run
/// together with the other tests: a SPICE server disconnects the old client when a new one comes.
extension ServerTests {
    /// Set `METALSPICE_SNAPSHOT=/path/picture.png` to look at the result.
    @Test func drawsTheGuest() async throws {
        let renderer = try DisplayRenderer { event in
            if case .unsupported(let feature) = event { Issue.record("not supported: \(feature)") }
        }
        let session = SpiceSession(info: try TestServer.info("plain"), display: renderer)
        let run = Task { try await session.run() }
        defer { run.cancel() }

        var picture: (width: Int, height: Int, pixels: [UInt32])?
        for _ in 0 ..< 50 {
            try await Task.sleep(for: .milliseconds(100))
            picture = await renderer.snapshot()
            if let picture, Set(picture.pixels).count > 2 { break }
        }
        let result = try #require(picture)
        #expect(Set(result.pixels).count > 2, "the picture is empty")
        if let path = ProcessInfo.processInfo.environment["METALSPICE_SNAPSHOT"] {
            try Self.write(result.pixels, width: result.width, height: result.height, to: URL(filePath: path))
        }
    }

    static func write(_ pixels: [UInt32], width: Int, height: Int, to url: URL) throws {
        let data = pixels.withUnsafeBytes { Data($0) }
        let provider = try #require(CGDataProvider(data: data as CFData))
        let image = try #require(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
    }
}
