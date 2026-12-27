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
    let usb: USBModel
    @FocusedValue(SessionModel.self) private var session
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandMenu("Virtual Machine") {
            Group {
                Button("Send Ctrl-Alt-Delete") { session?.sendControlAltDelete() }
                Button("Actual Size") { session?.keyView?.showActualSize() }
                    .keyboardShortcut("0")
                Menu("Displays") {
                    if let session {
                        ForEach(session.otherScreens, id: \.self) { number in
                            Toggle("Display \(number + 1)", isOn: isOpen(number, session))
                        }
                    }
                }
                .disabled(session?.otherScreens.isEmpty != false)
                Menu("USB Devices") {
                    if let session { USBMenu(session: session, usb: usb) }
                }
                Divider()
                Button("Disconnect") { session?.disconnect() }
            }
            .disabled(session?.state != .connected)
            Button("Reconnect") { session?.connect() }
                .keyboardShortcut("r")
                .disabled(session == nil || session?.state == .connected || session?.state == .connecting)
        }
    }

    private func isOpen(_ number: Int, _ session: SessionModel) -> Binding<Bool> {
        Binding { session.openScreens.contains(number) } set: { open in
            // The window closes itself when its display is not among the open ones.
            guard open else { return session.closeScreen(number) }
            session.openScreen(number)
            openWindow(id: "session", value: ScreenID(session: session.id, number: number))
        }
    }
}
