import Foundation
import SpiceClient
import SpiceProtocol
import SpiceRenderer
import SpiceTransport
import SpiceUSB

/// What to tell the user about an error: what happened and what to do.
enum ErrorText {
    static func describe(_ error: any Error, info: ConnectionInfo) -> String {
        switch error {
        case let error as TransportError: transport(error, info: info)
        case let error as SessionError: session(error)
        case let error as MalformedData:
            String(localized: "The server sent data that SpiceMac does not understand (\(error.description)).")
        case let error as ConnectionInfo.ParseError: parse(error)
        case RendererError.noGPU: String(localized: "This Mac has no GPU that supports Metal.")
        case RendererError.outOfMemory: String(localized: "There is not enough memory for the display.")
        default: error.localizedDescription
        }
    }

    private static func transport(_ error: TransportError, info: ConnectionInfo) -> String {
        switch error {
        case .unreachable(let reason):
            if let server = info.sshServer {
                String(localized: "\(server) cannot reach \(info.host): \(reason)")
            } else if let proxy = info.proxy {
                String(localized: "The proxy \(proxy.host) cannot be reached: \(reason)")
            } else {
                String(localized: "\(info.host) cannot be reached: \(reason)")
            }
        case .timedOut: String(localized: "The server did not answer in time.")
        case .localNetworkDenied:
            String(localized: "macOS does not allow SpiceMac to use the local network. Allow it in System Settings, under Privacy & Security.")
        case .proxyRefused(401), .proxyRefused(403):
            String(localized: "The access ticket has expired. Download the connection file again.")
        case .proxyRefused(let status):
            String(localized: "The proxy refused the connection (HTTP \(status)).")
        case .untrustedCertificate(let reason):
            String(localized: "The identity of the server cannot be verified: \(reason)")
        case .tlsFailed(let reason): String(localized: "The secure connection failed: \(reason)")
        case .invalidCertificateAuthority: String(localized: "The CA certificate is not valid.")
        case .closed: String(localized: "The server closed the connection.")
        case .ssh(let error): ssh(error, server: info.sshServer ?? "")
        }
    }

    private static func ssh(_ error: SSHError, server: String) -> String {
        switch error {
        case .accessDenied:
            String(localized: "\(server) refused your SSH keys. SpiceMac cannot ask for a password: check that “ssh \(server)” works in Terminal without one.")
        case .unknownHost:
            String(localized: "The identity of \(server) is not known, or has changed. Connect once with “ssh \(server)” in Terminal to check it.")
        case .failed(let reason): String(localized: "The SSH connection to \(server) failed: \(reason)")
        }
    }

    static func describeUSB(_ error: any Error) -> String {
        switch error {
        case let error as DiskInUse:
            String(localized: "“\(error.volume)” is in use. Close its files, then try again.")
        case USBRedirectionError.noPort:
            String(localized: "The virtual machine has no free USB port. Disconnect another device first.")
        case USBRedirectionError.noAnswer:
            String(localized: "The virtual machine does not answer. Try again when it has started.")
        case USBRedirectionError.rejected:
            String(localized: "The virtual machine refused this device. Its USB controller may be too old for it.")
        case USBRedirectionError.isochronous: String(localized: "Audio and video devices are not supported.")
        case USBRedirectionError.device(let error), let error as USBError: usb(error)
        default: String(localized: "The device does not work as expected. Unplug it, then try again.")
        }
    }

    private static func usb(_ error: USBError) -> String {
        switch error {
        case .noHelper:
            String(localized: "The USB helper of SpiceMac is not running, or was started for another copy of the application. See “USB devices” in the README.")
        case .inUse: String(localized: "Another program is using this device. Quit it, then try again.")
        case .notPermitted: String(localized: "macOS does not allow SpiceMac to take this device.")
        case .notFound: String(localized: "The device is no longer connected to this Mac.")
        case .cancelled, .stalled, .timedOut, .overrun, .invalid, .failed:
            String(localized: "The device does not work as expected. Unplug it, then try again.")
        }
    }

    private static func session(_ error: SessionError) -> String {
        switch error {
        case .authenticationFailed: String(localized: "The password is wrong or has expired.")
        case .unsupportedAuthentication:
            String(localized: "The server requires SASL authentication, which is not supported yet.")
        case .refused(.needSecured):
            String(localized: "The server accepts only TLS connections. Enable TLS and check the port.")
        case .refused(.needUnsecured):
            String(localized: "The server does not accept TLS on this port.")
        case .refused: String(localized: "The server refused the connection.")
        case .handshakeTimedOut: String(localized: "The server did not answer in time.")
        case .migrated:
            String(localized: "The virtual machine moved to another host. Connect again.")
        case .noDisplay: String(localized: "This virtual machine has no display to show.")
        }
    }

    private static func parse(_ error: ConnectionInfo.ParseError) -> String {
        switch error {
        case .notAConnectionFile: String(localized: "This is not a connection file.")
        case .unsupportedType(let type):
            String(localized: "Only SPICE connections are supported, not “\(type)”.")
        case .missingHost: String(localized: "The address of the server is missing.")
        case .missingPort: String(localized: "The port of the server is missing.")
        case .invalidValue(let name): String(localized: "The value of “\(name)” is not valid.")
        }
    }
}
