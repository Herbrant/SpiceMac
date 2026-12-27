import Foundation
import Observation

/// The library, saved as JSON in Application Support.
@Observable
final class ConnectionStore {
    private(set) var connections: [SavedConnection] = []
    /// Set when the library cannot be read or written.
    var error: String?

    @ObservationIgnored private let file: URL
    /// An unreadable library is never overwritten.
    @ObservationIgnored private var canSave = true

    init(directory: URL = .applicationSupportDirectory.appending(path: "MetalSpice")) {
        file = directory.appending(path: "Connections.json")
        do {
            connections = try JSONDecoder().decode([SavedConnection].self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            // First launch.
        } catch {
            canSave = false
            self.error = String(localized: "The library could not be read: \(error.localizedDescription)")
        }
    }

    func save(_ connection: SavedConnection, password: String?) {
        if let index = connections.firstIndex(where: { $0.id == connection.id }) {
            connections[index] = connection
        } else {
            connections.append(connection)
        }
        connections.sort { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        if !Keychain.setPassword(password, for: connection.id, name: connection.displayName) {
            error = String(localized: "The password could not be saved in the keychain.")
        }
        write()
    }

    func remove(_ ids: Set<SavedConnection.ID>) {
        for connection in connections where ids.contains(connection.id) {
            Keychain.setPassword(nil, for: connection.id, name: connection.displayName)
        }
        connections.removeAll { ids.contains($0.id) }
        write()
    }

    private func write() {
        guard canSave else { return }
        do {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(connections).write(to: file, options: .atomic)
        } catch {
            self.error = String(localized: "The library could not be saved: \(error.localizedDescription)")
        }
    }
}
