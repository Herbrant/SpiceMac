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
}
