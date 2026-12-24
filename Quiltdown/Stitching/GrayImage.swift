import Accelerate
import CoreGraphics

/// A single-channel 8-bit image, row-major, top row first.
///
/// Pixels stay 8-bit at every resolution: the sums below are exact in integers and
/// read a quarter of the memory floats would need, which is what limits full-size snaps.
struct GrayImage: Equatable {
    let width: Int
    let height: Int
    let pixels: [UInt8]

    init(width: Int, height: Int, pixels: [UInt8]) {
        self.width = width
        self.height = height
        self.pixels = pixels
    }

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
        self.init(width: w, height: h, pixels: bytes)
    }

    /// Fallback for images vImage can't convert: draws `image` at the given size.
    init?(drawing image: CGImage, width w: Int, height h: Int) {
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
        self.init(width: w, height: h, pixels: bytes)
    }

    /// Lanczos-resampled copy.
    func scaled(width w: Int, height h: Int) -> GrayImage? {
        var out = [UInt8](repeating: 0, count: w * h)
        let error = pixels.withUnsafeBytes { src in
            out.withUnsafeMutableBytes { dst in
                // vImage only reads from the source buffer.
                var s = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: src.baseAddress!),
                                      height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width)
                var d = vImage_Buffer(data: dst.baseAddress, height: vImagePixelCount(h),
                                      width: vImagePixelCount(w), rowBytes: w)
                return vImageScale_Planar8(&s, &d, nil, vImage_Flags(kvImageNoFlags))
            }
        }
        return error == kvImageNoError ? GrayImage(width: w, height: h, pixels: out) : nil
    }

    /// Cached grayscale rendering of `image` at the given size (full size by default).
    /// The snap is converted to 8-bit gray once; smaller sizes are resampled from that.
    static func cached(_ image: CGImage, width: Int? = nil, height: Int? = nil) -> GrayImage? {
        let w = max(1, width ?? image.width)
        let h = max(1, height ?? image.height)
        return StitchCache.shared.value(for: image, key: "gray \(w)x\(h)", bytes: { $0.pixels.count }) {
            if w == image.width && h == image.height {
                return GrayImage(image) ?? GrayImage(drawing: image, width: w, height: h)
            }
            return cached(image)?.scaled(width: w, height: h) ?? GrayImage(drawing: image, width: w, height: h)
        }
    }

    /// Mean absolute difference between row `y` of self and row `y2` of `other`,
    /// over columns `0..<columns`.
    func rowDifference(_ y: Int, _ other: GrayImage, _ y2: Int, columns: Int) -> Float {
        let n = min(columns, width, other.width)
        return pixels.withUnsafeBufferPointer { a in
            other.pixels.withUnsafeBufferPointer { b in
                let sum = PixelSums.absoluteDifference(a.baseAddress! + y * width, b.baseAddress! + y2 * other.width, n)
                return Float(sum) / Float(max(n, 1))
            }
        }
    }

    /// Standard deviation of row `y` over the given column range.
    func rowDeviation(_ y: Int, columns: Range<Int>) -> Float {
        let cols = max(0, columns.lowerBound)..<max(0, min(width, columns.upperBound))
        let n = cols.count
        guard n > 0, y >= 0, y < height else { return 0 }
        return pixels.withUnsafeBufferPointer { p in
            let (sum, squares) = PixelSums.sumAndSquares(p.baseAddress! + y * width + cols.lowerBound, n)
            let mean = Double(sum) / Double(n)
            return Float(max(0, Double(squares) / Double(n) - mean * mean).squareRoot())
        }
    }
}

/// Integer sums over one row of pixels. A row's sum of products fits 32 bits up to
/// 66,051 pixels, far wider than any screen, which lets the loops vectorize well.
enum PixelSums {
    typealias Row = UnsafePointer<UInt8>

    @inline(__always)
    static func dot(_ a: Row, _ b: Row, _ n: Int) -> UInt32 {
        var sum: UInt32 = 0
        for i in 0..<n { sum &+= UInt32(a[i]) &* UInt32(b[i]) }
        return sum
    }

    @inline(__always)
    static func sumAndSquares(_ a: Row, _ n: Int) -> (sum: UInt32, squares: UInt32) {
        var sum: UInt32 = 0, squares: UInt32 = 0
        for i in 0..<n {
            let v = UInt32(a[i])
            sum &+= v
            squares &+= v &* v
        }
        return (sum, squares)
    }

    @inline(__always)
    static func add(_ a: Row, to columns: inout [UInt32]) {
        columns.withUnsafeMutableBufferPointer { c in
            for i in 0..<c.count { c[i] &+= UInt32(a[i]) }
        }
    }

    @inline(__always)
    static func absoluteDifference(_ a: Row, _ b: Row, _ n: Int) -> UInt32 {
        var sum: UInt32 = 0
        for i in 0..<n { sum &+= UInt32(max(a[i], b[i]) &- min(a[i], b[i])) }
        return sum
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
        if let value: T = lock.withLock({ lookup(image, key) }) { return value }
        guard let value = make() else { return nil }
        let size = bytes(value)
        return lock.withLock {
            // Another thread may have made the same value in the meantime.
            if let existing: T = lookup(image, key) { return existing }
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

    /// Frees everything, so finished or discarded screenshots do not stay in memory.
    func removeAll() {
        lock.withLock {
            entries.removeAll()
            totalBytes = 0
        }
    }

    /// Call with the lock held.
    private func lookup<T>(_ image: CGImage, _ key: String) -> T? {
        clock += 1
        guard let index = entries.firstIndex(where: { $0.image === image && $0.key == key }) else { return nil }
        entries[index].lastUse = clock
        return entries[index].value as? T
    }
}
