import Accelerate
import CoreGraphics

enum NoOverlapReason: Equatable {
    case tooNarrow
    case lowConfidence(Double)
    case notEnoughContent
    case tooShort

    /// Short form for the notch.
    var shortMessage: String {
        switch self {
        case .tooNarrow: return "Too little overlap · new page"
        case .lowConfidence: return "No overlap · new page"
        case .notEnoughContent: return "No text in overlap · new page"
        case .tooShort: return "Too short · new page"
        }
    }

    var message: String {
        switch self {
        case .tooNarrow:
            return "Snaps share too few columns, kept as new page"
        case .lowConfidence:
            return "No overlap found, kept as new page"
        case .notEnoughContent:
            return "Overlap has no text to match, kept as new page"
        case .tooShort:
            return "Snap too short to stitch, kept as new page"
        }
    }
}

struct StitchMatch: Equatable {
    /// Rows the new snap is scrolled down relative to the previous one (device pixels):
    /// row `r` of the new snap shows the same content as row `r + offset` of the previous snap.
    let offset: Int
    /// Horizontal shift: column `c` of the new snap shows column `c + xOffset` of the previous
    /// snap. Non-zero when the two snaps were taken with different regions.
    var xOffset: Int = 0
    /// Where to cut: keep the previous snap above `cutInPrevious`, the new snap from `cutInCurrent`.
    let cutInPrevious: Int
    let cutInCurrent: Int
    let confidence: Double
}

enum StitchOutcome: Equatable {
    case stitched(StitchMatch)
    case noOverlap(NoOverlapReason)
}

/// Finds where a new snap continues the previous one (FR12–FR16).
///
/// Snaps taken by hand rarely share the exact region, so two searches are used:
///
/// - **Same width** (within a few pixels, the common case of re-snapping the same area):
///   mask the scrollbar and sticky header/footer rows, run normalized cross-correlation
///   over every vertical offset on downscaled grayscale, then refine the strongest peaks
///   at full resolution.
/// - **Any width or horizontal shift**: FFT phase correlation on downscaled grayscale
///   proposes (dx, dy) candidates, which are verified with NCC on the overlapping
///   rectangle (with mismatching header/footer rows trimmed) and refined at full resolution.
///
/// Either way the cut row runs through whitespace, so no text line is split.
enum Stitcher {
    static let maxWidthDifference = 4
    static let coarseWidth = 256
    /// Minimum overlap height in device pixels (roughly one line of text at 2x).
    static let minOverlapPixels = 36
    static let coarseAcceptance = 0.75
    private static let maxPeaks = 6

    static func match(previous a: CGImage, current b: CGImage, threshold: Double) -> StitchOutcome {
        guard a.height >= minOverlapPixels * 2, b.height >= minOverlapPixels * 2 else {
            return .noOverlap(.tooShort)
        }
        var sameWidthOutcome: StitchOutcome?
        if abs(a.width - b.width) <= maxWidthDifference {
            let outcome = matchSameWidth(a, b, threshold: threshold)
            if case .stitched = outcome { return outcome }
            sameWidthOutcome = outcome
        }
        // Different widths, or same width but a horizontally shifted region.
        let outcome = matchAnyOffset(a, b, threshold: threshold)
        if case .stitched = outcome { return outcome }
        return sameWidthOutcome ?? outcome
    }

    private static func matchSameWidth(_ a: CGImage, _ b: CGImage, threshold: Double) -> StitchOutcome {
        let width = min(a.width, b.width)

        // MARK: Coarse search
        let scale = max(1.0, Double(width) / Double(coarseWidth))
        let cw = max(8, Int((Double(width) / scale).rounded()))
        let cha = max(4, Int((Double(a.height) / scale).rounded()))
        let chb = max(4, Int((Double(b.height) / scale).rounded()))
        // Both rendered at the same scale; tiny width differences are absorbed by cropping.
        guard let ga = GrayImage.cached(a, width: Int((Double(a.width) / scale).rounded()), height: cha),
              let gb = GrayImage.cached(b, width: Int((Double(b.width) / scale).rounded()), height: chb)
        else { return .noOverlap(.lowConfidence(0)) }

        let scrollbarCoarse = min(cw / 5, max(2, Int((32.0 / scale).rounded(.up))))
        let colsCoarse = cw - scrollbarCoarse
        let (hdrC, ftrC) = stickyBands(ga, gb, columns: colsCoarse, tolerance: 2.5)

        let A = Block.cached(a, ga, columns: colsCoarse)
        let B = Block.cached(b, gb, columns: colsCoarse)
        let minOverlapCoarse = max(3, Int((Double(minOverlapPixels) / scale).rounded(.up)))

        var candidates: [(d: Int, score: Double, length: Int)] = []
        if cha - minOverlapCoarse >= 1 {
            for d in 1...(cha - minOverlapCoarse) {
                let r0 = hdrC
                let r1 = min(chb - ftrC, cha - ftrC - d)
                let length = r1 - r0
                guard length >= minOverlapCoarse else { continue }
                guard let score = ncc(A, rowA: r0 + d, B, rowB: r0, rows: length) else { continue }
                candidates.append((d, score, length))
            }
        }
        guard let bestCoarse = candidates.max(by: { $0.score < $1.score }) else {
            return .noOverlap(.notEnoughContent)
        }
        guard bestCoarse.score >= coarseAcceptance else { return .noOverlap(.lowConfidence(bestCoarse.score)) }

        // Repeated content (similar rows) gives several near-equal peaks at coarse scale.
        // Keep the strongest local maxima and let full resolution decide.
        var peaks: [(d: Int, score: Double, length: Int)] = []
        for (i, c) in candidates.enumerated() where c.score >= coarseAcceptance {
            let left = i > 0 ? candidates[i - 1].score : -1
            let right = i + 1 < candidates.count ? candidates[i + 1].score : -1
            if c.score >= left && c.score >= right { peaks.append(c) }
        }
        peaks = Array(peaks.sorted { $0.score > $1.score }.prefix(maxPeaks))

        // MARK: Full-resolution refinement
        guard let fa = GrayImage.cached(a), let fb = GrayImage.cached(b) else { return .noOverlap(.lowConfidence(bestCoarse.score)) }
        let scrollbarFull = min(width / 5, 32)
        let colsFull = width - scrollbarFull
        let (hdr, ftr) = stickyBands(fa, fb, columns: colsFull, tolerance: 1.5)
        let FA = Block.cached(a, fa, columns: colsFull)
        let FB = Block.cached(b, fb, columns: colsFull)
        let radius = Int(scale.rounded(.up)) + 2

        var refined: (d: Int, score: Double, length: Int)?
        var tested = Set<Int>()
        for peak in peaks {
            let center = Int((Double(peak.d) * scale).rounded())
            for d in max(1, center - radius)...max(1, center + radius) where tested.insert(d).inserted {
                let r0 = hdr
                let r1 = min(b.height - ftr, a.height - ftr - d)
                guard r1 - r0 >= minOverlapPixels else { continue }
                guard let score = ncc(FA, rowA: r0 + d, FB, rowB: r0, rows: r1 - r0) else { continue }
                if let current = refined {
                    // Near-ties: prefer the larger overlap (users rarely scroll past the visible area).
                    if score > current.score + 0.0005 || (score > current.score - 0.0005 && r1 - r0 > current.length) {
                        refined = (d, score, r1 - r0)
                    }
                } else {
                    refined = (d, score, r1 - r0)
                }
            }
        }
        guard let final = refined else { return .noOverlap(.notEnoughContent) }
        guard final.score >= threshold else { return .noOverlap(.lowConfidence(final.score)) }

        // MARK: Cut row through whitespace
        let d = final.d
        let overlapTopB = hdr
        let overlapBottomB = min(b.height - ftr, a.height - ftr - d)
        let midB = (overlapTopB + overlapBottomB) / 2
        var cutB = midB
        let searchRadius = (overlapBottomB - overlapTopB) / 2 - 1
        if searchRadius > 0 {
            search: for delta in 0...searchRadius {
                for candidate in [midB + delta, midB - delta] where candidate > overlapTopB && candidate < overlapBottomB {
                    if fb.rowDeviation(candidate, columns: colsFull) < 2.0,
                       fa.rowDeviation(candidate + d, columns: colsFull) < 2.0 {
                        cutB = candidate
                        break search
                    }
                }
            }
        }
        return .stitched(StitchMatch(offset: d, cutInPrevious: cutB + d, cutInCurrent: cutB, confidence: final.score))
    }

    // MARK: - Helpers

    /// Rows identical at the same position in both images: sticky header (top) and footer (bottom).
    private static func stickyBands(_ a: GrayImage, _ b: GrayImage, columns: Int, tolerance: Float) -> (Int, Int) {
        let limit = Int(Double(min(a.height, b.height)) * 0.3)
        var header = 0
        while header < limit, a.rowDifference(header, b, header, columns: columns) < tolerance {
            header += 1
        }
        var footer = 0
        while footer < limit,
              a.rowDifference(a.height - 1 - footer, b, b.height - 1 - footer, columns: columns) < tolerance {
            footer += 1
        }
        return (header, footer)
    }

    /// Image cropped to `columns` columns, with per-row sums for fast mean/variance.
    private struct Block {
        let columns: Int
        let rows: Int
        let data: [Float]
        let rowSum: [Double]   // prefix sums, count rows + 1
        let rowSqSum: [Double]

        init(_ image: GrayImage, columns: Int) {
            let cols = min(columns, image.width)
            var data = [Float](repeating: 0, count: cols * image.height)
            var sum = [Double](repeating: 0, count: image.height + 1)
            var sq = [Double](repeating: 0, count: image.height + 1)
            image.pixels.withUnsafeBufferPointer { src in
                data.withUnsafeMutableBufferPointer { dst in
                    for y in 0..<image.height {
                        let s = UnsafeBufferPointer(start: src.baseAddress! + y * image.width, count: cols)
                        let dRow = UnsafeMutableBufferPointer(start: dst.baseAddress! + y * cols, count: cols)
                        _ = dRow.initialize(from: s)
                        sum[y + 1] = sum[y] + Double(vDSP.sum(s))
                        sq[y + 1] = sq[y] + Double(vDSP.sumOfSquares(s))
                    }
                }
            }
            self.columns = cols
            self.rows = image.height
            self.data = data
            self.rowSum = sum
            self.rowSqSum = sq
        }

        static func cached(_ source: CGImage, _ image: GrayImage, columns: Int) -> Block {
            StitchCache.shared.value(for: source, key: "block \(image.width)x\(image.height) \(columns)",
                                     bytes: { $0.data.count * 4 }) { Block(image, columns: columns) }
                ?? Block(image, columns: columns)
        }
    }

    /// Normalized cross-correlation between `rows` rows of A starting at `rowA` and of B at `rowB`.
    /// Returns nil when either region is (nearly) uniform.
    private static func ncc(_ a: Block, rowA: Int, _ b: Block, rowB: Int, rows: Int) -> Double? {
        let cols = min(a.columns, b.columns)
        guard rows > 0, rowA + rows <= a.rows, rowB + rows <= b.rows else { return nil }
        let n = Double(rows * cols)

        let sumA: Double, sqA: Double, sumB: Double, sqB: Double
        if a.columns == cols && b.columns == cols {
            sumA = a.rowSum[rowA + rows] - a.rowSum[rowA]
            sqA = a.rowSqSum[rowA + rows] - a.rowSqSum[rowA]
            sumB = b.rowSum[rowB + rows] - b.rowSum[rowB]
            sqB = b.rowSqSum[rowB + rows] - b.rowSqSum[rowB]
        } else {
            // Widths differ by a few pixels: compute on the shared columns row by row.
            var sa = 0.0, qa = 0.0, sb = 0.0, qb = 0.0
            a.data.withUnsafeBufferPointer { pa in
                b.data.withUnsafeBufferPointer { pb in
                    for r in 0..<rows {
                        let ra = UnsafeBufferPointer(start: pa.baseAddress! + (rowA + r) * a.columns, count: cols)
                        let rb = UnsafeBufferPointer(start: pb.baseAddress! + (rowB + r) * b.columns, count: cols)
                        sa += Double(vDSP.sum(ra)); qa += Double(vDSP.sumOfSquares(ra))
                        sb += Double(vDSP.sum(rb)); qb += Double(vDSP.sumOfSquares(rb))
                    }
                }
            }
            sumA = sa; sqA = qa; sumB = sb; sqB = qb
        }

        let varA = sqA - sumA * sumA / n
        let varB = sqB - sumB * sumB / n
        // Require some texture: mean squared deviation of at least ~4 gray levels².
        guard varA > 4 * n, varB > 4 * n else { return nil }

        var dot = 0.0
        a.data.withUnsafeBufferPointer { pa in
            b.data.withUnsafeBufferPointer { pb in
                if a.columns == cols && b.columns == cols {
                    let ra = UnsafeBufferPointer(start: pa.baseAddress! + rowA * cols, count: rows * cols)
                    let rb = UnsafeBufferPointer(start: pb.baseAddress! + rowB * cols, count: rows * cols)
                    dot = Double(vDSP.dot(ra, rb))
                } else {
                    for r in 0..<rows {
                        let ra = UnsafeBufferPointer(start: pa.baseAddress! + (rowA + r) * a.columns, count: cols)
                        let rb = UnsafeBufferPointer(start: pb.baseAddress! + (rowB + r) * b.columns, count: cols)
                        dot += Double(vDSP.dot(ra, rb))
                    }
                }
            }
        }
        let cov = dot - sumA * sumB / n
        return cov / (varA * varB).squareRoot()
    }
}
