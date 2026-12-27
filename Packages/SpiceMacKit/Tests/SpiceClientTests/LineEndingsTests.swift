import AppKit
import Testing
@testable import SpiceClient

struct LineEndingsTests {
    @Test(arguments: [
        ("", ""), ("one", "one"), ("a\nb\n", "a\r\nb\r\n"), ("\n\n", "\r\n\r\n"), ("a\rb", "a\rb"), ("a\r", "a\r"),
        ("a\r\rb", "a\r\rb"), ("\r", "\r"), ("\n", "\r\n"),
    ])
    func bothWays(unix: String, windows: String) {
        #expect(LineEndings.windows(Data(unix.utf8)) == Data(windows.utf8))
        #expect(LineEndings.unix(Data(windows.utf8)) == Data(unix.utf8))
    }

    @Test func windowsTextStaysTheSame() {
        #expect(LineEndings.windows(Data("a\r\nb".utf8)) == Data("a\r\nb".utf8))
    }

    @Test func carriageReturnsBeforeTheEndOfALine() {
        #expect(LineEndings.unix(Data("a\r\r\nb".utf8)) == Data("a\r\nb".utf8))
    }

    /// Windows ends its texts with a zero, and any guest can send bytes that are not text.
    @MainActor @Test(arguments: [
        ("two\nlines", "two\nlines"), ("windows\0", "windows"), ("one\0two\0", "one"), ("\0\u{301}", ""), ("", ""),
    ])
    func textFromTheGuest(sent: String, pasted: String) {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let sharing = ClipboardSharing(agent: GuestAgent(), pasteboard: pasteboard)
        // A slice does not start from zero.
        for data in [Data(sent.utf8), Data([1, 2, 3] + sent.utf8).dropFirst(3)] {
            sharing.handle(.clipboardOffered([.text]))
            sharing.handle(.clipboardReceived(.text, data))
            #expect(pasteboard.string(forType: .string) ?? "" == pasted)
        }
        sharing.handle(.clipboardOffered([.text]))
        sharing.handle(.clipboardReceived(.text, Data([0x61, 0xFF, 0x62])))
        #expect(pasteboard.string(forType: .string) == "a\u{FFFD}b")
    }
}
