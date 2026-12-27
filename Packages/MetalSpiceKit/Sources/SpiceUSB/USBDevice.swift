import Foundation

/// Raw values travel between the application and the helper.
public enum USBError: Int, Error, Sendable {
    case cancelled = 1, stalled, timedOut, overrun, invalid, failed
    /// Unplugged, or already given to someone else.
    case notFound
    /// Another program does not let it go.
    case inUse
    /// Only root can take a device from macOS.
    case notPermitted
    /// It is not running, or it does not accept this copy of the application.
    case noHelper
}

/// The setup packet of a control transfer.
public struct USBSetup: Sendable, Equatable {
    public var requestType: UInt8
    public var request: UInt8
    public var value: UInt16
    public var index: UInt16
    public var length: UInt16

    public init(requestType: UInt8, request: UInt8, value: UInt16, index: UInt16, length: UInt16) {
        self.requestType = requestType
        self.request = request
        self.value = value
        self.index = index
        self.length = length
    }

    public var isInput: Bool { requestType & 0x80 != 0 }
}

/// What a device says of itself, as it said it.
public struct USBDeviceDescription: Sendable, Equatable {
    /// Low, full, high, super: from 0 to 3.
    public var speed: Int
    public var device: Data
    /// The configuration in use with all its interfaces, empty without one.
    public var configuration: Data

    public init(speed: Int, device: Data, configuration: Data) {
        self.speed = speed
        self.device = device
        self.configuration = configuration
    }
}

public struct USBTransferResult: Sendable, Equatable {
    public var error: USBError?
    /// Bytes that moved, in either direction. A transfer that fails can have moved some.
    public var transferred: Int
    /// What the device sent.
    public var data: Data

    public init(error: USBError? = nil, transferred: Int = 0, data: Data = Data()) {
        self.error = error
        self.transferred = transferred
        self.data = data
    }
}

/// A USB device taken from macOS.
///
/// Transfers start in the order of the calls. Each completion runs once, on any thread, and never
/// before the call has returned.
public protocol USBDevice: AnyObject, Sendable {
    typealias Completion = @Sendable (USBTransferResult) -> Void

    /// `lost` runs when the device is gone, unless `close` was called.
    func open(lost: @escaping @Sendable () -> Void) async throws(USBError) -> USBDeviceDescription
    /// Stops everything and gives the device back.
    func close() async

    func control(_ setup: USBSetup, data: Data, completion: @escaping Completion)
    /// Sends `data` or receives at most `length` bytes, according to the direction of the endpoint.
    /// `stream` is 0 for an endpoint without streams.
    func transfer(endpoint: UInt8, stream: UInt32, data: Data, length: Int, completion: @escaping Completion)
    /// The transfers in progress end with `cancelled`.
    func abort(endpoint: UInt8, stream: UInt32)

    // The following need an endpoint, an interface or a device without transfers in progress.

    func clearStall(endpoint: UInt8) async throws(USBError)
    func setStreams(_ enabled: Bool, endpoint: UInt8) async throws(USBError)
    func selectAlternate(_ alternate: UInt8, interface: UInt8) async throws(USBError)
    /// Returns the new configuration with its interfaces.
    func configure(_ value: UInt8) async throws(USBError) -> Data
    /// The configuration stays the same, with every alternate setting back to 0.
    func reset() async throws(USBError)
}
