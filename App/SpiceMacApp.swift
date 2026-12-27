import SwiftUI

@main
struct SpiceMacApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        let model = delegate.model

        Window("SpiceMac", id: "library") {
            LibraryView()
                .environment(model)
        }
        .defaultSize(width: 520, height: 440)
        .commands {
            CommandGroup(replacing: .newItem) { OpenCommands(model: model) }
            SessionCommands(usb: model.usb)
        }
        .onChange(of: model.sessionsToOpen, initial: true) { _, ids in
            guard !ids.isEmpty else { return }
            model.sessionsToOpen = []
            for id in ids { openWindow(id: "session", value: ScreenID(session: id, number: 0)) }
        }
        // That window shows them, and can be closed.
        .onChange(of: model.error != nil || model.linked != nil) { _, hasMessage in
            if hasMessage { openWindow(id: "library") }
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
