import Foundation
import SpiceUSB

/// A USB device made of a disk and a keyboard, as real drivers expect them.
final class SimulatedUSBDevice: USBDevice, @unchecked Sendable {
    static let blockSize = 512

    private struct Read {
        let length: Int
        let completion: Completion
    }

    /// Everything below belongs to this queue.
    private let queue = DispatchQueue(label: "simulated device")
    private var disk: Data
    private var reads: [UInt8: [Read]] = [:]
    /// What the disk sends next, one element for each packet that ends a transfer.
    private var output: [Data] = []
    private var stalled: Set<UInt8> = []
    /// Block and bytes that the guest is writing.
    private var write: (offset: Int, missing: Int, tag: Data)?
    private var lost: (@Sendable () -> Void)?
    private var log: [String] = []
    private let speed: Int

    init(disk: Data = Data(count: 64 * blockSize), speed: Int = 2) {
        self.disk = disk
        self.speed = speed
    }

    /// What happened, without the transfers.
    var events: [String] { queue.sync { log } }
    var contents: Data { queue.sync { disk } }
    var pendingReads: Int { queue.sync { reads.values.reduce(0) { $0 + $1.count } } }

    func unplug() {
        queue.async { [self] in
            log.append("unplug")
            endReads(.notFound)
            lost?()
            lost = nil
        }
    }

    /// Presses and releases a key of the HID usage table.
    func type(_ usage: UInt8) {
        queue.async { [self] in
            for key in [usage, 0] { reports.append(Data([0, 0, key, 0, 0, 0, 0, 0])) }
            serve()
        }
    }
    private var reports: [Data] = []

    // MARK: Descriptors

    static let deviceDescriptor = Data([18, 1, 0x00, 0x02, 0, 0, 0, 64, 0x09, 0x12, 0x01, 0x00, 0x34, 0x12, 1, 2, 3, 1])
    static let reportDescriptor = Data([
        0x05, 0x01, 0x09, 0x06, 0xA1, 0x01, 0x05, 0x07, 0x19, 0xE0, 0x29, 0xE7, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x08,
        0x81, 0x02, 0x95, 0x01, 0x75, 0x08, 0x81, 0x01, 0x95, 0x06, 0x75, 0x08, 0x15, 0x00, 0x25, 0x65, 0x05, 0x07, 0x19, 0x00,
        0x29, 0x65, 0x81, 0x00, 0xC0,
    ])
    static let configuration: Data = {
        let interfaces = Data([
            9, 4, 0, 0, 2, 0x08, 0x06, 0x50, 0, 7, 5, 0x81, 2, 0x00, 0x02, 0, 7, 5, 0x02, 2, 0x00, 0x02, 0,
            9, 4, 1, 0, 1, 0x03, 0x01, 0x01, 0, 9, 0x21, 0x11, 0x01, 0, 1, 0x22, UInt8(reportDescriptor.count), 0,
            7, 5, 0x83, 3, 8, 0, 4,
        ])
        return Data([9, 2, UInt8(interfaces.count + 9), 0, 2, 1, 0, 0xC0, 50]) + interfaces
    }()

    private func descriptor(_ value: UInt16) -> Data? {
        switch (value >> 8, value & 0xFF) {
        case (1, _): return Self.deviceDescriptor
        case (2, _): return Self.configuration
        case (3, 0): return Data([4, 3, 0x09, 0x04])
        case (3, let index):
            let text = ["MetalSpice", "Simulated Disk", "0123456789AB"][Int(min(index, 3)) - 1]
            return Data([UInt8(text.utf8.count * 2 + 2), 3]) + text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        case (0x22, _): return Self.reportDescriptor
        default: return nil
        }
    }

    // MARK: USBDevice

    func open(lost: @escaping @Sendable () -> Void) async throws(USBError) -> USBDeviceDescription {
        queue.sync {
            log.append("open")
            self.lost = lost
        }
        return USBDeviceDescription(speed: speed, device: Self.deviceDescriptor, configuration: Self.configuration)
    }

    func close() async {
        queue.sync {
            log.append("close")
            lost = nil
            endReads(.cancelled)
        }
    }

    private func endReads(_ error: USBError) {
        let pending = reads
        reads = [:]
        for read in pending.values.joined() { read.completion(USBTransferResult(error: error)) }
    }

    func control(_ setup: USBSetup, data: Data, completion: @escaping Completion) {
        queue.async { [self] in
            func reply(_ data: Data) {
                let data = Data(data.prefix(Int(setup.length)))
                completion(USBTransferResult(transferred: data.count, data: data))
            }
            switch (setup.requestType, setup.request) {
            case (0x80, 6), (0x81, 6):
                guard let data = descriptor(setup.value) else { return completion(USBTransferResult(error: .stalled)) }
                reply(data)
            case (0x80 ... 0x82, 0): reply(Data([0, 0]))
            case (0xA1, 0xFE): reply(Data([0]))
            case (0xA1, 1): reply(Data(count: 8))
            case (0x21, 0xFF):
                log.append("storage reset")
                output = []
                write = nil
                reply(Data())
            case (0x21, _): completion(USBTransferResult(transferred: data.count))
            default: completion(USBTransferResult(error: .stalled))
            }
        }
    }

    func transfer(endpoint: UInt8, stream: UInt32, data: Data, length: Int, completion: @escaping Completion) {
        queue.async { [self] in
            if stalled.contains(endpoint) { return completion(USBTransferResult(error: .stalled)) }
            switch endpoint {
            case 0x02:
                receive(data)
                completion(USBTransferResult(transferred: data.count))
            case 0x81, 0x83:
                reads[endpoint, default: []].append(Read(length: length, completion: completion))
            default: completion(USBTransferResult(error: .invalid))
            }
            serve()
        }
    }

    func abort(endpoint: UInt8, stream: UInt32) {
        queue.async { [self] in
            log.append("abort \(String(endpoint, radix: 16))")
            for read in reads.removeValue(forKey: endpoint) ?? [] { read.completion(USBTransferResult(error: .cancelled)) }
        }
    }

    func clearStall(endpoint: UInt8) async throws(USBError) {
        queue.sync {
            log.append("clear \(String(endpoint, radix: 16))")
            stalled.remove(endpoint)
        }
    }

    func setStreams(_ enabled: Bool, endpoint: UInt8) async throws(USBError) { throw .invalid }
    func selectAlternate(_ alternate: UInt8, interface: UInt8) async throws(USBError) { throw .invalid }

    func configure(_ value: UInt8) async throws(USBError) -> Data {
        queue.sync { log.append("configure \(value)") }
        return value == 1 ? Self.configuration : Data()
    }

    func reset() async throws(USBError) {
        queue.sync {
            log.append("reset")
            output = []
            write = nil
            stalled = []
        }
    }

    // MARK: The disk

    private func serve() {
        while let report = reports.first, var list = reads[0x83], !list.isEmpty {
            reports.removeFirst()
            list.removeFirst().completion(USBTransferResult(transferred: report.count, data: report))
            reads[0x83] = list
        }
        while let next = output.first, var list = reads[0x81], !list.isEmpty {
            let read = list.removeFirst()
            reads[0x81] = list
            let part = Data(next.prefix(read.length))
            // Only what fills the read exactly goes on in the next one.
            output[0] = Data(next.dropFirst(part.count))
            if output[0].isEmpty { output.removeFirst() }
            read.completion(USBTransferResult(transferred: part.count, data: part))
        }
    }

    private func status(_ tag: Data, _ status: UInt8, residue: Int = 0) {
        let residue = withUnsafeBytes(of: UInt32(residue).littleEndian) { Data($0) }
        output.append(Data("USBS".utf8) + tag + residue + Data([status]))
    }

    private func receive(_ data: Data) {
        if let (offset, missing, tag) = write {
            disk.replaceSubrange(offset ..< offset + data.count, with: data)
            if missing > data.count {
                write = (offset + data.count, missing - data.count, tag)
            } else {
                write = nil
                status(tag, 0)
            }
            return
        }
        guard data.count == 31, data.prefix(4) == Data("USBC".utf8) else {
            stalled = [0x81, 0x02]
            return
        }
        let bytes = [UInt8](data)
        let tag = Data(bytes[4 ..< 8])
        let command = Array(bytes[15...])
        let blocks = UInt32(disk.count / Self.blockSize)
        func big(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
        let offset = command[2 ... 5].reduce(0) { $0 << 8 | Int($1) } * Self.blockSize
        let count = (Int(command[7]) << 8 | Int(command[8])) * Self.blockSize
        func answer(_ data: Data) {
            output.append(data)
            status(tag, 0)
        }
        switch command[0] {
        case 0x00: status(tag, 0)
        case 0x03: answer(Data([0x70, 0, 5, 0, 0, 0, 0, 10, 0, 0, 0, 0, 0x20, 0, 0, 0, 0, 0]).prefix(Int(command[4])))
        case 0x12 where command[1] == 0:
            answer((Data([0, 0x80, 4, 2, 31, 0, 0, 0]) + Data("MetalSpcSimulated Disk  1.0 ".utf8)).prefix(Int(command[4])))
        case 0x25: answer(big(blocks - 1) + big(UInt32(Self.blockSize)))
        case 0x28 where offset + count <= disk.count: answer(Data(disk[offset ..< offset + count]))
        case 0x2A where offset + count <= disk.count: write = (offset, count, tag)
        case 0x1E, 0x1B, 0x35: status(tag, 0)
        default:
            // An unknown command that wants data: the guest must clear the stall to go on.
            log.append("refuse \(String(command[0], radix: 16))")
            let length = bytes[8 ..< 12].reversed().reduce(0) { $0 << 8 | Int($1) }
            if length > 0, bytes[12] & 0x80 != 0 {
                for read in reads.removeValue(forKey: 0x81) ?? [] { read.completion(USBTransferResult(error: .stalled)) }
                stalled.insert(0x81)
            }
            status(tag, 1, residue: length)
        }
    }
}
