/// The two loops where the LZ decoders spend their time. Most pieces are of a few pixels: writing some
/// more, that the next piece replaces, is faster than counting.
enum PixelCopy {
    private static let step = 4
    /// From here on the function of the system is faster.
    private static let longCount = 64

    /// Expands `count` pixels of three bytes, opaque. `available` is how many bytes can be read.
    @inline(__always)
    static func expandBGR(
        _ source: UnsafePointer<UInt8>, available: Int, to target: UnsafeMutablePointer<UInt32>, count: Int
    ) {
        let bytes = UnsafeRawPointer(source)
        // Each pixel is read with the byte after it, which becomes the alpha. The last one can have none.
        let fast = available > count * 3 ? count : count - 1
        for index in 0 ..< fast {
            target[index] = 0xFF00_0000 | bytes.loadUnaligned(fromByteOffset: index &* 3, as: UInt32.self)
        }
        for index in fast ..< count {
            let pixel = source + index * 3
            target[index] = 0xFF00_0000 | UInt32(pixel[0]) | UInt32(pixel[1]) << 8 | UInt32(pixel[2]) << 16
        }
    }

    /// Copies `count` pixels from `source`, of which `readable` can be read, to `target`, where there is
    /// room for `writable`. The source can be `distance` pixels before the target, and then the pixels
    /// repeat when it is less than `count`; for the pixels of another image it is nil.
    @inline(__always)
    static func copy(
        _ source: UnsafePointer<UInt32>, readable: Int, to target: UnsafeMutablePointer<UInt32>, writable: Int,
        count: Int, distance: Int?
    ) {
        let overlaps = distance.map { $0 < count } ?? false
        if distance == 1 {
            if count > longCount || writable < count + step { return target.update(repeating: source.pointee, count: count) }
            store(SIMD4(repeating: source.pointee), to: target, count: count)
        } else if overlaps, distance! < step || writable < count + step {
            for index in 0 ..< count { target[index] = source[index] }
        } else if !overlaps, count > longCount || writable < count + step || readable < count + step {
            target.update(from: source, count: count)
        } else {
            // What is read was written before, even with an overlap: the distance is of a step at least.
            var done = 0
            repeat {
                let pixels = UnsafeRawPointer(source + done).loadUnaligned(as: SIMD4<UInt32>.self)
                UnsafeMutableRawPointer(target + done).storeBytes(of: pixels, as: SIMD4<UInt32>.self)
                done &+= step
            } while done < count
        }
    }

    @inline(__always)
    private static func store(_ pixels: SIMD4<UInt32>, to target: UnsafeMutablePointer<UInt32>, count: Int) {
        var done = 0
        repeat {
            UnsafeMutableRawPointer(target + done).storeBytes(of: pixels, as: SIMD4<UInt32>.self)
            done &+= step
        } while done < count
    }
}
