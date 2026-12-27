import SpiceProtocol

public enum SessionError: Error, Equatable, Sendable {
    /// Wrong password, or a ticket that expired or was already used.
    case authenticationFailed
    /// The server requires an authentication method this client does not have, such as SASL.
    case unsupportedAuthentication
    case refused(LinkError)
    case handshakeTimedOut
    /// The virtual machine moved to another host.
    case migrated
    /// The virtual machine has no graphics card: there is nothing to show.
    case noDisplay
}
