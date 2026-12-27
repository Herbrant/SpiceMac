import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Metal
import SpiceProtocol
import Testing
import VideoToolbox
@testable import SpiceRenderer

@Suite(.enabled(if: MTLCreateSystemDefaultDevice() != nil, "no GPU"))
struct VideoTests {
    static let side = 64
    static let whole = Rect(x: 0, y: 0, width: side, height: side)
    /// One for each quarter, from the upper left one.
    static let colors: [UInt32] = [0xFFC0_2020, 0xFF20_B040, 0xFF20_40D0, 0xFFE0_E0E0]

    let renderer: DisplayRenderer

    init() throws {
        renderer = try DisplayRenderer { _ in }
        try renderer.handle(.surfaceCreate(id: 0, width: Self.side, height: Self.side, primary: true))
    }

    /// Draws `frames` and checks the middle of each quarter. `shift` is how many quarters the last
    /// frame moved its colors.
    func check(_ frames: [Data], _ codec: VideoCodec, topDown: Bool = true, shift: Int = 0) async throws {
        try renderer.handle(.streamCreate(VideoStream(
            id: 3, surfaceID: 0, codec: codec, topDown: topDown, destination: Self.whole, clip: .none)))
        for frame in frames { try renderer.handle(.streamData(id: 3, time: 0, frame: frame, destination: nil)) }
        renderer.flush()
        let pixels = try #require(await renderer.snapshot()).pixels
        for quarter in 0 ..< 4 {
            let (x, y) = (quarter % 2 * 32 + 16, quarter / 2 * 32 + 16)
            let pixel = pixels[y * Self.side + x]
            let expected = Self.colors[((topDown ? quarter : quarter ^ 2) + shift) % 4]
            for channel in [0, 8, 16] {
                let difference = Int(pixel >> channel & 0xFF) - Int(expected >> channel & 0xFF)
                #expect(abs(difference) <= 4, "quarter \(quarter): \(String(pixel, radix: 16))")
            }
        }
    }

    static func picture() throws -> CGImage {
        let context = try #require(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        for quarter in 0 ..< 4 {
            let color = colors[quarter]
            let channels = [16, 8, 0].map { CGFloat(color >> $0 & 0xFF) / 255 }
            context.setFillColor(red: channels[0], green: channels[1], blue: channels[2], alpha: 1)
            context.fill(CGRect(x: quarter % 2 * 32, y: quarter < 2 ? 32 : 0, width: 32, height: 32))
        }
        return try #require(context.makeImage())
    }

    @Test(arguments: [true, false])
    func motionJPEG(topDown: Bool) async throws {
        let data = NSMutableData()
        let writer = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        let options = [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary
        CGImageDestinationAddImage(writer, try Self.picture(), options)
        CGImageDestinationFinalize(writer)
        // The server sends the Huffman tables with the first frame only.
        let frames = [data as Data, Self.withoutHuffmanTables(data as Data)]
        #expect(frames[1].count < frames[0].count)
        for frame in frames { try await check([frame], .motionJPEG, topDown: topDown) }
    }

    static func withoutHuffmanTables(_ image: Data) -> Data {
        let bytes = [UInt8](image)
        var result = Data(bytes.prefix(2))
        var position = 2
        while position + 4 <= bytes.count {
            let end = position + 2 + Int(bytes[position + 2]) << 8 + Int(bytes[position + 3])
            if bytes[position + 1] == 0xDA { return result + bytes[position...] }
            if bytes[position + 1] != 0xC4 { result += bytes[position ..< end] }
            position = end
        }
        return result
    }

    /// A picture in YUV, with the values from 16 to 235 of a video, converted here and not by macOS.
    static func planes(shift: Int, matrix: CFString) throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        CVPixelBufferCreate(nil, side, side, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &created)
        let buffer = try #require(created)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate)
        let (red, blue) = matrix == kCVImageBufferYCbCrMatrix_ITU_R_709_2 ? (0.2126, 0.0722) : (0.299, 0.114)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        for plane in 0 ..< 2 {
            let bytes = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
            let half = side / 2 / (plane + 1)
            for y in 0 ..< side / (plane + 1) {
                let row = (bytes + y * CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)).assumingMemoryBound(to: UInt8.self)
                for x in 0 ..< side / (plane + 1) {
                    let color = colors[(y / half * 2 + x / half + shift) % 4]
                    let (r, g, b) = (Double(color >> 16 & 0xFF), Double(color >> 8 & 0xFF), Double(color & 0xFF))
                    let luma = red * r + (1 - red - blue) * g + blue * b
                    if plane == 0 {
                        row[x] = UInt8((16 + luma * 219 / 255).rounded())
                    } else {
                        row[2 * x] = UInt8((128 + (b - luma) / (2 * (1 - blue)) * 224 / 255).rounded())
                        row[2 * x + 1] = UInt8((128 + (r - luma) / (2 * (1 - red)) * 224 / 255).rounded())
                    }
                }
            }
        }
        return buffer
    }

    /// The frames of a short video, with start codes and with the parameters before the first one,
    /// as the encoders of GStreamer write them.
    static func encode(_ codec: VideoCodec, matrix: CFString) throws -> [Data] {
        var session: VTCompressionSession?
        VTCompressionSessionCreate(
            allocator: nil, width: Int32(side), height: Int32(side),
            codecType: codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC, encoderSpecification: nil,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
            compressionSessionOut: &session)
        let encoder = try #require(session)
        for (key, value) in [
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse as CFTypeRef),
            (kVTCompressionPropertyKey_YCbCrMatrix, matrix), (kVTCompressionPropertyKey_Quality, 0.95 as CFNumber),
        ] { VTSessionSetProperty(encoder, key: key, value: value) }

        final class Output: @unchecked Sendable { var frames: [Data] = [] }
        let output = Output()
        for index in 0 ..< 4 {
            let pixels = try planes(shift: index, matrix: matrix)
            VTCompressionSessionEncodeFrame(
                encoder, imageBuffer: pixels, presentationTimeStamp: CMTime(value: CMTimeValue(index), timescale: 30),
                duration: .invalid, frameProperties: nil, infoFlagsOut: nil
            ) { _, _, sample in
                if let sample { output.frames.append(annexB(sample, codec, parameters: index == 0)) }
            }
        }
        VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid)
        try #require(output.frames.count == 4)
        return output.frames
    }

    static func annexB(_ sample: CMSampleBuffer, _ codec: VideoCodec, parameters: Bool) -> Data {
        let start = Data([0, 0, 0, 1])
        var result = start + (codec == .h264 ? Data([9, 0xF0]) : Data([70, 1, 0x50])) // Access unit delimiter.
        if parameters, let format = CMSampleBufferGetFormatDescription(sample) {
            let get = codec == .h264 ? CMVideoFormatDescriptionGetH264ParameterSetAtIndex
                : CMVideoFormatDescriptionGetHEVCParameterSetAtIndex
            for index in 0 ..< (codec == .h264 ? 2 : 3) {
                var bytes: UnsafePointer<UInt8>?
                var size = 0
                _ = get(format, index, &bytes, &size, nil, nil)
                if let bytes { result += start + Data(bytes: bytes, count: size) }
            }
        }
        guard let block = CMSampleBufferGetDataBuffer(sample), let data = try? block.dataBytes() else { return result }
        var position = 0
        while position + 4 <= data.count {
            let length = data[position ..< position + 4].reduce(0) { $0 << 8 | Int($1) }
            result += start.dropFirst() + data[position + 4 ..< position + 4 + length]
            position += 4 + length
        }
        return result
    }

    @Test(arguments: [VideoCodec.h264, .h265], [kCVImageBufferYCbCrMatrix_ITU_R_601_4, kCVImageBufferYCbCrMatrix_ITU_R_709_2] as [String])
    func interFrameVideo(codec: VideoCodec, matrix: String) async throws {
        let frames = try Self.encode(codec, matrix: matrix as CFString)
        try await check(frames, codec, shift: 3)
    }

    /// The picture parameters `id` 0 as others with identifier 1, which no picture uses.
    static func renumbered(_ unit: Data, header: Int) -> Data {
        // The code of 0 is the bit 1, that of 1 is 010: everything after moves by two bits.
        var bits = unit.dropFirst(header).flatMap { byte in (0 ..< 8).map { byte >> (7 - $0) & 1 } }
        bits.replaceSubrange(0 ..< 1, with: [0, 1, 0])
        while bits.last == 0 { bits.removeLast() }
        while bits.count % 8 != 0 { bits.append(0) }
        return unit.prefix(header) + Data(stride(from: 0, to: bits.count, by: 8).map { start in
            bits[start ..< start + 8].reduce(0) { $0 << 1 | $1 }
        })
    }

    /// Those that come later must not take the place of the ones in use.
    @Test(arguments: [VideoCodec.h264, .h265]) func severalPictureParameters(codec: VideoCodec) async throws {
        var frames = try Self.encode(codec, matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        let header = codec == .h264 ? 1 : 2
        func isPictureSet(_ unit: Data) -> Bool {
            codec == .h264 ? unit.first! & 0x1F == 8 : unit.first! >> 1 & 0x3F == 34
        }
        var first = Data()
        for unit in VideoDecoder.units(frames[0]) {
            first += Data([0, 0, 0, 1]) + unit
            if isPictureSet(unit) {
                #expect(unit[unit.startIndex + header] & 0x80 != 0)
                first += Data([0, 0, 0, 1]) + Self.renumbered(Data(unit), header: header)
            }
        }
        frames[0] = first
        try await check(frames, codec, shift: 3)
    }

    /// A stream that cannot be shown must not end the session.
    @Test func brokenVideoIsReportedOnce() throws {
        for (id, codec, frame) in [
            (1, .h264, Data([0, 0, 0, 1, 0x65, 1, 2, 3])), (2, .motionJPEG, Data([0xFF, 0xD8, 0xFF, 0xD9])),
            (4, .h264, Data([0, 0, 1, 0x67, 1, 0, 0, 1, 0x68, 2, 0, 0, 1, 0x65, 9])),
        ] as [(UInt32, VideoCodec, Data)] {
            try renderer.handle(.streamCreate(VideoStream(
                id: id, surfaceID: 0, codec: codec, topDown: true, destination: Self.whole, clip: .none)))
            let message = DisplayMessage.streamData(id: id, time: 0, frame: frame, destination: nil)
            #expect(throws: UnplayableVideo(streamID: id)) { try renderer.handle(message) }
            try renderer.handle(message)
        }
        #expect(throws: UnplayableVideo(streamID: 5)) {
            try renderer.handle(.streamCreate(VideoStream(
                id: 5, surfaceID: 0, codec: .vp8, topDown: true, destination: Self.whole, clip: .none)))
        }
    }

    @Test func damagedVideoDoesNotCrash() throws {
        let frames = try Self.encode(.h264, matrix: kCVImageBufferYCbCrMatrix_ITU_R_601_4)
        for _ in 0 ..< 40 {
            try renderer.handle(.streamCreate(VideoStream(
                id: 1, surfaceID: 0, codec: .h264, topDown: true, destination: Self.whole, clip: .none)))
            for var frame in frames {
                for _ in 0 ..< 3 { frame[Int.random(in: 0 ..< frame.count)] = .random(in: 0 ... 255) }
                do {
                    try renderer.handle(.streamData(id: 1, time: 0, frame: frame, destination: nil))
                } catch is UnplayableVideo {}
            }
            renderer.flush()
        }
    }

    @Test func splitsUnits() {
        let units: [[UInt8]] = [[9], [0x67, 0, 1, 0, 0, 3], [0x65, 0, 0], [1, 2]]
        var stream = Data([0, 0, 0, 1])
        for (index, unit) in units.enumerated() {
            if index > 0 { stream += index % 2 == 0 ? [0, 0, 0, 1] : [0, 0, 1] }
            stream += unit
        }
        // Zeros at the end of a unit are padding.
        #expect(VideoDecoder.units(stream).map(Array.init) == [[9], [0x67, 0, 1, 0, 0, 3], [0x65], [1, 2]])
        #expect(VideoDecoder.units(Data([0, 0])).isEmpty)
        #expect(VideoDecoder.units(Data([0, 0, 1])).isEmpty)
    }
}
