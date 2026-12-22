import CoreGraphics
import Dispatch

/// Finds which of the recent snaps a new snap continues.
extension Stitcher {
    struct Neighbor {
        let candidate: Int
        /// The new snap sits above the candidate (the user scrolled up).
        let isAbove: Bool
        let match: StitchMatch
    }

    /// At this confidence the search stops: usually the user just scrolled down.
    private static let certainConfidence = 0.98

    /// Compares `image` with `candidates` (newest first) in both directions. The most
    /// confident match wins: on repetitive pages a wrong direction can pass with a small
    /// overlap. Without a match, `reason` says why.
    static func neighbor(of image: CGImage, in candidates: [CGImage], threshold: Double)
        -> (neighbor: Neighbor?, reason: NoOverlapReason?) {
        var best: Neighbor?
        var reason: NoOverlapReason?

        /// Returns true when the search can stop.
        func consider(_ outcome: StitchOutcome, candidate: Int, isAbove: Bool) -> Bool {
            switch outcome {
            case let .stitched(match):
                if match.confidence > (best?.match.confidence ?? 0) {
                    best = Neighbor(candidate: candidate, isAbove: isAbove, match: match)
                }
            case let .noOverlap(why):
                if reason == nil, !isAbove { reason = why }
            }
            return (best?.match.confidence ?? 0) >= certainConfidence
        }
        func isCertain(_ outcome: StitchOutcome) -> Bool {
            if case let .stitched(match) = outcome { return match.confidence >= certainConfidence }
            return false
        }
        /// `above` is nil when `below` already settles the search.
        func compare(with candidate: CGImage) -> (below: StitchOutcome, above: StitchOutcome?) {
            let below = match(previous: candidate, current: image, threshold: threshold)
            return (below, isCertain(below) ? nil : match(previous: image, current: candidate, threshold: threshold))
        }
        func search(_ results: [(below: StitchOutcome, above: StitchOutcome?)], from first: Int) -> Bool {
            for (offset, result) in results.enumerated() {
                if consider(result.below, candidate: first + offset, isAbove: false) { return true }
                if let above = result.above, consider(above, candidate: first + offset, isAbove: true) { return true }
            }
            return false
        }

        // The previous snap almost always matches. Only otherwise are the older ones
        // compared, all at once; their results are still weighed newest first.
        guard let newest = candidates.first else { return (nil, nil) }
        if !search([compare(with: newest)], from: 0), candidates.count > 1 {
            let older = Array(candidates.dropFirst())
            var results = [(below: StitchOutcome, above: StitchOutcome?)?](repeating: nil, count: older.count)
            results.withUnsafeMutableBufferPointer { buffer in
                nonisolated(unsafe) let slots = buffer // each iteration writes only its own slot
                DispatchQueue.concurrentPerform(iterations: older.count) { slots[$0] = compare(with: older[$0]) }
            }
            _ = search(results.map { $0! }, from: 1)
        }
        return (best, best == nil ? reason : nil)
    }
}
