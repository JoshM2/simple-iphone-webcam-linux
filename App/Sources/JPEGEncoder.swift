import CoreImage
import CoreVideo
import Foundation

/// Turns camera frames into JPEGs. MJPEG needs no special codec on the computer:
/// every Linux desktop can decode JPEG out of the box.
final class JPEGEncoder {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    func encode(_ pixelBuffer: CVPixelBuffer, quality: CGFloat) -> Data? {
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        return context.jpegRepresentation(
            of: image,
            colorSpace: colorSpace,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality]
        )
    }
}
