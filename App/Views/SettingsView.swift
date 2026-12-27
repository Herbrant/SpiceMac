import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(UserDefaults.commandKeyName) private var commandKey = CommandKey.windows
    @AppStorage(UserDefaults.sharesClipboardName) private var sharesClipboard = true
    @AppStorage(UserDefaults.resizesGuestName) private var resizesGuest = true
    @AppStorage(UserDefaults.usesRetinaName) private var usesRetina = false

    var body: some View {
        Form {
            Section {
                Toggle("Share the clipboard", isOn: $sharesClipboard)
                Toggle("Match the resolution to the window", isOn: $resizesGuest)
                Toggle(isOn: $usesRetina) {
                    Text("Use the full Retina resolution")
                    Text("Sharper, but small unless the virtual machine enlarges its interface.")
                }
            } footer: {
                Text("These need the SPICE agent in the virtual machine.")
                    .foregroundStyle(.secondary)
            }
            Picker("In the virtual machine, ⌘ is", selection: $commandKey) {
                Text("Windows key").tag(CommandKey.windows)
                Text("Ctrl").tag(CommandKey.control)
            }
        }
        .formStyle(.grouped)
        .onChange(of: [sharesClipboard, resizesGuest, usesRetina]) { model.preferencesChanged() }
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
    }
}
