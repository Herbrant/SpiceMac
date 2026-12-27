import Foundation
import Testing
@testable import SpiceProtocol

struct AgentMessageTests {
    static let layouts = [
        AgentMessage.Layout(), .init(hasSelection: true), .init(hasSelection: true, hasSerial: true),
    ]
    static let messages: [AgentMessage] = [
        .capabilities(CapabilitySet(bits: [1, 5, 33]), isRequest: true), .clipboardRequest(.png),
        .clipboard(.text, Data("però".utf8)), .clipboard(nil, Data()), .clipboardRelease,
        .clipboardGrab(serial: 0, [.text, .tiff]),
    ]

    static func assemble(
        _ data: Data, _ layout: AgentMessage.Layout, piece: Int, maximumSize: Int = 1000
    ) throws -> [AgentMessage] {
        var assembler = AgentMessageAssembler(maximumSize: maximumSize)
        var result: [AgentMessage] = []
        for start in stride(from: 0, to: data.count, by: piece) {
            assembler.append(data[start ..< min(start + piece, data.count)])
            while let message = try assembler.next(layout: layout) { result.append(message) }
        }
        return result
    }

    @Test(arguments: layouts, [1, 7, 2048])
    func roundTrip(layout: AgentMessage.Layout, piece: Int) throws {
        let data = Self.messages.reduce(Data()) { $0 + $1.encoded(layout: layout) }
        #expect(try Self.assemble(data, layout, piece: piece) == Self.messages)
    }

    @Test func monitorsOnTheWire() throws {
        let data = AgentMessage.monitors([Rect(x: 0, y: 0, width: 800, height: 600), nil]).encoded()
        let words = data.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) }
        #expect(words == [1, 2, 0, 0, 48, 2, 1, 600, 800, 32, 0, 0, 0, 0, 32, 0, 0])
    }

    /// The text selected with the mouse has its own messages, which are not for the Mac.
    @Test func otherSelectionsAreIgnored() throws {
        var data = AgentMessage.clipboardRequest(.text).encoded(layout: Self.layouts[1])
        data[AgentMessage.headerSize] = 1
        #expect(try Self.assemble(data, Self.layouts[1], piece: 2048) == [])
    }

    @Test(arguments: [1, 30, 2048])
    func hugeMessagesAreSkipped(piece: Int) throws {
        let huge = AgentMessage.clipboard(.png, Data(count: 5000)).encoded()
        let after = AgentMessage.clipboardRelease.encoded()
        #expect(try Self.assemble(after + huge + after, .init(), piece: piece) == [.clipboardRelease, .clipboardRelease])
    }

    @Test func damagedMessagesDoNotCrash() throws {
        for layout in Self.layouts {
            for message in Self.messages {
                let data = message.encoded(layout: layout)
                for size in 0 ..< data.count - AgentMessage.headerSize {
                    var damaged = data.prefix(AgentMessage.headerSize + size)
                    damaged.replaceSubrange(16 ..< 20, with: [UInt8(size), 0, 0, 0])
                    _ = try? Self.assemble(damaged, layout, piece: 2048)
                }
            }
        }
        #expect(throws: MalformedData.self) { try Self.assemble(Data(repeating: 0xFF, count: 64), .init(), piece: 64) }
    }
}
