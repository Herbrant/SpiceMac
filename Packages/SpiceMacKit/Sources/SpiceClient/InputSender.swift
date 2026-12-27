import SpiceProtocol
import Synchronization

/// Keyboard and mouse of the guest. Calls are cheap, thread-safe and ignored while disconnected.
public final class InputSender: Sendable {
    /// Motions the server may have pending: it acknowledges them in groups of four.
    private static let ackGroup = 4
    private static let maximumPendingMotions = 8

    private struct State {
        var link: ChannelLink?
        var pendingMotions = 0
        var buttons: UInt16 = 0
        var motion = Point(x: 0, y: 0)
        var position: Point?
        /// The monitor that `position` refers to.
        var display: UInt8 = 0
        var pressedKeys: Set<UInt16> = []
    }

    private let state = Mutex(State())

    init() {}

    func attach(_ link: ChannelLink?) {
        state.withLock { $0 = State(link: link) }
    }

    func motionAcknowledged() {
        state.withLock { state in
            state.pendingMotions = max(0, state.pendingMotions - Self.ackGroup)
            Self.flushMotion(&state)
        }
    }

    /// `scancode` is a PC XT set 1 code, with 0x100 added to the codes that have the 0xE0 prefix.
    public func key(_ scancode: UInt16, down: Bool) {
        state.withLock { state in
            guard let link = state.link else { return }
            if down {
                state.pressedKeys.insert(scancode)
            } else if state.pressedKeys.remove(scancode) == nil {
                return
            }
            Self.sendKey(scancode, down: down, on: link)
        }
    }

    /// Releases what is still pressed, so that nothing gets stuck when the window loses the focus.
    public func releaseAll() {
        state.withLock { state in
            guard let link = state.link else { return }
            for key in state.pressedKeys { Self.sendKey(key, down: false, on: link) }
            state.pressedKeys = []
            for button in [MouseButton.left, .middle, .right, .side, .extra] where state.buttons & button.mask != 0 {
                Self.sendButton(button, down: false, &state)
            }
        }
    }

    public func setLocks(_ locks: KeyboardLocks) {
        state.withLock { state in
            state.link?.send(ClientMessage.Inputs.keyModifiers) { $0.write(locks.rawValue) }
        }
    }

    /// Relative motion, for the server mouse mode.
    public func move(dx: Int, dy: Int) {
        state.withLock { state in
            state.motion.x += dx
            state.motion.y += dy
            Self.flushMotion(&state)
        }
    }

    /// Absolute position on a monitor of the guest, for the client mouse mode. `display` is the number
    /// of the display channel or, when there is only one, of the monitor.
    public func move(to position: Point, display: UInt8 = 0) {
        state.withLock { state in
            state.position = position
            state.display = display
            Self.flushMotion(&state)
        }
    }

    public func button(_ button: MouseButton, down: Bool) {
        state.withLock { Self.sendButton(button, down: down, &$0) }
    }

    public func scroll(up: Bool) {
        state.withLock { state in
            let button = up ? MouseButton.wheelUp : .wheelDown
            Self.sendButton(button, down: true, &state)
            Self.sendButton(button, down: false, &state)
        }
    }

    // MARK: Sending

    static func wireCode(_ scancode: UInt16, down: Bool) -> UInt32 {
        let code = UInt32(scancode & 0x7F) | (down ? 0 : 0x80)
        return scancode & 0x100 != 0 ? 0xE0 | code << 8 : code
    }

    private static func sendKey(_ scancode: UInt16, down: Bool, on link: ChannelLink) {
        link.send(down ? ClientMessage.Inputs.keyDown : ClientMessage.Inputs.keyUp) {
            $0.write(wireCode(scancode, down: down))
        }
    }

    private static func sendButton(_ button: MouseButton, down: Bool, _ state: inout State) {
        guard let link = state.link else { return }
        if down { state.buttons |= button.mask } else { state.buttons &= ~button.mask }
        // The click must land where the pointer is now, whatever is still waiting.
        flushMotion(&state, force: true)
        link.send(down ? ClientMessage.Inputs.mousePress : ClientMessage.Inputs.mouseRelease) {
            $0.write(button.rawValue)
            $0.write(state.buttons)
        }
    }

    /// Sends the accumulated motion, unless the server is behind: it will be sent on the next
    /// acknowledgment, already merged.
    private static func flushMotion(_ state: inout State, force: Bool = false) {
        guard let link = state.link, force || state.pendingMotions < maximumPendingMotions else { return }
        let buttons = state.buttons
        if state.motion != Point(x: 0, y: 0) {
            let motion = state.motion
            link.send(ClientMessage.Inputs.mouseMotion) {
                $0.write(Int32(clamping: motion.x))
                $0.write(Int32(clamping: motion.y))
                $0.write(buttons)
            }
            state.motion = Point(x: 0, y: 0)
            state.pendingMotions += 1
        }
        if let position = state.position {
            let display = state.display
            link.send(ClientMessage.Inputs.mousePosition) {
                $0.write(UInt32(clamping: position.x))
                $0.write(UInt32(clamping: position.y))
                $0.write(buttons)
                $0.write(display)
            }
            state.position = nil
            state.pendingMotions += 1
        }
    }
}
