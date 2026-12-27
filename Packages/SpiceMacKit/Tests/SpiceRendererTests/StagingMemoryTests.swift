import Metal
import SpiceProtocol
import Testing
@testable import SpiceRenderer

@Suite(.enabled(if: MTLCreateSystemDefaultDevice() != nil, "no GPU"))
struct StagingMemoryTests {
    let memory: StagingMemory

    init() throws { memory = StagingMemory(device: try #require(MTLCreateSystemDefaultDevice())) }

    /// Bytes of the blocks that something uses.
    private var inUse: Int { memory.use.allocated - memory.use.idle }

    /// A few small images that stay must not keep the memory of all those that came with them.
    @Test func imagesThatStayDoNotKeepTheOthers() throws {
        let layout = PixelLayout(width: 32, height: 32)
        var icons: [PixelBuffer] = []
        var others: [PixelBuffer] = []
        for index in 0 ..< 8000 {
            if index % 100 == 0 { icons.append(try memory.allocate(layout, for: .cache)) }
            others.append(try memory.allocate(layout, for: .dictionary))
        }
        #expect(inUse > 30 << 20)
        others = []
        // One block for the icons, and the one of the next images.
        #expect(inUse <= 2 << 20)
        #expect(icons.count == 80)
    }
}
