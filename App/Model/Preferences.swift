import Foundation

/// What the Command key is in the guest.
enum CommandKey: String, CaseIterable {
    case windows, control
}

extension UserDefaults {
    static let commandKeyName = "commandKey"

    var commandKey: CommandKey {
        string(forKey: Self.commandKeyName).flatMap(CommandKey.init) ?? .windows
    }
}
