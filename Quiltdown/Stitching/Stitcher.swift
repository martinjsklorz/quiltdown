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

        let sumsA = RowSums.cached(a, ga, columns: colsCoarse)
        let sumsB = RowSums.cached(b, gb, columns: colsCoarse)
        let minOverlapCoarse = max(3, Int((Double(minOverlapPixels) / scale).rounded(.up)))

        var candidates: [(d: Int, score: Double, length: Int)] = []
        if cha - minOverlapCoarse >= 1 {
            for d in 1...(cha - minOverlapCoarse) {
                let r0 = hdrC
                let r1 = min(chb - ftrC, cha - ftrC - d)
                let length = r1 - r0
                guard length >= minOverlapCoarse else { continue }
                guard let score = ncc(ga, sumsA, rowA: r0 + d, gb, sumsB, rowB: r0, rows: length) else { continue }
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
        let fullSumsA = RowSums.cached(a, fa, columns: colsFull)
        let fullSumsB = RowSums.cached(b, fb, columns: colsFull)
        let radius = Int(scale.rounded(.up)) + 2

        // Every offset is scored on a sample of the rows; only those near the best are
        // scored on all of them. A row off costs far more than the sampling error.
        var screened: [(d: Int, length: Int, score: Double?)] = []
        var tested = Set<Int>()
        for peak in peaks {
            let center = Int((Double(peak.d) * scale).rounded())
            for d in max(1, center - radius)...max(1, center + radius) where tested.insert(d).inserted {
                let length = min(b.height - ftr, a.height - ftr - d) - hdr
                guard length >= minOverlapPixels else { continue }
                screened.append((d, length, ncc(fa, fullSumsA, rowA: hdr + d, fb, fullSumsB, rowB: hdr,
                                                rows: length, rowStride: sampleStride(rows: length))))
            }
        }
        let bestScreened = screened.compactMap(\.score).max() ?? 0

        var refined: (d: Int, score: Double, length: Int)?
        for (d, length, sampled) in screened where (sampled ?? 1) >= bestScreened - screeningMargin {
            guard let score = ncc(fa, fullSumsA, rowA: hdr + d, fb, fullSumsB, rowB: hdr, rows: length) else { continue }
            if let current = refined {
                // Near-ties: prefer the larger overlap (users rarely scroll past the visible area).
                if score > current.score + 0.0005 || (score > current.score - 0.0005 && length > current.length) {
                    refined = (d, score, length)
                }
            } else {
                refined = (d, score, length)
            }
        }
        guard let final = refined else { return .noOverlap(.notEnoughContent) }
        guard final.score >= threshold else { return .noOverlap(.lowConfidence(final.score)) }

        // MARK: Cut row through whitespace
        let d = final.d
        let overlapTopB = hdr
        let overlapBottomB = min(b.height - ftr, a.height - ftr - d)
        let midB = (overlapTopB + overlapBottomB) / 2
        let cutB = whitespaceRow(near: midB, in: overlapTopB + 1..<max(overlapTopB + 2, overlapBottomB)) {
            max(fb.rowDeviation($0, columns: 0..<colsFull), fa.rowDeviation($0 + d, columns: 0..<colsFull))
        }
        return .stitched(StitchMatch(offset: d, cutInPrevious: cutB + d, cutInCurrent: cutB, confidence: final.score))
    }

    // MARK: - Helpers

    /// The emptiest row nearest to `target`. Rows are rarely completely blank when something
    /// runs down beside the text (a table border, a quote bar, a sidebar edge), so the
    /// emptiest rows of the overlap set the scale.
    static func whitespaceRow(near target: Int, in rows: Range<Int>, deviation: (Int) -> Float) -> Int {
        guard !rows.isEmpty else { return target }
        let deviations = rows.map(deviation)
        let limit = max(2, (deviations.min() ?? 0) * 1.02 + 0.1)
        return zip(rows, deviations).filter { $0.1 <= limit }.map(\.0).min { abs($0 - target) < abs($1 - target) } ?? target
    }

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

    /// Row step for comparing `rows` rows approximately: about 100 sampled rows are enough
    /// to rank offsets, so tall overlaps are not read in full for every candidate.
    static func sampleStride(rows: Int) -> Int { max(1, min(8, rows / 96)) }
    /// How far below the best sampled score an offset may be and still be scored in full.
    private static let screeningMargin = 0.05

    /// Prefix sums over the rows of an image's first `columns` columns, for fast mean/variance.
    private struct RowSums {
        let columns: Int
        let sum: [Int]      // count rows + 1
        let squares: [Int]

        init(_ image: GrayImage, columns: Int) {
            var sum = [Int](repeating: 0, count: image.height + 1)
            var squares = sum
            image.pixels.withUnsafeBufferPointer { p in
                for y in 0..<image.height {
                    let row = PixelSums.sumAndSquares(p.baseAddress! + y * image.width, columns)
                    sum[y + 1] = sum[y] + Int(row.sum)
                    squares[y + 1] = squares[y] + Int(row.squares)
                }
            }
            self.columns = columns
            self.sum = sum
            self.squares = squares
        }

        /// `columns` must not exceed the image width.
        static func cached(_ source: CGImage, _ image: GrayImage, columns: Int) -> RowSums {
            StitchCache.shared.value(for: source, key: "sums \(image.width)x\(image.height) \(columns)",
                                     bytes: { $0.sum.count * 16 }) { RowSums(image, columns: columns) }
                ?? RowSums(image, columns: columns)
        }
    }

    /// Normalized cross-correlation between `rows` rows of A starting at `rowA` and of B at
    /// `rowB`, reading every `rowStride`-th row. Returns nil when either region is (nearly) uniform.
    private static func ncc(_ a: GrayImage, _ sumsA: RowSums, rowA: Int, _ b: GrayImage, _ sumsB: RowSums, rowB: Int,
                            rows: Int, rowStride: Int = 1) -> Double? {
        let cols = sumsA.columns
        guard rows > 0, rowA + rows <= a.height, rowB + rows <= b.height else { return nil }
        var totals = PairTotals()
        var columnsA = [UInt32](repeating: 0, count: cols), columnsB = columnsA
        a.pixels.withUnsafeBufferPointer { pa in
            b.pixels.withUnsafeBufferPointer { pb in
                for r in stride(from: 0, to: rows, by: rowStride) {
                    PixelSums.add(pa.baseAddress! + (rowA + r) * a.width, to: &columnsA)
                    PixelSums.add(pb.baseAddress! + (rowB + r) * b.width, to: &columnsB)
                    totals.dot += Int(PixelSums.dot(pa.baseAddress! + (rowA + r) * a.width,
                                                    pb.baseAddress! + (rowB + r) * b.width, cols))
                }
            }
        }
        if rowStride == 1 {
            totals.sumA = sumsA.sum[rowA + rows] - sumsA.sum[rowA]
            totals.squaresA = sumsA.squares[rowA + rows] - sumsA.squares[rowA]
            totals.sumB = sumsB.sum[rowB + rows] - sumsB.sum[rowB]
            totals.squaresB = sumsB.squares[rowB + rows] - sumsB.squares[rowB]
        } else {
            for r in stride(from: 0, to: rows, by: rowStride) {
                totals.sumA += sumsA.sum[rowA + r + 1] - sumsA.sum[rowA + r]
                totals.squaresA += sumsA.squares[rowA + r + 1] - sumsA.squares[rowA + r]
                totals.sumB += sumsB.sum[rowB + r + 1] - sumsB.sum[rowB + r]
                totals.squaresB += sumsB.squares[rowB + r + 1] - sumsB.squares[rowB + r]
            }
        }
        return totals.correlation(columnsA: columnsA, columnsB: columnsB, rows: (rows + rowStride - 1) / rowStride)
    }

    /// Sums over two equally sized regions.
    struct PairTotals {
        var sumA = 0, squaresA = 0, sumB = 0, squaresB = 0, dot = 0

        /// Normalized cross-correlation over `count` pixels; nil when either region is
        /// (nearly) uniform: a mean squared deviation of at least ~4 gray levels² is required.
        /// Each column's own mean is removed first: a sidebar or page frame has the same
        /// columns at every offset and would otherwise make unrelated content look alike.
        func correlation(columnsA: [UInt32], columnsB: [UInt32], rows: Int) -> Double? {
            let n = Double(rows * columnsA.count)
            var a = 0.0, b = 0.0, ab = 0.0
            for i in columnsA.indices {
                let x = Double(columnsA[i]), y = Double(columnsB[i])
                a += x * x; b += y * y; ab += x * y
            }
            let varA = Double(squaresA) - a / Double(rows), varB = Double(squaresB) - b / Double(rows)
            guard varA > 4 * n, varB > 4 * n else { return nil }
            return (Double(dot) - ab / Double(rows)) / (varA * varB).squareRoot()
        }
    }
}
