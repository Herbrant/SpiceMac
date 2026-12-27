import Foundation
import Observation
import SpiceClient
import SpiceProtocol
import SpiceRenderer
import Synchronization

/// One virtual machine window.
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

    nonisolated let id = UUID()
    private(set) var state = State.connecting
    private(set) var title: String
    private(set) var pointer = PointerState()
    private(set) var mouseMode = MouseMode.server
    private(set) var guestSize: CGSize?
    private(set) var unsupportedFeatures: [String] = []
    /// The pointer is locked in the window, in server mouse mode.
    var isPointerCaptured = false

    @ObservationIgnored private(set) var renderer: DisplayRenderer?
    @ObservationIgnored private(set) var input: InputSender?
    /// The view that shows the picture.
    @ObservationIgnored weak var display: DisplayView?
    @ObservationIgnored private var info: ConnectionInfo
    @ObservationIgnored private var task: Task<Void, Never>?

    var opensFullScreen: Bool { info.fullScreen }

    init(info: ConnectionInfo) {
        self.info = info
        title = info.title ?? info.host
    }

    func connect(password: String? = nil) {
        if let password { info.password = password }
        task?.cancel()
        state = .connecting
        pointer = PointerState()
        mouseMode = .server
        unsupportedFeatures = []

        let frames = FrameSignal { [weak self] in self?.display?.setNeedsFrame() }
        let renderer: DisplayRenderer
        do {
            renderer = try DisplayRenderer { [weak self] event in
                if event == .frame { return frames.raise() }
                Task { @MainActor in self?.handle(event) }
            }
        } catch {
            state = .failed(ErrorText.describe(error, info: info), wasConnected: false)
            return
        }
        let session = SpiceSession(info: info, display: renderer)
        self.renderer = renderer
        input = session.input
        display?.sessionChanged()
        task = Task { [weak self] in await self?.run(session) }
    }

    func disconnect() {
        task?.cancel()
        task = nil
        isPointerCaptured = false
        state = .disconnected
    }

    func sendControlAltDelete() {
        for code in KeyMap.controlAltDelete { input?.key(code, down: true) }
        for code in KeyMap.controlAltDelete.reversed() { input?.key(code, down: false) }
    }

    private func run(_ session: SpiceSession) async {
        let events = Task { [weak self] in
            for await event in session.events { self?.handle(event) }
        }
        defer { events.cancel() }
        do {
            try await session.run()
        } catch {
            guard !Task.isCancelled else { return }
            isPointerCaptured = false
            if error as? SessionError == .authenticationFailed, info.proxy == nil {
                state = .needsPassword(retry: !(info.password ?? "").isEmpty)
            } else {
                state = .failed(ErrorText.describe(error, info: info), wasConnected: state == .connected)
            }
        }
    }

    private func handle(_ event: SessionEvent) {
        switch event {
        case .connected:
            state = .connected
            display?.takeFocus()
        case .name(let name): if info.title == nil { title = name }
        case .mouseMode(let mode):
            mouseMode = mode
            if mode == .client { isPointerCaptured = false }
            display?.pointerChanged()
        case .pointer(let pointer):
            self.pointer = pointer
            display?.pointerChanged()
        case .keyboardLocks: break
        }
    }

    private func handle(_ event: RendererEvent) {
        switch event {
        case .frame: break
        case .resized(let width, let height):
            guestSize = CGSize(width: width, height: height)
            display?.guestResized()
        case .unsupported(let feature): unsupportedFeatures.append(feature)
        }
    }
}

/// Wakes up the main thread for a new frame, once however many frames arrive meanwhile.
nonisolated final class FrameSignal: Sendable {
    private let pending = Mutex(false)
    private let action: @MainActor @Sendable () -> Void

    init(action: @escaping @MainActor @Sendable () -> Void) {
        self.action = action
    }

    func raise() {
        let first = pending.withLock { pending in
            defer { pending = true }
            return !pending
        }
        guard first else { return }
        DispatchQueue.main.async {
            self.pending.withLock { $0 = false }
            self.action()
        }
    }
}
