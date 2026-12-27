import CoreMedia
import CoreVideo
import Foundation
import SpiceProtocol
import VideoToolbox

/// Decodes the frames of a video stream with VideoToolbox, hence with the video engine of the Mac.
final class VideoDecoder {
    /// Two planes, luma and chroma: what the hardware produces.
    static let pixelFormats = [
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
    ]

    private let codec: VideoCodec
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    /// They describe the video, and are repeated now and then.
    private var parameterSets: [ParameterSet: Data] = [:]

    private struct ParameterSet: Hashable {
        let type: UInt8
        /// A video can have several picture parameter sets, and each picture says which one it uses.
        var id = 0
    }

    init(_ codec: VideoCodec) {
        self.codec = codec
    }

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    static func supports(_ codec: VideoCodec) -> Bool {
        switch codec {
        case .motionJPEG, .h264, .h265: true
        case .vp8, .vp9: false
        }
    }

    /// The picture of a frame, or nil when the decoder needs more data.
    func decode(_ frame: Data) throws -> CVPixelBuffer? {
        let sample: Data
        if codec == .motionJPEG {
            try prepareJPEG(frame)
            sample = frame
        } else {
            guard let units = try prepareUnits(frame) else { return nil }
            sample = units
        }
        guard let session, let format else { throw MalformedData("video without a description") }
        let output = Output()
        let submitted = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: try Self.sampleBuffer(sample, format), flags: [], infoFlagsOut: nil
        ) { status, _, image, _, _ in
            output.status = status
            output.image = image
        }
        guard submitted == noErr, output.status == noErr else {
            throw MalformedData("video frame refused by the decoder (\(submitted), \(output.status))")
        }
        return output.image
    }

    /// Written before the decoding function returns, because it is not asynchronous.
    private final class Output: @unchecked Sendable {
        var status = OSStatus.zero
        var image: CVPixelBuffer?
    }

    private func open(_ description: CMVideoFormatDescription) throws {
        format = description
        if let session, VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: description) {
            return
        }
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: Self.pixelFormats,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
        ]
        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: description, decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary, decompressionSessionOut: &created)
        guard status == noErr, let created else { throw MalformedData("no decoder for the video (\(status))") }
        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = created
    }

    // MARK: JPEG

    private func prepareJPEG(_ frame: Data) throws {
        let size = try Self.jpegSize(frame)
        if let format {
            let current = CMVideoFormatDescriptionGetDimensions(format)
            if Int(current.width) == size.width, Int(current.height) == size.height { return }
        }
        var description: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreate(
            allocator: nil, codecType: kCMVideoCodecType_JPEG, width: Int32(size.width), height: Int32(size.height),
            extensions: nil, formatDescriptionOut: &description)
        guard let description else { throw MalformedData("invalid JPEG") }
        try open(description)
    }

    /// Finds the size in the frame header, after the other segments.
    static func jpegSize(_ data: Data) throws -> (width: Int, height: Int) {
        var reader = try ByteReader(data)
        func short() throws -> Int { Int(try reader.read(UInt16.self).byteSwapped) }
        guard try short() == 0xFFD8 else { throw MalformedData("invalid JPEG") }
        while true {
            let marker = try short()
            guard marker >> 8 == 0xFF else { throw MalformedData("invalid JPEG") }
            let length = try short()
            // Start of frame, except the tables that share the same range.
            if 0xC0 ... 0xCF ~= marker & 0xFF, ![0xC4, 0xC8, 0xCC].contains(marker & 0xFF) {
                _ = try reader.read(UInt8.self)
                let (height, width) = (try short(), try short())
                guard 1 ... Image.maximumSide ~= width, 1 ... Image.maximumSide ~= height else {
                    throw MalformedData("JPEG of \(width)×\(height)")
                }
                return (width, height)
            }
            _ = try reader.bytes(length - 2)
        }
    }

    // MARK: H.264 and HEVC

    /// SPICE sends units separated by start codes, VideoToolbox wants them after their length and
    /// without the parameter sets.
    private func prepareUnits(_ frame: Data) throws -> Data? {
        var output = Data(capacity: frame.count + 64)
        var changed = false
        for unit in Self.units(frame) {
            guard let first = unit.first else { continue }
            let type = codec == .h264 ? first & 0x1F : first >> 1 & 0x3F
            if parameterTypes.contains(type) {
                let isPicture = type == parameterTypes.last
                let key = ParameterSet(type: type, id: isPicture ? try pictureSetID(unit) : 0)
                if parameterSets[key] != unit {
                    // Those of the pictures refer to the others: after a change they come again.
                    if !isPicture { parameterSets = parameterSets.filter { $0.key.type != parameterTypes.last } }
                    parameterSets[key] = Data(unit)
                    changed = true
                }
                continue
            }
            // Delimiters and filler only separate the frames.
            if codec == .h264 ? type == 9 || type == 12 : type == 35 || type == 38 { continue }
            withUnsafeBytes(of: UInt32(unit.count).bigEndian) { output.append(contentsOf: $0) }
            output.append(unit)
        }
        if changed || session == nil {
            let sets = parameterTypes.map { type in
                parameterSets.filter { $0.key.type == type }.sorted { $0.key.id < $1.key.id }.map(\.value)
            }
            if sets.allSatisfy({ !$0.isEmpty }) { try open(description(sets.flatMap { $0 })) }
        }
        return output.isEmpty ? nil : output
    }

    /// The identifier of a picture parameter set: an Exp-Golomb code right after the header.
    private func pictureSetID(_ unit: Data) throws -> Int {
        var bits: UInt32 = 0
        for (index, byte) in unit.dropFirst(codec == .h264 ? 1 : 2).prefix(3).enumerated() {
            bits |= UInt32(byte) << UInt32(24 - 8 * index)
        }
        let zeros = bits.leadingZeroBitCount
        guard zeros <= 8 else { throw MalformedData("invalid video parameters") }
        return Int((bits << UInt32(zeros)) >> UInt32(31 - zeros)) - 1
    }

    /// In the order VideoToolbox expects, with that of the pictures at the end.
    private var parameterTypes: [UInt8] { codec == .h264 ? [7, 8] : [32, 33, 34] }

    private func description(_ sets: [Data]) throws -> CMVideoFormatDescription {
        let sizes = sets.map(\.count)
        let joined = sets.reduce(into: Data()) { $0 += $1 }
        var description: CMFormatDescription?
        joined.withUnsafeBytes { bytes in
            let base = bytes.assumingMemoryBound(to: UInt8.self).baseAddress!
            var pointers: [UnsafePointer<UInt8>] = []
            var offset = 0
            for size in sizes {
                pointers.append(base + offset)
                offset += size
            }
            if codec == .h264 {
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers,
                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &description)
            } else {
                CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers,
                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil,
                    formatDescriptionOut: &description)
            }
        }
        guard let description else { throw MalformedData("invalid video parameters") }
        let size = CMVideoFormatDescriptionGetDimensions(description)
        guard 1 ... Image.maximumSide ~= Int(size.width), 1 ... Image.maximumSide ~= Int(size.height) else {
            throw MalformedData("video of \(size.width)×\(size.height)")
        }
        return description
    }

    /// Splits at the start codes: two zeros and a one, or three zeros and a one.
    static func units(_ data: Data) -> [Data] {
        var units: [Data] = []
        data.withUnsafeBytes { bytes in
            let count = bytes.count
            var start: Int?
            var position = 0
            func finish(_ end: Int) {
                guard let start else { return }
                var end = end
                while end > start, bytes[end - 1] == 0 { end -= 1 }
                if end > start { units.append(data[data.startIndex + start ..< data.startIndex + end]) }
            }
            while position + 2 < count {
                // A start code cannot contain a byte larger than one.
                if bytes[position + 2] > 1 {
                    position += 3
                } else if bytes[position] == 0, bytes[position + 1] == 0, bytes[position + 2] == 1 {
                    finish(position)
                    position += 3
                    start = position
                } else {
                    position += 1
                }
            }
            finish(count)
        }
        return units
    }

    private static func sampleBuffer(_ data: Data, _ format: CMVideoFormatDescription) throws -> CMSampleBuffer {
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard let block, !data.isEmpty else { throw MalformedData("empty video frame") }
        _ = data.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count)
        }
        var sample: CMSampleBuffer?
        var size = data.count
        CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0,
            sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard let sample else { throw RendererError.outOfMemory }
        return sample
    }
}

extension VideoParameters {
    /// Conversion to RGB for the colors of `frame`.
    init(_ frame: CVPixelBuffer) {
        if CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
            lumaScale = 255 / 219
            lumaOffset = 16 / 255
        }
        let matrix = CVBufferCopyAttachment(frame, kCVImageBufferYCbCrMatrixKey, nil) as? String
        // Weights of red and blue in the luma. Without a description, the usual choice by size.
        let highDefinition = matrix == nil && CVPixelBufferGetHeight(frame) > 576
        let (red, blue): (Float, Float) =
            if highDefinition || matrix == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String { (0.2126, 0.0722) }
            else if matrix == kCVImageBufferYCbCrMatrix_ITU_R_2020 as String { (0.2627, 0.0593) }
            else { (0.299, 0.114) }
        let scale: Float = lumaScale == 1 ? 1 : 255 / 224
        let green = 1 - red - blue
        chroma = scale * SIMD4(
            2 * (1 - red), -2 * (1 - blue) * blue / green, -2 * (1 - red) * red / green, 2 * (1 - blue))
    }
}
