import Accelerate
import CoreGraphics

/// A single-channel float image, row-major, top row first.
struct GrayImage {
    let width: Int
    let height: Int
    var pixels: [Float]

    /// Renders `image` as 8-bit grayscale at the given size, then converts to floats in 0...255.
    init?(_ image: CGImage, width: Int? = nil, height: Int? = nil) {
        let w = max(1, width ?? image.width)
        let h = max(1, height ?? image.height)
        var bytes = [UInt8](repeating: 0, count: w * h)
        let ok = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(
                data: buffer.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            ctx.interpolationQuality = .high
            // Composite on white so transparent areas don't turn black.
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        // CGContext memory is top row first for bitmap contexts.
        var floats = [Float](repeating: 0, count: w * h)
        vDSP.convertElements(of: bytes, to: &floats)
        self.width = w
        self.height = h
        self.pixels = floats
    }

    /// Downscaled copy whose width is at most `maxWidth` (aspect preserved).
    static func downscaled(_ image: CGImage, maxWidth: Int) -> (GrayImage, scale: Double)? {
        let scale = min(1.0, Double(maxWidth) / Double(image.width))
        let w = max(1, Int((Double(image.width) * scale).rounded()))
        let h = max(1, Int((Double(image.height) * scale).rounded()))
        guard let gray = GrayImage(image, width: w, height: h) else { return nil }
        return (gray, Double(image.width) / Double(w))
    }

    func row(_ y: Int) -> ArraySlice<Float> {
        pixels[(y * width)..<((y + 1) * width)]
    }

    /// Mean absolute difference between row `y` of self and row `y2` of `other`,
    /// over columns `0..<columns`.
    func rowDifference(_ y: Int, _ other: GrayImage, _ y2: Int, columns: Int) -> Float {
        let n = min(columns, width, other.width)
        return pixels.withUnsafeBufferPointer { a in
            other.pixels.withUnsafeBufferPointer { b in
                var sum: Float = 0
                let pa = a.baseAddress! + y * width
                let pb = b.baseAddress! + y2 * other.width
                for i in 0..<n { sum += abs(pa[i] - pb[i]) }
                return sum / Float(max(n, 1))
            }
        }
    }

    /// Standard deviation of row `y` over the first `columns` columns.
    func rowDeviation(_ y: Int, columns: Int) -> Float {
        rowDeviation(y, columns: 0..<min(columns, width))
    }

    /// Standard deviation of row `y` over the given column range.
    func rowDeviation(_ y: Int, columns: Range<Int>) -> Float {
        let cols = max(0, columns.lowerBound)..<min(width, columns.upperBound)
        let n = cols.count
        guard n > 0, y >= 0, y < height else { return 0 }
        return pixels.withUnsafeBufferPointer { p in
            let buf = UnsafeBufferPointer(start: p.baseAddress! + y * width + cols.lowerBound, count: n)
            let mean = vDSP.mean(buf)
            var sq: Float = 0
            for v in buf { sq += (v - mean) * (v - mean) }
            return (sq / Float(max(n, 1))).squareRoot()
        }
    }
}

/// Grayscale renderings (and derived data) of snaps, reused across stitch checks: a new
/// snap is compared with several earlier snaps in both directions, and every check
/// needs the same images at the same few sizes. Least recently used entries are dropped
/// beyond a memory budget. Thread-safe.
final class StitchCache: @unchecked Sendable {
    static let shared = StitchCache()

    private struct Entry {
        let image: CGImage
        let key: String
        let value: Any
        let bytes: Int
        var lastUse: UInt64
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var totalBytes = 0
    private var clock: UInt64 = 0
    private let budget = 192 << 20

    func value<T>(for image: CGImage, key: String, bytes: (T) -> Int, make: () -> T?) -> T? {
        lock.lock()
        clock += 1
        if let index = entries.firstIndex(where: { $0.image === image && $0.key == key }) {
            entries[index].lastUse = clock
            let value = entries[index].value as? T
            lock.unlock()
            return value
        }
        lock.unlock()

        guard let value = make() else { return nil }
        let size = bytes(value)
        lock.lock()
        defer { lock.unlock() }
        entries.append(Entry(image: image, key: key, value: value, bytes: size, lastUse: clock))
        totalBytes += size
        while totalBytes > budget, entries.count > 1,
              let oldest = entries.indices.min(by: { entries[$0].lastUse < entries[$1].lastUse }) {
            totalBytes -= entries[oldest].bytes
            entries.remove(at: oldest)
        }
        return value
    }
}

extension GrayImage {
    /// Cached grayscale rendering of `image` at the given size (full size by default).
    /// The snap is converted to 8-bit gray once; smaller sizes are resampled from that.
    static func cached(_ image: CGImage, width: Int? = nil, height: Int? = nil) -> GrayImage? {
        let w = max(1, width ?? image.width)
        let h = max(1, height ?? image.height)
        return StitchCache.shared.value(for: image, key: "gray \(w)x\(h)", bytes: { $0.pixels.count * 4 }) {
            guard let base = Planar8.cached(image) else { return GrayImage(image, width: w, height: h) }
            if w == base.width && h == base.height { return GrayImage(base) }
            return base.scaled(width: w, height: h).map(GrayImage.init) ?? GrayImage(image, width: w, height: h)
        }
    }

    init(_ planar: Planar8) {
        var floats = [Float](repeating: 0, count: planar.bytes.count)
        vDSP.convertElements(of: planar.bytes, to: &floats)
        self.width = planar.width
        self.height = planar.height
        self.pixels = floats
    }
}

/// 8-bit grayscale pixels, top row first.
struct Planar8 {
    let width: Int
    let height: Int
    var bytes: [UInt8]

    /// Decodes and converts `image` with vImage (much faster than drawing into a
    /// gray CGContext, which runs a full color conversion every time).
    init?(_ image: CGImage) {
        guard let format = vImage_CGImageFormat(
            bitsPerComponent: 8, bitsPerPixel: 8,
            colorSpace: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue)),
            let buffer = try? vImage_Buffer(cgImage: image, format: format)
        else { return nil }
        defer { buffer.free() }
        let w = Int(buffer.width), h = Int(buffer.height)
        var bytes = [UInt8](repeating: 0, count: w * h)
        let src = buffer.data.assumingMemoryBound(to: UInt8.self)
        bytes.withUnsafeMutableBufferPointer { dst in
            for y in 0..<h {
                (dst.baseAddress! + y * w).update(from: src + y * buffer.rowBytes, count: w)
            }
        }
        self.width = w
        self.height = h
        self.bytes = bytes
    }

    init(width: Int, height: Int, bytes: [UInt8]) {
        self.width = width
        self.height = height
        self.bytes = bytes
    }

    static func cached(_ image: CGImage) -> Planar8? {
        StitchCache.shared.value(for: image, key: "planar8", bytes: { $0.bytes.count }) { Planar8(image) }
    }

    /// Lanczos-resampled copy.
    func scaled(width w: Int, height h: Int) -> Planar8? {
        var out = [UInt8](repeating: 0, count: w * h)
        var source = bytes
        let error = source.withUnsafeMutableBytes { src in
            out.withUnsafeMutableBytes { dst in
                var s = vImage_Buffer(data: src.baseAddress, height: vImagePixelCount(height),
                                      width: vImagePixelCount(width), rowBytes: width)
                var d = vImage_Buffer(data: dst.baseAddress, height: vImagePixelCount(h),
                                      width: vImagePixelCount(w), rowBytes: w)
                return vImageScale_Planar8(&s, &d, nil, vImage_Flags(kvImageNoFlags))
            }
        }
        return error == kvImageNoError ? Planar8(width: w, height: h, bytes: out) : nil
    }
}
