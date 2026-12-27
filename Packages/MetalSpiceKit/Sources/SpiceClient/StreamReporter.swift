import Foundation
import SpiceProtocol
import Synchronization

/// The multimedia clock of the server, which says when to show each frame. It runs behind the real
/// one, to leave the frames time to arrive.
final class MultimediaClock: Sendable {
    private let offset = Mutex<UInt32?>(nil)

    private static func milliseconds(_ now: ContinuousClock.Instant) -> UInt32 {
        let (seconds, attoseconds) = (now - start).components
        return UInt32(truncatingIfNeeded: seconds * 1000 + attoseconds / 1_000_000_000_000_000)
    }

    private static let start = ContinuousClock.now

    func set(_ time: UInt32, now: ContinuousClock.Instant = .now) {
        offset.withLock { $0 = time &- Self.milliseconds(now) }
    }

    /// Milliseconds before `time`, negative when it has passed.
    func remaining(until time: UInt32, now: ContinuousClock.Instant = .now) -> Int32 {
        guard let offset = offset.withLock({ $0 }) else { return 0 }
        return Int32(bitPattern: time &- (Self.milliseconds(now) &+ offset))
    }
}

struct StreamReport: Equatable {
    var streamID: UInt32
    var reportID: UInt32 = 0
    var firstFrame: UInt32 = 0
    var lastFrame: UInt32 = 0
    var frames: UInt32 = 0
    var drops: UInt32 = 0
    var margin: Int32 = 0

    /// Tells the server to stop a stream.
    static func unplayable(_ streamID: UInt32) -> StreamReport {
        StreamReport(streamID: streamID, drops: .max)
    }

    func write(to writer: inout ByteWriter) {
        for value in [streamID, reportID, firstFrame, lastFrame, frames, drops] { writer.write(value) }
        writer.write(margin)
        writer.write(UInt32.max) // No audio to wait for.
    }
}

/// Counts the frames in time and the late ones, from which the server chooses the quality.
struct StreamReporter {
    /// Late frames in a row that the server must know about at once.
    private static let maximumLateFrames = 3

    private struct Window {
        let request: StreamReportRequest
        var report: StreamReport
        var start = ContinuousClock.now
        var lateInARow = 0
    }

    private var windows: [UInt32: Window] = [:]

    mutating func start(_ request: StreamReportRequest) {
        windows[request.streamID] = Window(
            request: request, report: StreamReport(streamID: request.streamID, reportID: request.reportID))
    }

    mutating func stop(_ streamID: UInt32) { windows[streamID] = nil }
    mutating func stopAll() { windows = [:] }

    /// Returns a report when it is time to send one. A late frame counts as dropped, although it is
    /// drawn, because the protocol has no other way to say it.
    mutating func frame(
        of streamID: UInt32, time: UInt32, margin: Int32, now: ContinuousClock.Instant = .now
    ) -> StreamReport? {
        guard var window = windows[streamID] else { return nil }
        if window.report.frames == 0 {
            window.report.firstFrame = time
            window.start = now
        }
        window.report.frames += 1
        window.report.lastFrame = time
        window.report.margin = margin
        window.lateInARow = margin < 0 ? window.lateInARow + 1 : 0
        if margin < 0 { window.report.drops += 1 }

        guard window.report.frames >= window.request.maximumFrames
                || now - window.start >= .milliseconds(Int64(window.request.timeout))
                || window.lateInARow >= Self.maximumLateFrames else {
            windows[streamID] = window
            return nil
        }
        start(window.request)
        return window.report
    }
}
