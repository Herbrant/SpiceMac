import CoreGraphics
import Foundation
import ImageIO
import SpiceProtocol

enum JPEGDecoder {
    static func decode(_ data: Data, into target: PixelBuffer) throws {
        // The system would also open any other format, and the data comes from the network.
        guard data.starts(with: [0xFF, 0xD8, 0xFF]),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.jpeg",
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == target.width, image.height == target.height else {
            throw MalformedData("invalid JPEG")
        }
        // The color space of the image itself, so that the values are not converted.
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: target.pixels.baseAddress, width: target.width, height: target.height,
            bitsPerComponent: 8, bytesPerRow: target.layout.rowPixels * 4, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { throw RendererError.outOfMemory }
        context.setBlendMode(.copy)
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: target.width, height: target.height))
    }
}
