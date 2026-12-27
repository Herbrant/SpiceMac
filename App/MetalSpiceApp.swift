import SwiftUI

@main
struct MetalSpiceApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        let model = delegate.model

        Window("MetalSpice", id: "library") {
            LibraryView()
                .environment(model)
        }
        .defaultSize(width: 520, height: 440)
        .commands {
            CommandGroup(replacing: .newItem) { OpenCommands(model: model) }
            SessionCommands(usb: model.usb)
        }
        .onChange(of: model.sessionToOpen, initial: true) { _, id in
            guard let id else { return }
            openWindow(id: "session", value: ScreenID(session: id, number: 0))
            model.sessionToOpen = nil
        }

        WindowGroup("Virtual Machine", id: "session", for: ScreenID.self) { $id in
            if let id, let session = model.session(id.session) {
                SessionView(session: session, number: id.number)
                    .environment(model)
            } else {
                ClosedSessionView()
            }
        }
        .defaultSize(width: 1024, height: 768)
        .windowToolbarStyle(.unified)
        // A session cannot be restored: its password may work only once.
        .restorationBehavior(.disabled)
        .commandsRemoved()

        Settings {
            SettingsView()
                .environment(model)
        }
    }
}
