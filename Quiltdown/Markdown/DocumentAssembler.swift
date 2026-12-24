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
            joinSeam(&result, part)
        }
        return demoteExtraTitles(result)
    }

    /// Appends `next` to `previous`. Only the end of `previous` is looked at, so the cost
    /// of a seam does not grow with the document.
    private static func joinSeam(_ previous: inout [MarkdownBlock], _ next: [MarkdownBlock]) {
        guard !previous.isEmpty else {
            previous = next
            return
        }
        var next = next
        defer { previous += next }

        // 1. Text repeated on both sides of the seam (the snaps overlapped in text, even
        //    if not in pixels). Compared line by line (paragraphs, headings, list items,
        //    table rows), so it matches even when each side was structured differently.
        //    The last line of `previous` and the first of `next` may be cut off at the
        //    snap edge, so one partial line on each side may be skipped.
        if let overlap = repeatedRun(lastLines(of: previous), firstLines(of: next)) {
            next = dropLeadingLines(next, count: overlap.skipNext + overlap.length)
            if overlap.skipPrevious > 0 {
                // The partial line at the end of `previous` is shown in full in `next`.
                dropTrailingLine(&previous)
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
        guard let first = next.first, let last = previous.last else { return }

        switch (last, first) {
        case let (.paragraph(a), .paragraph(b)):
            let trimmed = dropWordOverlap(a, b)
            if trimmed.isEmpty {
                next.removeFirst()
            } else if trimmed != b || (TextJoiner.endsMidSentence(a) && TextJoiner.startsLowercase(trimmed)) {
                previous[previous.count - 1] = .paragraph(TextJoiner.append(a, trimmed))
                next.removeFirst()
            }
        case let (.list(orderedA, startA, itemsA), .list(orderedB, startB, itemsB))
            where orderedA == orderedB && (!orderedA || startB > 1):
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
        case let (.code(linesA), .code(linesB)):
            previous[previous.count - 1] = .code(lines: mergeRuns(linesA, linesB) { $0 })
            next.removeFirst()
        default:
            break
        }
    }

    private static let maxRepeatedRun = 60

    /// Comparable text lines of blocks: one per heading/paragraph, list item or table row.
    private static func firstLines(of blocks: [MarkdownBlock]) -> [String] {
        var result: [String] = []
        for block in blocks where result.count < maxRepeatedRun { result += lines(of: block) }
        return Array(result.prefix(maxRepeatedRun))
    }

    private static func lastLines(of blocks: [MarkdownBlock]) -> [String] {
        var count = 0
        let start = blocks.lastIndex { block in
            count += lineCount(block)
            return count >= maxRepeatedRun
        } ?? 0
        return blocks[start...].flatMap(lines(of:)).suffix(maxRepeatedRun)
    }

    private static func lineCount(_ block: MarkdownBlock) -> Int {
        switch block {
        case .heading, .paragraph: return 1
        case let .list(_, _, items): return items.count
        case let .table(rows): return rows.count
        case let .code(lines): return lines.count
        }
    }

    private static func lines(of block: MarkdownBlock) -> [String] {
        switch block {
        case let .heading(_, text), let .paragraph(text): return [stripListMarker(text)]
        case let .list(_, _, items): return items.map { stripListMarker(MarkdownBlock.nestedItem($0)?.text ?? $0) }
        case let .table(rows): return rows.map { stripListMarker($0.filter { !$0.isEmpty }.joined(separator: " ")) }
        case let .code(lines): return lines
        }
    }

    /// List numbering is structure: "1. Daten" in a paragraph equals the list item "Daten".
    private static func stripListMarker(_ text: String) -> String {
        dropPrefix(listMarker, from: text) ?? text
    }

    private static let listMarker = prefixPattern("^\\s*([•●▪◦‣*+–-]|\\d{1,3}[.)])\\s+")
    private static let orderedMarker = prefixPattern("^\\s*\\d{1,3}[.)]\\s+")
    private static let bulletMarker = prefixPattern("^\\s*[•●▪◦‣*+–-]\\s+")

    private static func prefixPattern(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern) // constant patterns
    }

    /// `text` without the list marker `pattern` matches, nil if it has none.
    private static func dropPrefix(_ pattern: NSRegularExpression, from text: String) -> String? {
        guard mayStartWithMarker(text),
              let match = pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return nil }
        return String(text[range.upperBound...])
    }

    /// Cheap check that spares most lines the regular expression.
    private static func mayStartWithMarker(_ text: String) -> Bool {
        guard let first = text.unicodeScalars.first(where: { !$0.properties.isWhitespace }) else { return false }
        return "•●▪◦‣*+–-".unicodeScalars.contains(first) || first.properties.generalCategory == .decimalNumber
    }

    /// The item text if `text` starts with a marker matching the list kind.
    private static func listItem(_ text: String, ordered: Bool) -> String? {
        guard let item = dropPrefix(ordered ? orderedMarker : bulletMarker, from: text), !item.isEmpty else { return nil }
        return item
    }

    /// Removes the first `count` lines from `blocks`, trimming a list or table that is
    /// only partly covered.
    private static func dropLeadingLines(_ blocks: [MarkdownBlock], count: Int) -> [MarkdownBlock] {
        var remaining = count
        var result = blocks[...]
        while remaining > 0, let first = result.first {
            let n = lineCount(first)
            if n <= remaining {
                result.removeFirst()
                remaining -= n
                continue
            }
            switch first {
            case let .list(ordered, start, items):
                result[result.startIndex] = .list(ordered: ordered, start: start + MarkdownBlock.numberedCount(Array(items.prefix(remaining))),
                                                  items: Array(items.dropFirst(remaining)))
            case let .table(rows):
                result[result.startIndex] = .table(rows: Array(rows.dropFirst(remaining)))
            case let .code(lines):
                result[result.startIndex] = .code(lines: Array(lines.dropFirst(remaining)))
            default:
                result.removeFirst()
            }
            remaining = 0
        }
        return Array(result)
    }

    private static func dropTrailingLine(_ blocks: inout [MarkdownBlock]) {
        guard let last = blocks.last else { return }
        switch last {
        case let .list(ordered, start, items) where items.count > 1:
            blocks[blocks.count - 1] = .list(ordered: ordered, start: start, items: Array(items.dropLast()))
        case let .table(rows) where rows.count > 1:
            blocks[blocks.count - 1] = .table(rows: Array(rows.dropLast()))
        case let .code(lines) where lines.count > 1:
            blocks[blocks.count - 1] = .code(lines: Array(lines.dropLast()))
        default:
            blocks.removeLast()
        }
    }

    /// Finds the longest run of lines at the end of `previous` (optionally ignoring its
    /// last line) that matches the start of `next` (optionally ignoring its first line).
    private static func repeatedRun(_ previous: [String], _ next: [String])
        -> (length: Int, skipPrevious: Int, skipNext: Int)? {
        let previousKeys = previous.map(TextJoiner.ComparisonKey.init)
        let nextKeys = next.map(TextJoiner.ComparisonKey.init)
        var best: (length: Int, skipPrevious: Int, skipNext: Int)?
        for skipPrevious in 0...1 {
            for skipNext in 0...1 {
                let available = min(previous.count - skipPrevious, next.count - skipNext)
                guard available >= 1 else { continue }
                for k in stride(from: available, through: 1, by: -1) {
                    if let current = best, k <= current.length { break }
                    let tail = previousKeys[(previous.count - skipPrevious - k)..<(previous.count - skipPrevious)]
                    let head = nextKeys[skipNext..<(skipNext + k)]
                    guard zip(tail, head).allSatisfy(TextJoiner.isSimilar) else { continue }
                    // A single short line (e.g. "Agenda") repeated on two slides is not proof of overlap.
                    let characters = head.reduce(0) { $0 + $1.count }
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
        // "Results 2024" is not a cut-off "Results 2023".
        let numbers = fw.filter { $0.contains(where: \.isNumber) }
        guard numbers.isSubset(of: ww) else { return false }
        return Double(fw.intersection(ww).count) / Double(fw.count) >= 0.6
    }

    /// Appends `b` to `a`, skipping a prefix of `b` that repeats a suffix of `a`.
    private static func mergeRuns<T>(_ a: [T], _ b: [T], text: (T) -> String) -> [T] {
        let maxK = min(a.count, b.count)
        guard maxK > 0 else { return a + b }
        let keysA = a.suffix(maxK).map { TextJoiner.ComparisonKey(text($0)) }
        let keysB = b.prefix(maxK).map { TextJoiner.ComparisonKey(text($0)) }
        for k in stride(from: maxK, through: 1, by: -1) {
            if zip(keysA.suffix(k), keysB.prefix(k)).allSatisfy(TextJoiner.isSimilar) { return a + b.dropFirst(k) }
        }
        return a + b
    }

    /// If `b` begins with the last words of `a` (at least 6), returns `b` without them.
    private static func dropWordOverlap(_ a: String, _ b: String) -> String {
        let wa = a.split(separator: " ").map(String.init)
        let wb = b.split(separator: " ").map(String.init)
        let maxM = min(wa.count, wb.count, 80)
        guard maxM >= 6 else { return b }
        let endOfA = wa.suffix(maxM).map(TextJoiner.normalized)
        let startOfB = wb.prefix(maxM).map(TextJoiner.normalized)
        for m in stride(from: maxM, through: 6, by: -1) {
            if endOfA.suffix(m) == startOfB.prefix(m) { return wb.dropFirst(m).joined(separator: " ") }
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
