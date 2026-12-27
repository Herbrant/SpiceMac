import Foundation
import Observation
import SpiceClient
import SpiceProtocol
import SpiceRenderer
import SpiceTransport
import Synchronization

/// A window shows one monitor of a virtual machine. Number 0 is the main one.
nonisolated struct ScreenID: Codable, Hashable {
    let session: UUID
    let number: Int
}

/// One virtual machine, with a window for each of its monitors.
@Observable
final class SessionModel: Identifiable {
    enum State: Equatable {
        case connecting
        case connected
        /// `retry` tells whether a password was already refused.
        case needsPassword(retry: Bool)
        case failed(String, wasConnected: Bool)
        case disconnected
    }

    /// A monitor that the guest shows now.
    struct Screen: Equatable {
        let channel: UInt8
        /// Its identifier in the display channel.
        let monitor: UInt32
        /// Its place on the surface of the channel.
        let area: Rect

        var size: CGSize { CGSize(width: area.width, height: area.height) }
    }

    /// The most that a graphics card of QEMU has.
    private static let maximumMonitors = 4
    /// Identifiers from here on are not of a real monitor: the server chooses them.
    private static let maximumScreens = 16
    /// The window has this size for a while before the guest is asked to follow it.
    private static let resizeDelay: Duration = .milliseconds(300)

    nonisolated let id = UUID()
    private(set) var state = State.connecting
    private(set) var title: String
    private(set) var mouseMode = MouseMode.server
    private(set) var screens: [Int: Screen] = [:]
    /// The monitors that have a window.
    private(set) var openScreens: Set<Int> = [0]
    /// What the agent in the guest can do, nil without one.
    private(set) var agentFeatures: GuestAgent.Features?
    private(set) var unsupportedFeatures: [String] = []
    /// How many USB devices the guest can have.
    private(set) var usbPorts = 0
    /// Why the last USB device could not be connected.
    var usbError: String?
    /// The window that has locked the pointer, in server mouse mode.
    var capturingScreen: Int?

    @ObservationIgnored private(set) var input: InputSender?
    @ObservationIgnored private(set) var usb: USBRedirection?
    @ObservationIgnored private var renderers: [UInt8: DisplayRenderer] = [:]
    @ObservationIgnored private var monitors: [UInt8: [UInt32: Rect]] = [:]
    @ObservationIgnored private var pointers: [UInt8: PointerState] = [:]
    @ObservationIgnored private let views = NSMapTable<NSNumber, DisplayView>.strongToWeakObjects()
    @ObservationIgnored private var info: ConnectionInfo
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Grows at each connection and disconnection: what comes from the previous ones is late.
    @ObservationIgnored private var attempt = 0
    @ObservationIgnored private var agent: GuestAgent?
    @ObservationIgnored private var clipboard: ClipboardSharing?
    /// Sizes for the guest, one for each window.
    @ObservationIgnored private var windowSizes: [Int: CGSize] = [:]
    @ObservationIgnored private var requestedMonitors: [Rect?] = []
    @ObservationIgnored private var resizing: Task<Void, Never>?

    var opensFullScreen: Bool { info.fullScreen }
    var isPointerCaptured: Bool { capturingScreen != nil }
    /// The resolution of the guest is that of the window.
    var guestFollowsWindow: Bool { agentFeatures?.resolution == true && UserDefaults.standard.resizesGuest }

    init(info: ConnectionInfo) {
        self.info = info
        title = info.title ?? info.host
    }

    // MARK: Connection

    func connect(password: String? = nil) {
        if let password { info.password = password }
        let previous = task
        previous?.cancel()
        state = .connecting
        mouseMode = .server
        unsupportedFeatures = []
        usbPorts = 0
        usbError = nil
        pointers = [:]
        renderers = [:]
        monitors = [:]
        releasePointer()
        agentLost()
        attempt += 1
        let attempt = attempt

        // Ready by the time the server answers.
        Task.detached(priority: .userInitiated) { DisplayRenderer.prepare() }
        let session = SpiceSession(info: info) { [weak self] channel in
            let frames = FrameSignal { [weak self] area in self?.frameReady(channel, area) }
            let renderer = try DisplayRenderer { [weak self] event in
                if case .frame(let area) = event { return frames.raise(area) }
                Task { @MainActor in self?.handle(event, channel, attempt) }
            }
            Task { @MainActor in self?.add(renderer, channel, attempt) }
            return renderer
        }
        input = session.input
        usb = session.usb
        agent = session.agent
        clipboard = ClipboardSharing(agent: session.agent)
        clipboard?.isEnabled = UserDefaults.standard.sharesClipboard
        clipboard?.canAnswer = { [weak self] in self?.keyView != nil }
        task = Task { [weak self] in
            await previous?.value
            await self?.run(session, attempt)
        }
    }

    func disconnect() {
        task?.cancel()
        attempt += 1
        state = .disconnected
        releasePointer()
        agentLost()
    }

    /// Returns when the connection and its SSH tunnel are closed.
    func finish() async {
        disconnect()
        await task?.value
    }

    func close() {
        disconnect()
        openScreens = []
    }

    private func run(_ session: SpiceSession, _ attempt: Int) async {
        guard !Task.isCancelled else { return }
        let events = Task { [weak self] in
            for await event in session.events {
                guard !Task.isCancelled, let self, self.attempt == attempt else { return }
                handle(event)
            }
        }
        defer { events.cancel() }
        do {
            try await session.run()
            // It always ends with an error, but a window without its session must never look alive.
            throw TransportError.closed
        } catch {
            guard !Task.isCancelled else { return }
            agentLost()
            if error as? SessionError == .authenticationFailed, info.proxy == nil {
                state = .needsPassword(retry: !(info.password ?? "").isEmpty)
            } else {
                state = .failed(ErrorText.describe(error, info: info), wasConnected: state == .connected)
            }
            releasePointer()
        }
    }

    private func handle(_ event: SessionEvent) {
        switch event {
        case .connected:
            state = .connected
            (keyView ?? view(0))?.takeFocus()
            requestMonitors()
        case .name(let name): if info.title == nil { title = name }
        case .mouseMode(let mode):
            mouseMode = mode
            if mode == .client { capturingScreen = nil }
            allViews.forEach { $0.pointerChanged() }
        case .pointer(let pointer, let channel):
            pointers[channel] = pointer
            for (number, screen) in screens where screen.channel == channel { view(number)?.pointerChanged() }
        case .keyboardLocks: break
        case .usbPorts(let count): usbPorts = count
        case .agent(let event):
            clipboard?.handle(event)
            switch event {
            case .started(let features):
                agentFeatures = features
                requestedMonitors = []
                requestMonitors()
                if keyView != nil { clipboard?.offer() }
            case .stopped: agentLost()
            default: break
            }
        }
    }

    /// The views give the pointer back to macOS: without it nobody could reach the button to reconnect.
    private func releasePointer() {
        capturingScreen = nil
        allViews.forEach { $0.pointerChanged() }
    }

    private func agentLost() {
        resizing?.cancel()
        agentFeatures = nil
        requestedMonitors = []
    }

    // MARK: Picture

    private func add(_ renderer: DisplayRenderer, _ channel: UInt8, _ attempt: Int) {
        guard attempt == self.attempt else { return }
        renderers[channel] = renderer
        updateScreens()
    }

    private func handle(_ event: RendererEvent, _ channel: UInt8, _ attempt: Int) {
        guard attempt == self.attempt else { return }
        switch event {
        case .frame: break
        case .screens(let list):
            monitors[channel] = list
            updateScreens()
        case .unsupported(let feature): unsupportedFeatures.append(feature)
        }
    }

    /// Numbers the monitors: those of the only graphics card or, when there are several as in Windows
    /// guests, the first one of each.
    private func updateScreens() {
        var list: [Int: Screen] = [:]
        if renderers.count > 1 {
            for (number, channel) in renderers.keys.sorted().enumerated() {
                guard let (monitor, area) = monitors[channel]?.min(by: { $0.key < $1.key }) else { continue }
                list[number] = Screen(channel: channel, monitor: monitor, area: area)
            }
        } else if let channel = renderers.keys.first {
            for (monitor, area) in monitors[channel] ?? [:] where monitor < Self.maximumScreens {
                list[Int(monitor)] = Screen(channel: channel, monitor: monitor, area: area)
            }
        }
        guard list != screens else { return }
        let changed = Set(list.keys).union(screens.keys).filter { list[$0]?.size != screens[$0]?.size }
        screens = list
        for number in changed { view(number)?.guestResized() }
        allViews.forEach { $0.pointerChanged(); $0.setNeedsFrame() }
    }

    /// Only the monitors where something was drawn have a new picture.
    private func frameReady(_ channel: UInt8, _ area: Rect) {
        for (number, screen) in screens where screen.channel == channel && !screen.area.intersection(area).isEmpty {
            view(number)?.setNeedsFrame()
        }
    }

    /// What draws a monitor, and its identifier there.
    func renderer(_ number: Int) -> (DisplayRenderer, UInt32)? {
        guard let screen = screens[number], let renderer = renderers[screen.channel] else { return nil }
        return (renderer, screen.monitor)
    }

    /// The pointer of the guest, with its position on a monitor.
    func pointer(on number: Int) -> PointerState {
        guard let screen = screens[number], var pointer = pointers[screen.channel] else { return PointerState() }
        pointer.position.x -= screen.area.left
        pointer.position.y -= screen.area.top
        return pointer
    }

    /// The number that the server gives to a monitor in the messages of the mouse.
    func inputDisplay(_ number: Int) -> UInt8 {
        guard let screen = screens[number] else { return 0 }
        return screen.channel == 0 ? UInt8(clamping: screen.monitor) : screen.channel
    }

    // MARK: Windows

    func attach(_ view: DisplayView, _ number: Int) {
        views.setObject(view, forKey: NSNumber(value: number))
    }

    private func view(_ number: Int) -> DisplayView? { views.object(forKey: NSNumber(value: number)) }
    private var allViews: [DisplayView] { openScreens.compactMap(view) }

    /// The one with the keyboard.
    var keyView: DisplayView? { allViews.first { $0.window?.isKeyWindow == true } }

    /// The monitors that can have a window, besides the main one.
    var otherScreens: Range<Int> {
        if agentFeatures?.resolution != true { return 1 ..< max(1, (screens.keys.max() ?? 0) + 1) }
        return 1 ..< (renderers.count > 1 ? renderers.count : Self.maximumMonitors)
    }

    func openScreen(_ number: Int) {
        openScreens.insert(number)
    }

    func closeScreen(_ number: Int) {
        guard openScreens.remove(number) != nil else { return }
        windowSizes[number] = nil
        requestMonitors()
    }

    /// `size` is what the guest should have to fill the window.
    func windowResized(_ number: Int, to size: CGSize) {
        guard openScreens.contains(number), windowSizes[number] != size else { return }
        windowSizes[number] = size
        resizing?.cancel()
        resizing = Task {
            try? await Task.sleep(for: Self.resizeDelay)
            if !Task.isCancelled { requestMonitors() }
        }
    }

    /// Asks the guest for one monitor for each window, side by side.
    private func requestMonitors() {
        guard state == .connected, agentFeatures?.resolution == true, let agent, let last = openScreens.max() else { return }
        // Without the resolution that follows the window, only the number of monitors matters.
        if !guestFollowsWindow, openScreens == Set(screens.keys) { return }
        var list: [Rect?] = []
        var x = 0
        for number in 0 ... last {
            guard openScreens.contains(number) else {
                list.append(nil)
                continue
            }
            let current = screens[number]?.size
            // A window without a size has just opened: it will say it soon.
            guard let size = guestFollowsWindow ? windowSizes[number] : current ?? windowSizes[number] else { return }
            list.append(Rect(x: x, y: 0, width: Int(size.width), height: Int(size.height)))
            x += Int(size.width)
        }
        guard list != requestedMonitors else { return }
        requestedMonitors = list
        agent.setMonitors(list)
    }

    // MARK: Requests

    func preferencesChanged() {
        clipboard?.isEnabled = UserDefaults.standard.sharesClipboard
        allViews.forEach { $0.reportSize() }
        requestMonitors()
    }

    /// The user is about to do something in the guest: it must know what can be pasted.
    func offerClipboard() {
        clipboard?.offer()
    }

    func sendControlAltDelete() {
        for code in KeyMap.controlAltDelete { input?.key(code, down: true) }
        for code in KeyMap.controlAltDelete.reversed() { input?.key(code, down: false) }
    }
}

/// Wakes up the main thread for a new frame, once however many frames arrive meanwhile.
nonisolated final class FrameSignal: Sendable {
    /// Where they were drawn, all together.
    private let pending = Mutex<Rect?>(nil)
    private let action: @MainActor @Sendable (Rect) -> Void

    init(action: @escaping @MainActor @Sendable (Rect) -> Void) {
        self.action = action
    }

    func raise(_ area: Rect) {
        let first = pending.withLock { pending in
            defer { pending = pending?.union(area) ?? area }
            return pending == nil
        }
        guard first else { return }
        DispatchQueue.main.async {
            let area = self.pending.withLock { pending in
                defer { pending = nil }
                return pending
            }
            if let area { self.action(area) }
        }
    }
}
