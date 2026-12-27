import AppKit
import Carbon.HIToolbox
import Metal
import QuartzCore
import SpiceClient
import SpiceProtocol
import SpiceRenderer

/// Shows the guest and sends it keyboard and mouse.
final class DisplayView: NSView {
    private let session: SessionModel
    private let metalLayer = CAMetalLayer()
    /// The guest pointer while it is captured: macOS hides its own.
    private let pointerLayer = CALayer()
    private var displayLink: CAMetalDisplayLink?
    private var needsFrame = false
    private var geometry: DisplayGeometry?
    private var guestCursor: NSCursor?
    private var scrollRemainder: CGFloat = 0
    /// The window size chosen here, until the user picks another one.
    private var automaticSize: CGSize?
    private var hasShownGuest = false
    private var isHidingCursor = false
    /// Active while the pointer is captured, and to get what AppKit keeps for itself.
    private var eventMonitor: Any?

    private static let invisibleCursor = NSCursor(
        image: NSImage(size: NSSize(width: 1, height: 1), flipped: false) { _ in true }, hotSpot: .zero)

    init(session: SessionModel) {
        self.session = session
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        pointerLayer.isHidden = true
        pointerLayer.anchorPoint = .zero
        pointerLayer.actions = ["position": NSNull(), "contents": NSNull(), "bounds": NSNull(), "hidden": NSNull()]
        session.display = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: Presentation

    override func makeBackingLayer() -> CALayer {
        metalLayer.device = session.renderer?.device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        metalLayer.backgroundColor = .black
        metalLayer.addSublayer(pointerLayer)
        return metalLayer
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self)
        displayLink?.invalidate()
        displayLink = nil
        guard let window else {
            removeMonitor()
            releaseInput()
            return
        }
        center.addObserver(self, selector: #selector(focusLost), name: NSWindow.didResignKeyNotification, object: window)
        center.addObserver(self, selector: #selector(focusGained), name: NSWindow.didBecomeKeyNotification, object: window)
        let link = CAMetalDisplayLink(metalLayer: metalLayer)
        link.delegate = self
        link.preferredFrameLatency = 1
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        displayLink = link
        addMonitor()
        updateGeometry()
        window.makeFirstResponder(self)
        if session.guestSize != nil { guestResized() }
        if window.isKeyWindow { focusGained() }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateGeometry()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateGeometry()
    }

    private func updateGeometry() {
        let scale = window?.backingScaleFactor ?? 2
        metalLayer.contentsScale = scale
        let size = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        if size.width > 0, size.height > 0, metalLayer.drawableSize != size { metalLayer.drawableSize = size }
        geometry = session.guestSize.flatMap { DisplayGeometry(guest: $0, container: bounds.size) }
        pointerChanged()
        setNeedsFrame()
    }

    /// Asks for the current picture at the next refresh. The display link runs only while there is
    /// something to show.
    func setNeedsFrame() {
        needsFrame = true
        displayLink?.isPaused = false
    }

    func sessionChanged() {
        metalLayer.device = session.renderer?.device
    }

    func guestResized() {
        updateGeometry()
        guard let window else { return }
        // A guest changes resolution several times while it starts: follow it.
        if !hasShownGuest || window.frame.size == automaticSize { showActualSize() }
        if !hasShownGuest, session.opensFullScreen, !window.styleMask.contains(.fullScreen) {
            window.toggleFullScreen(nil)
        }
        hasShownGuest = true
    }

    /// Resizes the window so that a guest pixel is a point, or as close as the screen allows.
    func showActualSize() {
        guard let window, let guest = session.guestSize, !window.styleMask.contains(.fullScreen),
              let screen = window.screen ?? .main else { return }
        let extra = CGSize(width: window.frame.width - bounds.width, height: window.frame.height - bounds.height)
        let available = CGSize(
            width: screen.visibleFrame.width - extra.width, height: screen.visibleFrame.height - extra.height)
        let scale = min(1, available.width / guest.width, available.height / guest.height)
        let size = CGSize(
            width: (guest.width * scale).rounded() + extra.width,
            height: (guest.height * scale).rounded() + extra.height)
        var frame = CGRect(
            x: window.frame.midX - size.width / 2, y: window.frame.maxY - size.height,
            width: size.width, height: size.height)
        frame.origin.x = min(max(frame.minX, screen.visibleFrame.minX), screen.visibleFrame.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, screen.visibleFrame.minY), screen.visibleFrame.maxY - frame.height)
        window.setFrame(frame, display: true)
        automaticSize = window.frame.size
    }

    // MARK: Pointer

    func pointerChanged() {
        let pointer = session.pointer
        let scale = geometry?.scale ?? 1
        let image = pointer.shape.flatMap(Self.image)
        if let image, let shape = pointer.shape, pointer.visible {
            let size = NSSize(width: CGFloat(shape.width) * scale, height: CGFloat(shape.height) * scale)
            guestCursor = NSCursor(
                image: NSImage(cgImage: image, size: size),
                hotSpot: NSPoint(x: CGFloat(shape.hotSpot.x) * scale, y: CGFloat(shape.hotSpot.y) * scale))
        } else {
            // The guest draws its own pointer, or wants none.
            guestCursor = nil
        }
        window?.invalidateCursorRects(for: self)

        // In server mode only the server knows where the pointer is.
        guard session.mouseMode != .client, let geometry, let image, let shape = pointer.shape, pointer.visible else {
            pointerLayer.isHidden = true
            updateCapture()
            return
        }
        pointerLayer.contents = image
        pointerLayer.bounds = CGRect(x: 0, y: 0, width: CGFloat(shape.width) * scale, height: CGFloat(shape.height) * scale)
        pointerLayer.position = CGPoint(
            x: geometry.frame.minX + CGFloat(pointer.position.x - shape.hotSpot.x) * scale,
            y: geometry.frame.minY + CGFloat(pointer.position.y - shape.hotSpot.y) * scale)
        pointerLayer.isHidden = false
        updateCapture()
    }

    private static func image(_ shape: CursorShape) -> CGImage? {
        guard let provider = CGDataProvider(data: shape.pixels as CFData) else { return nil }
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        return CGImage(
            width: shape.width, height: shape.height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: shape.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider, decode: nil, shouldInterpolate: true,
            intent: .defaultIntent)
    }

    override func resetCursorRects() {
        guard session.state == .connected, let geometry else { return }
        if session.mouseMode == .client {
            addCursorRect(geometry.frame, cursor: guestCursor ?? Self.invisibleCursor)
        }
    }

    /// Locks or frees the macOS pointer according to the state of the session.
    private func updateCapture() {
        let captured = session.isPointerCaptured
        guard captured != isHidingCursor else { return }
        isHidingCursor = captured
        CGAssociateMouseAndMouseCursorPosition(captured ? 0 : 1)
        if captured { NSCursor.hide() } else { NSCursor.unhide() }
    }

    private func setCaptured(_ captured: Bool) {
        session.isPointerCaptured = captured
        updateCapture()
    }

    // MARK: Focus

    /// The keyboard goes back to the guest after the password field or a button had it.
    func takeFocus() {
        window?.makeFirstResponder(self)
        window?.invalidateCursorRects(for: self)
        if window?.isKeyWindow == true { focusGained() }
    }

    @objc private func focusGained() {
        sendLocks(NSEvent.modifierFlags)
    }

    @objc private func focusLost() {
        releaseInput()
    }

    private func releaseInput() {
        session.input?.releaseAll()
        setCaptured(false)
    }

    private func sendLocks(_ flags: NSEvent.ModifierFlags) {
        // A Mac keypad always types digits.
        session.input?.setLocks(flags.contains(.capsLock) ? [.numLock, .capsLock] : .numLock)
    }

    /// AppKit does not deliver the release of a key while Command is down.
    private func addMonitor() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
            guard let self, event.modifierFlags.contains(.command), event.window == window,
                  window?.firstResponder == self else { return event }
            keyUp(with: event)
            return nil
        }
    }

    private func removeMonitor() {
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        eventMonitor = nil
    }

    // MARK: Keyboard

    private func scancode(_ event: NSEvent) -> UInt16? {
        let type = event.cgEvent?.getIntegerValueField(.keyboardEventKeyboardType) ?? Int64(LMGetKbdType())
        let iso = KBGetLayoutType(Int16(truncatingIfNeeded: type)) == PhysicalKeyboardLayoutType(kKeyboardISO)
        let code = KeyMap.scancode(keyCode: event.keyCode, iso: iso)
        guard UserDefaults.standard.commandKey == .control else { return code }
        return switch code {
        case KeyMap.leftWindows: KeyMap.leftControl
        case KeyMap.rightWindows: KeyMap.rightControl
        default: code
        }
    }

    override func keyDown(with event: NSEvent) {
        guard let code = scancode(event) else { return }
        // Repeats are sent as further presses, like a PC keyboard does.
        session.input?.key(code, down: true)
    }

    override func keyUp(with event: NSEvent) {
        guard let code = scancode(event) else { return }
        session.input?.key(code, down: false)
    }

    override func flagsChanged(with event: NSEvent) {
        if event.keyCode == kVK_CapsLock { return sendLocks(event.modifierFlags) }
        guard let mask = Self.modifierMasks[Int(event.keyCode)], let code = scancode(event) else { return }
        session.input?.key(code, down: event.modifierFlags.rawValue & mask != 0)
        let release: NSEvent.ModifierFlags = [.control, .option]
        if session.isPointerCaptured, event.modifierFlags.intersection([.control, .option, .command, .shift]) == release {
            releaseInput()
        }
    }

    /// Bits of the single modifier keys, from IOKit's IOLLEvent.h: the public flags do not tell left
    /// from right.
    private static let modifierMasks: [Int: UInt] = [
        kVK_Control: 0x1, kVK_Shift: 0x2, kVK_RightShift: 0x4, kVK_Command: 0x8, kVK_RightCommand: 0x10,
        kVK_Option: 0x20, kVK_RightOption: 0x40, kVK_RightControl: 0x2000,
    ]

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    private func motion(_ event: NSEvent) {
        if session.mouseMode == .client {
            guard let geometry else { return }
            session.input?.move(to: geometry.guestPoint(at: convert(event.locationInWindow, from: nil)))
        } else if session.isPointerCaptured {
            session.input?.move(dx: Int(event.deltaX), dy: Int(event.deltaY))
        }
    }

    private func press(_ button: MouseButton, _ event: NSEvent) {
        if session.mouseMode != .client, !session.isPointerCaptured {
            // The first click only takes the pointer.
            if session.state == .connected { setCaptured(true) }
            return
        }
        motion(event)
        session.input?.button(button, down: true)
    }

    private func release(_ button: MouseButton, _ event: NSEvent) {
        guard session.mouseMode == .client || session.isPointerCaptured else { return }
        motion(event)
        session.input?.button(button, down: false)
    }

    private static func otherButton(_ event: NSEvent) -> MouseButton? {
        [2: .middle, 3: .side, 4: .extra][event.buttonNumber]
    }

    override func mouseMoved(with event: NSEvent) { motion(event) }
    override func mouseDragged(with event: NSEvent) { motion(event) }
    override func rightMouseDragged(with event: NSEvent) { motion(event) }
    override func otherMouseDragged(with event: NSEvent) { motion(event) }
    override func mouseDown(with event: NSEvent) { press(.left, event) }
    override func mouseUp(with event: NSEvent) { release(.left, event) }
    override func rightMouseDown(with event: NSEvent) { press(.right, event) }
    override func rightMouseUp(with event: NSEvent) { release(.right, event) }
    override func otherMouseDown(with event: NSEvent) { Self.otherButton(event).map { press($0, event) } }
    override func otherMouseUp(with event: NSEvent) { Self.otherButton(event).map { release($0, event) } }

    override func scrollWheel(with event: NSEvent) {
        // The guest knows only wheel clicks: a trackpad gives one every few points.
        if event.phase == .began { scrollRemainder = 0 }
        scrollRemainder += event.scrollingDeltaY / (event.hasPreciseScrollingDeltas ? 16 : 1)
        let clicks = Int(scrollRemainder.rounded(.towardZero))
        scrollRemainder -= CGFloat(clicks)
        for _ in 0 ..< min(abs(clicks), 10) { session.input?.scroll(up: clicks > 0) }
    }
}

extension DisplayView: @MainActor CAMetalDisplayLinkDelegate {
    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        guard needsFrame else {
            link.isPaused = true
            return
        }
        needsFrame = false
        let texture = update.drawable.texture
        let guest = session.renderer?.size.map { CGSize(width: $0.width, height: $0.height) }
        guard let guest,
              let geometry = DisplayGeometry(guest: guest, container: CGSize(width: texture.width, height: texture.height)),
              let commands = session.renderer?.present(on: texture, viewport: geometry.frame) else { return }
        commands.present(update.drawable)
        commands.commit()
    }
}
