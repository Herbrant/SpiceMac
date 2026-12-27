import Foundation
import os
import SpiceProtocol

/// Decodes the images and keeps the ones the server will use again.
///
/// Belongs to the display channel. Every image must go through here, even one that is not visible:
/// the next ones can depend on it.
final class ImageStore {
    enum Failure: Error {
        case missingCachedImage
    }

    private static let signposter = OSSignposter(subsystem: "SpiceMac", category: "images")

    private let staging: StagingMemory
    private let quic = QUICDecoder()
    private let glz = GLZDecoder<PixelBuffer>(window: Image.dictionaryPixels)
    private var images: [UInt64: PixelBuffer] = [:]
    private var masks: [UInt64: Coverage] = [:]
    private var palettes: [UInt64: [UInt32]] = [:]
    /// Of images and masks.
    private var cachedPixels = 0

    /// Twice what the server was told, because it can count in another way.
    private static let maximumCachedPixels = 2 * Image.cachePixels
    /// A server uses 128.
    private static let maximumPalettes = 1024
    /// Even an image of one pixel takes some memory.
    private static let minimumCost = 64

    init(staging: StagingMemory) {
        self.staging = staging
    }

    func forget(_ ids: [UInt64]) {
        for id in ids {
            if let old = images.removeValue(forKey: id) { cachedPixels -= Self.cost(old.width, old.height) }
            if let old = masks.removeValue(forKey: id) { cachedPixels -= Self.cost(old.width, old.height) }
        }
    }

    func forgetAll() {
        images = [:]
        masks = [:]
        cachedPixels = 0
    }

    /// Bytes of the images kept, each one counted once.
    var keptBytes: Int {
        struct Place: Hashable {
            let block: ObjectIdentifier
            let offset: Int
        }
        var sizes: [Place: Int] = [:]
        for image in Array(images.values) + glz.kept {
            sizes[Place(block: ObjectIdentifier(image.block), offset: image.offset)] = image.layout.count * 4
        }
        for mask in masks.values {
            sizes[Place(block: ObjectIdentifier(mask.block), offset: mask.offset)] = mask.width * mask.height
        }
        return sizes.values.reduce(0, +)
    }

    private static func cost(_ width: Int, _ height: Int) -> Int { width * height + minimumCost }

    /// Before the memory is taken: a few bytes can become a huge image.
    private func makeRoom(for image: Image) throws {
        guard image.cache else { return }
        forget([image.id])
        cachedPixels += Self.cost(image.width, image.height)
        guard cachedPixels <= Self.maximumCachedPixels else { throw MalformedData("too many images to keep") }
    }

    /// Everything, even what the server could use again.
    func end() {
        forgetAll()
        forgetAllPalettes()
        glz.reset()
    }

    func forgetPalette(_ id: UInt64) { palettes[id] = nil }
    func forgetAllPalettes() { palettes = [:] }

    /// The pixels of an image that is not a surface.
    func pixels(of image: Image) throws -> PixelBuffer {
        if case .fromCache = image.content {
            guard let cached = images[image.id] else { throw Failure.missingCachedImage }
            return cached
        }
        try makeRoom(for: image)
        let signpost = Self.signposter.beginInterval("decode", "\(image.width)×\(image.height)")
        defer { Self.signposter.endInterval("decode", signpost) }
        let result = try decode(image)
        if image.cache { images[image.id] = result }
        return result
    }

    private func decode(_ image: Image) throws -> PixelBuffer {
        let plain = PixelLayout(width: image.width, height: image.height)
        func allocate(_ layout: PixelLayout) throws -> PixelBuffer {
            try staging.allocate(layout, for: image.cache ? .cache : .batch)
        }
        switch image.content {
        case .fromCache, .surface: preconditionFailure("not a compressed image")
        case .bitmap(let bitmap):
            guard bitmap.width == image.width, bitmap.height == image.height else {
                throw MalformedData("bitmap size differs from its image")
            }
            let result = try allocate(bitmap.layout)
            try BitmapDecoder.decode(bitmap, palette: try palette(bitmap.palette), into: result.pixels)
            return result
        case .quic(let data):
            let result = try allocate(plain)
            try quic.decode(data, width: image.width, height: image.height, into: result.pixels)
            return result
        case .lz(let data, let reference):
            let colors = try palette(reference)
            let result = try allocate(LZDecoder.layout(data, width: image.width, height: image.height))
            try LZDecoder.decode(data, palette: colors, layout: result.layout, into: result.pixels)
            return result
        case .glz(let data): return try decodeGLZ(data, image)
        case .zlibGLZ(let data, let size):
            // Compressed data larger than this would be a mistake.
            let limit = 2 * plain.count * 4 + 1024
            return try decodeGLZ(ZlibDecoder.decode(data, size: size, limit: limit), image)
        case .lz4(let data):
            let result = try allocate(LZ4Decoder.layout(data, width: image.width, height: image.height))
            try LZ4Decoder.decode(data, layout: result.layout, into: result.pixels)
            return result
        case .jpeg(let data):
            let result = try allocate(plain)
            try JPEGDecoder.decode(data, into: result)
            return result
        case .jpegAlpha(let jpeg, let alpha):
            let result = try allocate(plain)
            try JPEGDecoder.decode(jpeg, into: result)
            try LZDecoder.decodeAlpha(alpha, width: image.width, height: image.height, into: result.pixels)
            return result
        }
    }

    /// The next images can use the pixels of this one, even if the server does not keep it.
    private func decodeGLZ(_ data: Data, _ image: Image) throws -> PixelBuffer {
        try glz.decode(data, palette: nil, width: image.width, height: image.height) { layout in
            let result = try staging.allocate(layout, for: image.cache ? .cache : .dictionary)
            return (result, result.pixels)
        }.storage
    }

    private func palette(_ reference: PaletteReference) throws -> [UInt32]? {
        switch reference {
        case .none: return nil
        case .cached(let id): return palettes[id]
        case .inline(let palette, let cache):
            if cache {
                palettes[palette.id] = palette.colors
                guard palettes.count <= Self.maximumPalettes else { throw MalformedData("too many palettes to keep") }
            }
            return palette.colors
        }
    }

    /// The pixels a mask lets through.
    func coverage(of image: Image) throws -> Coverage {
        switch image.content {
        case .fromCache:
            guard let cached = masks[image.id] else { throw Failure.missingCachedImage }
            return cached
        case .bitmap(let bitmap):
            let result = try staging.allocateCoverage(
                width: bitmap.width, height: bitmap.height, for: image.cache ? .cache : .batch)
            try Rasterizer.expand(bitmap, result.bytes)
            if image.cache { masks[image.id] = result }
            return result
        default: throw MalformedData("compressed mask")
        }
    }
}
