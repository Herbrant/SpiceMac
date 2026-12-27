import AppKit
import Carbon.HIToolbox
import Metal
import os
import QuartzCore
import SpiceClient
import SpiceProtocol
import SpiceRenderer

/// Shows a monitor of the guest and sends it keyboard and mouse.
final class DisplayView: NSView {
    private let session: SessionModel
    /// Which monitor.
    private let number: Int
    private let metalLayer = CAMetalLayer()
    /// The guest pointer while it is captured: macOS hides its own.
    private let pointerLayer = CALayer()
    private var displayLink: CAMetalDisplayLink?
    private var needsFrame = false
    /// In pixels, not points.
    private var geometry: DisplayGeometry?
    private var backingScale: CGFloat = 2
    private var guestCursor: NSCursor?
    /// What `guestCursor` and `pointerLayer` were made for.
    private var pointerLook: PointerLook?
    private var scrollRemainder: CGFloat = 0
    /// The window size chosen here, until the user picks another one.
    private var automaticSize: CGSize?
    private var hasShownGuest = false
    private var isHidingCursor = false
    /// Active while the pointer is captured, and to get what AppKit keeps for itself.
    private var eventMonitor: Any?

    private static let signposter = OSSignposter(subsystem: "SpiceMac", category: "view")
    private static let invisibleCursor = NSCursor(
        image: NSImage(size: NSSize(width: 1, height: 1), flipped: false) { _ in true }, hotSpot: .zero)

    init(session: SessionModel, number: Int) {
        self.session = session
        self.number = number
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        pointerLayer.isHidden = true
        pointerLayer.anchorPoint = .zero
        pointerLayer.actions = ["position": NSNull(), "contents": NSNull(), "bounds": NSNull(), "hidden": NSNull()]
        session.attach(self, number)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: Presentation

    override func makeBackingLayer() -> CALayer {
        metalLayer.device = MTLCreateSystemDefaultDevice()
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
        // The areas of the pointer belong to the window.
        pointerLook = nil
        guard let window else {
            removeMonitor()
            releaseInput()
            return
        }
        center.addObserver(self, selector: #selector(focusLost), name: NSWindow.didResignKeyNotification, object: window)
        center.addObserver(self, selector: #selector(focusGained), name: NSWindow.didBecomeKeyNotification, object: window)
        // What changed while the window was covered.
        center.addObserver(
            self, selector: #selector(resumeFrames), name: NSWindow.didChangeOcclusionStateNotification, object: window)
        let link = CAMetalDisplayLink(metalLayer: metalLayer)
        link.delegate = self
        link.preferredFrameLatency = 1
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        displayLink = link
        addMonitor()
        updateGeometry()
        window.makeFirstResponder(self)
        if guestSize != nil { guestResized() }
        reportSize()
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

    private var guestSize: CGSize? { session.screens[number]?.size }

    private func updateGeometry() {
        let scale = window?.backingScaleFactor ?? 2
        backingScale = scale
        metalLayer.contentsScale = scale
        let size = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        if size.width > 0, size.height > 0, metalLayer.drawableSize != size { metalLayer.drawableSize = size }
        geometry = guestSize.flatMap { DisplayGeometry(guest: $0, container: size) }
        reportSize()
        pointerChanged()
        setNeedsFrame()
    }

    /// Tells the session how large the guest should be to fill this window.
    func reportSize() {
        // The main window takes first the size of the guest.
        guard window != nil, number > 0 || hasShownGuest, bounds.width > 0, bounds.height > 0 else { return }
        let scale = UserDefaults.standard.usesRetina ? backingScale : 1
        // Guests round the width to 8 pixels: this way they all do it in the same direction.
        session.windowResized(number, to: CGSize(
            width: max(320, (bounds.width * scale / 8).rounded(.down) * 8),
            height: max(200, (bounds.height * scale).rounded(.down))))
    }

    /// Asks for the current picture at the next refresh. The display link runs only while there is
    /// something to show, and somebody who can see it.
    func setNeedsFrame() {
        needsFrame = true
        resumeFrames()
    }

    @objc private func resumeFrames() {
        if needsFrame, isSeen { displayLink?.isPaused = false }
    }

    /// Some part of the window is on the screen.
    private var isSeen: Bool { window?.occlusionState.contains(.visible) == true }

    func guestResized() {
        updateGeometry()
        guard let window, let guestSize else { return }
        let isFirst = !hasShownGuest
        hasShownGuest = true
        // A guest changes resolution several times while it starts: follow it, unless it is the guest
        // that follows the window.
        // Wider than any monitor, it is what remains of several: Linux keeps it after the others are off.
        let isLeftover = session.agentFeatures?.resolution == true && guestSize.width > guestSize.height * 2.4
        if isFirst && number == 0 && !isLeftover || !session.guestFollowsWindow && (isFirst || window.frame.size == automaticSize) {
            showActualSize()
        }
        if isFirst, number == 0, session.opensFullScreen, !window.styleMask.contains(.fullScreen) {
            window.toggleFullScreen(nil)
        }
        reportSize()
    }

    /// Resizes the window so that a guest pixel is a point, or a pixel of the screen if the user wants
    /// so, or as close as the screen allows.
    func showActualSize() {
        guard let window, var guest = guestSize, !window.styleMask.contains(.fullScreen),
              let screen = window.screen ?? .main else { return }
        if UserDefaults.standard.usesRetina {
            guest = CGSize(width: guest.width / backingScale, height: guest.height / backingScale)
        }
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
        let signpost = Self.signposter.beginInterval("pointer")
        defer { Self.signposter.endInterval("pointer", signpost) }
        let pointer = session.pointer(on: number)
        let look = PointerLook(
            shape: pointer.visible ? pointer.shape : nil, geometry: geometry, backingScale: backingScale,
            mouseMode: session.mouseMode, isConnected: session.state == .connected)
        // Most changes are only motions, and making a pointer costs far more than moving it.
        if look != pointerLook {
            pointerLook = look
            updateLook(look)
        }
        if !pointerLayer.isHidden, let geometry, let shape = look.shape {
            pointerLayer.position = CGPoint(
                x: geometry.frame.minX / backingScale + CGFloat(pointer.position.x - shape.hotSpot.x) * look.scale,
                y: geometry.frame.minY / backingScale + CGFloat(pointer.position.y - shape.hotSpot.y) * look.scale)
        }
        updateCapture()
    }

    private func updateLook(_ look: PointerLook) {
        if let shape = look.shape, let image = Self.image(shape) {
            let size = CGSize(width: CGFloat(shape.width) * look.scale, height: CGFloat(shape.height) * look.scale)
            guestCursor = NSCursor(
                image: NSImage(cgImage: image, size: size),
                hotSpot: NSPoint(x: CGFloat(shape.hotSpot.x) * look.scale, y: CGFloat(shape.hotSpot.y) * look.scale))
            pointerLayer.contents = image
            pointerLayer.bounds = CGRect(origin: .zero, size: size)
        } else {
            // The guest draws its own pointer, or wants none.
            guestCursor = nil
            pointerLayer.contents = nil
        }
        // In server mode only the server knows where the pointer is.
        pointerLayer.isHidden = look.mouseMode == .client || look.geometry == nil || guestCursor == nil
        window?.invalidateCursorRects(for: self)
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
            let frame = geometry.frame.applying(CGAffineTransform(scaleX: 1 / backingScale, y: 1 / backingScale))
            addCursorRect(frame, cursor: guestCursor ?? Self.invisibleCursor)
        }
    }

    /// Locks or frees the macOS pointer according to the state of the session.
    private func updateCapture() {
        let captured = isCaptured
        guard captured != isHidingCursor else { return }
        isHidingCursor = captured
        CGAssociateMouseAndMouseCursorPosition(captured ? 0 : 1)
        if captured { NSCursor.hide() } else { NSCursor.unhide() }
    }

    private var isCaptured: Bool { session.capturingScreen == number }

    private func setCaptured(_ captured: Bool) {
        if captured { session.capturingScreen = number } else if isCaptured { session.capturingScreen = nil }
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
        session.offerClipboard()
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
        // Control and Command come a moment before the key that pastes.
        if !event.modifierFlags.isDisjoint(with: [.control, .command]) { session.offerClipboard() }
        guard let mask = Self.modifierMasks[Int(event.keyCode)], let code = scancode(event) else { return }
        session.input?.key(code, down: event.modifierFlags.rawValue & mask != 0)
        let release: NSEvent.ModifierFlags = [.control, .option]
        if isCaptured, event.modifierFlags.intersection([.control, .option, .command, .shift]) == release {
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
            let location = convert(event.locationInWindow, from: nil)
            session.input?.move(
                to: geometry.guestPoint(at: CGPoint(x: location.x * backingScale, y: location.y * backingScale)),
                display: session.inputDisplay(number))
        } else if isCaptured {
            session.input?.move(dx: Int(event.deltaX), dy: Int(event.deltaY))
        }
    }

    private func press(_ button: MouseButton, _ event: NSEvent) {
        session.offerClipboard()
        if session.mouseMode != .client, !isCaptured {
            // The first click only takes the pointer.
            if session.state == .connected { setCaptured(true) }
            return
        }
        motion(event)
        session.input?.button(button, down: true)
    }

    private func release(_ button: MouseButton, _ event: NSEvent) {
        guard session.mouseMode == .client || isCaptured else { return }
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

/// Everything that the aspect of the pointer depends on, but not where it is.
private struct PointerLook: Equatable {
    var shape: CursorShape?
    var geometry: DisplayGeometry?
    var backingScale: CGFloat
    var mouseMode: MouseMode
    var isConnected: Bool

    /// Points for each pixel of the guest.
    var scale: CGFloat { (geometry?.scale ?? 1) / backingScale }
}

extension DisplayView: @MainActor CAMetalDisplayLinkDelegate {
    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        guard needsFrame, isSeen else {
            link.isPaused = true
            return
        }
        needsFrame = false
        let texture = update.drawable.texture
        guard let (renderer, monitor) = session.renderer(number), let area = renderer.screens[monitor],
              let geometry = DisplayGeometry(
                guest: CGSize(width: area.width, height: area.height),
                container: CGSize(width: texture.width, height: texture.height)),
              let commands = renderer.present(monitor, on: texture, viewport: geometry.frame) else { return }
        // From here to the event: how long a picture takes to be seen.
        if Self.signposter.isEnabled {
            update.drawable.addPresentedHandler { [signposter = Self.signposter] drawable in
                if drawable.presentedTime > 0 { signposter.emitEvent("presented") }
            }
        }
        commands.present(update.drawable)
        commands.commit()
    }
}
