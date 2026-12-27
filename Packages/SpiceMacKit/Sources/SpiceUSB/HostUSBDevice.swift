import Foundation
import IOKit
import IOUSBHost
import os

/// A device taken from the drivers of macOS. Only root can do it.
public actor HostUSBDevice: USBDevice {
    private static let log = Logger(subsystem: "SpiceMac", category: "usb")
    /// A device that does not answer to a control request within this time has a problem.
    private static let controlTimeout: TimeInterval = 5
    private static let appearanceTimeout: Duration = .seconds(5)

    private nonisolated let queue = DispatchSerialQueue(label: "SpiceMac.usb.device", qos: .userInitiated)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let registryID: UInt64
    private var lost: (@Sendable () -> Void)?
    private var device: IOUSBHostDevice?
    private var interfaces: [UInt8: IOUSBHostInterface] = [:]
    /// Each with the number of its interface.
    private var pipes: [UInt8: (interface: UInt8, pipe: IOUSBHostPipe)] = [:]
    private var streams: [UInt8: [UInt32: IOUSBHostStream]] = [:]
    /// Grows each time the device is taken: messages about the previous ones are old.
    private var generation = 0

    public init(registryID: UInt64) {
        self.registryID = registryID
    }

    // MARK: Taking and giving back

    public func open(lost: @escaping @Sendable () -> Void) async throws(USBError) -> USBDeviceDescription {
        let service = Service(IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(registryID)))
        // The application shows the same list, but this process is the one that decides.
        guard service.service != 0, AttachedUSBDevice(service: service.service) != nil else { throw .notFound }
        self.lost = lost
        do {
            let device = try await capture(service, configuration: nil)
            guard let descriptor = device.deviceDescriptor else { throw USBError.failed }
            let speeds = [1: 1, 2: 0, 3: 2, 4: 3, 5: 3, 6: 3]
            let speed = IORegistryEntryCreateCFProperty(service.service, "USBSpeed" as CFString, nil, 0)?.takeRetainedValue() as? Int
            return USBDeviceDescription(
                speed: speeds[speed ?? 0] ?? 255, device: Data(bytes: descriptor, count: MemoryLayout<IOUSBDeviceDescriptor>.size),
                configuration: configuration)
        } catch {
            await close()
            throw error as? USBError ?? USBError(error)
        }
    }

    public func close() async {
        lost = nil
        release()
    }

    private func release() {
        generation += 1
        pipes = [:]
        streams = [:]
        interfaces.values.forEach { $0.destroy() }
        interfaces = [:]
        // This also resets the device, and macOS looks for its drivers again.
        device?.destroy()
        device = nil
    }

    private func capture(_ service: Service, configuration value: UInt8?) async throws -> IOUSBHostDevice {
        generation += 1
        let current = generation
        // The framework keeps a reference of its own.
        IOObjectRetain(service.service)
        let device = try IOUSBHostDevice(
            __ioService: service.service, options: .deviceCapture, queue: nil
        ) { [weak self] _, message, _ in
            // kIOMessageServiceIsTerminated
            guard message == 0xE000_0010, let self else { return }
            self.queue.async { self.assumeIsolated { $0.terminated(current) } }
        }
        self.device = device
        let value = value ?? device.configurationDescriptor?.pointee.bConfigurationValue
            ?? (try? device.configurationDescriptor(with: 0))?.pointee.bConfigurationValue
        if let value { try await select(value) }
        return device
    }

    private func terminated(_ generation: Int) {
        guard generation == self.generation, let lost else { return }
        self.lost = nil
        release()
        lost()
    }

    // MARK: Configuration

    private var configuration: Data {
        guard let descriptor = device?.configurationDescriptor else { return Data() }
        return Data(bytes: descriptor, count: Int(UInt16(littleEndian: descriptor.pointee.wTotalLength)))
    }

    /// Without looking for the drivers of macOS, then opens every interface.
    private func select(_ value: UInt8) async throws {
        guard let device else { throw USBError.notFound }
        pipes = [:]
        streams = [:]
        interfaces.values.forEach { $0.destroy() }
        interfaces = [:]
        do {
            try device.__configure(withValue: Int(value), matchInterfaces: false)
        } catch where UInt32(truncatingIfNeeded: (error as NSError).code) == 0xE000_5002 {
            // kUSBHostReturnRedundant: it was already like this.
        }
        guard value != 0, let descriptor = device.configurationDescriptor else { return }
        // They appear a moment later, and those of before can still be there.
        let deadline = ContinuousClock.now + Self.appearanceTimeout
        while true {
            do {
                try openInterfaces(of: device, count: Int(descriptor.pointee.bNumInterfaces))
                return
            } catch {
                interfaces.values.forEach { $0.destroy() }
                interfaces = [:]
                guard ContinuousClock.now < deadline else { throw error }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    private func openInterfaces(of device: IOUSBHostDevice, count: Int) throws {
        for service in AttachedUSBDevice.children(of: device.ioService, conformingTo: "IOUSBHostInterface") {
            IOObjectRetain(service.service)
            let interface = try IOUSBHostInterface(
                __ioService: service.service, options: [], queue: nil, interestHandler: nil)
            interfaces[interface.interfaceDescriptor.pointee.bInterfaceNumber] = interface
        }
        if interfaces.count < count { throw USBError.failed }
    }

    public func configure(_ value: UInt8) async throws(USBError) -> Data {
        do {
            try await select(value)
            return configuration
        } catch { throw USBError(error) }
    }

    public func selectAlternate(_ alternate: UInt8, interface: UInt8) async throws(USBError) {
        guard let found = interfaces[interface] else { throw .invalid }
        // The other interfaces go on, and their transfers can still be cancelled.
        for (endpoint, pipe) in pipes where pipe.interface == interface {
            pipes[endpoint] = nil
            streams[endpoint] = nil
        }
        do { try found.selectAlternateSetting(Int(alternate)) } catch { throw USBError(error) }
    }

    /// On macOS the device goes away and comes back as a new one, that must be taken again.
    public func reset() async throws(USBError) {
        guard let old = device else { throw .notFound }
        do {
            guard let identity = AttachedUSBDevice(service: old.ioService) else { throw USBError.notFound }
            let value = old.configurationDescriptor?.pointee.bConfigurationValue
            generation += 1
            pipes = [:]
            streams = [:]
            interfaces.values.forEach { $0.destroy() }
            interfaces = [:]
            try old.reset()
            old.destroy()
            device = nil
            let deadline = ContinuousClock.now + Self.appearanceTimeout
            while ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
                guard let new = AttachedUSBDevice.all().first(where: {
                    $0.id == identity.id && $0.registryID != identity.registryID
                }) else { continue }
                let service = Service(IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(new.registryID)))
                guard service.service != 0 else { continue }
                _ = try await capture(service, configuration: value)
                return
            }
            throw USBError.notFound
        } catch { throw USBError(error) }
    }

    // MARK: Transfers

    private func pipe(_ endpoint: UInt8) -> IOUSBHostPipe? {
        if let found = pipes[endpoint] { return found.pipe }
        for (number, interface) in interfaces {
            guard let pipe = try? interface.copyPipe(withAddress: Int(endpoint)) else { continue }
            pipes[endpoint] = (number, pipe)
            return pipe
        }
        return nil
    }

    private func stream(_ stream: UInt32, endpoint: UInt8) -> IOUSBHostStream? {
        if let found = streams[endpoint]?[stream] { return found }
        let new = try? pipe(endpoint)?.copyStream(withStreamID: Int(stream))
        streams[endpoint, default: [:]][stream] = new
        return new
    }

    /// Answers when the framework does, or with the error of the call.
    private func start(
        input length: Int?, output: Data, _ completion: @escaping Completion,
        _ enqueue: (NSMutableData?, @escaping @Sendable (IOReturn, Int) -> Void) throws -> Void
    ) {
        let size = length ?? output.count
        // Nil is a packet without data.
        nonisolated(unsafe) let buffer = size == 0 ? nil : length == nil ? NSMutableData(data: output) : NSMutableData(length: size)
        do {
            try enqueue(buffer) { status, transferred in
                let count = min(max(0, transferred), size)
                let received = length == nil || count == 0 ? Data() : Data(bytes: buffer!.bytes, count: count)
                completion(USBTransferResult(error: USBError(status: status), transferred: count, data: received))
            }
        } catch {
            completion(USBTransferResult(error: USBError(error)))
        }
    }

    public nonisolated func control(_ setup: USBSetup, data: Data, completion: @escaping Completion) {
        queue.async { [self] in
            assumeIsolated { actor in
                guard let device = actor.device else { return completion(USBTransferResult(error: .notFound)) }
                let request = IOUSBDeviceRequest(
                    bmRequestType: setup.requestType, bRequest: setup.request, wValue: setup.value, wIndex: setup.index,
                    wLength: setup.length)
                actor.start(input: setup.isInput ? Int(setup.length) : nil, output: data, completion) {
                    try device.__enqueue(request, data: $0, completionTimeout: Self.controlTimeout, completionHandler: $1)
                }
            }
        }
    }

    public nonisolated func transfer(
        endpoint: UInt8, stream: UInt32, data: Data, length: Int, completion: @escaping Completion
    ) {
        queue.async { [self] in
            assumeIsolated { actor in
                actor.start(input: endpoint & 0x80 != 0 ? length : nil, output: data, completion) {
                    if stream == 0 {
                        guard let pipe = actor.pipe(endpoint) else { throw USBError.invalid }
                        try pipe.enqueueIORequest(with: $0, completionTimeout: 0, completionHandler: $1)
                    } else {
                        guard let stream = actor.stream(stream, endpoint: endpoint) else { throw USBError.invalid }
                        try stream.enqueueIORequest(with: $0, completionHandler: $1)
                    }
                }
            }
        }
    }

    public nonisolated func abort(endpoint: UInt8, stream: UInt32) {
        queue.async { [self] in
            assumeIsolated { actor in
                if stream == 0 {
                    try? actor.pipes[endpoint]?.pipe.__abort(with: .asynchronous)
                } else {
                    try? actor.streams[endpoint]?[stream]?.abort(with: .asynchronous)
                }
            }
        }
    }

    public func clearStall(endpoint: UInt8) async throws(USBError) {
        guard let pipe = pipe(endpoint) else { throw .invalid }
        do { try pipe.clearStall() } catch { throw USBError(error) }
    }

    public func setStreams(_ enabled: Bool, endpoint: UInt8) async throws(USBError) {
        guard let pipe = pipe(endpoint) else { throw .invalid }
        streams[endpoint] = nil
        do { try enabled ? pipe.enableStreams() : pipe.disableStreams() } catch { throw USBError(error) }
    }
}

extension USBError {
    /// Nil for success.
    init?(status: IOReturn) {
        switch UInt32(bitPattern: status) {
        case 0, 0xE000_02E7: return nil // kIOReturnUnderrun: less data than asked, which is normal.
        case 0xE000_5000, 0xE000_404F: self = .stalled // kUSBHostReturnPipeStalled, kIOUSBPipeStalled
        case 0xE000_02EB: self = .cancelled // kIOReturnAborted
        case 0xE000_02D6, 0xE000_4051: self = .timedOut // kIOReturnTimeout, kIOUSBTransactionTimeout
        case 0xE000_02E8: self = .overrun // kIOReturnOverrun
        case 0xE000_02C0, 0xE000_02D9: self = .notFound // kIOReturnNoDevice, kIOReturnNotAttached
        case 0xE000_02C1, 0xE000_02E2: self = .notPermitted // kIOReturnNotPrivileged, kIOReturnNotPermitted
        case 0xE000_02C5, 0xE000_02D5: self = .inUse // kIOReturnExclusiveAccess, kIOReturnBusy
        case 0xE000_02C2: self = .invalid // kIOReturnBadArgument
        default: self = .failed
        }
    }

    init(_ error: any Error) {
        if let error = error as? USBError {
            self = error
        } else {
            self = USBError(status: IOReturn(truncatingIfNeeded: (error as NSError).code)) ?? .failed
        }
    }
}
