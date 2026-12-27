import Foundation
import SpiceProtocol

/// A server in the library. Its password lives in the keychain.
struct SavedConnection: Codable, Identifiable, Hashable {
    var id = UUID()
    var name = ""
    var host = ""
    var port: UInt16 = 5900
    var usesTLS = false
    /// PEM certificates of a private authority.
    var certificateAuthority: String?
    var hostSubject: String?

    var displayName: String { name.isEmpty ? host : name }
    var address: String { "\(host):\(port)" }

    var info: ConnectionInfo {
        var info = ConnectionInfo(host: host, port: usesTLS ? nil : port, tlsPort: usesTLS ? port : nil)
        info.title = displayName
        info.certificateAuthority = certificateAuthority
        info.hostSubject = hostSubject
        return info
    }

    func matches(_ search: String) -> Bool {
        search.isEmpty || name.localizedStandardContains(search) || host.localizedStandardContains(search)
    }
}
