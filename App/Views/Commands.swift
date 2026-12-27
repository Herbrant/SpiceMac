import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let spiceConnection = UTType(importedAs: "org.virt-manager.virt-viewer.connection")
}

struct OpenCommands: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("New Connection…", systemImage: "plus") {
            openWindow(id: "library")
            model.edited = SavedConnection()
        }
        .keyboardShortcut("n")
        Button("Open Connection File…", systemImage: "folder") {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.spiceConnection]
            if panel.runModal() == .OK, let url = panel.url { model.open(url) }
        }
        .keyboardShortcut("o")
    }
}

/// Menu of the front virtual machine.
struct SessionCommands: Commands {
    @FocusedValue(SessionModel.self) private var session

    var body: some Commands {
        CommandMenu("Virtual Machine") {
            Group {
                Button("Send Ctrl-Alt-Delete") { session?.sendControlAltDelete() }
                Button("Actual Size") { session?.display?.showActualSize() }
                    .keyboardShortcut("0")
                Divider()
                Button("Disconnect") { session?.disconnect() }
            }
            .disabled(session?.state != .connected)
            Button("Reconnect") { session?.connect() }
                .keyboardShortcut("r")
                .disabled(session == nil || session?.state == .connected || session?.state == .connecting)
        }
    }
}
