import Foundation
import SpiceProtocol

/// Sessions made here, always the same, to measure what the test servers do not do. Unlike the
/// recorded ones they hold nothing private.
struct Synthesis {
    static let width = 1920
    static let height = 1080

    static let scenarios: [(name: String, make: @Sendable () -> Recording)] = [
        ("copies", copies), ("scroll", scroll), ("offscreen", offscreen), ("text", text), ("icons", icons),
        ("sizes", sizes),
    ]

    private var recording = Recording()
    private var random = Generator()

    /// SplitMix64: the same numbers on every run.
    struct Generator: RandomNumberGenerator {
        var state: UInt64 = 1
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    // MARK: Scenarios

    /// Many small images in each batch, as when a page with icons is drawn.
    @Sendable static func copies() -> Recording {
        var session = Synthesis()
        session.surface(0, primary: true)
        for _ in 0 ..< 60 {
            for _ in 0 ..< 300 {
                let (w, h) = (session.random(16 ... 64), session.random(12 ... 32))
                let place = Point(x: session.random(0 ... width - w), y: session.random(0 ... height - h))
                session.copy(to: 0, Rect(x: place.x, y: place.y, width: w, height: h)) { session, body in
                    session.bitmap(w, h, id: 0, cache: false, &body)
                }
            }
            session.endBatch()
        }
        return session.recording
    }

    /// A page that goes up by 48 lines at a time.
    @Sendable static func scroll() -> Recording {
        var session = Synthesis()
        session.surface(0, primary: true)
        for _ in 0 ..< 120 {
            session.message(.copyBits) { body in
                Self.base(0, Rect(x: 0, y: 0, width: width, height: height - 48), &body)
                body.write(Int32(0)); body.write(Int32(48))
            }
            session.copy(to: 0, Rect(x: 0, y: height - 48, width: width, height: 48)) { session, body in
                session.bitmap(width, 48, id: 0, cache: false, &body)
            }
            session.endBatch()
        }
        return session.recording
    }

    /// Small pieces copied from a large surface that is not on screen, as some Windows drivers do.
    @Sendable static func offscreen() -> Recording {
        var session = Synthesis()
        session.surface(0, primary: true)
        session.surface(1, primary: false)
        session.copy(to: 1, Rect(x: 0, y: 0, width: width, height: height)) { session, body in
            session.bitmap(width, height, id: 0, cache: false, &body)
        }
        session.endBatch()
        for _ in 0 ..< 60 {
            for _ in 0 ..< 20 {
                let target = Rect(x: session.random(0 ... width - 64), y: session.random(0 ... height - 64), width: 64, height: 64)
                let source = Rect(x: session.random(0 ... width - 64), y: session.random(0 ... height - 64), width: 64, height: 64)
                session.copy(to: 0, target, source: source) { _, body in
                    Self.image(type: 104, width, height, id: 0, cache: false, &body)
                    body.write(UInt32(1))
                }
            }
            session.endBatch()
        }
        return session.recording
    }

    /// Lines of characters, each one a drawing command.
    @Sendable static func text() -> Recording {
        var session = Synthesis()
        session.surface(0, primary: true)
        for _ in 0 ..< 60 {
            for line in 0 ..< 50 { session.line(y: line * 20 + 20, characters: 120) }
            session.endBatch()
        }
        return session.recording
    }

    /// Icons that the server keeps for a while, among images that it does not keep.
    @Sendable static func icons() -> Recording {
        var session = Synthesis()
        session.surface(0, primary: true)
        var kept: [UInt64] = []
        for id in UInt64(1) ... 6000 {
            let isIcon = id % 8 == 0
            let (w, h) = isIcon ? (32, 32) : (160, 120)
            let place = Point(x: session.random(0 ... width - w), y: session.random(0 ... height - h))
            session.copy(to: 0, Rect(x: place.x, y: place.y, width: w, height: h)) { session, body in
                session.glz(w, h, id: id, cache: isIcon, &body)
            }
            if isIcon { kept.append(id) }
            // The server forgets the oldest.
            if kept.count > 400 {
                let old = kept.removeFirst()
                session.message(.invalidateList) { $0.write(UInt16(1)); $0.write(UInt8(1)); $0.write(old) }
            }
            if id % 25 == 0 { session.endBatch() }
        }
        return session.recording
    }

    /// Large images of many sizes, as when windows are opened and resized.
    @Sendable static func sizes() -> Recording {
        var session = Synthesis()
        session.surface(0, primary: true)
        for _ in 0 ..< 60 {
            let (w, h) = (session.random(200 ... 1600), session.random(150 ... 900))
            let place = Point(x: session.random(0 ... width - w), y: session.random(0 ... height - h))
            session.copy(to: 0, Rect(x: place.x, y: place.y, width: w, height: h)) { session, body in
                session.bitmap(w, h, id: 0, cache: false, &body)
            }
            session.endBatch()
        }
        return session.recording
    }

    // MARK: Pictures

    /// A picture as smooth and noisy as a photograph, or with flat areas and text like a desktop.
    static func picture(photograph: Bool) -> [UInt32] {
        var random = Generator()
        var pixels = [UInt32](repeating: 0xFFF0_F0F0, count: width * height)
        if photograph {
            for y in 0 ..< height {
                for x in 0 ..< width {
                    let (u, v) = (Double(x) / Double(width), Double(y) / Double(height))
                    let light = 0.5 + 0.2 * sin(9 * u + 4 * sin(5 * v)) + 0.15 * cos(17 * v - 6 * u) + 0.1 * sin(60 * u * v)
                    let noise = Double(random.next() & 15) - 7.5
                    func channel(_ scale: Double, _ phase: Double) -> UInt32 {
                        UInt32(min(255, max(0, 255 * light * scale + 30 * sin(phase + 7 * v) + noise)))
                    }
                    pixels[y * width + x] = 0xFF00_0000 | channel(1, 0) << 16 | channel(0.9, 1) << 8 | channel(0.75, 2)
                }
            }
            return pixels
        }
        // Windows with a border, and in each one lines of characters out of 64 shapes.
        let shapes = (0 ..< 64).map { _ in random.next() & 0x7E7E_7E7E_7E7E_7E00 }
        for index in 0 ..< 6 {
            let (left, top) = (40 + index % 3 * 620, 40 + index / 3 * 510)
            for y in top ..< top + 480 {
                for x in left ..< left + 590 { pixels[y * width + x] = y < top + 24 ? 0xFF30_60A0 : 0xFFFF_FFFF }
            }
            for line in 0 ..< 27 {
                for column in 0 ..< Int(random.next() % 70) {
                    let shape = shapes[Int(random.next() % 64)]
                    for bit in 0 ..< 64 where shape >> UInt64(bit) & 1 != 0 {
                        pixels[(top + 32 + line * 16 + bit / 8) * width + left + 8 + column * 8 + bit % 8] = 0xFF20_2020
                    }
                }
            }
        }
        return pixels
    }

    // MARK: Messages

    private mutating func random(_ range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &random) }

    private mutating func message(_ type: ServerMessage.Display, _ build: (inout ByteWriter) -> Void) {
        var body = ByteWriter()
        build(&body)
        recording.append(Message(type: type.rawValue, body: body.data))
    }

    private mutating func endBatch() { recording.append(nil) }

    private mutating func surface(_ id: UInt32, primary: Bool) {
        message(.surfaceCreate) { body in
            for value in [id, UInt32(Self.width), UInt32(Self.height), 32, primary ? 1 : 0] { body.write(value) }
        }
    }

    private static func rect(_ rect: Rect, _ body: inout ByteWriter) {
        for value in [rect.top, rect.left, rect.bottom, rect.right] { body.write(Int32(value)) }
    }

    private static func base(_ surface: UInt32, _ box: Rect, _ body: inout ByteWriter) {
        body.write(surface)
        rect(box, &body)
        body.write(UInt8(0))
    }

    private mutating func copy(
        to surface: UInt32, _ box: Rect, source: Rect? = nil, image: (inout Synthesis, inout ByteWriter) -> Void
    ) {
        var body = ByteWriter()
        Self.base(surface, box, &body)
        body.write(57 as UInt32) // Where the image starts: after the base, the source, the options and the mask.
        Self.rect(source ?? Rect(x: 0, y: 0, width: box.width, height: box.height), &body)
        body.write(UInt16(8)); body.write(UInt8(1)) // Put, nearest.
        body.write(Data(count: 13)) // No mask.
        image(&self, &body)
        recording.append(Message(type: ServerMessage.Display.drawCopy.rawValue, body: body.data))
    }

    private static func image(type: UInt8, _ width: Int, _ height: Int, id: UInt64, cache: Bool, _ body: inout ByteWriter) {
        body.write(id)
        body.write(type); body.write(UInt8(cache ? 1 : 0))
        body.write(UInt32(width)); body.write(UInt32(height))
    }

    private mutating func bitmap(_ width: Int, _ height: Int, id: UInt64, cache: Bool, _ body: inout ByteWriter) {
        Self.image(type: 0, width, height, id: id, cache: cache, &body)
        body.write(BitmapFormat.rgb32.rawValue); body.write(UInt8(0b100))
        for value in [width, height, width * 4, 0] { body.write(UInt32(value)) }
        let seed = UInt32(truncatingIfNeeded: random.next())
        let pixels = (0 ..< width * height).map { seed &+ UInt32($0) &* 0x0001_0305 }
        body.write(pixels.withUnsafeBytes { Data($0) })
    }

    /// Only literals: what matters here is the life of the memory.
    private mutating func glz(_ width: Int, _ height: Int, id: UInt64, cache: Bool, _ body: inout ByteWriter) {
        var data = ByteWriter()
        for value in [0x2020_5A4C, 0x0001_0001] as [UInt32] { data.write(value.byteSwapped) }
        data.write(UInt8(8 | 0x10))
        for value in [width, height, width * 4] { data.write(UInt32(value).byteSwapped) }
        data.write(id.byteSwapped)
        // The server lets the client forget what is outside of its window of 4 million pixels.
        data.write(UInt32(min(id - 1, 200)).byteSwapped)
        let seed = UInt32(truncatingIfNeeded: random.next())
        var left = width * height
        while left > 0 {
            let count = min(32, left)
            data.write(UInt8(count - 1))
            for index in 0 ..< count {
                let pixel = seed &+ UInt32(left - index) &* 0x0001_0305
                data.write(UInt8(pixel & 0xFF)); data.write(UInt16(pixel >> 8 & 0xFFFF))
            }
            left -= count
        }
        Self.image(type: 102, width, height, id: id, cache: cache, &body)
        body.write(UInt32(data.data.count))
        body.write(data.data)
    }

    private mutating func line(y: Int, characters: Int) {
        var body = ByteWriter()
        Self.base(0, Rect(x: 0, y: y - 16, width: Self.width, height: 20), &body)
        body.write(55 as UInt32) // Where the characters start: after the base, the area, two colors and the modes.
        Self.rect(Rect(x: 0, y: y - 16, width: characters * 9, height: 20), &body)
        for color in [0x202020, 0xFFFFFF] as [UInt32] { body.write(UInt8(1)); body.write(color) }
        body.write(UInt32(0)) // Modes.
        body.write(UInt16(characters)); body.write(UInt8(4 | 8)) // 8 bits, from the top.
        for index in 0 ..< characters {
            for value in [index * 9, y, 0, -12] { body.write(Int32(value)) }
            body.write(UInt16(8)); body.write(UInt16(14))
            let seed = random.next()
            body.write(Data((0 ..< 8 * 14).map { UInt8(truncatingIfNeeded: seed >> ($0 % 57)) }))
        }
        recording.append(Message(type: ServerMessage.Display.drawText.rawValue, body: body.data))
    }
}
