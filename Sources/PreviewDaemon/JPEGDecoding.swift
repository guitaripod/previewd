import Foundation

#if canImport(ImageIO)
    import CoreGraphics
    import ImageIO
#endif

/// Turns a JPEG into pixels for comparison. It is a value so a test can hand the routes a decoder
/// of its own, and so a platform without a decoder is a decoder that says it has none rather than
/// a missing route.
public struct PictureDecoder: Sendable {
    public var isAvailable: Bool
    public var decode: @Sendable (Data) -> PixelBuffer?

    public init(isAvailable: Bool = true, decode: @escaping @Sendable (Data) -> PixelBuffer?) {
        self.isAvailable = isAvailable
        self.decode = decode
    }

    public static let unavailable = PictureDecoder(isAvailable: false) { _ in nil }

    public static var platform: PictureDecoder {
        #if canImport(ImageIO)
            PictureDecoder { JPEGDecoding.pixels(of: $0) }
        #else
            .unavailable
        #endif
    }
}

#if canImport(ImageIO)
    public enum JPEGDecoding {
        /// RGBA, eight bits a channel, in sRGB, at the picture's own size, so two pictures from
        /// the same stream line up pixel for pixel whatever colour profile the encoder tagged.
        public static func pixels(of jpeg: Data) -> PixelBuffer? {
            guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
                let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                let space = CGColorSpace(name: CGColorSpace.sRGB)
            else { return nil }
            let width = image.width
            let height = image.height
            guard width > 0, height > 0 else { return nil }
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
                guard
                    let context = CGContext(
                        data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                        bytesPerRow: width * 4, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                else { return false }
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            return drawn ? PixelBuffer(width: width, height: height, bytes: bytes) : nil
        }
    }
#endif
