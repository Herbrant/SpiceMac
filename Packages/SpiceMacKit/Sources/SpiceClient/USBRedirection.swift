import SpiceUSB
import Synchronization

/// Gives the USB devices of this Mac to the virtual machine.
public final class USBRedirection: Sendable {
    private struct State {
        var ports: [USBPort] = []
        var busy: Set<UInt8> = []
    }

    private let state = Mutex(State())

    /// How many devices the virtual machine can have at the same time.
    public var portCount: Int { state.withLock { $0.ports.count } }

    /// Gives a device to the guest until the task is cancelled, or throws when something else ends it.
    /// `attached` runs when the guest has it. On return, macOS has the device back.
    public func redirect(_ device: any USBDevice, attached: @escaping @Sendable () -> Void = {}) async throws {
        let port = state.withLock { state in
            let port = state.ports.filter { !state.busy.contains($0.id) }.min { $0.id < $1.id }
            if let port { state.busy.insert(port.id) }
            return port
        }
        guard let port else { throw USBRedirectionError.noPort }
        defer { _ = state.withLock { $0.busy.remove(port.id) } }
        try await port.redirect(device, attached: attached)
    }

    func add(_ port: USBPort) { state.withLock { $0.ports.append(port) } }
    func remove(_ port: USBPort) { state.withLock { state in state.ports.removeAll { $0 === port } } }
}
