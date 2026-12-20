import Foundation

/// Joins the blocks of consecutive tiles and pages into one document (FR19).
///
/// At every seam it drops near-identical content that appears on both sides
/// (a safety net for stitch cuts and for snaps that were not stitched) and
/// continues paragraphs, lists and tables that run across the seam.
enum DocumentAssembler {
    static func join(_ parts: [[MarkdownBlock]]) -> [MarkdownBlock] {
        var result: [MarkdownBlock] = []
        for part in parts {
            result = joinSeam(result, part)
        }
        return demoteExtraTitles(result)
    }

    static func joinSeam(_ previous: [MarkdownBlock], _ next: [MarkdownBlock]) -> [MarkdownBlock] {
        guard !previous.isEmpty else { return next }
        var next = next
        var previous = previous

        // 1. Text repeated on both sides of the seam (the snaps overlapped in text, even
        //    if not in pixels). Compared line by line (paragraphs, headings, list items,
        //    table rows), so it matches even when each side was structured differently.
        //    The last line of `previous` and the first of `next` may be cut off at the
        //    snap edge, so one partial line on each side may be skipped.
        let tail = lines(of: previous).suffix(maxRepeatedRun)
        let head = lines(of: next).prefix(maxRepeatedRun)
        if let overlap = repeatedRun(Array(tail), Array(head)) {
            next = dropLeadingLines(next, count: overlap.skipNext + overlap.length)
            if overlap.skipPrevious > 0 {
                // The partial line at the end of `previous` is shown in full in `next`.
                previous = dropTrailingLine(previous)
            }
        }
        // 2. Continuations across the seam.
        // A list continued by lines that carry list markers ("3. …", "- …"), e.g. when
        // one side was cleaned up and the other kept as plain lines.
        if case let .list(ordered, start, items)? = previous.last {
            var items = items
            while case let .paragraph(text)? = next.first,
                  let item = listItem(text, ordered: ordered) {
                items.append(item)
                next.removeFirst()
            }
            previous[previous.count - 1] = .list(ordered: ordered, start: start, items: items)
        }
        guard let first = next.first, let last = previous.last else { return previous + next }

        switch (last, first) {
        case let (.paragraph(a), .paragraph(b)):
            let trimmed = dropWordOverlap(a, b)
            if trimmed.isEmpty {
                next.removeFirst()
            } else if trimmed != b || (TextJoiner.endsMidSentence(a) && TextJoiner.startsLowercase(trimmed)) {
                previous[previous.count - 1] = .paragraph(TextJoiner.append(a, trimmed))
                next.removeFirst()
            }
        case let (.list(orderedA, startA, itemsA), .list(orderedB, _, itemsB)) where orderedA == orderedB:
            previous[previous.count - 1] = .list(ordered: orderedA, start: startA, items: mergeRuns(itemsA, itemsB) { $0 })
            next.removeFirst()
        case let (.table(rowsA), .table(rowsB))
            where (rowsA.first?.count ?? 0) == (rowsB.first?.count ?? -1):
            var body = rowsB
            if let headerA = rowsA.first, let headerB = body.first,
               TextJoiner.similarity(headerA.joined(separator: " "), headerB.joined(separator: " ")) >= 0.9 {
                body.removeFirst() // repeated table header on the next page
            }
            previous[previous.count - 1] = .table(rows: mergeRuns(rowsA, body) { $0.joined(separator: " ") })
            next.removeFirst()
        default:
            break
        }
        return previous + next
    }

    private static let maxRepeatedRun = 60

    /// Comparable text lines of blocks: one per heading/paragraph, list item or table row.
    private static func lines(of blocks: [MarkdownBlock]) -> [String] {
        blocks.flatMap(lines(of:))
    }

    private static func lines(of block: MarkdownBlock) -> [String] {
        switch block {
        case let .heading(_, text), let .paragraph(text): return [stripListMarker(text)]
        case let .list(_, _, items): return items.map(stripListMarker)
        case let .table(rows): return rows.map { stripListMarker($0.filter { !$0.isEmpty }.joined(separator: " ")) }
        }
    }

    /// List numbering is structure: "1. Daten" in a paragraph equals the list item "Daten".
    private static func stripListMarker(_ text: String) -> String {
        text.replacingOccurrences(of: "^\\s*([•●▪◦‣*+–-]|\\d{1,3}[.)])\\s+", with: "", options: .regularExpression)
    }

    /// The item text if `text` starts with a marker matching the list kind.
    private static func listItem(_ text: String, ordered: Bool) -> String? {
        let pattern = ordered ? "^\\s*\\d{1,3}[.)]\\s+" : "^\\s*[•●▪◦‣*+–-]\\s+"
        guard let range = text.range(of: pattern, options: .regularExpression) else { return nil }
        let item = String(text[range.upperBound...])
        return item.isEmpty ? nil : item
    }

    /// Removes the first `count` lines from `blocks`, trimming a list or table that is
    /// only partly covered.
    private static func dropLeadingLines(_ blocks: [MarkdownBlock], count: Int) -> [MarkdownBlock] {
        var remaining = count
        var result = blocks[...]
        while remaining > 0, let first = result.first {
            let n = lines(of: first).count
            if n <= remaining {
                result.removeFirst()
                remaining -= n
                continue
            }
            switch first {
            case let .list(ordered, start, items):
                result[result.startIndex] = .list(ordered: ordered, start: start + remaining, items: Array(items.dropFirst(remaining)))
            case let .table(rows):
                result[result.startIndex] = .table(rows: Array(rows.dropFirst(remaining)))
            default:
                result.removeFirst()
            }
            remaining = 0
        }
        return Array(result)
    }

    private static func dropTrailingLine(_ blocks: [MarkdownBlock]) -> [MarkdownBlock] {
        var result = blocks
        guard let last = result.last else { return result }
        switch last {
        case let .list(ordered, start, items) where items.count > 1:
            result[result.count - 1] = .list(ordered: ordered, start: start, items: Array(items.dropLast()))
        case let .table(rows) where rows.count > 1:
            result[result.count - 1] = .table(rows: Array(rows.dropLast()))
        default:
            result.removeLast()
        }
        return result
    }

    /// Finds the longest run of lines at the end of `previous` (optionally ignoring its
    /// last line) that matches the start of `next` (optionally ignoring its first line).
    private static func repeatedRun(_ previous: [String], _ next: [String])
        -> (length: Int, skipPrevious: Int, skipNext: Int)? {
        var best: (length: Int, skipPrevious: Int, skipNext: Int)?
        for skipPrevious in 0...1 {
            for skipNext in 0...1 {
                let available = min(previous.count - skipPrevious, next.count - skipNext)
                guard available >= 1 else { continue }
                for k in stride(from: available, through: 1, by: -1) {
                    if let current = best, k <= current.length { break }
                    let tail = previous[(previous.count - skipPrevious - k)..<(previous.count - skipPrevious)]
                    let head = next[skipNext..<(skipNext + k)]
                    guard zip(tail, head).allSatisfy({ TextJoiner.similarity($0, $1) >= 0.9 }) else { continue }
                    // A single short line (e.g. "Agenda") repeated on two slides is not proof of overlap.
                    let characters = head.reduce(0) { $0 + TextJoiner.normalized($1).count }
                    let substantial = (k > 1 && characters >= 12) || characters >= 20
                    // A skipped edge line must be a cut-off piece of its full version on the
                    // other side: the line right after the run in `next`, or right before it in `previous`.
                    var skipsPlausible = true
                    if skipPrevious == 1 {
                        let fullIndex = skipNext + k
                        skipsPlausible = fullIndex < next.count && isFragment(previous[previous.count - 1], of: next[fullIndex])
                    }
                    if skipsPlausible && skipNext == 1 {
                        let fullIndex = previous.count - skipPrevious - k - 1
                        skipsPlausible = fullIndex >= 0 && isFragment(next[0], of: previous[fullIndex])
                    }
                    if substantial && skipsPlausible {
                        best = (k, skipPrevious, skipNext)
                        break
                    }
                }
            }
        }
        return best
    }

    /// Whether `fragment` is a cut-off piece of `full` (its words contained in it).
    private static func isFragment(_ fragment: String, of full: String) -> Bool {
        let f = TextJoiner.normalized(fragment)
        let w = TextJoiner.normalized(full)
        guard !f.isEmpty, f.count <= w.count + 4 else { return false }
        if w.hasPrefix(f) || w.hasSuffix(f) { return true }
        // OCR of a half-visible line differs slightly: compare by word overlap.
        let fw = Set(fragment.lowercased().split(separator: " "))
        let ww = Set(full.lowercased().split(separator: " "))
        guard !fw.isEmpty else { return false }
        return Double(fw.intersection(ww).count) / Double(fw.count) >= 0.6
    }

    /// Appends `b` to `a`, skipping a prefix of `b` that repeats a suffix of `a`.
    private static func mergeRuns<T>(_ a: [T], _ b: [T], text: (T) -> String) -> [T] {
        let maxK = min(a.count, b.count)
        guard maxK > 0 else { return a + b }
        for k in stride(from: maxK, through: 1, by: -1) {
            let same = zip(a.suffix(k), b.prefix(k)).allSatisfy {
                TextJoiner.similarity(text($0), text($1)) >= 0.9
            }
            if same { return a + b.dropFirst(k) }
        }
        return a + b
    }

    /// If `b` begins with the last words of `a` (at least 6), returns `b` without them.
    private static func dropWordOverlap(_ a: String, _ b: String) -> String {
        let wa = a.split(separator: " ").map(String.init)
        let wb = b.split(separator: " ").map(String.init)
        let maxM = min(wa.count, wb.count, 80)
        guard maxM >= 6 else { return b }
        for m in stride(from: maxM, through: 6, by: -1) {
            let same = zip(wa.suffix(m), wb.prefix(m)).allSatisfy {
                TextJoiner.normalized($0) == TextJoiner.normalized($1)
            }
            if same { return wb.dropFirst(m).joined(separator: " ") }
        }
        return b
    }

    /// Only the first title stays `#`; later page titles become `##`.
    private static func demoteExtraTitles(_ blocks: [MarkdownBlock]) -> [MarkdownBlock] {
        var seenTitle = false
        return blocks.map { block in
            guard case let .heading(1, text) = block else { return block }
            if seenTitle { return .heading(level: 2, text: text) }
            seenTitle = true
            return block
        }
    }
}
