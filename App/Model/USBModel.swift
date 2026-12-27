import Foundation
import Observation
import SpiceClient
import SpiceTransport
import SpiceUSB

/// The USB devices of this Mac, and which virtual machine has them.
@Observable
final class USBModel {
    struct Use: Equatable {
        let session: SessionModel.ID
        var isReady = false
    }

    private(set) var devices: [AttachedUSBDevice] = []
    private(set) var uses: [AttachedUSBDevice.ID: Use] = [:]
    @ObservationIgnored private var tasks: [AttachedUSBDevice.ID: Task<Void, Never>] = [:]
    @ObservationIgnored private var watching: Task<Void, Never>?

    /// Called when the first virtual machine that can use the devices is there.
    func watch() {
        guard watching == nil else { return }
        watching = Task { [weak self] in
            for await devices in AttachedUSBDevice.updates() {
                self?.devices = devices.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            }
        }
    }

    func connect(_ device: AttachedUSBDevice, to session: SessionModel) {
        guard uses[device.id] == nil, let usb = session.usb else { return }
        uses[device.id] = Use(session: session.id)
        tasks[device.id] = Task { [weak self, weak session] in
            var wasReady = false
            do {
                let remote = RemoteUSBDevice(id: device.registryID)
                try await remote.checkHelper()
                try await device.unmountVolumes()
                try await usb.redirect(remote) {
                    Task { @MainActor in self?.uses[device.id]?.isReady = true }
                }
            } catch {
                wasReady = self?.uses[device.id]?.isReady == true
                // Unplugging the device or closing the virtual machine are not problems.
                let isExpected = error is CancellationError || error is TransportError
                    || wasReady && error as? USBRedirectionError == .device(.notFound)
                if !isExpected { session?.usbError = ErrorText.describeUSB(error) }
                await device.mountVolumes()
            }
            self?.uses[device.id] = nil
            self?.tasks[device.id] = nil
        }
    }

    func disconnect(_ device: AttachedUSBDevice) {
        tasks[device.id]?.cancel()
    }
}

extension AttachedUSBDevice {
    var title: String {
        if name.isEmpty {
            let code = String(format: "%04x:%04x", id.vendorID, id.productID)
            return String(localized: "USB device \(code)")
        }
        return vendor.isEmpty || name.localizedCaseInsensitiveContains(vendor) ? name : "\(vendor) \(name)"
    }

    var symbol: String {
        switch kind {
        case .storage: "externaldrive"
        case .input: "keyboard"
        case .audio: "headphones"
        case .video: "web.camera"
        case .printer: "printer"
        case .network: "network"
        case .smartCard: "creditcard"
        case .other: "cable.connector"
        }
    }
}
