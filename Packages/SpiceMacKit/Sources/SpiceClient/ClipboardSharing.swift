import AppKit
import ImageIO
import SpiceProtocol
import UniformTypeIdentifiers

/// Keeps the clipboards of the Mac and of a guest equal.
///
/// The guest hears at once that something was copied on the Mac, but gets the contents only when it
/// asks for them: macOS warns the user about apps that read the clipboard, and it can hold secrets.
/// A good guest asks when something is pasted there, but nothing forces it to wait: `canAnswer` tells
/// when the user can be pasting. What is copied in the guest comes at once, so that it can be pasted
/// even after the session has ended.
@MainActor
public final class ClipboardSharing {
    public var isEnabled = true {
        didSet {
            guard isEnabled != oldValue else { return }
            if isEnabled { offer() } else { withdraw() }
        }
    }

    /// Whether the user is in front of the guest. Otherwise it does not get what it asks for.
    public var canAnswer: @MainActor () -> Bool = { true }

    /// The largest image that is converted.
    private nonisolated static let maximumPixels = 1 << 26

    private let agent: GuestAgent
    private let pasteboard: NSPasteboard
    private var isRunning = false
    /// The contents of the Mac's clipboard that the guest knows about.
    private var known: Int?
    /// Whether the guest believes that the Mac has something to paste.
    private var hasOffer = false
    /// What was asked to the guest, and the state of the Mac's clipboard then.
    private var expected: (format: ClipboardFormat, changeCount: Int)?

    public init(agent: GuestAgent, pasteboard: NSPasteboard = .general) {
        self.agent = agent
        self.pasteboard = pasteboard
    }

    /// Tells the guest if something was copied on the Mac since the last time. Cheap enough to call at
    /// each key: macOS has no notification for it.
    public func offer() {
        guard isEnabled, isRunning, pasteboard.changeCount != known else { return }
        known = pasteboard.changeCount
        let types = pasteboard.types ?? []
        var formats: [ClipboardFormat] = []
        if types.contains(.string) { formats.append(.text) }
        if types.contains(.png) || types.contains(.tiff) { formats.append(.png) }
        guard !formats.isEmpty else { return withdraw() }
        agent.offerClipboard(formats)
        hasOffer = true
    }

    public func handle(_ event: GuestAgent.Event) {
        switch event {
        case .started(let features):
            isRunning = features.clipboard
            known = nil
            hasOffer = false
            expected = nil
        case .stopped: isRunning = false
        case .clipboardOffered(let formats):
            hasOffer = false
            guard isEnabled,
                  let format = [.text, .png, .tiff, .jpeg, .bmp].first(where: formats.contains) else { return }
            expected = (format, pasteboard.changeCount)
            agent.requestClipboard(format)
        case .clipboardRequested(let format): answer(format)
        case .clipboardReceived(let format, let data): receive(format, data)
        }
    }

    private func withdraw() {
        if hasOffer { agent.offerClipboard([]) }
        hasOffer = false
    }

    // MARK: From the Mac

    private func answer(_ format: ClipboardFormat) {
        // Never something copied after the offer: the guest would get what nobody has pasted there.
        guard isEnabled, hasOffer, pasteboard.changeCount == known else { return agent.sendClipboard(format, nil) }
        guard canAnswer() else {
            // The guest can believe that there is nothing: the next offer tells it again.
            known = nil
            return agent.sendClipboard(format, nil)
        }
        switch format {
        case .text: agent.sendClipboard(.text, pasteboard.string(forType: .string).map { Data($0.utf8) })
        case .png:
            if let image = pasteboard.data(forType: .png) { return agent.sendClipboard(.png, image) }
            let image = pasteboard.data(forType: .tiff)
            Task { [agent] in agent.sendClipboard(.png, await Self.png(image, .tiff)) }
        default: agent.sendClipboard(format, nil)
        }
    }

    // MARK: From the guest

    private func receive(_ format: ClipboardFormat, _ data: Data) {
        guard isEnabled, let expected, expected.format == format else { return }
        self.expected = nil
        func write(_ type: NSPasteboard.PasteboardType, _ data: Data?) {
            // Something copied on the Mac meanwhile is newer.
            guard let data, !data.isEmpty, pasteboard.changeCount == expected.changeCount else { return }
            pasteboard.clearContents()
            pasteboard.setData(data, forType: type)
            known = pasteboard.changeCount
        }
        switch format {
        case .text:
            // Windows ends its texts with a zero.
            let end = data.withUnsafeBytes { $0.firstIndex(of: 0) ?? $0.count }
            write(.string, Data(String(decoding: data.prefix(end), as: UTF8.self).utf8))
        case .png: write(.png, data)
        case .tiff: write(.tiff, data)
        case .jpeg: Task { write(.png, await Self.png(data, .jpeg)) }
        case .bmp: Task { write(.png, await Self.png(data, .bmp)) }
        }
    }

    /// Off the main thread, because an image can be large. The guest chooses the data: only the format
    /// that it declared, and not a few bytes that become a huge image.
    @concurrent
    nonisolated static func png(_ image: Data?, _ type: UTType) async -> Data? {
        guard let image, let source = CGImageSourceCreateWithData(image as CFData, nil),
              CGImageSourceGetType(source) as String? == type.identifier,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              1 ... Image.maximumSide ~= width, 1 ... Image.maximumSide ~= height, width * height <= maximumPixels
        else { return nil }
        let result = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(result, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImageFromSource(destination, source, 0, nil)
        return CGImageDestinationFinalize(destination) ? result as Data : nil
    }
}
