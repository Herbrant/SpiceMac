import SpiceUSB
import SwiftUI

/// The devices of this Mac: those with a check mark are in the virtual machine.
struct USBMenu: View {
    let session: SessionModel
    let usb: USBModel

    var body: some View {
        if session.usbPorts == 0 {
            Text("This virtual machine has no USB redirection device")
        } else if usb.devices.isEmpty {
            Text("No USB devices are connected to this Mac")
        } else {
            ForEach(usb.devices.filter(\.isSupported)) { device in
                Toggle(title(device), systemImage: device.symbol, isOn: isConnected(device))
                    .disabled(isElsewhere(device))
            }
            let others = usb.devices.filter { !$0.isSupported }
            if !others.isEmpty {
                Section("Audio and video devices are not supported") {
                    ForEach(others) { device in
                        Button(device.title, systemImage: device.symbol) {}
                            .disabled(true)
                    }
                }
            }
        }
    }

    private func isElsewhere(_ device: AttachedUSBDevice) -> Bool {
        usb.uses[device.id].map { $0.session != session.id } ?? false
    }

    private func title(_ device: AttachedUSBDevice) -> String {
        if isElsewhere(device) { return String(localized: "\(device.title) (in use by another virtual machine)") }
        if usb.uses[device.id]?.isReady == false { return String(localized: "\(device.title) (connecting…)") }
        return device.title
    }

    private func isConnected(_ device: AttachedUSBDevice) -> Binding<Bool> {
        Binding { usb.uses[device.id]?.session == session.id } set: { connect in
            if connect { usb.connect(device, to: session) } else { usb.disconnect(device) }
        }
    }
}
