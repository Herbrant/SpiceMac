import Darwin
import Foundation

/// Memory followed by a page that cannot be used: reading or writing one byte too many ends the tests.
final class GuardedMemory {
    let bytes: UnsafeMutableRawBufferPointer
    private let base: UnsafeMutableRawPointer
    private let size: Int

    init(count: Int) {
        let page = Int(getpagesize())
        let used = max(1, (count + page - 1) / page) * page
        size = used + page
        base = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)
        precondition(base != MAP_FAILED && mprotect(base + used, page, PROT_NONE) == 0)
        bytes = UnsafeMutableRawBufferPointer(start: base + used - count, count: count)
    }

    convenience init(_ data: Data) {
        self.init(count: data.count)
        data.copyBytes(to: bytes)
    }

    deinit { munmap(base, size) }

    var pixels: UnsafeMutableBufferPointer<UInt32> { bytes.bindMemory(to: UInt32.self) }
    /// Shares the memory, that must live longer.
    var data: Data { Data(bytesNoCopy: bytes.baseAddress!, count: bytes.count, deallocator: .none) }
}
