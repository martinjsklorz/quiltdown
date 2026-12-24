import CoreGraphics

/// Difference hash (dHash) on a 33×32 grayscale thumbnail: 1,024 bits.
///
/// A 64-bit hash is too coarse for text screenshots: two snaps scrolled by a few lines
/// look the same at 9×8. 1,024 bits tells them apart while still ignoring
/// recompression noise, so it reliably detects an accidental double snap (FR7).
struct PerceptualHash: Equatable {
    let bits: [UInt64]
    let pixelWidth: Int
    let pixelHeight: Int
    /// One value per 8x8 pixels: a changed digit or word shows up here, but not in `bits`.
    private let blocks: GrayImage

    private static let hashWidth = 33
    private static let hashHeight = 32

    init?(_ image: CGImage) {
        guard let blocks = GrayImage.cached(image, width: max(1, image.width / 8), height: max(1, image.height / 8)) else { return nil }
        self.blocks = blocks
        guard let gray = GrayImage.cached(image, width: Self.hashWidth, height: Self.hashHeight) else { return nil }
        var words = [UInt64](repeating: 0, count: (Self.hashHeight * (Self.hashWidth - 1) + 63) / 64)
        var bit = 0
        for y in 0..<Self.hashHeight {
            for x in 0..<(Self.hashWidth - 1) {
                let left = gray.pixels[y * Self.hashWidth + x]
                let right = gray.pixels[y * Self.hashWidth + x + 1]
                if left > right { words[bit / 64] |= (1 << UInt64(bit % 64)) }
                bit += 1
            }
        }
        bits = words
        pixelWidth = image.width
        pixelHeight = image.height
    }

    func distance(to other: PerceptualHash) -> Int {
        zip(bits, other.bits).reduce(0) { $0 + ($1.0 ^ $1.1).nonzeroBitCount }
    }

    /// Same size and (almost) the same pixels.
    func isDuplicate(of other: PerceptualHash) -> Bool {
        abs(pixelWidth - other.pixelWidth) <= 2
            && abs(pixelHeight - other.pixelHeight) <= 2
            && distance(to: other) <= 8
            && hasSameBlocks(as: other)
    }

    private func hasSameBlocks(as other: PerceptualHash) -> Bool {
        let w = min(blocks.width, other.blocks.width), h = min(blocks.height, other.blocks.height)
        for y in 0..<h {
            for x in 0..<w where abs(Int(blocks.pixels[y * blocks.width + x]) - Int(other.blocks.pixels[y * other.blocks.width + x])) > 24 {
                return false
            }
        }
        return true
    }
}
