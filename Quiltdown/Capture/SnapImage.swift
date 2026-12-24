import CoreGraphics
import Foundation
import ImageIO

/// A decoded screenshot with what the session needs to know about it. Create it off the
/// main thread: inflating the PNG of a Retina screenshot takes a while.
struct SnapImage {
    let image: CGImage
    let hash: PerceptualHash?
    let thumbnail: CGImage?

    init?(data: Data) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        self.init(source)
    }

    init?(url: URL) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        self.init(source)
    }

    private init?(_ source: CGImageSource) {
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, options) else { return nil }
        self.image = image
        hash = PerceptualHash(image)
        thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 240,
        ] as CFDictionary)
    }
}
