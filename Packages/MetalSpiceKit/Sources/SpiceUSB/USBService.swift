import Foundation

/// What the application can ask to the helper, which runs as root. Kept as small as possible: the
/// data of the virtual machine is interpreted in the application, never here.
///
/// A connection has one device. When it ends for any reason, macOS gets the device back.
@objc(MetalSpiceUSBService) protocol USBServiceProtocol {
    typealias Reply = @Sendable (_ error: Int, _ transferred: Int, _ data: Data) -> Void

    /// `device` is the identifier of its entry in the I/O Registry.
    func open(_ device: UInt64, reply: @escaping @Sendable (_ error: Int, _ speed: Int, _ device: Data, _ configuration: Data) -> Void)
    func close(reply: @escaping Reply)
    func control(requestType: UInt8, request: UInt8, value: UInt16, index: UInt16, length: UInt16, data: Data, reply: @escaping Reply)
    func transfer(endpoint: UInt8, stream: UInt32, data: Data, length: Int, reply: @escaping Reply)
    func abort(endpoint: UInt8, stream: UInt32)
    func clearStall(endpoint: UInt8, reply: @escaping Reply)
    func setStreams(_ enabled: Bool, endpoint: UInt8, reply: @escaping Reply)
    func selectAlternate(_ alternate: UInt8, interface: UInt8, reply: @escaping Reply)
    func configure(_ value: UInt8, reply: @escaping Reply)
    func reset(reply: @escaping Reply)
}

/// The side of the helper: offers devices to the applications that are allowed to use them.
public final class USBServiceListener: NSObject, NSXPCListenerDelegate, Sendable {
    /// Name of the Mach service.
    public static let name = "io.github.herbrant.MetalSpice.usb"
    /// More than any driver asks for at once.
    static let maximumLength = 16 << 20

    private let accepts: @Sendable (_ user: uid_t) -> Bool
    private let makeDevice: @Sendable (UInt64) -> any USBDevice

    /// `accepts` tells whether a user can have devices, `makeDevice` gives the device with an
    /// identifier. Set this as the delegate of a listener, that must check the code signature.
    public init(accepts: @escaping @Sendable (uid_t) -> Bool, makeDevice: @escaping @Sendable (UInt64) -> any USBDevice) {
        self.accepts = accepts
        self.makeDevice = makeDevice
    }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard accepts(connection.effectiveUserIdentifier) else { return false }
        nonisolated(unsafe) weak let link = connection
        let session = USBServiceSession(makeDevice: makeDevice) { link?.invalidate() }
        connection.exportedInterface = NSXPCInterface(with: USBServiceProtocol.self)
        connection.exportedObject = session
        connection.invalidationHandler = { session.end() }
        connection.resume()
        return true
    }
}

/// One connection. Its methods run one after the other.
private final class USBServiceSession: NSObject, USBServiceProtocol, @unchecked Sendable {
    private let makeDevice: @Sendable (UInt64) -> any USBDevice
    private let lost: @Sendable () -> Void
    private let lock = NSLock()
    private var device: (any USBDevice)?
    private var hasEnded = false

    init(makeDevice: @escaping @Sendable (UInt64) -> any USBDevice, lost: @escaping @Sendable () -> Void) {
        self.makeDevice = makeDevice
        self.lost = lost
    }

    func end() {
        let device = lock.withLock {
            hasEnded = true
            defer { self.device = nil }
            return self.device
        }
        guard let device else { return }
        Task { await device.close() }
    }

    func open(_ id: UInt64, reply: @escaping @Sendable (Int, Int, Data, Data) -> Void) {
        let device: (any USBDevice)? = lock.withLock {
            guard self.device == nil, !hasEnded else { return nil }
            self.device = makeDevice(id)
            return self.device
        }
        guard let device else { return reply(USBError.invalid.rawValue, 0, Data(), Data()) }
        Task {
            do throws(USBError) {
                let description = try await device.open(lost: lost)
                // The application may have left in the meantime.
                if lock.withLock({ hasEnded }) { return await device.close() }
                reply(0, description.speed, description.device, description.configuration)
            } catch {
                lock.withLock { self.device = nil }
                reply(error.rawValue, 0, Data(), Data())
            }
        }
    }

    func close(reply: @escaping Reply) {
        let device = lock.withLock {
            defer { self.device = nil }
            return self.device
        }
        Task {
            await device?.close()
            reply(0, 0, Data())
        }
    }

    private var current: (any USBDevice)? { lock.withLock { device } }

    func control(
        requestType: UInt8, request: UInt8, value: UInt16, index: UInt16, length: UInt16, data: Data,
        reply: @escaping Reply
    ) {
        let setup = USBSetup(requestType: requestType, request: request, value: value, index: index, length: length)
        guard let current, setup.isInput || data.count == Int(length) else {
            return reply(USBError.invalid.rawValue, 0, Data())
        }
        current.control(setup, data: data) { reply($0.error?.rawValue ?? 0, $0.transferred, $0.data) }
    }

    func transfer(endpoint: UInt8, stream: UInt32, data: Data, length: Int, reply: @escaping Reply) {
        guard let current, (0 ... USBServiceListener.maximumLength).contains(length) else {
            return reply(USBError.invalid.rawValue, 0, Data())
        }
        current.transfer(endpoint: endpoint, stream: stream, data: data, length: length) {
            reply($0.error?.rawValue ?? 0, $0.transferred, $0.data)
        }
    }

    func abort(endpoint: UInt8, stream: UInt32) {
        current?.abort(endpoint: endpoint, stream: stream)
    }

    private func perform(
        _ reply: @escaping Reply, _ work: @escaping @Sendable (any USBDevice) async throws(USBError) -> Data
    ) {
        guard let current else { return reply(USBError.notFound.rawValue, 0, Data()) }
        Task {
            do throws(USBError) {
                reply(0, 0, try await work(current))
            } catch {
                reply(error.rawValue, 0, Data())
            }
        }
    }

    func clearStall(endpoint: UInt8, reply: @escaping Reply) {
        perform(reply) { (device) throws(USBError) in
            try await device.clearStall(endpoint: endpoint)
            return Data()
        }
    }

    func setStreams(_ enabled: Bool, endpoint: UInt8, reply: @escaping Reply) {
        perform(reply) { (device) throws(USBError) in
            try await device.setStreams(enabled, endpoint: endpoint)
            return Data()
        }
    }

    func selectAlternate(_ alternate: UInt8, interface: UInt8, reply: @escaping Reply) {
        perform(reply) { (device) throws(USBError) in
            try await device.selectAlternate(alternate, interface: interface)
            return Data()
        }
    }

    func configure(_ value: UInt8, reply: @escaping Reply) {
        perform(reply) { (device) throws(USBError) in try await device.configure(value) }
    }

    func reset(reply: @escaping Reply) {
        perform(reply) { (device) throws(USBError) in
            try await device.reset()
            return Data()
        }
    }
}
