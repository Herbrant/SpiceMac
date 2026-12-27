import Foundation
import SpiceUSB
import SystemConfiguration

// Runs as root, started by launchd, and takes USB devices from macOS for MetalSpice.
// Its argument is the code signing requirement of who can use it.

guard CommandLine.arguments.count == 2, geteuid() == 0 else {
    FileHandle.standardError.write(Data("Started by launchd: see scripts/usb-helper.sh.\n".utf8))
    exit(EX_USAGE)
}

let service = USBServiceListener { user in
    // Who is not in front of the Mac must not take its devices.
    var console: uid_t = 0
    return SCDynamicStoreCopyConsoleUser(nil, &console, nil) != nil && console != 0 && user == console
} makeDevice: {
    HostUSBDevice(registryID: $0)
}
let listener = NSXPCListener(machServiceName: USBServiceListener.name)
listener.setConnectionCodeSigningRequirement(CommandLine.arguments[1])
listener.delegate = service
listener.resume()
dispatchMain()
