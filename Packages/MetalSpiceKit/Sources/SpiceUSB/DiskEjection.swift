import DiskArbitration
import Foundation
import IOKit

/// A disk that cannot be unmounted, because a program has files open on it.
public struct DiskInUse: Error, Equatable {
    /// Name of the volume.
    public let volume: String
}

extension AttachedUSBDevice {
    /// Unmounts the volumes of a disk: taking it from macOS while they are mounted loses data.
    public func unmountVolumes() async throws {
        try await Self.unmountVolumes(below: service())
    }

    /// For when the device stays with the Mac after all.
    public func mountVolumes() async {
        guard let device = try? service() else { return }
        try? await Self.forEachDisk(below: device) { disk, _ in
            _ = await Self.wait { DADiskMount(disk, nil, DADiskMountOptions(kDADiskMountOptionDefault), $0, $1) }
        }
    }

    private func service() throws -> Service {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(registryID))
        guard service != 0 else { throw USBError.notFound }
        return Service(service)
    }

    static func unmountVolumes(below device: Service) async throws {
        try await forEachDisk(below: device) { disk, description in
            guard description[kDADiskDescriptionVolumePathKey] != nil else { return }
            let isUnmounted = await wait { DADiskUnmount(disk, DADiskUnmountOptions(kDADiskUnmountOptionDefault), $0, $1) }
            if !isUnmounted { throw DiskInUse(volume: description[kDADiskDescriptionVolumeNameKey] as? String ?? "") }
        }
    }

    /// Partitions, and the volumes inside an APFS container, are entries below that of the disk.
    private static func forEachDisk(below device: Service, _ body: (DADisk, [CFString: Any]) async throws -> Void) async throws {
        guard let session = DASessionCreate(nil) else { throw USBError.failed }
        DASessionSetDispatchQueue(session, DispatchQueue(label: "MetalSpice.usb.disks"))
        defer { DASessionSetDispatchQueue(session, nil) }
        for media in children(of: device.service, conformingTo: "IOMedia", recursively: true) {
            guard let disk = DADiskCreateFromIOMedia(nil, session, media.service),
                  let description = DADiskCopyDescription(disk) as? [CFString: Any]
            else { continue }
            try await body(disk, description)
        }
    }

    /// Whether an operation succeeded.
    private static func wait(_ start: (@escaping DADiskUnmountCallback, UnsafeMutableRawPointer) -> Void) async -> Bool {
        await withCheckedContinuation { continuation in
            start({ _, dissenter, context in
                Unmanaged<Box>.fromOpaque(context!).takeRetainedValue().continuation.resume(returning: dissenter == nil)
            }, Unmanaged.passRetained(Box(continuation)).toOpaque())
        }
    }

    private final class Box {
        let continuation: CheckedContinuation<Bool, Never>
        init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }
    }
}
