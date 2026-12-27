import Foundation
import SpiceProtocol
import Testing
@testable import SpiceClient

struct SessionTests {
    /// The server would send to a channel the images that only another one has.
    @Test func displaysDoNotShareCaches() throws {
        var caches: Set<UInt8> = [], dictionaries: Set<UInt8> = []
        for channel in 0 ..< 16 as Range<UInt8> {
            var writer = ByteWriter()
            SpiceSession.writeInitialization(of: channel, to: &writer)
            var reader = try ByteReader(writer.data)
            caches.insert(try reader.read())
            #expect(try reader.read(Int64.self) == 32 << 20)
            dictionaries.insert(try reader.read())
            #expect(try reader.read(Int32.self) == Int32(Image.dictionaryPixels))
            #expect(reader.remaining == 0)
        }
        #expect(caches.count == 16 && dictionaries.count == 16)
    }

    @Test func secureChannels() throws {
        var info = ConnectionInfo(host: "vm", port: 5900, tlsPort: 5901)
        #expect(try !ChannelLink.usesTLS(.main, info))
        info.secureChannels = [.main]
        #expect(try ChannelLink.usesTLS(.main, info))
        #expect(try !ChannelLink.usesTLS(.display, info))
        info.port = nil
        #expect(try ChannelLink.usesTLS(.display, info))
        // Not in the clear: the password would follow.
        info = ConnectionInfo(host: "vm", port: 5900)
        info.secureChannels = [.main]
        #expect(throws: SessionError.refused(.needSecured)) { try ChannelLink.usesTLS(.main, info) }
    }

    @Test func pointersToKeepHaveALimit() throws {
        func shape(_ id: UInt64, _ side: Int) -> CursorShape {
            CursorShape(id: id, width: side, height: side, hotSpot: Point(x: 0, y: 0), pixels: Data())
        }
        var cache = CursorCache()
        for _ in 0 ..< 100 { try cache.keep(shape(1, 1024)) }
        for id in 2 ... 32 { try cache.keep(shape(UInt64(id), 1024)) }
        #expect(throws: MalformedData.self) { try cache.keep(shape(33, 1024)) }
        cache = CursorCache()
        for id in 0 ..< 1024 { try cache.keep(shape(UInt64(id), 32)) }
        #expect(throws: MalformedData.self) { try cache.keep(shape(2000, 32)) }
        cache.forget(2000)
        cache.forget(5)
        try cache.keep(shape(2001, 32))
        #expect(cache.shapes[5] == nil && cache.shapes[2001] != nil)
    }
}
