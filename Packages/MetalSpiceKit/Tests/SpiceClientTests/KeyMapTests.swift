import Testing
@testable import SpiceClient

struct KeyMapTests {
    @Test func physicalPositions() {
        #expect(KeyMap.scancode(keyCode: 0x00, iso: false) == 0x1E) // A.
        #expect(KeyMap.scancode(keyCode: 0x7E, iso: true) == 0x148) // Up.
        #expect(KeyMap.scancode(keyCode: 0x3F, iso: false) == nil) // Fn.
    }

    /// Above Tab, and next to the left Shift.
    @Test func isoKeyboardSwap() {
        #expect(KeyMap.scancode(keyCode: 0x32, iso: false) == 0x29)
        #expect(KeyMap.scancode(keyCode: 0x0A, iso: true) == 0x29)
        #expect(KeyMap.scancode(keyCode: 0x32, iso: true) == 0x56)
    }

    @Test func noTwoKeysShareAScancode() {
        let codes = (0 ..< 0x80 as Range<UInt16>).compactMap { KeyMap.scancode(keyCode: $0, iso: false) }
        #expect(Set(codes).count == codes.count)
        #expect(codes.count > 100)
    }
}
