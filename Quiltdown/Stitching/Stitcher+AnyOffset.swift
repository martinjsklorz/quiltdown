import Accelerate
import CoreGraphics

/// 2D offset search for snaps that differ in width or horizontal position.
extension Stitcher {
    /// Largest side of the FFT grid; each axis uses the smallest power of two that fits.
    private static let maxFFTSize = 1024
    private static let phasePeakCount = 12
    private static let anyOffsetCoarseAcceptance = 0.6
    private static let scrollbarPixels = 32
    private static let refinedCandidates = 10
    /// Candidates refined at full resolution after the mid-resolution pass.
    private static let fullResolutionCandidates = 3

    static func matchAnyOffset(_ a: CGImage, _ b: CGImage, threshold: Double) -> StitchOutcome {
        // The overlap must share a real part of the text column, not a sliver.
        let minColumns = max(120, Int(Double(min(a.width, b.width)) * 0.4))
        guard min(a.width, b.width) >= minColumns else { return .noOverlap(.tooNarrow) }

        // MARK: Coarse candidates by phase correlation
        var scale = max(1.0, Double(max(a.width, b.width)) / Double(coarseWidth))
        // Linear (non-circular) correlation needs room for both images on each axis.
        let span = Double(max(a.width + b.width, a.height + b.height))
        scale = max(scale, span / Double(maxFFTSize - 8))
        // A slightly coarser grid that fits 512² makes the transforms 4× cheaper.
        if span / 504 <= scale * 1.25 { scale = max(scale, span / 504) }
        func coarse(_ image: CGImage) -> GrayImage? {
            GrayImage.cached(image,
                             width: max(8, Int((Double(image.width) / scale).rounded())),
                             height: max(8, Int((Double(image.height) / scale).rounded())))
        }
        guard let ga = coarse(a), let gb = coarse(b) else { return .noOverlap(.lowConfidence(0)) }

        let minRowsC = max(3, Int((Double(minOverlapPixels) / scale).rounded(.up)))
        let minColsC = max(8, Int((Double(minColumns) / scale).rounded(.down)))
        let scrollbarC = max(1, Int((Double(scrollbarPixels) / scale).rounded(.up)))

        func coarseScore(_ dx: Int, _ dy: Int) -> Double? {
            guard dy >= 1,
                  let region = overlap(ga, gb, dx: dx, dy: dy, scrollbar: scrollbarC),
                  region.cols.count >= minColsC, region.rows.count >= minRowsC
            else { return nil }
            // Coarse resampling differs between the two snaps, so trim generously.
            let rows = trimMismatchedRows(ga, gb, dx: dx, dy: dy, cols: region.cols,
                                          rows: region.rows, tolerance: 12)
            guard rows.count >= minRowsC else { return nil }
            return ncc(ga, gb, dx: dx, dy: dy, cols: region.cols, rows: rows)
        }

        // Phase correlation reliably finds the horizontal offset (every peak of a
        // repeated-content family shares it), but a small vertical overlap can give a
        // peak too weak to show up. So take the leading dx values from the peaks and
        // scan every vertical offset at those columns.
        let peaks = phaseCorrelationPeaks(ga, gb, count: phasePeakCount)
        var columnOffsets: [Int] = []
        for peak in peaks where peak.dy >= 1 && !columnOffsets.contains(peak.dx) {
            columnOffsets.append(peak.dx)
            if columnOffsets.count == 2 { break }
        }
        var scored: [(dx: Int, dy: Int, score: Double)] = []
        for peak in peaks {
            if let score = coarseScore(peak.dx, peak.dy) { scored.append((peak.dx, peak.dy, score)) }
        }
        var scanned = Set<Int>()
        for center in columnOffsets {
            for dx in (center - 1)...(center + 1) where scanned.insert(dx).inserted {
                var column: [(dy: Int, score: Double)] = []
                for dy in 1..<max(2, ga.height - minRowsC + 1) {
                    if let score = coarseScore(dx, dy) { column.append((dy, score)) }
                }
                // Keep local maxima along dy.
                for (i, c) in column.enumerated() {
                    let left = i > 0 ? column[i - 1].score : -1
                    let right = i + 1 < column.count ? column[i + 1].score : -1
                    if c.score >= left && c.score >= right { scored.append((dx, c.dy, c.score)) }
                }
            }
        }
        scored.sort { $0.score > $1.score }
        var distinct: [(dx: Int, dy: Int, score: Double)] = []
        for c in scored where !distinct.contains(where: { abs($0.dx - c.dx) <= 1 && abs($0.dy - c.dy) <= 1 }) {
            distinct.append(c)
        }
        scored = distinct
        guard let bestCoarse = scored.first else { return .noOverlap(.notEnoughContent) }
        guard bestCoarse.score >= anyOffsetCoarseAcceptance else {
            return .noOverlap(.lowConfidence(bestCoarse.score))
        }

        // MARK: Refinement, coarse → mid → full resolution
        // Repeated content (similar sections, list rows) produces a family of peaks whose
        // coarse scores are close; finer resolution tells them apart, so several are
        // refined at mid resolution (cheap) and only the best few at full resolution.
        let midScale = max(1.0, scale / 2.5)
        guard let ma = GrayImage.cached(a, width: Int((Double(a.width) / midScale).rounded()),
                                        height: Int((Double(a.height) / midScale).rounded())),
              let mb = GrayImage.cached(b, width: Int((Double(b.width) / midScale).rounded()),
                                        height: Int((Double(b.height) / midScale).rounded()))
        else { return .noOverlap(.lowConfidence(bestCoarse.score)) }

        var midResults: [(dx: Int, dy: Int, score: Double)] = []
        for candidate in scored.prefix(refinedCandidates) where candidate.score >= anyOffsetCoarseAcceptance {
            let ratio = scale / midScale
            let found = refine(ma, mb, dx: Int((Double(candidate.dx) * ratio).rounded()),
                               dy: Int((Double(candidate.dy) * ratio).rounded()),
                               radius: Int(ratio.rounded(.up)) + 1,
                               minColumns: Int(Double(minColumns) / midScale),
                               minRows: max(3, Int((Double(minOverlapPixels) / midScale).rounded(.up))),
                               scrollbar: max(1, Int((Double(scrollbarPixels) / midScale).rounded(.up))),
                               tolerance: 9)
            if let found { midResults.append((found.dx, found.dy, found.score)) }
        }
        midResults.sort { $0.score > $1.score }

        guard let fa = GrayImage.cached(a), let fb = GrayImage.cached(b) else {
            return .noOverlap(.lowConfidence(bestCoarse.score))
        }
        var best: (dx: Int, dy: Int, score: Double, cols: Range<Int>, rows: Range<Int>)?
        // Mid-resolution scores are only used for ranking: at a fractional offset the
        // resampled text blurs and scores drop well below full resolution.
        for candidate in midResults.prefix(fullResolutionCandidates) where candidate.score >= anyOffsetCoarseAcceptance {
            // A sample of the rows is enough to locate the peak; the winner is rescored on all rows.
            guard let found = refine(fa, fb, dx: Int((Double(candidate.dx) * midScale).rounded()),
                                     dy: Int((Double(candidate.dy) * midScale).rounded()),
                                     radius: Int(midScale.rounded(.up)) + 1,
                                     minColumns: minColumns, minRows: minOverlapPixels,
                                     scrollbar: scrollbarPixels, tolerance: 6),
                  let exact = ncc(fa, fb, dx: found.dx, dy: found.dy, cols: found.cols, rows: found.rows)
            else { continue }
            if best == nil || exact > best!.score { best = (found.dx, found.dy, exact, found.cols, found.rows) }
        }
        guard let final = best else { return .noOverlap(.notEnoughContent) }
        guard final.score >= threshold else { return .noOverlap(.lowConfidence(final.score)) }

        // MARK: Cut row through whitespace (inside the shared columns)
        let rows = final.rows
        // When one snap shows all columns of the other, keep as much of it as possible:
        // the narrower one cuts lines off.
        let spare = 24
        let target: Int
        if final.dx >= 0, final.dx + b.width < a.width - spare {
            target = rows.upperBound - 1
        } else if final.dx <= 0, a.width - final.dx < b.width - spare {
            target = rows.lowerBound
        } else {
            target = (rows.lowerBound + rows.upperBound) / 2
        }
        let colsA = (final.cols.lowerBound + final.dx)..<(final.cols.upperBound + final.dx)
        let cutB = whitespaceRow(near: target, in: rows) {
            max(fb.rowDeviation($0, columns: final.cols), fa.rowDeviation($0 + final.dy, columns: colsA))
        }
        return .stitched(StitchMatch(
            offset: final.dy, xOffset: final.dx,
            cutInPrevious: cutB + final.dy, cutInCurrent: cutB, confidence: final.score))
    }

    /// Best offset near (dx, dy): a separable search (dy, then dx) within `radius`, then
    /// a joint ±1 search. Mismatching header/footer rows are found once at the estimate.
    private static func refine(_ a: GrayImage, _ b: GrayImage, dx cx: Int, dy cy: Int, radius: Int,
                               minColumns: Int, minRows: Int, scrollbar: Int,
                               tolerance: Float)
        -> (dx: Int, dy: Int, score: Double, cols: Range<Int>, rows: Range<Int>)? {
        guard let region = overlap(a, b, dx: cx, dy: max(1, cy), scrollbar: scrollbar) else { return nil }
        let trimmed = trimMismatchedRows(a, b, dx: cx, dy: max(1, cy), cols: region.cols,
                                         rows: region.rows, tolerance: tolerance)

        func score(_ dx: Int, _ dy: Int) -> (Double, Range<Int>, Range<Int>)? {
            guard dy >= 1, let r = overlap(a, b, dx: dx, dy: dy, scrollbar: scrollbar),
                  r.cols.count >= minColumns else { return nil }
            let rows = max(r.rows.lowerBound, trimmed.lowerBound)..<min(r.rows.upperBound, trimmed.upperBound)
            guard rows.count >= minRows,
                  let s = ncc(a, b, dx: dx, dy: dy, cols: r.cols, rows: rows, rowStride: sampleStride(rows: rows.count)) else { return nil }
            return (s, r.cols, rows)
        }

        var bx = cx, by = max(1, cy), bs = -2.0
        for dy in max(1, by - radius)...(by + radius) {
            if let (s, _, _) = score(bx, dy), s > bs { bs = s; by = dy }
        }
        for dx in (bx - radius)...(bx + radius) {
            if let (s, _, _) = score(dx, by), s > bs { bs = s; bx = dx }
        }
        var best: (dx: Int, dy: Int, score: Double, cols: Range<Int>, rows: Range<Int>)?
        for dy in max(1, by - 1)...(by + 1) {
            for dx in (bx - 1)...(bx + 1) {
                guard let (s, cols, rows) = score(dx, dy) else { continue }
                if best == nil || s > best!.score { best = (dx, dy, s, cols, rows) }
            }
        }
        return best
    }

    // MARK: - Geometry

    /// Overlapping rectangle in the new snap's coordinates for offset (dx, dy), where
    /// pixel (c, r) of `b` corresponds to (c + dx, r + dy) of `a`. Excludes each image's
    /// rightmost `scrollbar` columns.
    private static func overlap(_ a: GrayImage, _ b: GrayImage, dx: Int, dy: Int, scrollbar: Int)
        -> (cols: Range<Int>, rows: Range<Int>)? {
        let c0 = max(0, -dx)
        let c1 = min(b.width - scrollbar, a.width - dx - scrollbar)
        let r0 = max(0, -dy)
        let r1 = min(b.height, a.height - dy)
        guard c1 > c0, r1 > r0 else { return nil }
        return (c0..<c1, r0..<r1)
    }

    /// Drops rows at the top and bottom of the overlap (up to 30% each) that don't match:
    /// sticky headers and footers sit at the same screen position, not the same content position.
    private static func trimMismatchedRows(_ a: GrayImage, _ b: GrayImage, dx: Int, dy: Int,
                                           cols: Range<Int>, rows: Range<Int>, tolerance: Float) -> Range<Int> {
        let limit = Int(Double(rows.count) * 0.3)
        guard limit > 0 else { return rows }
        let w = cols.count
        return a.pixels.withUnsafeBufferPointer { pa in
            b.pixels.withUnsafeBufferPointer { pb in
                func mismatch(_ r: Int) -> Bool {
                    let sum = PixelSums.absoluteDifference(pa.baseAddress! + (r + dy) * a.width + cols.lowerBound + dx,
                                                           pb.baseAddress! + r * b.width + cols.lowerBound, w)
                    return Float(sum) > tolerance * Float(w)
                }
                // The innermost mismatching row decides, so search from the inside out.
                let lead = (0..<limit).last { mismatch(rows.lowerBound + $0) }.map { $0 + 1 } ?? 0
                let trail = (0..<limit).last { mismatch(rows.upperBound - 1 - $0) }.map { $0 + 1 } ?? 0
                return (rows.lowerBound + lead)..<max(rows.lowerBound + lead, rows.upperBound - trail)
            }
        }
    }

    /// NCC between `b[rows, cols]` and the matching rectangle of `a` at (dx, dy).
    private static func ncc(_ a: GrayImage, _ b: GrayImage, dx: Int, dy: Int,
                            cols: Range<Int>, rows: Range<Int>, rowStride: Int = 1) -> Double? {
        let w = cols.count
        guard w > 0, !rows.isEmpty,
              rows.lowerBound + dy >= 0, rows.upperBound + dy <= a.height,
              cols.lowerBound + dx >= 0, cols.upperBound + dx <= a.width,
              rows.upperBound <= b.height, cols.upperBound <= b.width
        else { return nil }
        var totals = PairTotals()
        var columnsA = [UInt32](repeating: 0, count: w), columnsB = columnsA
        a.pixels.withUnsafeBufferPointer { pa in
            b.pixels.withUnsafeBufferPointer { pb in
                for r in stride(from: rows.lowerBound, to: rows.upperBound, by: rowStride) {
                    let ra = pa.baseAddress! + (r + dy) * a.width + cols.lowerBound + dx
                    let rb = pb.baseAddress! + r * b.width + cols.lowerBound
                    PixelSums.add(ra, to: &columnsA)
                    PixelSums.add(rb, to: &columnsB)
                    let (sumA, squaresA) = PixelSums.sumAndSquares(ra, w)
                    let (sumB, squaresB) = PixelSums.sumAndSquares(rb, w)
                    totals.sumA += Int(sumA); totals.squaresA += Int(squaresA)
                    totals.sumB += Int(sumB); totals.squaresB += Int(squaresB)
                    totals.dot += Int(PixelSums.dot(ra, rb, w))
                }
            }
        }
        return totals.correlation(columnsA: columnsA, columnsB: columnsB, rows: (rows.count + rowStride - 1) / rowStride)
    }

    // MARK: - Phase correlation

    /// Strongest translation peaks (dx, dy) such that b(p) ≈ a(p + (dx, dy)).
    private static func phaseCorrelationPeaks(_ a: GrayImage, _ b: GrayImage, count: Int)
        -> [(dx: Int, dy: Int)] {
        // Smallest power-of-two grid with room for both images on each axis (linear correlation).
        func fit(_ length: Int) -> Int { var n = 8; while n < length + 8 { n *= 2 }; return n }
        let nx = fit(a.width + b.width), ny = fit(a.height + b.height)
        let log2x = vDSP_Length(nx.trailingZeroBitCount), log2y = vDSP_Length(ny.trailingZeroBitCount)
        guard nx <= maxFFTSize, ny <= maxFFTSize,
              let setup = vDSP_create_fftsetup(max(log2x, log2y), FFTRadix(kFFTRadix2))
        else { return [] }
        defer { vDSP_destroy_fftsetup(setup) }

        let n = nx
        let total = nx * ny
        var aRe = [Float](repeating: 0, count: total), aIm = [Float](repeating: 0, count: total)
        var bRe = [Float](repeating: 0, count: total), bIm = [Float](repeating: 0, count: total)
        place(a, into: &aRe, n: n)
        place(b, into: &bRe, n: n)

        var peaks: [(dx: Int, dy: Int)] = []
        aRe.withUnsafeMutableBufferPointer { ar in
        aIm.withUnsafeMutableBufferPointer { ai in
        bRe.withUnsafeMutableBufferPointer { br in
        bIm.withUnsafeMutableBufferPointer { bi in
            var A = DSPSplitComplex(realp: ar.baseAddress!, imagp: ai.baseAddress!)
            var B = DSPSplitComplex(realp: br.baseAddress!, imagp: bi.baseAddress!)
            let len = vDSP_Length(total)
            vDSP_fft2d_zip(setup, &A, 1, 0, log2x, log2y, FFTDirection(kFFTDirection_Forward))
            vDSP_fft2d_zip(setup, &B, 1, 0, log2x, log2y, FFTDirection(kFFTDirection_Forward))

            // Cross-power spectrum A · conj(B), normalized to unit magnitude.
            // vDSP_zvcmul computes conj(first) · second, so pass B first; store in B.
            vDSP_zvcmul(&B, 1, &A, 1, &B, 1, len)
            var magnitude = [Float](repeating: 0, count: total)
            vDSP_zvabs(&B, 1, &magnitude, 1, len)
            var maxMagnitude: Float = 0
            vDSP_maxv(magnitude, 1, &maxMagnitude, len)
            var epsilon = max(maxMagnitude * 1e-6, 1e-12)
            vDSP_vsadd(magnitude, 1, &epsilon, &magnitude, 1, len)
            vDSP_vdiv(magnitude, 1, B.realp, 1, B.realp, 1, len)
            vDSP_vdiv(magnitude, 1, B.imagp, 1, B.imagp, 1, len)

            vDSP_fft2d_zip(setup, &B, 1, 0, log2x, log2y, FFTDirection(kFFTDirection_Inverse))

            // Pick peaks, suppressing a small neighborhood around each.
            let surface = B.realp
            let suppress = 3
            for _ in 0..<count {
                var value: Float = 0
                var index: vDSP_Length = 0
                vDSP_maxvi(surface, 1, &value, &index, len)
                guard value > 0 else { break }
                let x = Int(index) % nx, y = Int(index) / nx
                peaks.append((x < nx / 2 ? x : x - nx, y < ny / 2 ? y : y - ny))
                for oy in -suppress...suppress {
                    for ox in -suppress...suppress {
                        let yy = (y + oy + ny) % ny, xx = (x + ox + nx) % nx
                        surface[yy * nx + xx] = -.greatestFiniteMagnitude
                    }
                }
            }
        }}}}
        return peaks
    }

    /// Copies `image` (mean removed) into the top-left of an n×n grid.
    private static func place(_ image: GrayImage, into grid: inout [Float], n: Int) {
        let total = image.pixels.reduce(0) { $0 + Int($1) }
        var negMean = -Float(total) / Float(image.pixels.count)
        image.pixels.withUnsafeBufferPointer { src in
            grid.withUnsafeMutableBufferPointer { dst in
                for y in 0..<image.height {
                    let row = dst.baseAddress! + y * n
                    vDSP_vfltu8(src.baseAddress! + y * image.width, 1, row, 1, vDSP_Length(image.width))
                    vDSP_vsadd(row, 1, &negMean, row, 1, vDSP_Length(image.width))
                }
            }
        }
    }
}
