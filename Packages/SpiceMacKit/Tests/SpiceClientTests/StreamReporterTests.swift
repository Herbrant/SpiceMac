import Foundation
import SpiceProtocol
import Testing
@testable import SpiceClient

struct StreamReporterTests {
    static let request = StreamReportRequest(streamID: 7, reportID: 40, maximumFrames: 5, timeout: 1000)
    let start = ContinuousClock.now

    @Test func reportsAfterTheRequestedFrames() {
        var reporter = StreamReporter()
        #expect(reporter.frame(of: 7, time: 0, margin: 0) == nil)
        reporter.start(Self.request)
        for round in 0 ..< 2 as Range<UInt32> {
            for index in 0 ..< 4 as Range<UInt32> {
                let margin: Int32 = index == 1 ? -5 : 30
                #expect(reporter.frame(of: 7, time: round * 100 + index, margin: margin, now: start) == nil)
            }
            #expect(reporter.frame(of: 7, time: round * 100 + 4, margin: 20, now: start) == StreamReport(
                streamID: 7, reportID: 40, firstFrame: round * 100, lastFrame: round * 100 + 4, frames: 5, drops: 1,
                margin: 20))
        }
    }

    @Test func reportsAfterTheTimeout() {
        var reporter = StreamReporter()
        reporter.start(Self.request)
        #expect(reporter.frame(of: 7, time: 0, margin: 0, now: start) == nil)
        #expect(reporter.frame(of: 7, time: 9, margin: 0, now: start + .seconds(1))?.frames == 2)
    }

    @Test func reportsLateFramesAtOnce() {
        var reporter = StreamReporter()
        reporter.start(Self.request)
        #expect(reporter.frame(of: 7, time: 0, margin: -1, now: start) == nil)
        #expect(reporter.frame(of: 7, time: 1, margin: -1, now: start) == nil)
        #expect(reporter.frame(of: 7, time: 2, margin: -1, now: start)?.drops == 3)
    }

    @Test func clockSurvivesOverflow() {
        let clock = MultimediaClock()
        #expect(clock.remaining(until: 5) == 0)
        clock.set(.max - 10, now: start)
        #expect(clock.remaining(until: 89, now: start) == 100)
        #expect(-51 ... -49 ~= clock.remaining(until: 89, now: start + .milliseconds(150))) // Rounded.
    }

    @Test func layout() {
        var writer = ByteWriter()
        StreamReport.unplayable(3).write(to: &writer)
        #expect(writer.data.count == 32)
        #expect(Array(writer.data.prefix(24)) == [3] + [UInt8](repeating: 0, count: 19) + [255, 255, 255, 255])
    }
}
