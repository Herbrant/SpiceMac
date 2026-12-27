import SwiftUI

struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @State private var selection: Set<SavedConnection.ID> = []
    @State private var search = ""
    @State private var removed: Set<SavedConnection.ID> = []

    private var visible: [SavedConnection] { model.store.connections.filter { $0.matches(search) } }

    var body: some View {
        @Bindable var model = model
        @Bindable var store = model.store

        list
            .overlay { emptyState }
            .searchable(text: $search, prompt: "Name or address")
            .toolbar {
                Button("New Connection", systemImage: "plus") { model.edited = SavedConnection() }
                    .help("New Connection")
            }
            .frame(minWidth: 380, minHeight: 280)
            .dropDestination(for: URL.self) { urls, _ in
                urls.forEach(model.open)
                return !urls.isEmpty
            }
            .sheet(item: $model.edited) { ConnectionEditor(connection: $0) }
            .confirmationDialog("Delete the selected connections?", isPresented: isRemoving) {
                Button("Delete", role: .destructive) {
                    store.remove(removed)
                    selection.subtract(removed)
                }
            } message: {
                Text("Their passwords are removed from the keychain too.")
            }
            .confirmationDialog("Connect to \(model.linked?.host ?? "")?", isPresented: isLinked, presenting: model.linked) { info in
                Button("Connect") { model.open(info) }
            } message: { _ in
                Text("A link asks for this connection. Connect only if you trust the server: it can read what you copy on the Mac while its window is active.")
            }
            .alert("Cannot open the connection", isPresented: $model.error.isPresent, presenting: model.error) { _ in
            } message: { Text($0) }
            .alert("Library", isPresented: $store.error.isPresent, presenting: store.error) { _ in
            } message: { Text($0) }
    }

    private var isRemoving: Binding<Bool> {
        Binding { !removed.isEmpty } set: { if !$0 { removed = [] } }
    }

    private var isLinked: Binding<Bool> {
        Binding { model.linked != nil } set: { if !$0 { model.linked = nil } }
    }

    private var list: some View {
        List(visible, selection: $selection) { ConnectionRow(connection: $0) }
            .contextMenu(forSelectionType: SavedConnection.ID.self) { ids in
                if !ids.isEmpty {
                    Button("Connect", systemImage: "play") { connect(ids) }
                    if ids.count == 1 {
                        Button("Edit…", systemImage: "pencil") { model.edited = connections(ids).first }
                    }
                    Divider()
                    Button("Delete", systemImage: "trash", role: .destructive) { removed = ids }
                }
            } primaryAction: { connect($0) }
            .onDeleteCommand { removed = selection }
    }

    @ViewBuilder private var emptyState: some View {
        if model.store.connections.isEmpty {
            ContentUnavailableView {
                Label("No Connections", systemImage: "display")
            } description: {
                Text("Add a server, or drop a .vv file downloaded from Proxmox here.")
            } actions: {
                Button("New Connection") { model.edited = SavedConnection() }
                    .buttonStyle(.borderedProminent)
            }
        } else if visible.isEmpty {
            ContentUnavailableView.search(text: search)
        }
    }

    private func connections(_ ids: Set<SavedConnection.ID>) -> [SavedConnection] {
        model.store.connections.filter { ids.contains($0.id) }
    }

    private func connect(_ ids: Set<SavedConnection.ID>) {
        connections(ids).forEach(model.open)
    }
}

private struct ConnectionRow: View {
    let connection: SavedConnection

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(connection.displayName)
                HStack(spacing: 4) {
                    if connection.usesTLS {
                        Image(systemName: "lock.fill")
                            .accessibilityLabel("Encrypted with TLS")
                    }
                    Text(connection.address)
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: "display")
                .font(.title2)
                .foregroundStyle(.tint)
        }
        .padding(.vertical, 4)
    }
}

extension Binding<String?> {
    /// True while there is a text; setting it to false removes the text.
    var isPresent: Binding<Bool> {
        Binding<Bool> { wrappedValue != nil } set: { if !$0 { wrappedValue = nil } }
    }
}
