import Foundation

/// What the Command key is in the guest.
enum CommandKey: String, CaseIterable {
    case windows, control
}

extension UserDefaults {
    static let commandKeyName = "commandKey"
    static let sharesClipboardName = "sharesClipboard"
    static let resizesGuestName = "resizesGuest"
    static let usesRetinaName = "usesRetina"

    var commandKey: CommandKey {
        string(forKey: Self.commandKeyName).flatMap(CommandKey.init) ?? .windows
    }

    var sharesClipboard: Bool { object(forKey: Self.sharesClipboardName) as? Bool ?? true }
    /// The resolution of the guest follows the size of its window.
    var resizesGuest: Bool { object(forKey: Self.resizesGuestName) as? Bool ?? true }
    /// A pixel of the guest is a pixel of the screen, not a point.
    var usesRetina: Bool { bool(forKey: Self.usesRetinaName) }
}
