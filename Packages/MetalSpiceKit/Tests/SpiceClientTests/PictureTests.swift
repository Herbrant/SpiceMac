import CoreGraphics
import Foundation
import ImageIO
import SpiceProtocol
import SpiceRenderer
import Synchronization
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

    /// Needs `TestServer/run.sh video`, which shows a video with a color in each quarter.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: TestServer.directory.appending(path: "video.vv").path)))
    func playsVideo() async throws {
        final class Counter: DisplaySink {
            let renderer: DisplayRenderer
            let frames = Mutex(0)
            init(_ renderer: DisplayRenderer) { self.renderer = renderer }
            func handle(_ message: DisplayMessage) throws {
                try renderer.handle(message)
                if case .streamData = message { frames.withLock { $0 += 1 } }
            }
            func flush() { renderer.flush() }
        }
        let renderer = try DisplayRenderer { event in
            if case .unsupported(let feature) = event { Issue.record("not supported: \(feature)") }
        }
        let counter = Counter(renderer)
        let session = SpiceSession(info: try TestServer.info("video"), display: counter)
        let run = Task { try await session.run() }
        defer { run.cancel() }
        for _ in 0 ..< 100 where counter.frames.withLock({ $0 }) < 60 { try await Task.sleep(for: .milliseconds(100)) }
        #expect(counter.frames.withLock { $0 } >= 60)

        let picture = try #require(await renderer.snapshot())
        for (index, expected) in [0xC02020, 0x20B040, 0x2040D0, 0xE0E0E0].enumerated() {
            let (x, y) = (index % 2 == 0 ? 200 : 1000, index < 2 ? 100 : 600)
            let pixel = Int(picture.pixels[y * picture.width + x])
            for channel in [0, 8, 16] {
                #expect(abs((pixel >> channel & 0xFF) - (expected >> channel & 0xFF)) <= 6, "\(String(pixel, radix: 16))")
            }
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
