import Foundation
import SpiceProtocol
import SpiceUSB
import Synchronization
import Testing
@testable import SpiceClient

// Together with the others that use the desktop: its server keeps one client.
extension DesktopTests {
    /// The guest of `TestServer/run.sh desktop` uses simulated devices, through the interface of the helper.
    @Suite struct USB {
        /// The helper, without root and in this process.
        final class Helper: Sendable {
            private let service: USBServiceListener
            private nonisolated(unsafe) let listener = NSXPCListener.anonymous()

            init(_ device: any USBDevice) {
                service = USBServiceListener { $0 == getuid() } makeDevice: { _ in device }
                listener.delegate = service
                listener.resume()
            }

            deinit { listener.invalidate() }

            func device() -> RemoteUSBDevice {
                RemoteUSBDevice(id: 1, connection: NSXPCConnection(listenerEndpoint: listener.endpoint))
            }
        }

        /// Plugs a device, and waits until the guest has it.
        private func plug(_ device: any USBDevice, _ session: SpiceSession) async throws -> Task<Void, any Error> {
            for _ in 0 ..< 100 where session.usb.portCount < 2 { try await Task.sleep(for: .milliseconds(50)) }
            #expect(session.usb.portCount == 2)
            let (attached, signal) = AsyncStream<Void>.makeStream()
            let task = Task {
                defer { signal.finish() }
                try await session.usb.redirect(device) { signal.finish() }
            }
            for await _ in attached {}
            return task
        }

        private func wait(for command: String, _ matches: (String) -> Bool) async throws -> String {
            var answer = ""
            for _ in 0 ..< 40 {
                answer = try await TestServer.shell(command)
                if matches(answer) { return answer }
                try await Task.sleep(for: .milliseconds(200))
            }
            Issue.record("\(command): \(answer)")
            return answer
        }

        @Test func disk() async throws {
            let client = try await DesktopTests.Client(TestServer.info("desktop"))
            let size = 4 << 20
            let content = Data((0 ..< size / 4).flatMap { withUnsafeBytes(of: UInt32($0) &* 2_654_435_761) { Array($0) } })
            let device = SimulatedUSBDevice(disk: content)
            let helper = Helper(device)
            defer { withExtendedLifetime(helper) {} }
            let task = try await plug(helper.device(), client.session)
            _ = try await wait(for: "ls /dev/sd?") { $0.contains("/dev/sda") }
            #expect(try await TestServer.shell("lsusb -v -d 1209:0001 2>/dev/null | grep -E 'iProduct|bcdDevice'").contains("Simulated Disk"))

            #expect(try await TestServer.shell("cat /sys/block/sda/size").contains("\(size / 512)"))
            let read = try await TestServer.shell("dd if=/dev/sda bs=1M iflag=direct 2>/dev/null | cksum")
            let expected = try await TestServer.cksum(content)
            #expect(read.contains(expected))

            _ = try await TestServer.shell("mke2fs -q -F /dev/sda; mkdir -p /mnt/usb; mount /dev/sda /mnt/usb; echo ciao > /mnt/usb/a; umount /mnt/usb; sync")
            #expect(device.contents.range(of: Data("ciao\n".utf8)) != nil)
            // The guest resets the device while it gets to know it, and macOS must not notice.
            #expect(!device.events.contains("reset"), "\(device.events)")

            task.cancel()
            try await task.value
            #expect(device.events.last == "close")
            _ = try await wait(for: "ls /dev/sd? 2>&1") { $0.contains("No such file") }
        }

        @Test func keyboard() async throws {
            let client = try await DesktopTests.Client(TestServer.info("desktop"))
            let device = SimulatedUSBDevice()
            let helper = Helper(device)
            defer { withExtendedLifetime(helper) {} }
            let task = try await plug(helper.device(), client.session)
            defer { task.cancel() }
            _ = try await wait(for: "ls /dev/input/by-id/ 2>&1") { $0.contains("Simulated_Disk") }
            // It reads the events for two seconds.
            async let events = TestServer.shell("timeout 2 evtest /dev/input/by-id/*Simulated_Disk*event-kbd 2>&1 | grep 'value 1'")
            try await Task.sleep(for: .seconds(1))
            for usage in 4 ..< 14 { device.type(UInt8(usage)) }
            let keys = try await events
            for key in "ABCDEFGHIJ" { #expect(keys.contains("KEY_\(key))"), "\(keys)") }
        }

        /// Twice on the same channel, and two devices together.
        @Test func plugAgain() async throws {
            let client = try await DesktopTests.Client(TestServer.info("desktop"))
            for _ in 0 ..< 2 {
                let devices = [SimulatedUSBDevice(), SimulatedUSBDevice()]
                var tasks: [Task<Void, any Error>] = []
                for device in devices { tasks.append(try await plug(device, client.session)) }
                _ = try await wait(for: "ls /dev/sd?") { $0.contains("sda") && $0.contains("sdb") }
                await #expect(throws: USBRedirectionError.noPort) { try await client.session.usb.redirect(SimulatedUSBDevice()) }
                tasks.forEach { $0.cancel() }
                for task in tasks { try await task.value }
            }
        }

        @Test func unplugged() async throws {
            let client = try await DesktopTests.Client(TestServer.info("desktop"))
            let device = SimulatedUSBDevice()
            let helper = Helper(device)
            defer { withExtendedLifetime(helper) {} }
            let task = try await plug(helper.device(), client.session)
            _ = try await wait(for: "ls /dev/sd?") { $0.contains("sda") }
            device.unplug()
            await #expect(throws: USBRedirectionError.device(.notFound)) { try await task.value }
            _ = try await wait(for: "ls /dev/sd? 2>&1") { $0.contains("No such file") }
        }

        /// The device goes back to macOS also when the session ends.
        @Test func sessionEnds() async throws {
            let device = SimulatedUSBDevice()
            var client: DesktopTests.Client? = try await DesktopTests.Client(TestServer.info("desktop"))
            let helper = Helper(device)
            defer { withExtendedLifetime(helper) {} }
            let task = try await plug(helper.device(), client!.session)
            client = nil
            await #expect(throws: (any Error).self) { try await task.value }
            for _ in 0 ..< 20 where device.events.last != "close" { try await Task.sleep(for: .milliseconds(50)) }
            #expect(device.events.last == "close")
        }
    }
}

extension TestServer {
    static func cksum(_ data: Data) async throws -> String {
        let file = FileManager.default.temporaryDirectory.appending(path: "metalspice-\(UUID()).bin")
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/cksum")
        process.arguments = [file.path]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let text = String(decoding: try output.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
        return text.split(separator: " ").prefix(2).joined(separator: " ")
    }
}
