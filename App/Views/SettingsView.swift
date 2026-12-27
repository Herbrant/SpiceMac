import SwiftUI

struct SettingsView: View {
    @AppStorage(UserDefaults.commandKeyName) private var commandKey = CommandKey.windows

    var body: some View {
        Form {
            Picker("In the virtual machine, ⌘ is", selection: $commandKey) {
                Text("Windows key").tag(CommandKey.windows)
                Text("Ctrl").tag(CommandKey.control)
            }
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
    }
}
