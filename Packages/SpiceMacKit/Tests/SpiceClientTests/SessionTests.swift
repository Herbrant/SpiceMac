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
}
