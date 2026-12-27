/// Draws what the display channel receives. Called by one task at a time, off the main thread.
public protocol DisplaySink: AnyObject, Sendable {
    func handle(_ message: DisplayMessage) throws
    /// Everything received so far has been handled: time to show it.
    func flush()
}
