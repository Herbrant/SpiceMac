import Foundation
import IOKit
import IOKit.usb

/// A device plugged into this Mac that can be given to a virtual machine.
public struct AttachedUSBDevice: Sendable, Equatable, Identifiable {
    /// Stays the same when the device is reset, unlike its entry in the I/O Registry.
    public struct ID: Sendable, Hashable {
        public let location: UInt32
        public let vendorID: UInt16
        public let productID: UInt16
    }

    public enum Kind: Sendable {
        case storage, input, audio, video, printer, network, smartCard, other
    }

    public let id: ID
    /// Identifier of its entry in the I/O Registry.
    public let registryID: UInt64
    /// Empty if the device does not say it.
    public let name: String
    public let vendor: String
    public let kind: Kind
    /// Audio and video need isochronous transfers, that are not supported.
    public let isSupported: Bool

    public init(id: ID, registryID: UInt64, name: String, vendor: String, interfaceClasses: Set<UInt8>) {
        self.id = id
        self.registryID = registryID
        self.name = name
        self.vendor = vendor
        isSupported = interfaceClasses.isDisjoint(with: [0x01, 0x0E, 0x10])
        let kinds: [(UInt8, Kind)] = [
            (0x0E, .video), (0x01, .audio), (0x10, .video), (0x08, .storage), (0x07, .printer), (0x0B, .smartCard),
            (0x02, .network), (0xE0, .network), (0x03, .input),
        ]
        kind = kinds.first { interfaceClasses.contains($0.0) }?.1 ?? .other
    }

    /// Nil for what must stay with the Mac: hubs and built-in devices.
    init?(service: io_service_t) {
        guard IOObjectConformsTo(service, "IOUSBHostDevice") != 0 else { return nil }
        var registryID: UInt64 = 0
        var table: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryGetRegistryEntryID(service, &registryID) == KERN_SUCCESS,
              IORegistryEntryCreateCFProperties(service, &table, nil, 0) == KERN_SUCCESS,
              let properties = table?.takeRetainedValue() as? [String: Any]
        else { return nil }
        func number(_ key: String) -> Int { (properties[key] as? NSNumber)?.intValue ?? 0 }
        func text(_ keys: String...) -> String {
            keys.lazy.compactMap { properties[$0] as? String }.first.map(Self.clean) ?? ""
        }
        func isSet(_ key: String) -> Bool {
            (properties[key] as? Bool) == true || ["yes", "true"].contains((properties[key] as? String)?.lowercased())
        }
        guard number("bDeviceClass") != 9, !isSet("Built-In"), !isSet("non-removable") else { return nil }
        let classes = Self.children(of: service, conformingTo: "IOUSBHostInterface").compactMap {
            (IORegistryEntryCreateCFProperty($0.service, "bInterfaceClass" as CFString, nil, 0)?.takeRetainedValue() as? NSNumber)?
                .uint8Value
        }
        self.init(
            id: ID(
                location: UInt32(truncatingIfNeeded: number("locationID")),
                vendorID: UInt16(truncatingIfNeeded: number("idVendor")),
                productID: UInt16(truncatingIfNeeded: number("idProduct"))),
            registryID: registryID, name: text("USB Product Name", "kUSBProductString"),
            vendor: text("USB Vendor Name", "kUSBVendorString"),
            interfaceClasses: Set(classes).union([UInt8(truncatingIfNeeded: number("bDeviceClass"))]))
    }

    /// The names come from the device and are shown to the user.
    private static func clean(_ text: String) -> String {
        String(text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(80))
            .trimmingCharacters(in: .whitespaces)
    }

    /// The devices plugged in now, and again at each change.
    public static func updates() -> AsyncStream<[AttachedUSBDevice]> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let monitor = Monitor { continuation.yield(all()) }
            continuation.onTermination = { _ in monitor.stop() }
            monitor.start()
        }
    }

    static func all() -> [AttachedUSBDevice] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iterator) == KERN_SUCCESS
        else { return [] }
        return Service.all(iterator).compactMap { AttachedUSBDevice(service: $0.service) }
    }

    /// The entries of a class below another one.
    static func children(of service: io_service_t, conformingTo name: String, recursively: Bool = false) -> [Service] {
        var iterator: io_iterator_t = 0
        let options = recursively ? IOOptionBits(kIORegistryIterateRecursively) : 0
        guard IORegistryEntryCreateIterator(service, kIOServicePlane, options, &iterator) == KERN_SUCCESS else { return [] }
        return Service.all(iterator).filter { IOObjectConformsTo($0.service, name) != 0 }
    }
}

/// Owns a reference to an entry of the I/O Registry.
final class Service {
    let service: io_service_t

    init(_ service: io_service_t) { self.service = service }
    deinit { IOObjectRelease(service) }

    static func all(_ iterator: io_iterator_t) -> [Service] {
        defer { IOObjectRelease(iterator) }
        var list: [Service] = []
        while case let service = IOIteratorNext(iterator), service != 0 { list.append(Service(service)) }
        return list
    }
}

/// Tells when USB devices come and go.
private final class Monitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "MetalSpice.usb.monitor")
    private let changed: () -> Void
    private var port: IONotificationPortRef?
    private var iterators: [io_iterator_t] = []

    init(changed: @escaping () -> Void) { self.changed = changed }

    func start() {
        queue.async { [self] in
            guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return changed() }
            self.port = port
            IONotificationPortSetDispatchQueue(port, queue)
            // `stop` removes the notifications before this object can go.
            let context = Unmanaged.passUnretained(self).toOpaque()
            // The first is raised when macOS has found the drivers, thus the interfaces are known.
            for name in [kIOMatchedNotification, kIOTerminatedNotification] {
                var iterator: io_iterator_t = 0
                let status = IOServiceAddMatchingNotification(port, name, IOServiceMatching("IOUSBHostDevice"), { context, iterator in
                    let monitor = Unmanaged<Monitor>.fromOpaque(context!).takeUnretainedValue()
                    Monitor.drain(iterator)
                    monitor.changed()
                }, context, &iterator)
                guard status == KERN_SUCCESS else { continue }
                // This arms the notification.
                Self.drain(iterator)
                iterators.append(iterator)
            }
            changed()
        }
    }

    func stop() {
        queue.async { [self] in
            iterators.forEach { IOObjectRelease($0) }
            iterators = []
            if let port { IONotificationPortDestroy(port) }
            port = nil
        }
    }

    private static func drain(_ iterator: io_iterator_t) {
        while case let service = IOIteratorNext(iterator), service != 0 { IOObjectRelease(service) }
    }
}
