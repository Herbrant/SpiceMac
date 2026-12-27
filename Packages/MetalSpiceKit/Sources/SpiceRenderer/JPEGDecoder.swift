import CoreGraphics
import Foundation
import ImageIO
import SpiceProtocol

enum JPEGDecoder {
    static func image(_ data: Data) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              1 ... Image.maximumSide ~= image.width, 1 ... Image.maximumSide ~= image.height else {
            throw MalformedData("invalid JPEG")
        }
        return image
    }

    static func draw(_ image: CGImage, into target: PixelBuffer, flipped: Bool = false) throws {
        // The color space of the image itself, so that the values are not converted.
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: target.pixels.baseAddress, width: target.width, height: target.height,
            bitsPerComponent: 8, bytesPerRow: target.width * 4, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { throw RendererError.outOfMemory }
        if flipped {
            context.translateBy(x: 0, y: CGFloat(target.height))
            context.scaleBy(x: 1, y: -1)
        }
        context.setBlendMode(.copy)
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: target.width, height: target.height))
    }
}
