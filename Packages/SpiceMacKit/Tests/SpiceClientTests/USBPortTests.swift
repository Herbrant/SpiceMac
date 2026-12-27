import Foundation
import SpiceProtocol
import SpiceUSB
import Synchronization
import Testing
@testable import SpiceClient

/// A device that does only what the test says.
private final class ManualDevice: USBDevice, @unchecked Sendable {
    struct Started {
        let endpoint: UInt8
        let data: Data
        let length: Int
        let completion: Completion
    }

    /// Two alternate settings of a storage interface, and a keyboard.
    static let interfaces: [UInt8] = [
        9, 4, 0, 0, 2, 8, 6, 0x50, 0, 7, 5, 0x81, 2, 0, 2, 0, 7, 5, 0x02, 2, 0, 2, 0,
        9, 4, 0, 1, 1, 8, 6, 0x62, 0, 7, 5, 0x84, 2, 0, 4, 0, 6, 0x30, 15, 5, 0, 0,
        9, 4, 1, 0, 1, 3, 1, 1, 0, 7, 5, 0x83, 3, 8, 0, 4,
    ]

    private let lock = NSLock()
    private var started: [Started] = []
    private var log: [String] = []
    private var gate: CheckedContinuation<Void, Never>?
    let blocksChanges: Bool

    init(blocksChanges: Bool = false) { self.blocksChanges = blocksChanges }

    var events: [String] { lock.withLock { log } }
    var transfers: [Started] { lock.withLock { started } }
    var isWaiting: Bool { lock.withLock { gate != nil } }

    /// Ends the oldest transfer.
    func finish(_ result: USBTransferResult) {
        lock.withLock { started.removeFirst() }.completion(result)
    }

    func letGo() {
        lock.withLock { () -> CheckedContinuation<Void, Never>? in
            defer { gate = nil }
            return gate
        }?.resume()
    }

    private func change(_ event: String) async {
        lock.withLock { log.append(event) }
        if blocksChanges { await withCheckedContinuation { continuation in lock.withLock { gate = continuation } } }
    }

    func open(lost: @escaping @Sendable () -> Void) async throws(USBError) -> USBDeviceDescription {
        USBDeviceDescription(speed: 3, device: SimulatedUSBDevice.deviceDescriptor, configuration: Self.configuration)
    }
    static let configuration = Data([9, 2, UInt8(interfaces.count + 9), 0, 2, 1, 0, 0xC0, 50] + interfaces)
    func close() async { lock.withLock { log.append("close") } }
    func control(_ setup: USBSetup, data: Data, completion: @escaping Completion) {
        lock.withLock { started.append(Started(endpoint: 0, data: data, length: Int(setup.length), completion: completion)) }
    }
    func transfer(endpoint: UInt8, stream: UInt32, data: Data, length: Int, completion: @escaping Completion) {
        lock.withLock { started.append(Started(endpoint: endpoint, data: data, length: length, completion: completion)) }
    }
    func abort(endpoint: UInt8, stream: UInt32) { lock.withLock { log.append("abort \(endpoint)") } }
    func clearStall(endpoint: UInt8) async throws(USBError) { await change("clear \(endpoint)") }
    func setStreams(_ enabled: Bool, endpoint: UInt8) async throws(USBError) { await change("streams \(enabled) \(endpoint)") }
    func selectAlternate(_ alternate: UInt8, interface: UInt8) async throws(USBError) { await change("select \(alternate)") }
    func configure(_ value: UInt8) async throws(USBError) -> Data {
        await change("configure \(value)")
        return Self.configuration
    }
    func reset() async throws(USBError) { await change("reset") }
}

/// The virtual machine: writes messages by hand and reads the header of the answers.
private final class Guest: Sendable {
    struct Answer: Equatable {
        let type: UInt32
        let id: UInt64
        let body: Data
    }

    private let output = Mutex(Data())
    let isClosed = Mutex(false)
    private let task = Mutex<Task<Void, any Error>?>(nil)
    nonisolated(unsafe) private(set) var port: USBPort!

    init(_ device: any USBDevice) async throws {
        port = USBPort(id: 0) { [weak self] data in self?.output.withLock { $0 += data } } close: { [weak self] in
            self?.isClosed.withLock { $0 = true }
        }
        let port = port!
        await port.start()
        output.withLock { $0 = Data() } // The hello, that has the short header.
        var hello = ByteWriter()
        for word in [0, 68, 0] as [UInt32] { hello.write(word) }
        hello.write(Data(count: 64))
        hello.write(UInt32(0xFF))
        try await port.receive(hello.data)
        task.withLock { $0 = Task { try await port.redirect(device) {} } }
        let first = try await answers(3)
        #expect(first.map(\.type) == [4, 5, 1])
    }

    deinit { task.withLock { $0?.cancel() } }

    static func message(_ type: UInt32, _ id: UInt64, _ body: [UInt8]) -> Data {
        var writer = ByteWriter()
        writer.write(type)
        writer.write(UInt32(body.count))
        writer.write(id)
        return writer.data + body
    }

    func send(_ type: UInt32, id: UInt64 = 0, _ body: [UInt8] = []) async throws {
        try await port.receive(Self.message(type, id, body))
    }

    func read(_ endpoint: UInt8 = 0x81, id: UInt64, length: UInt16 = 512) async throws {
        try await send(101, id: id, [endpoint, 0, UInt8(length & 0xFF), UInt8(length >> 8), 0, 0, 0, 0, 0, 0])
    }

    /// Waits for some answers and removes them.
    func answers(_ count: Int) async throws -> [Answer] {
        for _ in 0 ..< 200 {
            let all = try output.withLock { data in
                var list: [Answer] = []
                var reader = try ByteReader(data)
                while reader.remaining > 0 {
                    let type = try reader.read(UInt32.self), length = try reader.read(UInt32.self)
                    list.append(Answer(type: type, id: try reader.read(), body: try reader.bytes(Int(length))))
                }
                if list.count >= count { data = Data() }
                return list
            }
            if all.count >= count { return all }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw MalformedData("no answer")
    }

    var hasAnswers: Bool { output.withLock { !$0.isEmpty } }
}

/// Fails after a second.
private func until(_ condition: () -> Bool) async throws {
    for _ in 0 ..< 200 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
    #expect(condition())
}

@Suite(.timeLimit(.minutes(1))) struct USBPortTests {
    /// macOS cancels all the transfers of an endpoint: those that the guest still wants start again.
    @Test func cancelOne() async throws {
        let device = ManualDevice()
        let guest = try await Guest(device)
        for id in 1 ... 3 { try await guest.read(id: UInt64(id), length: UInt16(id) * 512) }
        try await until { device.transfers.count == 3 }
        try await guest.send(21, id: 2)
        let answer = try await guest.answers(1)[0]
        #expect(answer.id == 2 && answer.body[answer.body.startIndex + 1] == 1)
        // It must come after the first and the third.
        try await guest.read(id: 4, length: 2048)
        for _ in 0 ..< 2 { device.finish(USBTransferResult(error: .cancelled)) }
        try await Task.sleep(for: .milliseconds(30))
        #expect(device.transfers.count == 1)
        device.finish(USBTransferResult(error: .cancelled))
        try await until { device.transfers.count == 3 }
        #expect(device.transfers.map(\.length) == [512, 1536, 2048])
        #expect(device.events == ["abort 129"])
        #expect(!guest.hasAnswers)
        device.finish(USBTransferResult(transferred: 2, data: Data([7, 8])))
        let data = try await guest.answers(1)[0]
        #expect(data.id == 1 && data.body == Data([0x81, 0, 2, 0, 0, 0, 0, 0, 0, 0, 7, 8]))
    }

    /// What ended before the cancellation reached it is not lost.
    @Test func cancelTooLate() async throws {
        let device = ManualDevice()
        let guest = try await Guest(device)
        for id in 1 ... 2 { try await guest.read(id: UInt64(id)) }
        try await until { device.transfers.count == 2 }
        try await guest.send(21, id: 2)
        _ = try await guest.answers(1)
        device.finish(USBTransferResult(transferred: 1, data: Data([5])))
        #expect(try await guest.answers(1)[0].id == 1)
    }

    /// A reset on macOS makes the device disappear for a moment: it happens only when it is useful.
    @Test func resetOnlyAfterUse() async throws {
        let device = ManualDevice(blocksChanges: true)
        let guest = try await Guest(device)
        try await guest.send(3)
        try await guest.send(100, id: 1, [0x80, 6, 0x80, 0, 0, 1, 0, 0, 18, 0])
        try await until { device.transfers.count == 1 }
        device.finish(USBTransferResult(transferred: 2, data: Data([18, 1])))
        let answer = try await guest.answers(1)[0]
        #expect(answer.body == Data([0x80, 6, 0x80, 0, 0, 1, 0, 0, 2, 0, 18, 1]))
        try await guest.send(3)
        #expect(device.events.isEmpty)

        try await guest.read(id: 2)
        try await guest.send(3)
        #expect(try await guest.answers(1)[0].id == 2)
        try await until { device.isWaiting }
        #expect(device.events == ["abort 129", "reset"])
        // The rest waits for the end of the reset.
        try await guest.read(id: 3)
        try await Task.sleep(for: .milliseconds(20))
        #expect(device.transfers.count == 1)
        device.letGo()
        try await until { device.transfers.count == 2 }
        // The transfer from before the reset ends now, and nobody wants it.
        device.finish(USBTransferResult(transferred: 1, data: Data([1])))
        device.finish(USBTransferResult(transferred: 1, data: Data([2])))
        #expect(try await guest.answers(1).map(\.id) == [3])
    }

    @Test func stall() async throws {
        let device = ManualDevice()
        let guest = try await Guest(device)
        try await guest.read(id: 1)
        try await until { device.transfers.count == 1 }
        device.finish(USBTransferResult(error: .stalled))
        #expect(try await guest.answers(1)[0].body.dropFirst().first == 4)
        // The guest clears it with a request that macOS must see as such.
        try await guest.send(100, id: 2, [0, 1, 0x02, 0, 0, 0, 0x81, 0, 0, 0])
        #expect(try await guest.answers(1)[0].body == Data([0, 1, 0x02, 0, 0, 0, 0x81, 0, 0, 0]))
        #expect(device.events == ["clear 129"] && device.transfers.isEmpty)
        // The address and the configuration are not for the guest to change behind our back.
        try await guest.send(100, id: 3, [0, 9, 0, 0, 1, 0, 0, 0, 0, 0])
        #expect(try await guest.answers(1)[0].body == Data([0, 9, 0, 2, 1, 0, 0, 0, 0, 0]))
        #expect(device.transfers.isEmpty)
    }

    @Test func interrupts() async throws {
        let device = ManualDevice()
        let guest = try await Guest(device)
        try await guest.send(15, id: 5, [0x83])
        #expect(try await guest.answers(1)[0] == Guest.Answer(type: 17, id: 5, body: Data([0, 0x83])))
        try await until { device.transfers.count == 4 }
        for value in 0 ..< 3 { device.finish(USBTransferResult(transferred: 1, data: Data([UInt8(value)]))) }
        let answers = try await guest.answers(3)
        #expect(answers.map(\.id) == [0, 1, 2])
        #expect(answers.map { $0.body.last } == [0, 1, 2])
        try await until { device.transfers.count == 4 }
        // Twice is a mistake of the guest.
        try await guest.send(15, id: 6, [0x83])
        #expect(try await guest.answers(1)[0].body == Data([4, 0x83]))
        device.finish(USBTransferResult(error: .stalled))
        #expect(try await guest.answers(1)[0] == Guest.Answer(type: 17, id: 0, body: Data([4, 0x83])))
        try await until { device.events == ["abort 131", "clear 131"] }
        try await guest.send(15, id: 7, [0x83])
        #expect(try await guest.answers(1)[0].body == Data([0, 0x83]))
    }

    /// The guest must know the new endpoints before it is told that they are there.
    @Test func alternateSettings() async throws {
        let device = ManualDevice()
        let guest = try await Guest(device)
        try await guest.send(9, id: 1, [0, 1])
        var answers = try await guest.answers(3)
        #expect(answers.map(\.type) == [4, 5, 11])
        #expect(answers[2].body == Data([0, 0, 1]))
        #expect(answers[1].body[answers[1].body.startIndex + 0x14] == 2)
        #expect(answers[1].body[answers[1].body.startIndex + 0x11] == 255)
        try await guest.send(9, id: 2, [0, 7])
        #expect(try await guest.answers(1)[0].body == Data([2, 0, 0]))
        // Streams: 32 at most on this endpoint.
        try await guest.send(18, id: 3, [0, 0, 0x10, 0, 32, 0, 0, 0])
        #expect(try await guest.answers(1)[0].body == Data([0, 0, 0x10, 0, 32, 0, 0, 0, 0]))
        try await guest.send(18, id: 4, [0, 0, 0x10, 0, 33, 0, 0, 0])
        #expect(try await guest.answers(1)[0].body.last == 2)
        // The configuration in use, but with another setting: it must be set again.
        try await guest.send(6, id: 5, [1])
        answers = try await guest.answers(3)
        #expect(answers.map(\.type) == [4, 5, 8] && answers[2].body == Data([0, 1]))
        try await guest.send(6, id: 6, [1])
        #expect(try await guest.answers(1).map(\.type) == [8])
        #expect(device.events == ["select 1", "streams true 132", "configure 1"])
    }

    @Test func tooMuchAtOnce() async throws {
        let guest = try await Guest(ManualDevice())
        await #expect(throws: MalformedData.self) {
            for id in 0 ..< 10 { try await guest.send(101, id: UInt64(id), [0x81, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0]) }
        }
    }

    /// What waits for a change of the device takes memory too.
    @Test func tooMuchWaiting() async throws {
        let device = ManualDevice(blocksChanges: true)
        let guest = try await Guest(device)
        try await guest.send(9, id: 1, [0, 1])
        try await until { device.isWaiting }
        let header: [UInt8] = [0x02, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0]
        let write = Guest.message(101, 2, header + [UInt8](repeating: 0, count: 0xFF0000))
        for _ in 0 ..< 4 { try await guest.port.receive(write) }
        await #expect(throws: MalformedData.self) { try await guest.port.receive(write) }
        device.letGo()
    }

    /// The guest gives up, but the device does not: the memory is free only when it has finished.
    @Test func cancelledControls() async throws {
        let device = ManualDevice()
        let guest = try await Guest(device)
        func ask(_ id: UInt64) async throws {
            try await guest.send(100, id: id, [0x80, 6, 0x80, 0, 0, 1, 0, 0, 0xFF, 0xFF])
            try await guest.send(21, id: id)
        }
        for id in 0 ..< 2000 {
            try await ask(UInt64(id))
            device.finish(USBTransferResult(error: .cancelled))
        }
        #expect(try await guest.answers(2000).count == 2000)
        await #expect(throws: MalformedData.self) { for id in 0 ..< 2000 { try await ask(UInt64(id)) } }
        #expect((1000 ... 1024).contains(device.transfers.count))
    }

    /// The same for the reads that go on by themselves, until a reset ends them all.
    @Test func stoppedReceivers() async throws {
        let device = ManualDevice()
        let guest = try await Guest(device)
        func startAndStop() async throws {
            try await guest.send(25, id: 1, [0, 0, 0, 0, 0, 0, 0x10, 0, 0x81, 32])
            try await guest.send(26, id: 2, [0, 0, 0, 0, 0x81])
        }
        for _ in 0 ..< 2 { try await startAndStop() }
        #expect(try await guest.answers(4).map(\.body.first) == [0, 0, 0, 0])
        try await guest.send(3)
        try await until { device.events.last == "reset" }
        for _ in 0 ..< 2 { try await startAndStop() }
        _ = try await guest.answers(4)
        await #expect(throws: MalformedData.self) { try await startAndStop() }
        #expect(device.transfers.count == 128)
    }

    /// Without an answer of the guest, the device stays with the Mac.
    @Test func noAnswer() async throws {
        let device = SimulatedUSBDevice()
        let port = USBPort(id: 0, output: { _ in }, close: {})
        await #expect(throws: USBRedirectionError.noAnswer) { try await port.redirect(device) {} }
        #expect(device.events.isEmpty)
    }

    /// Whatever the guest sends, the application goes on.
    @Test func hostileGuest() async throws {
        let types: [UInt32] = [3, 6, 7, 9, 10, 12, 13, 15, 16, 18, 19, 21, 24, 25, 26, 100, 101, 102, 103]
        let sizes: [UInt32: Int] = [6: 1, 9: 2, 10: 1, 12: 3, 13: 1, 15: 1, 16: 1, 18: 8, 19: 4, 25: 10, 26: 5]
        let endpoints: [UInt8] = [0, 0x80, 0x81, 0x02, 0x83, 0x84]
        for _ in 0 ..< 30 {
            let device = SimulatedUSBDevice()
            let guest = try await Guest(device)
            do {
                for _ in 0 ..< 400 {
                    let type = types.randomElement()!
                    var body = (0 ..< (sizes[type] ?? 0)).map { _ in UInt8.random(in: 0 ... 4) }
                    let endpoint = endpoints.randomElement()!
                    let length = UInt8.random(in: 0 ... 40)
                    let payload = [UInt8](repeating: 0x55, count: endpoint & 0x80 != 0 ? 0 : Int(length))
                    switch type {
                    case 12, 13, 15, 16: body[0] = endpoint
                    case 25: body[8] = endpoint; body[4 ..< 8] = [0, 2, 0, 0]
                    case 26: body[4] = endpoint
                    case 100:
                        body = [endpoint, .random(in: 0 ... 11), endpoint & 0x80 | .random(in: 0 ... 2), 0, 0, .random(in: 0 ... 3)]
                            + [endpoints.randomElement()!, 0, length, 0] + payload
                    case 101: body = [endpoint, 0, length, 0, 0, 0, 0, 0, 0, 0] + payload
                    case 102, 103: body = [endpoint, 0, length, 0] + payload
                    default: break
                    }
                    try await guest.send(type, id: .random(in: 0 ... 20), body)
                }
            } catch is MalformedData {}
        }
    }
}
