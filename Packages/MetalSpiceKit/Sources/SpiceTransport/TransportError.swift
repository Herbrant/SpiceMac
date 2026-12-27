public enum TransportError: Error, Equatable, Sendable {
    /// The server, or the proxy when there is one, did not answer.
    case unreachable(String)
    case timedOut
    /// macOS did not let the app use the local network.
    case localNetworkDenied
    case proxyRefused(status: Int)
    case untrustedCertificate(String)
    case tlsFailed(String)
    case invalidCertificateAuthority
    /// The other side closed the connection.
    case closed
}
