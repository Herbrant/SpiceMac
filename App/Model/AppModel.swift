import AppKit
import Observation
import SpiceProtocol

@Observable
final class AppModel {
    let store = ConnectionStore()
    let usb = USBModel()
    private(set) var sessions: [SessionModel.ID: SessionModel] = [:]
    /// The sessions whose window must be opened, watched by the app scene.
    var sessionsToOpen: [SessionModel.ID] = []
    /// The connection open in the editor.
    var edited: SavedConnection?
    var error: String?
    /// The connection of a link, until the user confirms it: any web page can open one.
    var linked: ConnectionInfo?

    func session(_ id: SessionModel.ID?) -> SessionModel? {
        id.flatMap { sessions[$0] }
    }

    func open(_ info: ConnectionInfo) {
        let session = SessionModel(info: info)
        sessions[session.id] = session
        session.connect()
        sessionsToOpen.append(session.id)
    }

    func open(_ connection: SavedConnection) {
        var info = connection.info
        info.password = Keychain.password(for: connection.id)
        open(info)
    }

    /// Opens a `.vv` file or a `spice://` link.
    func open(_ url: URL) {
        do {
            guard url.isFileURL else {
                let info = try ConnectionInfo(url: url)
                // Never in place of another one, that the user could be confirming right now.
                if linked == nil { linked = info }
                return
            }
            let info = try ConnectionInfo(virtViewerFile: String(contentsOf: url, encoding: .utf8))
            // The file holds a password that works once: its author asks not to leave it around.
            if info.deleteFile { try? FileManager.default.removeItem(at: url) }
            open(info)
        } catch let error as ConnectionInfo.ParseError {
            self.error = ErrorText.describe(error, info: ConnectionInfo(host: ""))
        } catch {
            self.error = error.localizedDescription
        }
    }

    func close(_ id: SessionModel.ID) {
        sessions.removeValue(forKey: id)?.close()
    }

    func preferencesChanged() {
        for session in sessions.values { session.preferencesChanged() }
    }

    /// Closes all the connections, or gives up after a moment.
    func finish() async {
        let sessions = Array(sessions.values)
        let (done, finished) = AsyncStream<Void>.makeStream()
        Task {
            for session in sessions { await session.finish() }
            finished.finish()
        }
        Task {
            try? await Task.sleep(for: .seconds(2))
            finished.finish()
        }
        for await _ in done {}
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { model.open(url) }
    }

    /// An SSH tunnel is another process: without this it would outlive the application.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.sessions.isEmpty { return .terminateNow }
        Task {
            await model.finish()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
