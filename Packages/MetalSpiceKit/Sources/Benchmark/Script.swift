import SpiceClient
import SpiceProtocol

/// Scancodes of a US keyboard, in the order of the rows.
private let keys: [Character: UInt16] = {
    var result: [Character: UInt16] = [" ": 0x39, "\n": 0x1C]
    for (first, row) in [(0x02, "1234567890-="), (0x10, "qwertyuiop[]"), (0x1E, "asdfghjkl;'`"), (0x2B, "\\zxcvbnm,./")] {
        for (index, key) in row.enumerated() { result[key] = UInt16(first + index) }
    }
    return result
}()

private let shifted: [Character: Character] = ["|": "\\", ">": ".", "&": "7", "*": "8", "$": "4", "\"": "'", "(": "9", ")": "0", "_": "-", ":": ";"]

/// Types and clicks in the guest, to have something to record.
func play(_ script: String, on input: InputSender) async throws {
    func press(_ code: UInt16) async throws {
        input.key(code, down: true)
        input.key(code, down: false)
        try await Task.sleep(for: .milliseconds(30))
    }
    for step in script.split(separator: ";") {
        let parts = step.split(separator: " ", maxSplits: 1).map(String.init)
        let value = parts.count > 1 ? parts[1] : ""
        switch parts[0] {
        case "wait": try await Task.sleep(for: .seconds(Double(value) ?? 1))
        case "keys": try await press(UInt16(value.dropFirst(2), radix: 16) ?? 0)
        case "move":
            let numbers = value.split(separator: ",").compactMap { Int($0) }
            if numbers.count == 2 { input.move(to: Point(x: numbers[0], y: numbers[1])) }
            try await Task.sleep(for: .milliseconds(20))
        case "by":
            // Small steps, that the guest does not accelerate.
            var rest = value.split(separator: ",").compactMap { Int($0) }
            while rest.count == 2, rest != [0, 0] {
                let step = rest.map { max(-2, min(2, $0)) }
                input.move(dx: step[0], dy: step[1])
                rest = zip(rest, step).map { $0 - $1 }
                try await Task.sleep(for: .milliseconds(8))
            }
        case "down": input.button(.left, down: true)
        case "up": input.button(.left, down: false)
        case "click":
            input.button(.left, down: true)
            input.button(.left, down: false)
            try await Task.sleep(for: .milliseconds(200))
        case "text":
            for character in value + "\n" {
                let base = shifted[character] ?? Character(character.lowercased())
                let needsShift = base != character
                if needsShift { input.key(0x2A, down: true) }
                if let code = keys[base] { try await press(code) }
                if needsShift { input.key(0x2A, down: false) }
            }
        default: print("unknown step: \(step)")
        }
    }
}
