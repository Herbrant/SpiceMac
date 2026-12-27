import CoreGraphics
import Foundation
import ImageIO
import Metal
import SpiceProtocol
import Synchronization
import Testing
@testable import SpiceRenderer

/// Draws on a small surface and compares the pixels.
@Suite(.enabled(if: MTLCreateSystemDefaultDevice() != nil, "no GPU"))
struct DisplayRendererTests {
    static let side = 8
    static let black: UInt32 = 0xFF00_0000
    static let red: UInt32 = 0xFFFF_0000
    static let blue: UInt32 = 0xFF00_00FF

    final class Events: Sendable {
        let list = Mutex<[RendererEvent]>([])
    }

    let events = Events()
    let renderer: DisplayRenderer

    init() throws {
        let events = events
        renderer = try DisplayRenderer { event in events.list.withLock { $0.append(event) } }
        try renderer.handle(.surfaceCreate(id: 0, width: Self.side, height: Self.side, primary: true))
    }

    static func base(_ rect: Rect, clip: Clip = .none, surface: UInt32 = 0) -> DrawBase {
        DrawBase(surfaceID: surface, box: rect, clip: clip)
    }

    static func image(
        _ width: Int, _ height: Int, id: UInt64 = 1, cache: Bool = false, _ pixel: (Int, Int) -> UInt32
    ) -> Image {
        var pixels = Data()
        for y in 0 ..< height {
            for x in 0 ..< width { withUnsafeBytes(of: pixel(x, y).littleEndian) { pixels.append(contentsOf: $0) } }
        }
        let bitmap = Bitmap(
            format: .rgba, topDown: true, width: width, height: height, stride: width * 4, palette: .none,
            pixels: pixels)
        return Image(id: id, width: width, height: height, cache: cache, content: .bitmap(bitmap))
    }

    func expect(_ pixel: (Int, Int) -> UInt32, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        renderer.flush()
        let picture = try #require(await renderer.snapshot())
        let expected = (0 ..< Self.side).flatMap { y in (0 ..< Self.side).map { x in pixel(x, y) } }
        #expect(picture.pixels == expected, sourceLocation: sourceLocation)
    }

    static func gradient(_ x: Int, _ y: Int) -> UInt32 { black | UInt32(x * 20) << 16 | UInt32(y * 20) }

    static let whole = Rect(x: 0, y: 0, width: side, height: side)

    @Test func fillHonorsClipAndBounds() async throws {
        let clip = Clip.rects([Rect(x: 1, y: 1, width: 2, height: 2), Rect(x: 6, y: 6, width: 10, height: 10)])
        try renderer.handle(.fill(
            Self.base(Rect(x: -5, y: -5, width: 50, height: 50), clip: clip), .solid(Self.red), .put, hasMask: false))
        try await expect { x, y in
            (1 ... 2 ~= x && 1 ... 2 ~= y) || (x >= 6 && y >= 6) ? Self.red : Self.black
        }
        #expect(events.list.withLock { $0 } == [.resized(width: 8, height: 8), .frame])
    }

    @Test func copyPlacesSourceArea() async throws {
        let image = Self.image(8, 8, Self.gradient)
        try renderer.handle(.copy(ImageCopy(
            base: Self.base(Rect(x: 4, y: 4, width: 4, height: 4)), image: image,
            source: Rect(x: 1, y: 2, width: 4, height: 4))))
        try await expect { x, y in x >= 4 && y >= 4 ? Self.gradient(x - 3, y - 2) : Self.black }
    }

    @Test func rasterOperations() async throws {
        try renderer.handle(.fill(Self.base(Self.whole), .solid(0x0F0F0F), .put, hasMask: false))
        try renderer.handle(.fill(
            Self.base(Rect(x: 0, y: 0, width: 4, height: 8)), .solid(0xFF00FF), .xor, hasMask: false))
        try renderer.handle(.fill(
            Self.base(Rect(x: 4, y: 0, width: 4, height: 4)), .none, .inverse, hasMask: false))
        try renderer.handle(.copy(ImageCopy(
            base: Self.base(Rect(x: 4, y: 4, width: 4, height: 4)), image: Self.image(4, 4) { _, _ in 0x3C3C3C },
            source: Rect(x: 0, y: 0, width: 4, height: 4), operation: [.and, .inverseSource])))
        try await expect { x, y in
            x < 4 ? 0xFFF0_0FF0 : y < 4 ? 0xFFF0_F0F0 : 0xFF03_0303
        }
    }

    /// Scrolling by one pixel in both directions: the result must not depend on the order in which
    /// the GPU visits the pixels.
    @Test(arguments: [(1, 1), (-1, -1), (0, 3)])
    func overlappingCopyBits(dx: Int, dy: Int) async throws {
        try renderer.handle(.copy(ImageCopy(
            base: Self.base(Self.whole), image: Self.image(8, 8, Self.gradient), source: Self.whole)))
        try renderer.handle(.copyBits(
            Self.base(Rect(x: dx, y: dy, width: 8, height: 8)), source: Point(x: 0, y: 0)))
        try await expect { x, y in
            0 ..< 8 ~= x - dx && 0 ..< 8 ~= y - dy ? Self.gradient(x - dx, y - dy) : Self.gradient(x, y)
        }
    }

    @Test func scaling() async throws {
        let image = Self.image(2, 2) { x, y in (x + y) % 2 == 0 ? Self.red : Self.blue }
        try renderer.handle(.copy(ImageCopy(
            base: Self.base(Self.whole), image: image, source: Rect(x: 0, y: 0, width: 2, height: 2))))
        try await expect { x, y in (x / 4 + y / 4) % 2 == 0 ? Self.red : Self.blue }
    }

    @Test func transparencyKey() async throws {
        let image = Self.image(8, 8) { x, _ in x < 4 ? 0x00FF00 : Self.red }
        try renderer.handle(.transparent(Self.base(Self.whole), image, source: Self.whole, key: 0x00FF00))
        try await expect { x, _ in x < 4 ? Self.black : Self.red }
    }

    @Test func alphaBlend() async throws {
        try renderer.handle(.fill(Self.base(Self.whole), .solid(Self.blue), .put, hasMask: false))
        // Premultiplied red at about 50%, and fully transparent.
        let image = Self.image(8, 8) { x, _ in x < 4 ? 0x8080_0000 : 0 }
        try renderer.handle(.alphaBlend(
            Self.base(Self.whole), image, source: Self.whole, alpha: 255, destinationHasAlpha: false))
        try await expect { x, _ in x < 4 ? 0xFF80_007F : Self.blue }
    }

    @Test func offscreenSurfaceAndCache() async throws {
        try renderer.handle(.surfaceCreate(id: 5, width: 8, height: 8, primary: false))
        try renderer.handle(.copy(ImageCopy(
            base: Self.base(Self.whole, surface: 5), image: Self.image(8, 8, id: 77, cache: true, Self.gradient),
            source: Self.whole)))
        let half = Rect(x: 0, y: 0, width: 4, height: 8)
        try renderer.handle(.copy(ImageCopy(
            base: Self.base(half), image: Image(id: 0, width: 8, height: 8, content: .surface(5)), source: half)))
        renderer.flush() // The cache must survive the batch.
        let other = Rect(x: 4, y: 0, width: 4, height: 8)
        try renderer.handle(.copy(ImageCopy(
            base: Self.base(other), image: Image(id: 77, width: 8, height: 8, content: .fromCache), source: other)))
        try await expect(Self.gradient)
    }

    @Test func motionJPEG() async throws {
        let context = try #require(CGContext(
            data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        // White on the upper half, black below.
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 8, width: 16, height: 8))
        let data = NSMutableData()
        let writer = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try #require(context.makeImage()), nil)
        CGImageDestinationFinalize(writer)

        for topDown in [true, false] {
            try renderer.handle(.streamCreate(VideoStream(
                id: 3, surfaceID: 0, codec: 1, topDown: topDown, destination: Self.whole, clip: .none)))
            try renderer.handle(.streamData(id: 3, frame: data as Data, destination: nil))
            renderer.flush()
            let pixels = try #require(await renderer.snapshot()).pixels
            let (top, bottom) = (pixels[0] & 0xFF, pixels[63] & 0xFF)
            #expect(topDown ? top > 240 && bottom < 15 : top < 15 && bottom > 240)
        }
    }

    @Test func singleMonitorCropsTheSurface() async throws {
        let frame = Rect(x: 2, y: 2, width: 4, height: 3)
        try renderer.handle(.monitors([Monitor(id: 0, surfaceID: 0, frame: frame)]))
        #expect(renderer.size ?? (0, 0) == (4, 3))
    }

    @Test func unsupportedFeaturesAreReportedOnce() throws {
        let image = Image(id: 1, width: 8, height: 8, content: .unsupported("QUIC"))
        for _ in 0 ..< 3 {
            try renderer.handle(.copy(ImageCopy(base: Self.base(Self.whole), image: image, source: Self.whole)))
        }
        let reports = events.list.withLock { $0.filter { $0 == .unsupported("QUIC images") } }
        #expect(reports.count == 1)
    }

    @Test func hostileGeometryDoesNotCrash() async throws {
        let image = Self.image(2, 2, Self.gradient)
        let huge = Int(Int32.max)
        for rect in [
            Rect(left: -huge, top: -huge, right: huge, bottom: huge), Rect(left: 5, top: 5, right: 1, bottom: 1),
            Rect(left: huge - 1, top: huge - 1, right: huge, bottom: huge),
        ] {
            try renderer.handle(.copy(ImageCopy(base: Self.base(rect), image: image, source: rect)))
            try renderer.handle(.copy(ImageCopy(base: Self.base(Self.whole), image: image, source: rect)))
            try renderer.handle(.copyBits(Self.base(rect), source: Point(x: huge, y: -huge)))
        }
        renderer.flush()
        #expect(await renderer.snapshot() != nil)
    }
}
