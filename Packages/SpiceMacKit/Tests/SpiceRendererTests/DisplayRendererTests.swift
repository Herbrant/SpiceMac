import Foundation
import ImageIO
import Metal
import SpiceProtocol
import Synchronization
import Testing
import UniformTypeIdentifiers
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
            Self.base(Rect(x: -5, y: -5, width: 50, height: 50), clip: clip), .solid(Self.red), .brush, nil))
        try await expect { x, y in
            (1 ... 2 ~= x && 1 ... 2 ~= y) || (x >= 6 && y >= 6) ? Self.red : Self.black
        }
        #expect(events.list.withLock { $0 } == [.screens([0: Self.whole]), .frame(Self.whole)])
    }

    /// A window shows again only the monitor where something was drawn.
    @Test func framesTellWhereTheyWereDrawn() throws {
        renderer.flush()
        events.list.withLock { $0 = [] }
        func fill(_ rect: Rect, clip: Clip = .none, surface: UInt32 = 0) throws {
            try renderer.handle(.fill(Self.base(rect, clip: clip, surface: surface), .solid(Self.red), .brush, nil))
        }
        let clip = Clip.rects([Rect(x: 1, y: 1, width: 2, height: 2), Rect(x: 4, y: 3, width: 1, height: 1)])
        try fill(Self.whole, clip: clip)
        renderer.flush()
        try fill(Rect(x: 6, y: 6, width: 50, height: 50))
        renderer.flush()
        // Out of the screen, and nothing at all.
        try renderer.handle(.surfaceCreate(id: 1, width: 4, height: 4, primary: false))
        try fill(Rect(x: 0, y: 0, width: 4, height: 4), surface: 1)
        renderer.flush()
        renderer.flush()
        #expect(events.list.withLock { $0 } == [
            .frame(Rect(left: 1, top: 1, right: 5, bottom: 4)),
            .frame(Rect(left: 6, top: 6, right: Self.side, bottom: Self.side)),
        ])
    }

    @Test func copyPlacesSourceArea() async throws {
        let image = Self.image(8, 8, Self.gradient)
        try renderer.handle(.copy(ImageCopy(
            base: Self.base(Rect(x: 4, y: 4, width: 4, height: 4)), image: image,
            source: Rect(x: 1, y: 2, width: 4, height: 4))))
        try await expect { x, y in x >= 4 && y >= 4 ? Self.gradient(x - 3, y - 2) : Self.black }
    }

    @Test func rasterOperations() async throws {
        try renderer.handle(.fill(Self.base(Self.whole), .solid(0x0F0F0F), .brush, nil))
        try renderer.handle(.fill(
            Self.base(Rect(x: 0, y: 0, width: 4, height: 8)), .solid(0xFF00FF), .brush ^ .destination, nil))
        try renderer.handle(.fill(
            Self.base(Rect(x: 4, y: 0, width: 4, height: 4)), .none, ~.destination, nil))
        try renderer.handle(.copy(ImageCopy(
            base: Self.base(Rect(x: 4, y: 4, width: 4, height: 4)), image: Self.image(4, 4) { _, _ in 0x3C3C3C },
            source: Rect(x: 0, y: 0, width: 4, height: 4), operation: ~.source & .destination)))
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
        try renderer.handle(.fill(Self.base(Self.whole), .solid(Self.blue), .brush, nil))
        // Premultiplied red at about 50%, and fully transparent.
        let image = Self.image(8, 8) { x, _ in x < 4 ? 0x8080_0000 : 0 }
        try renderer.handle(.alphaBlend(
            Self.base(Self.whole), image, source: Self.whole, alpha: 255, surfaceHasAlpha: false))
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

    /// The pattern goes on after a corner and moves by one for each pixel. The last point of a line
    /// is not drawn.
    @Test(arguments: [false, true])
    func dashes(startsWithGap: Bool) async throws {
        let line = [Point(x: 0, y: 1), Point(x: 5, y: 1), Point(x: 5, y: 7)]
        try renderer.handle(.stroke(Stroke(
            base: Self.base(Self.whole), lines: [line], dashes: [3, 2], startsWithGap: startsWithGap,
            brush: .solid(Self.red))))
        try await expect { x, y in
            guard (y == 1 && x < 5) || (x == 5 && 1 ..< 7 ~= y) else { return Self.black }
            let isDash = (x + y - 1) % 5 < 3
            return isDash != startsWithGap ? Self.red : Self.black
        }
    }

    @Test(arguments: [false, true])
    func textWithEightBits(topDown: Bool) async throws {
        let rows: [[UInt8]] = [[0, 128, 255], [255, 0, 0]]
        let glyph = Glyph(
            box: Rect(x: 2, y: 3, width: 3, height: 2), bitsPerPixel: 8, topDown: topDown,
            pixels: Data((topDown ? rows : rows.reversed()).joined()))
        try renderer.handle(.text(Text(
            base: Self.base(Self.whole), glyphs: [glyph], backgroundArea: Self.whole, foreground: .solid(0xFFFFFF),
            background: .solid(Self.blue))))
        try await expect { x, y in
            switch (x, y) {
            case (3, 3): 0xFF80_80FF
            case (4, 3), (2, 4): 0xFFFF_FFFF
            default: Self.blue
            }
        }
    }

    /// The alpha of a surface means something only when the command says so.
    @Test(arguments: [false, true])
    func blendingFromSurface(hasAlpha: Bool) async throws {
        try renderer.handle(.surfaceCreate(id: 5, width: 8, height: 8, primary: false))
        try renderer.handle(.fill(Self.base(Self.whole, surface: 5), .solid(0x00FF_0000), .brush, nil))
        try renderer.handle(.fill(Self.base(Self.whole), .solid(Self.blue), .brush, nil))
        try renderer.handle(.alphaBlend(
            Self.base(Self.whole), Image(id: 0, width: 8, height: 8, content: .surface(5)), source: Self.whole,
            alpha: 255, surfaceHasAlpha: hasAlpha))
        try await expect { _, _ in hasAlpha ? 0xFFFF_00FF : Self.red }
    }

    /// An image that is not drawn must still reach the cache.
    /// A surface gives the same result as an image with the same pixels, wherever the source is.
    @Test(arguments: [
        Rect(x: 2, y: 3, width: 3, height: 2), Rect(x: 0, y: 0, width: 8, height: 8), Rect(x: 5, y: 5, width: 3, height: 3),
        Rect(x: -3, y: 2, width: 6, height: 4), Rect(x: 6, y: -1, width: 5, height: 12), Rect(x: 20, y: 20, width: 4, height: 4),
    ], [false, true])
    func partsOfSurfaces(source: Rect, smooth: Bool) async throws {
        let image = Self.image(8, 8) { x, y in Self.black | UInt32(x * 30) << 16 | UInt32(y * 30) << 8 | UInt32(x * y * 5) }
        let surface = Image(id: 0, width: 8, height: 8, content: .surface(5))
        try renderer.handle(.surfaceCreate(id: 5, width: 8, height: 8, primary: false))
        try renderer.handle(.copy(ImageCopy(base: Self.base(Self.whole, surface: 5), image: image, source: Self.whole)))
        var pictures: [[UInt32]] = []
        for image in [image, surface] {
            try renderer.handle(.fill(Self.base(Self.whole), .solid(0x808080), .brush, nil))
            try renderer.handle(.copy(ImageCopy(base: Self.base(Self.whole), image: image, source: source, smooth: smooth)))
            try renderer.handle(.alphaBlend(
                Self.base(Rect(x: 1, y: 1, width: 4, height: 4)), image, source: source, alpha: 100, surfaceHasAlpha: false))
            try renderer.handle(.transparent(
                Self.base(Rect(x: 4, y: 0, width: 4, height: 8)), image, source: source, key: 0))
            renderer.flush()
            pictures.append(try #require(await renderer.snapshot()).pixels)
        }
        #expect(pictures[0] == pictures[1])
    }

    /// The window shows the last picture after the end of the session, but nothing else stays.
    @Test func endKeepsOnlyThePicture() async throws {
        let icon = Self.image(8, 8, id: 9, cache: true, Self.gradient)
        try renderer.handle(.surfaceCreate(id: 5, width: 8, height: 8, primary: false))
        try renderer.handle(.copy(ImageCopy(base: Self.base(Self.whole), image: icon, source: Self.whole)))
        renderer.flush()
        // Half of a batch.
        try renderer.handle(.fill(Self.base(Self.whole), .solid(Self.red), .brush, nil))
        renderer.end()
        try await expect(Self.gradient)
        #expect(renderer.memoryUse.kept == 0)
        #expect(renderer.memoryUse.allocated == 0)
        #expect(renderer.screens == [0: Self.whole])
    }

    @Test func invisibleImagesAreKept() async throws {
        try renderer.handle(.alphaBlend(
            Self.base(Self.whole), Self.image(8, 8, id: 9, cache: true, Self.gradient), source: Self.whole, alpha: 0,
            surfaceHasAlpha: false))
        renderer.flush()
        try renderer.handle(.copy(ImageCopy(
            base: Self.base(Self.whole), image: Image(id: 9, width: 8, height: 8, content: .fromCache),
            source: Self.whole)))
        try await expect(Self.gradient)
    }

    @Test func monitorsShowPartsOfTheSurface() async throws {
        let image = Self.image(8, 8, Self.gradient)
        try renderer.handle(.copy(ImageCopy(base: Self.base(Self.whole), image: image, source: Self.whole)))
        let left = Rect(x: 0, y: 0, width: 3, height: 8), right = Rect(x: 3, y: 2, width: 5, height: 4)
        try renderer.handle(.monitors([
            Monitor(id: 0, surfaceID: 0, frame: left), Monitor(id: 2, surfaceID: 0, frame: right),
            Monitor(id: 3, surfaceID: 0, frame: Rect(x: 8, y: 0, width: 8, height: 8)),
        ]))
        renderer.flush()
        #expect(renderer.screens == [0: left, 2: right])
        for (id, area) in [0: left, 2: right] as [UInt32: Rect] {
            let expected = (area.top ..< area.bottom).flatMap { y in
                (area.left ..< area.right).map { Self.gradient($0, y) }
            }
            #expect(await renderer.snapshot(id)?.pixels == expected)
        }
        #expect(await renderer.snapshot(3) == nil)
    }

    /// A guest that turns a monitor off sends the new list first and the smaller surface later.
    @Test func monitorsSurviveANewSurface() throws {
        let monitor = Rect(x: 0, y: 0, width: 4, height: 4)
        try renderer.handle(.monitors([Monitor(id: 0, surfaceID: 0, frame: monitor)]))
        try renderer.handle(.surfaceDestroy(id: 0))
        try renderer.handle(.surfaceCreate(id: 0, width: 6, height: 5, primary: true))
        #expect(renderer.screens == [0: monitor])
        // One that is not on the surface any more does not hide the picture.
        try renderer.handle(.monitors([Monitor(id: 0, surfaceID: 0, frame: Rect(x: 6, y: 0, width: 4, height: 4))]))
        #expect(renderer.screens == [0: Rect(x: 0, y: 0, width: 6, height: 5)])
    }

    @Test func unsupportedFeaturesAreReportedOnce() throws {
        for _ in 0 ..< 3 { try renderer.handle(.unsupported("drawComposite")) }
        let reports = events.list.withLock { $0.filter { $0 == .unsupported("drawComposite") } }
        #expect(reports.count == 1)
    }

    /// A few bytes for each image, but the server cannot fill the memory with them.
    @Test func imagesToKeepHaveALimit() throws {
        let side = 4096
        let bitmap = Bitmap(
            format: .rgba, topDown: true, width: side, height: side, stride: side * 4, palette: .none,
            pixels: Data(count: side * side * 4))
        func keep(_ id: UInt64) throws {
            let image = Image(id: id, width: side, height: side, cache: true, content: .bitmap(bitmap))
            try renderer.handle(.copy(ImageCopy(base: Self.base(Self.whole), image: image, source: Self.whole)))
            renderer.flush()
        }
        // The same one again takes the place of the first, and forgotten ones do not count.
        for _ in 0 ..< 5 { try keep(1) }
        try renderer.handle(.forgetImages([1]))
        for id in 1 ... 3 { try keep(UInt64(id)) }
        #expect(throws: MalformedData.self) { try keep(4) }
        try renderer.handle(.forgetAllImages)
        try keep(5)
    }

    @Test func surfacesHaveALimit() throws {
        func create(_ id: UInt32) throws {
            try renderer.handle(.surfaceCreate(id: id, width: 8192, height: 8192, primary: false))
        }
        for _ in 0 ..< 6 { try create(1) }
        for id in 2 ... 3 { try create(UInt32(id)) }
        #expect(throws: MalformedData.self) { try create(4) }
        try renderer.handle(.surfaceDestroy(id: 1))
        try create(4)
    }

    /// The system can open many formats, but the server must send the one that it says.
    @Test(arguments: [UTType.jpeg, .png, .tiff])
    func onlyJPEG(type: UTType) throws {
        let context = try #require(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let data = NSMutableData()
        let file = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(file, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(file))
        let image = Image(id: 1, width: 8, height: 8, cache: false, content: .jpeg(data as Data))
        let message = DisplayMessage.copy(ImageCopy(base: Self.base(Self.whole), image: image, source: Self.whole))
        if type == .jpeg {
            try renderer.handle(message)
        } else {
            #expect(throws: MalformedData.self) { try renderer.handle(message) }
        }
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
