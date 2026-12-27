import Foundation
import IOKit
import Synchronization
import Testing
@testable import SpiceUSB

/// Answers with what it was asked.
private final class EchoDevice: USBDevice {
    struct State {
        var lost: (@Sendable () -> Void)?
        var isClosed = false
    }
    let state = Mutex(State())

    func open(lost: @escaping @Sendable () -> Void) async throws(USBError) -> USBDeviceDescription {
        state.withLock { $0.lost = lost }
        return USBDeviceDescription(speed: 2, device: Data([1, 2]), configuration: Data([3]))
    }
    func close() async { state.withLock { $0.isClosed = true } }
    func control(_ setup: USBSetup, data: Data, completion: @escaping Completion) {
        completion(USBTransferResult(transferred: Int(setup.length), data: Data([setup.requestType, setup.request, UInt8(setup.value), UInt8(setup.index)]) + data))
    }
    func transfer(endpoint: UInt8, stream: UInt32, data: Data, length: Int, completion: @escaping Completion) {
        completion(endpoint == 0 ? USBTransferResult(error: .stalled, transferred: 3) : USBTransferResult(transferred: length, data: data))
    }
    func abort(endpoint: UInt8, stream: UInt32) {}
    func clearStall(endpoint: UInt8) async throws(USBError) { throw .timedOut }
    func setStreams(_ enabled: Bool, endpoint: UInt8) async throws(USBError) {}
    func selectAlternate(_ alternate: UInt8, interface: UInt8) async throws(USBError) {}
    func configure(_ value: UInt8) async throws(USBError) -> Data { Data([value]) }
    func reset() async throws(USBError) { throw .notFound }
}

/// The two sides of the helper, in this process and without root.
@Suite(.timeLimit(.minutes(1))) struct USBServiceTests {
    private final class Helper {
        let device = EchoDevice()
        let service: USBServiceListener
        let listener = NSXPCListener.anonymous()

        init(accepts: Bool = true, requirement: String? = nil) {
            service = USBServiceListener { _ in accepts } makeDevice: { [device] _ in device }
            listener.delegate = service
            if let requirement { listener.setConnectionCodeSigningRequirement(requirement) }
            listener.resume()
        }
        deinit { listener.invalidate() }

        func connect() -> RemoteUSBDevice {
            RemoteUSBDevice(id: 1, connection: NSXPCConnection(listenerEndpoint: listener.endpoint))
        }
    }

    private func transfer(_ device: RemoteUSBDevice, _ endpoint: UInt8, _ data: Data, _ length: Int) async -> USBTransferResult {
        await withCheckedContinuation { continuation in
            device.transfer(endpoint: endpoint, stream: 0, data: data, length: length) { continuation.resume(returning: $0) }
        }
    }

    @Test func everyRequest() async throws {
        let helper = Helper()
        let remote = helper.connect()
        try await remote.checkHelper()
        let description = try await remote.open {}
        #expect(description == USBDeviceDescription(speed: 2, device: Data([1, 2]), configuration: Data([3])))
        let setup = USBSetup(requestType: 0x21, request: 9, value: 7, index: 1, length: 2)
        let control = await withCheckedContinuation { continuation in
            remote.control(setup, data: Data([8, 9])) { continuation.resume(returning: $0) }
        }
        #expect(control == USBTransferResult(transferred: 2, data: Data([0x21, 9, 7, 1, 8, 9])))
        let large = Data(repeating: 7, count: 3 << 20)
        #expect(await transfer(remote, 2, large, large.count) == USBTransferResult(transferred: large.count, data: large))
        #expect(await transfer(remote, 0, Data(), 1) == USBTransferResult(error: .stalled, transferred: 3))
        #expect(await transfer(remote, 2, Data(), 1 << 40).error == .invalid)
        #expect(await transfer(remote, 2, Data(), -1).error == .invalid)
        #expect(try await remote.configure(5) == Data([5]))
        await #expect(throws: USBError.timedOut) { try await remote.clearStall(endpoint: 1) }
        await #expect(throws: USBError.notFound) { try await remote.reset() }
        await remote.close()
        #expect(helper.device.state.withLock { $0.isClosed })
        #expect(await transfer(remote, 2, Data(), 1).error == .notFound)
    }

    @Test func ordered() async throws {
        let helper = Helper()
        let remote = helper.connect()
        _ = try await remote.open {}
        let (results, output) = AsyncStream<Int>.makeStream()
        for length in 0 ..< 500 { remote.transfer(endpoint: 1, stream: 0, data: Data(), length: length) { output.yield($0.transferred) } }
        var seen: [Int] = []
        for await result in results {
            seen.append(result)
            if seen.count == 500 { break }
        }
        #expect(seen == Array(0 ..< 500))
    }

    /// The device goes back to macOS if the application crashes.
    @Test func applicationGone() async throws {
        let helper = Helper()
        var remote: RemoteUSBDevice? = helper.connect()
        _ = try await remote!.open {}
        remote = nil
        for _ in 0 ..< 200 where !helper.device.state.withLock({ $0.isClosed }) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(helper.device.state.withLock { $0.isClosed })
    }

    @Test func deviceGone() async throws {
        let helper = Helper()
        let remote = helper.connect()
        let (lost, signal) = AsyncStream<Void>.makeStream()
        _ = try await remote.open { signal.finish() }
        helper.device.state.withLock { $0.lost }?()
        for await _ in lost {}
        #expect(await transfer(remote, 2, Data(), 1).error == .notFound)
    }

    @Test func refused() async throws {
        let other = Helper(accepts: false)
        await #expect(throws: USBError.noHelper) { try await other.connect().open {} }
        // The code signature of someone else.
        let stranger = Helper(requirement: "identifier \"someone.else\"")
        await #expect(throws: USBError.noHelper) { try await stranger.connect().open {} }
        await #expect(throws: USBError.noHelper) { try await stranger.connect().checkHelper() }
    }

    /// Without root macOS does not give its devices, and this one does not exist either.
    @Test func noSuchDevice() async throws {
        await #expect(throws: USBError.notFound) { try await HostUSBDevice(registryID: 1).open {} }
    }

    @Test func listStartsAtOnce() async throws {
        var devices = AttachedUSBDevice.updates().makeAsyncIterator()
        let list = await devices.next()
        #expect(list != nil)
    }

    @Test func kinds() {
        func device(_ classes: Set<UInt8>) -> AttachedUSBDevice {
            AttachedUSBDevice(
                id: .init(location: 1, vendorID: 2, productID: 3), registryID: 4, name: "", vendor: "", interfaceClasses: classes)
        }
        #expect(device([0, 8]).kind == .storage && device([0, 8]).isSupported)
        #expect(device([0, 1, 3]).kind == .audio && !device([0, 1, 3]).isSupported)
        #expect(device([0xFF]).kind == .other)
    }

    /// With a disk image, that macOS mounts as it does with a USB disk.
    @Test func disksAreUnmounted() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "metalspice-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appending(path: "disk.dmg").path, mount = folder.appending(path: "mount").path
        try Self.hdiutil("create", "-size", "4m", "-fs", "HFS+", "-volname", "MetalSpiceTest", image)
        let output = try Self.hdiutil("attach", "-nobrowse", "-mountpoint", mount, image)
        let disk = try #require(output.split(whereSeparator: \.isWhitespace).first).dropFirst(5)
        defer { _ = try? Self.hdiutil("detach", "-force", "/dev/\(disk)") }
        let service = Service(IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, String(disk))))
        #expect(service.service != 0)

        let file = try FileHandle(forWritingTo: {
            FileManager.default.createFile(atPath: mount + "/open", contents: nil)
            return URL(filePath: mount + "/open")
        }())
        await #expect(throws: DiskInUse(volume: "MetalSpiceTest")) { try await AttachedUSBDevice.unmountVolumes(below: service) }
        try file.close()
        try await AttachedUSBDevice.unmountVolumes(below: service)
        #expect(!FileManager.default.fileExists(atPath: mount + "/open"))

        var id: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(service.service, &id)
        let device = AttachedUSBDevice(
            id: .init(location: 0, vendorID: 0, productID: 0), registryID: id, name: "", vendor: "", interfaceClasses: [8])
        await device.mountVolumes()
        #expect(try Self.hdiutil("info").contains("/Volumes/MetalSpiceTest"))
    }

    @discardableResult
    private static func hdiutil(_ arguments: String...) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/hdiutil")
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return String(decoding: data, as: UTF8.self)
    }
}
