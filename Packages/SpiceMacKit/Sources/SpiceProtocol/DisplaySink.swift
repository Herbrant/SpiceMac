/// Draws what the display channel receives. Called by one task at a time, off the main thread.
public protocol DisplaySink: AnyObject, Sendable {
    /// Throws `UnplayableVideo` when it cannot show a stream; any other error ends the session.
    func handle(_ message: DisplayMessage) throws
    /// Everything received so far has been handled: time to show it.
    func flush()
    /// The channel is closed and nothing else will come. The last picture can stay on screen.
    func end()
}

extension DisplaySink {
    public func end() {}
}

/// The client cannot decode a stream. The server can go on with images instead.
public struct UnplayableVideo: Error, Equatable {
    public let streamID: UInt32

    public init(streamID: UInt32) { self.streamID = streamID }
}
