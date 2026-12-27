import Foundation
import Testing
@testable import SpiceClient

struct LineEndingsTests {
    @Test(arguments: [
        ("", ""), ("one", "one"), ("a\nb\n", "a\r\nb\r\n"), ("\n\n", "\r\n\r\n"), ("a\rb", "a\rb"), ("a\r", "a\r"),
    ])
    func bothWays(unix: String, windows: String) {
        #expect(LineEndings.windows(Data(unix.utf8)) == Data(windows.utf8))
        #expect(LineEndings.unix(Data(windows.utf8)) == Data(unix.utf8))
    }

    @Test func windowsTextStaysTheSame() {
        #expect(LineEndings.windows(Data("a\r\nb".utf8)) == Data("a\r\nb".utf8))
    }
}
