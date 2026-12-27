import Foundation
import Synchronization

/// A device that the helper has taken on behalf of the application.
public final class RemoteUSBDevice: USBDevice {
    private struct State {
        var lost: (@Sendable () -> Void)?
        var isOpen = false
    }

    private let id: UInt64
    /// Its methods can be called from any thread.
    private nonisolated(unsafe) let connection: NSXPCConnection
    private let state = Mutex(State())

    /// `id` identifies the device in the I/O Registry.
    public convenience init(id: UInt64) {
        self.init(id: id, connection: NSXPCConnection(machServiceName: USBServiceListener.name, options: .privileged))
    }

    package init(id: UInt64, connection: NSXPCConnection) {
        self.id = id
        self.connection = connection
        connection.remoteObjectInterface = NSXPCInterface(with: USBServiceProtocol.self)
        // The helper ends the connection when the device is gone.
        connection.invalidationHandler = { [weak self] in self?.ended() }
        connection.interruptionHandler = { [weak self] in
            self?.connection.invalidate()
        }
        connection.resume()
    }

    deinit { connection.invalidate() }

    private func ended() {
        state.withLock { state in
            defer { state = State() }
            return state.isOpen ? state.lost : nil
        }?()
    }

    /// Either `failure` or the reply of the call runs, once.
    private func service(_ failure: @escaping @Sendable () -> Void) -> any USBServiceProtocol {
        connection.remoteObjectProxyWithErrorHandler { _ in failure() } as! any USBServiceProtocol
    }

    /// Fails if the helper is not there, without touching the device.
    public func checkHelper() async throws(USBError) {
        do { try await perform { $0.close(reply: $1) } } catch { throw .noHelper }
    }

    public func open(lost: @escaping @Sendable () -> Void) async throws(USBError) -> USBDeviceDescription {
        state.withLock { $0.lost = lost }
        let result: Result<USBDeviceDescription, USBError> = await withCheckedContinuation { continuation in
            service { continuation.resume(returning: .failure(.noHelper)) }.open(id) { error, speed, device, configuration in
                continuation.resume(returning: error == 0
                    ? .success(USBDeviceDescription(speed: speed, device: device, configuration: configuration))
                    : .failure(USBError(rawValue: error) ?? .failed))
            }
        }
        if case .success = result { state.withLock { $0.isOpen = true } }
        return try result.get()
    }

    public func close() async {
        state.withLock { $0 = State() }
        _ = try? await perform { $0.close(reply: $1) }
        connection.invalidate()
    }

    /// Without the helper the device is gone, and `lost` tells it.
    @discardableResult
    private func perform(
        _ call: (any USBServiceProtocol, @escaping USBServiceProtocol.Reply) -> Void
    ) async throws(USBError) -> Data {
        let result: Result<Data, USBError> = await withCheckedContinuation { continuation in
            call(service { continuation.resume(returning: .failure(.notFound)) }) { error, _, data in
                continuation.resume(returning: error == 0 ? .success(data) : .failure(USBError(rawValue: error) ?? .failed))
            }
        }
        return try result.get()
    }

    private func reply(_ completion: @escaping Completion) -> USBServiceProtocol.Reply {
        { error, transferred, data in
            completion(USBTransferResult(
                error: error == 0 ? nil : USBError(rawValue: error) ?? .failed, transferred: transferred, data: data))
        }
    }

    public func control(_ setup: USBSetup, data: Data, completion: @escaping Completion) {
        service { completion(USBTransferResult(error: .notFound)) }.control(
            requestType: setup.requestType, request: setup.request, value: setup.value, index: setup.index,
            length: setup.length, data: data, reply: reply(completion))
    }

    public func transfer(endpoint: UInt8, stream: UInt32, data: Data, length: Int, completion: @escaping Completion) {
        service { completion(USBTransferResult(error: .notFound)) }.transfer(
            endpoint: endpoint, stream: stream, data: data, length: length, reply: reply(completion))
    }

    public func abort(endpoint: UInt8, stream: UInt32) {
        service {}.abort(endpoint: endpoint, stream: stream)
    }

    public func clearStall(endpoint: UInt8) async throws(USBError) {
        try await perform { $0.clearStall(endpoint: endpoint, reply: $1) }
    }

    public func setStreams(_ enabled: Bool, endpoint: UInt8) async throws(USBError) {
        try await perform { $0.setStreams(enabled, endpoint: endpoint, reply: $1) }
    }

    public func selectAlternate(_ alternate: UInt8, interface: UInt8) async throws(USBError) {
        try await perform { $0.selectAlternate(alternate, interface: interface, reply: $1) }
    }

    public func configure(_ value: UInt8) async throws(USBError) -> Data {
        try await perform { $0.configure(value, reply: $1) }
    }

    public func reset() async throws(USBError) {
        try await perform { $0.reset(reply: $1) }
    }
}
