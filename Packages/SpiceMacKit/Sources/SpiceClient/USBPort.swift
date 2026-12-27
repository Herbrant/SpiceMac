import Foundation
import os
import SpiceProtocol
import SpiceTransport
import SpiceUSB

/// Why a device is not in the virtual machine, or not any more.
public enum USBRedirectionError: Error, Equatable {
    /// The virtual machine has no free channel for USB devices.
    case noPort
    /// The virtual machine does not answer on the channel.
    case noAnswer
    /// The virtual machine does not want the device.
    case rejected
    /// Audio and video devices need transfers that cannot wait for the network.
    case isochronous
    case device(USBError)
}

/// One USB redirection channel: a port of the virtual machine where a device can be plugged.
///
/// It stays open for the whole session, because the password can expire right after the start.
actor USBPort {
    private static let log = Logger(subsystem: "SpiceMac", category: "usb")
    private static let answerTimeout: Duration = .seconds(5)
    /// What the guest can have in progress: far more than a USB controller does.
    private static let maximumPendingBytes = 64 << 20
    private static let maximumPendingMessages = 4096
    /// Reads kept in progress on an interrupt endpoint, so that no event is lost.
    private static let interruptReads = 4

    /// Transfers with the same endpoint and stream happen in order.
    private struct Lane: Hashable {
        var endpoint: UInt8
        var stream: UInt32 = 0
    }

    private struct Transfer {
        let id: UInt64
        let lane: Lane
        let isBulk: Bool
        let data: Data
        let length: Int
        /// Its key in `submissions` while the device has it.
        var submission: Int?
    }

    private struct Queue {
        var transfers: [Transfer] = []
        /// Cancelled by the guest, but the device still has them.
        var leaving: Set<Int> = []
        /// macOS cancels all the transfers of an endpoint together. Until they have all come back
        /// nothing new starts, then those that the guest did not cancel start again.
        var isAborting = false
    }

    /// Reads that start again as soon as they end.
    private struct Receiver {
        let isBulk: Bool
        let stream: UInt32
        let length: Int
        var nextID: UInt64 = 0
    }

    /// What the device is doing. It takes memory until the device has finished, whatever the guest wants.
    private struct Submission {
        enum Purpose {
            case control(UInt64, USBControlPacket)
            case transfer(Lane)
            case receiver(UInt8)
            /// Nobody waits for it any more.
            case stopped
        }

        var purpose: Purpose
        let bytes: Int
    }

    private struct Attachment {
        let device: any USBDevice
        let ended: AsyncThrowingStream<Never, any Error>.Continuation
        var configuration: USBConfiguration?
        /// The settings that are not 0, by interface.
        var alternates: [UInt8: UInt8] = [:]
        var endpoints: [UInt8: USBEndpoint] = [:]
        /// Nothing has changed the device since the last reset, so that another one is useless.
        /// Guests reset a device several times while they get to know it, and on macOS a reset
        /// makes it disappear for a moment.
        var isPristine = true
        var queues: [Lane: Queue] = [:]
        var receivers: [UInt8: Receiver] = [:]
        var submissions: [Int: Submission] = [:]
        /// Those of the submissions and of the transfers that wait in the queues.
        var pendingBytes = 0
    }

    nonisolated let id: UInt8
    /// Completions must arrive in order: tasks do not grant it, a queue does.
    private nonisolated let queue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let output: @Sendable (Data) -> Void
    private let close: @Sendable () -> Void
    private var codec = USBMessageCodec()
    private var isClosed = false
    /// The guest has not yet seen that the last device is gone: what it sends is still for that one.
    private var awaitsAck = false
    private var attachment: Attachment?
    private var lastSubmission = 0
    /// Changing the device takes a while, and what comes after must wait.
    private var isChanging = false
    private var waiting: [(UInt64, USBGuestMessage)] = []
    private var waitingBytes = 0

    init(id: UInt8, output: @escaping @Sendable (Data) -> Void, close: @escaping @Sendable () -> Void) {
        self.id = id
        self.output = output
        self.close = close
        queue = DispatchSerialQueue(label: "SpiceMac.usb.port", qos: .userInitiated)
    }

    private nonisolated func perform(_ work: @escaping @Sendable (isolated USBPort) -> Void) {
        queue.async { self.assumeIsolated { work($0) } }
    }

    // MARK: Channel

    /// Receives until the channel ends, which always throws.
    func run(_ link: ChannelLink) async throws {
        defer { end() }
        start()
        try await link.run { message in
            if ServerMessage.USB(rawValue: message.type) == .data { try receive(message.body) }
        }
    }

    func start() { output(codec.hello(version: "SpiceMac")) }

    func end() {
        isClosed = true
        attachment?.ended.finish(throwing: TransportError.closed)
    }

    func receive(_ data: Data) throws {
        codec.append(data)
        while let (id, message) = try codec.next() {
            if isChanging {
                waitingBytes += message.payloadSize
                guard waiting.count < Self.maximumPendingMessages, waitingBytes <= Self.maximumPendingBytes
                else { throw MalformedData("too many USB messages") }
                waiting.append((id, message))
            } else {
                try handle(message, id)
            }
        }
    }

    private func send(_ message: USBHostMessage, id: UInt64 = 0) {
        output(codec.encode(message, id: id))
    }

    // MARK: Device

    /// Gives a device to the guest until the task is cancelled, or throws when something else ends it.
    func redirect(_ device: any USBDevice, attached: @Sendable () -> Void) async throws {
        // First of all, so that the Mac does not lose the device for nothing.
        try await waitForGuest()
        let description: USBDeviceDescription
        do {
            description = try await device.open { [weak self] in
                self?.perform { $0.attachment?.ended.finish(throwing: USBRedirectionError.device(.notFound)) }
            }
        } catch {
            throw USBRedirectionError.device(error)
        }
        do {
            let ended = try attach(device, description)
            attached()
            for try await _ in ended {}
        } catch {
            await detach(device)
            throw error
        }
        await detach(device)
    }

    private func waitForGuest() async throws {
        let deadline = ContinuousClock.now + Self.answerTimeout
        while !codec.isReady || awaitsAck {
            if isClosed { throw TransportError.closed }
            guard ContinuousClock.now < deadline else { throw USBRedirectionError.noAnswer }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func attach(
        _ device: any USBDevice, _ description: USBDeviceDescription
    ) throws -> AsyncThrowingStream<Never, any Error> {
        if isClosed { throw TransportError.closed }
        let descriptor = try USBDeviceDescriptor(parsing: description.device)
        let configuration = description.configuration.isEmpty ? nil : try USBConfiguration(parsing: description.configuration)
        if configuration?.isIsochronous == true { throw USBRedirectionError.isochronous }
        let (ended, signal) = AsyncThrowingStream<Never, any Error>.makeStream()
        attachment = Attachment(device: device, ended: signal, configuration: configuration)
        sendInterfaces()
        send(.deviceConnect(descriptor, USBSpeed(rawValue: UInt8(clamping: description.speed)) ?? .unknown))
        return ended
    }

    private func detach(_ device: any USBDevice) async {
        if attachment != nil {
            attachment = nil
            waiting = []
            waitingBytes = 0
            isChanging = false
            if !isClosed {
                send(.deviceDisconnect)
                awaitsAck = codec.supports(.disconnectAck)
            }
        }
        await device.close()
    }

    /// Tells the guest what the device is made of now.
    private func sendInterfaces() {
        guard let attachment else { return }
        let interfaces = attachment.configuration?.interfaces(alternates: attachment.alternates) ?? []
        let control = [0x00, 0x80].map {
            USBEndpoint(address: $0, type: .control, interval: 0, interface: 0, maximumPacketSize: 64)
        }
        let endpoints = control + interfaces.flatMap(\.endpoints)
        self.attachment!.endpoints = Dictionary(endpoints.map { ($0.address, $0) }) { first, _ in first }
        send(.interfaceInfo(interfaces))
        send(.endpointInfo(endpoints))
    }

    // MARK: Messages

    private func handle(_ message: USBGuestMessage, _ id: UInt64) throws {
        switch message {
        case .hello(let version):
            Self.log.info("USB port \(self.id) of \(version, privacy: .public)")
            return
        case .disconnectAck:
            awaitsAck = false
            return
        case .filter: return
        default: break
        }
        guard let attachment else { return }
        switch message {
        case .hello, .disconnectAck, .filter: break
        case .filterReject: attachment.ended.finish(throwing: USBRedirectionError.rejected)
        case .reset:
            if !attachment.isPristine { change { try await $0.reset($1) } }
        case .getConfiguration:
            send(.configurationStatus(.success, configuration: attachment.configuration?.value ?? 0), id: id)
        case .setConfiguration(let value):
            guard attachment.configuration?.value ?? 0 != value || !attachment.alternates.isEmpty else {
                return send(.configurationStatus(.success, configuration: value), id: id)
            }
            change { try await $0.configure(value, $1, id) }
        case .getAlternate(let interface):
            send(.alternateStatus(.success, interface: interface, alternate: attachment.alternates[interface] ?? 0), id: id)
        case .setAlternate(let alternate, let interface):
            guard attachment.configuration?.settings.contains(where: { $0.number == interface && $0.alternate == alternate }) == true
            else { return send(.alternateStatus(.invalid, interface: interface, alternate: 0), id: id) }
            change { try await $0.select(alternate, interface: interface, $1, id) }
        case .startIsochronous(let endpoint), .isochronous(let endpoint):
            send(.isochronousStatus(.stalled, endpoint: endpoint), id: id)
        case .stopIsochronous(let endpoint): send(.isochronousStatus(.success, endpoint: endpoint), id: id)
        case .startInterruptReceiving(let endpoint):
            guard let found = attachment.endpoints[endpoint], found.type == .interrupt, found.isInput,
                  found.maximumPacketSize > 0, attachment.receivers[endpoint] == nil
            else { return send(.interruptReceivingStatus(.stalled, endpoint: endpoint), id: id) }
            try startReceiver(endpoint, Receiver(isBulk: false, stream: 0, length: found.maximumPacketSize), Self.interruptReads)
            send(.interruptReceivingStatus(.success, endpoint: endpoint), id: id)
        case .stopInterruptReceiving(let endpoint):
            stop { $0 == endpoint }
            send(.interruptReceivingStatus(.success, endpoint: endpoint), id: id)
        case .startBulkReceiving(let endpoint, let stream, let length, let transfers):
            guard let found = attachment.endpoints[endpoint], found.type == .bulk, found.isInput,
                  found.maximumPacketSize > 0, attachment.receivers[endpoint] == nil, (1 ... 32).contains(transfers),
                  length > 0, length <= 1 << 20, Int(length) % found.maximumPacketSize == 0
            else { return send(.bulkReceivingStatus(.stalled, endpoint: endpoint, stream: stream), id: id) }
            try startReceiver(endpoint, Receiver(isBulk: true, stream: stream, length: Int(length)), Int(transfers))
            send(.bulkReceivingStatus(.success, endpoint: endpoint, stream: stream), id: id)
        case .stopBulkReceiving(let endpoint, let stream):
            stop { $0 == endpoint }
            send(.bulkReceivingStatus(.success, endpoint: endpoint, stream: stream), id: id)
        case .allocateStreams(let mask, let count): change { await $0.setStreams(count, mask, $1, id) }
        case .freeStreams(let mask): change { await $0.setStreams(0, mask, $1, id) }
        case .cancel: cancel(id)
        case .control(let packet, let data): try control(packet, data, id)
        case .bulk(let packet, let data):
            guard attachment.endpoints[packet.endpoint]?.type == .bulk else {
                return send(.bulk(packet, .invalid, transferred: 0, Data()), id: id)
            }
            try add(Transfer(
                id: id, lane: Lane(endpoint: packet.endpoint, stream: packet.stream), isBulk: true, data: data,
                length: packet.length))
        case .interrupt(let endpoint, let data):
            guard let found = attachment.endpoints[endpoint], found.type == .interrupt, !found.isInput,
                  data.count <= found.maximumPacketSize
            else { return send(.interrupt(endpoint: endpoint, .invalid, transferred: 0, Data()), id: id) }
            try add(Transfer(id: id, lane: Lane(endpoint: endpoint), isBulk: false, data: data, length: data.count))
        }
    }

    // MARK: Changes of the device

    /// Runs `work` while the following messages wait. If it throws, the device is not usable.
    private func change(_ work: @escaping @Sendable (isolated USBPort, any USBDevice) async throws -> Void) {
        guard let attachment else { return }
        isChanging = true
        self.attachment!.isPristine = false
        Task {
            do {
                try await work(self, attachment.device)
            } catch {
                attachment.ended.finish(throwing: USBRedirectionError.device(error as? USBError ?? .failed))
            }
            // Another device can have taken the place in the meantime.
            guard self.attachment?.device === attachment.device else { return }
            isChanging = false
            do {
                while !waiting.isEmpty, !isChanging {
                    let (id, message) = waiting.removeFirst()
                    waitingBytes -= message.payloadSize
                    try handle(message, id)
                }
            } catch {
                Self.log.error("USB port \(self.id): \(error)")
                close()
            }
        }
    }

    private func reset(_ device: any USBDevice) async throws {
        stop(notify: true) { _ in true }
        try await device.reset()
        guard attachment?.device === device else { return }
        forgetStopped()
        attachment!.isPristine = true
        if attachment!.alternates.isEmpty { return }
        attachment!.alternates = [:]
        sendInterfaces()
    }

    private func configure(_ value: UInt8, _ device: any USBDevice, _ id: UInt64) async throws {
        stop { _ in true }
        var status = USBTransferStatus.success
        do {
            let data = try await device.configure(value)
            guard attachment?.device === device else { return }
            forgetStopped()
            attachment!.configuration = value == 0 || data.isEmpty ? nil : try USBConfiguration(parsing: data)
            attachment!.alternates = [:]
        } catch let error as USBError where error != .notFound {
            guard attachment?.device === device else { return }
            status = USBTransferStatus(error)
        }
        sendInterfaces()
        send(.configurationStatus(status, configuration: attachment?.configuration?.value ?? 0), id: id)
    }

    private func select(_ alternate: UInt8, interface: UInt8, _ device: any USBDevice, _ id: UInt64) async throws {
        let endpoints = attachment?.endpoints ?? [:]
        stop { endpoints[$0]?.interface == interface }
        var status = USBTransferStatus.success
        do {
            try await device.selectAlternate(alternate, interface: interface)
            guard attachment?.device === device else { return }
            attachment!.alternates[interface] = alternate == 0 ? nil : alternate
            sendInterfaces()
        } catch where error != .notFound {
            guard attachment?.device === device else { return }
            status = USBTransferStatus(error)
        }
        send(.alternateStatus(status, interface: interface, alternate: attachment?.alternates[interface] ?? 0), id: id)
    }

    /// `endpoints` has a bit for each endpoint. A count of 0 frees the streams.
    private func setStreams(_ count: UInt32, _ mask: UInt32, _ device: any USBDevice, _ id: UInt64) async {
        let addresses = (0 ..< 32).filter { mask & 1 << UInt32($0) != 0 }.map(USBEndpoint.address)
        stop { addresses.contains($0) }
        var status = USBTransferStatus.success
        do throws(USBError) {
            for address in addresses {
                guard let endpoint = attachment?.endpoints[address], endpoint.type == .bulk, endpoint.maximumStreams >= count
                else { throw .invalid }
                try await device.setStreams(count > 0, endpoint: address)
            }
        } catch {
            status = USBTransferStatus(error)
        }
        guard attachment?.device === device else { return }
        send(.streamsStatus(status, endpoints: mask, count: count), id: id)
    }

    // MARK: Transfers

    private func submit(_ purpose: Submission.Purpose, _ bytes: Int) -> (Int, USBDevice.Completion) {
        lastSubmission += 1
        let key = lastSubmission
        attachment!.submissions[key] = Submission(purpose: purpose, bytes: bytes)
        attachment!.pendingBytes += bytes
        return (key, { [weak self] result in self?.perform { $0.completed(key, result) } })
    }

    /// Checks that there is memory for a transfer, which the guest can ask without sending anything.
    private func checkRoom(for bytes: Int) throws {
        guard attachment!.pendingBytes + bytes <= Self.maximumPendingBytes,
              attachment!.submissions.count < Self.maximumPendingMessages
        else { throw MalformedData("too many USB transfers at once") }
    }

    /// After a reset the device has nothing in progress, even if it does not say how each transfer ended.
    private func forgetStopped() {
        for (key, submission) in attachment!.submissions {
            guard case .stopped = submission.purpose else { continue }
            attachment!.submissions[key] = nil
            attachment!.pendingBytes -= submission.bytes
        }
    }

    private func control(_ packet: USBControlPacket, _ data: Data, _ id: UInt64) throws {
        func fail(_ status: USBTransferStatus) { send(.control(packet, status, transferred: 0, Data()), id: id) }
        let setup = USBSetup(
            requestType: packet.requestType, request: packet.request, value: packet.value, index: packet.index,
            length: packet.length)
        guard packet.endpoint & 0x7F == 0, USBEndpoint.isInput(packet.endpoint) == setup.isInput else { return fail(.invalid) }
        let endpoint = UInt8(truncatingIfNeeded: packet.index)
        switch (packet.requestType, packet.request) {
        case (0x00, 5), (0x00, 9), (0x01, 11):
            // The address belongs to macOS, the others have messages of their own.
            return fail(.invalid)
        case (0x02, 1) where packet.value == 0 && attachment!.endpoints[endpoint].map({ $0.type != .control }) == true:
            // macOS must know that the stall is over.
            return change { port, device in
                port.stop { $0 == endpoint }
                var status = USBTransferStatus.success
                do throws(USBError) {
                    try await device.clearStall(endpoint: endpoint)
                } catch {
                    if error == .notFound { throw error }
                    status = USBTransferStatus(error)
                }
                guard port.attachment?.device === device else { return }
                port.send(.control(packet, status, transferred: 0, Data()), id: id)
            }
        case (0x80 ... 0x82, _): break // It only reads.
        default: attachment!.isPristine = false
        }
        try checkRoom(for: Int(packet.length))
        let (_, completion) = submit(.control(id, packet), Int(packet.length))
        attachment!.device.control(setup, data: data, completion: completion)
    }

    private func add(_ transfer: Transfer) throws {
        attachment!.isPristine = false
        try checkRoom(for: transfer.length)
        guard attachment!.queues[transfer.lane]?.transfers.count ?? 0 < Self.maximumPendingMessages
        else { throw MalformedData("too many USB transfers at once") }
        attachment!.pendingBytes += transfer.length
        attachment!.queues[transfer.lane, default: Queue()].transfers.append(transfer)
        advance(transfer.lane)
    }

    /// Gives to the device the transfers that it can have now.
    private func advance(_ lane: Lane) {
        guard var queue = attachment?.queues[lane] else { return }
        if queue.isAborting, queue.leaving.isEmpty, queue.transfers.allSatisfy({ $0.submission == nil }) {
            queue.isAborting = false
        }
        if !queue.isAborting {
            for index in queue.transfers.indices where queue.transfers[index].submission == nil {
                let transfer = queue.transfers[index]
                attachment!.pendingBytes -= transfer.length // The submission counts it from now on.
                let (key, completion) = submit(.transfer(lane), transfer.length)
                queue.transfers[index].submission = key
                attachment!.device.transfer(
                    endpoint: lane.endpoint, stream: lane.stream, data: transfer.data, length: transfer.length,
                    completion: completion)
            }
        }
        attachment!.queues[lane] = queue.transfers.isEmpty && !queue.isAborting ? nil : queue
    }

    private func answer(_ transfer: Transfer, _ status: USBTransferStatus, _ result: USBTransferResult = USBTransferResult()) {
        if transfer.isBulk {
            let packet = USBBulkPacket(endpoint: transfer.lane.endpoint, stream: transfer.lane.stream, length: transfer.length)
            send(.bulk(packet, status, transferred: result.transferred, result.data), id: transfer.id)
        } else {
            send(.interrupt(endpoint: transfer.lane.endpoint, status, transferred: result.transferred, Data()), id: transfer.id)
        }
    }

    private func completed(_ key: Int, _ result: USBTransferResult) {
        guard let submission = attachment?.submissions.removeValue(forKey: key) else { return }
        attachment!.pendingBytes -= submission.bytes
        let status = result.error.map(USBTransferStatus.init) ?? .success
        switch submission.purpose {
        case .stopped: break
        case .control(let id, let packet):
            send(.control(packet, status, transferred: result.transferred, result.data), id: id)
        case .transfer(let lane):
            guard var queue = attachment!.queues[lane] else { return }
            if queue.leaving.remove(key) == nil, let index = queue.transfers.firstIndex(where: { $0.submission == key }) {
                if queue.isAborting, result.error == .cancelled, result.transferred == 0 {
                    attachment!.pendingBytes += queue.transfers[index].length // It waits again.
                    queue.transfers[index].submission = nil
                } else {
                    answer(queue.transfers.remove(at: index), status, result)
                }
            }
            attachment!.queues[lane] = queue
            advance(lane)
        case .receiver(let endpoint):
            guard var receiver = attachment!.receivers[endpoint] else { return }
            guard status == .success else { return receiverFailed(endpoint, receiver) }
            let message: USBHostMessage = receiver.isBulk
                ? .bufferedBulk(endpoint: endpoint, stream: receiver.stream, .success, result.data)
                : .interrupt(endpoint: endpoint, .success, transferred: result.data.count, result.data)
            send(message, id: receiver.nextID)
            receiver.nextID += 1
            attachment!.receivers[endpoint] = receiver
            receive(endpoint, receiver)
        }
    }

    private func cancel(_ id: UInt64) {
        for (key, submission) in attachment!.submissions {
            guard case .control(id, let packet) = submission.purpose else { continue }
            // It ends by itself after a while, without anyone waiting for it.
            attachment!.submissions[key]!.purpose = .stopped
            return send(.control(packet, .cancelled, transferred: 0, Data()), id: id)
        }
        for (lane, var queue) in attachment!.queues {
            guard let index = queue.transfers.firstIndex(where: { $0.id == id }) else { continue }
            let transfer = queue.transfers.remove(at: index)
            if let key = transfer.submission {
                queue.leaving.insert(key)
                if !queue.isAborting { attachment!.device.abort(endpoint: lane.endpoint, stream: lane.stream) }
                queue.isAborting = true
            } else {
                attachment!.pendingBytes -= transfer.length
            }
            attachment!.queues[lane] = queue
            answer(transfer, .cancelled)
            return
        }
    }

    // MARK: Receivers

    private func startReceiver(_ endpoint: UInt8, _ receiver: Receiver, _ count: Int) throws {
        try checkRoom(for: receiver.length * count)
        attachment!.isPristine = false
        attachment!.receivers[endpoint] = receiver
        for _ in 0 ..< count { receive(endpoint, receiver) }
    }

    private func receive(_ endpoint: UInt8, _ receiver: Receiver) {
        let (_, completion) = submit(.receiver(endpoint), receiver.length)
        attachment!.device.transfer(
            endpoint: endpoint, stream: receiver.stream, data: Data(), length: receiver.length, completion: completion)
    }

    /// The guest starts it again if it wants.
    private func receiverFailed(_ endpoint: UInt8, _ receiver: Receiver) {
        change { port, device in
            port.stop(notify: true) { $0 == endpoint }
            do throws(USBError) {
                try await device.clearStall(endpoint: endpoint)
            } catch {
                if error == .notFound { throw error }
            }
        }
    }

    /// Ends what is in progress on some endpoints. `notify` tells the guest that its receivers
    /// stopped, when it did not ask for it.
    private func stop(notify: Bool = false, _ matches: (UInt8) -> Bool) {
        guard let attachment else { return }
        for (key, submission) in attachment.submissions {
            switch submission.purpose {
            case .control, .stopped: continue
            case .transfer(let lane): if !matches(lane.endpoint) { continue }
            case .receiver(let endpoint): if !matches(endpoint) { continue }
            }
            self.attachment!.submissions[key]!.purpose = .stopped
        }
        for (lane, queue) in attachment.queues where matches(lane.endpoint) {
            self.attachment!.queues[lane] = nil
            attachment.device.abort(endpoint: lane.endpoint, stream: lane.stream)
            for transfer in queue.transfers {
                if transfer.submission == nil { self.attachment!.pendingBytes -= transfer.length }
                answer(transfer, .cancelled)
            }
        }
        for (endpoint, receiver) in attachment.receivers where matches(endpoint) {
            self.attachment!.receivers[endpoint] = nil
            attachment.device.abort(endpoint: endpoint, stream: receiver.stream)
            if notify {
                send(receiver.isBulk
                    ? .bulkReceivingStatus(.stalled, endpoint: endpoint, stream: receiver.stream)
                    : .interruptReceivingStatus(.stalled, endpoint: endpoint))
            }
        }
    }
}

extension USBTransferStatus {
    init(_ error: USBError) {
        self = switch error {
        case .cancelled: .cancelled
        case .stalled: .stalled
        case .timedOut: .timedOut
        case .overrun: .overrun
        case .invalid: .invalid
        case .failed, .notFound, .inUse, .notPermitted, .noHelper: .failed
        }
    }
}
