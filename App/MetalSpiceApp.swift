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
            SessionCommands()
        }
        .onChange(of: model.sessionToOpen, initial: true) { _, id in
            guard let id else { return }
            openWindow(id: "session", value: id)
            model.sessionToOpen = nil
        }

        WindowGroup("Virtual Machine", id: "session", for: SessionModel.ID.self) { $id in
            if let session = model.session(id) {
                SessionView(session: session)
                    .environment(model)
            }
        }
        .defaultSize(width: 1024, height: 768)
        .windowToolbarStyle(.unified)
        // A session cannot be restored: its password may work only once.
        .restorationBehavior(.disabled)
        .commandsRemoved()

        Settings { SettingsView() }
    }
}
