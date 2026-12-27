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
    case ssh(SSHError)
    /// The other side closed the connection.
    case closed
}

/// Why the SSH tunnel is not available.
public enum SSHError: Error, Equatable, Sendable {
    /// None of the keys of the user opens the account.
    case accessDenied
    /// The server is not among those the user has accepted, or its key has changed.
    case unknownHost
    /// Anything else, in the words of `ssh`.
    case failed(String)
}
