import Foundation

/// Structural Markdown element produced by the serializer.
enum MarkdownBlock: Equatable {
    case heading(level: Int, text: String)
    case paragraph(String)
    /// `start` is the number of the first item of an ordered list (lists cut by a snap edge keep their numbering).
    /// Items of a nested list start with one tab per level and keep their marker ("\t- Apples").
    case list(ordered: Bool, start: Int = 1, items: [String])
    case table(rows: [[String]])
    /// Source code or terminal output: lines with their indentation, kept as written.
    case code(lines: [String])

    var markdown: String {
        switch self {
        case let .heading(level, text):
            return String(repeating: "#", count: min(max(level, 1), 6)) + " " + Self.escaped(text)
        case let .paragraph(text):
            return Self.escaped(text, atLineStart: true)
        case let .list(ordered, start, items):
            var number = start - 1
            return items.enumerated().map { index, item in
                guard let nested = Self.nestedItem(item), index > 0 else {
                    number += 1
                    let text = Self.escaped(Self.nestedItem(item)?.text ?? item, atLineStart: true)
                    return ordered ? "\(number). \(text)" : "- \(text)"
                }
                // Four columns are inside "10." as well as inside "-".
                let indent = String(repeating: "    ", count: nested.level)
                let text = Self.escaped(nested.text, atLineStart: true)
                // Markdown has no "a." lists: the letter becomes part of a bullet's text.
                let isMarkdown = nested.marker == "-" || nested.marker.first!.isNumber
                return indent + (isMarkdown ? "" : "- ") + nested.marker + " " + text
            }.joined(separator: "\n")
        case let .table(rows):
            guard let header = rows.first else { return "" }
            let columns = rows.map(\.count).max() ?? header.count
            func line(_ cells: [String]) -> String {
                let padded = cells + Array(repeating: "", count: max(0, columns - cells.count))
                return "| " + padded.map { Self.escaped($0).replacingOccurrences(of: "|", with: "\\|") }.joined(separator: " | ") + " |"
            }
            var out = [line(header), "|" + Array(repeating: " --- |", count: columns).joined()]
            out += rows.dropFirst().map(line)
            return out.joined(separator: "\n")
        case let .code(lines):
            // The fence must be longer than any run of backticks in the code.
            var fence = "```"
            while lines.contains(where: { $0.contains(fence) }) { fence += "`" }
            return ([fence] + lines + [fence]).joined(separator: "\n")
        }
    }

    /// Level, marker and text of an item in a nested list, nil for one of the list itself.
    static func nestedItem(_ item: String) -> (level: Int, marker: String, text: String)? {
        let level = item.prefix { $0 == "\t" }.count
        guard level > 0 else { return nil }
        let parts = item.dropFirst(level).split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
        return (level, String(parts[0]), parts.count > 1 ? String(parts[1]) : "")
    }

    /// How many of the items the list itself numbers.
    static func numberedCount(_ items: [String]) -> Int { items.count { !$0.hasPrefix("\t") } }

    nonisolated(unsafe) private static let special = /[\\`*]|\b_+|_+\b|_{2,}|~~|\[(?=[^\]]*\]\()|<(?=[A-Za-z\/!?])|&(?=#?\w+;)/
    nonisolated(unsafe) private static let blockStart = /^(#{1,6}(?=\s|$)|>|[-+](?=\s|$)|-{3,}$|={3,}$)/
    nonisolated(unsafe) private static let numberStart = /^(\d{1,9})([.)])(?=\s|$)/

    /// Screen text as literal Markdown: characters that would format it get a backslash.
    static func escaped(_ text: String, atLineStart: Bool = false) -> String {
        var s = text.replacing(special) { match in match.0.map { "\\\($0)" }.joined() }
        if atLineStart {
            s = s.replacing(blockStart, maxReplacements: 1) { "\\\($0.0)" }
            s = s.replacing(numberStart, maxReplacements: 1) { "\($0.1)\\\($0.2)" }
        }
        return s
    }

    /// Plain text used for seam comparison.
    var plainText: String {
        switch self {
        case let .heading(_, text), let .paragraph(text): return text
        case let .list(_, _, items): return items.map { MarkdownBlock.nestedItem($0)?.text ?? $0 }.joined(separator: "\n")
        case let .table(rows): return rows.map { $0.joined(separator: " ") }.joined(separator: "\n")
        case let .code(lines): return lines.joined(separator: "\n")
        }
    }

    static func render(_ blocks: [MarkdownBlock]) -> String {
        blocks.map(\.markdown).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}

/// A block with its vertical extent in the snap it was read from (pixel rows, top = 0).
struct PositionedBlock: Equatable {
    let block: MarkdownBlock
    let top: Double
    let bottom: Double
    /// Text lines of a paragraph or list item, or table rows, so a cut can fall inside.
    var lines: [Line] = []

    struct Line: Equatable {
        let cells: [String]
        let top: Double
        let bottom: Double
        let left: Double
        let right: Double
        var center: Double { (top + bottom) / 2 }
    }

    func moved(by rows: Double) -> PositionedBlock {
        PositionedBlock(block: block, top: top + rows, bottom: bottom + rows, lines: lines.map {
            Line(cells: $0.cells, top: $0.top + rows, bottom: $0.bottom + rows, left: $0.left, right: $0.right)
        })
    }

    /// The part between two cut rows, nil if nothing is left.
    func trimmed(from lower: Double, to upper: Double) -> MarkdownBlock? {
        func isInside(_ y: Double) -> Bool { y >= lower && y < upper }
        let kept = lines.filter { isInside($0.center) }
        if lines.count < 2 { return isInside(center) ? block : nil }
        if kept.count == lines.count { return block }
        guard !kept.isEmpty else { return nil }
        switch block {
        case .table: return .table(rows: kept.map(\.cells))
        case .code: return .code(lines: kept.map { $0.cells[0] })
        case let .list(ordered, start, items):
            let text = TextJoiner.joinLines(kept.map { $0.cells[0] })
            guard kept[0] == lines[0] else { return .paragraph(text) }
            let nested = items.first.flatMap(Self.nestedPrefix) ?? ""
            return .list(ordered: ordered, start: start, items: [nested + text])
        default: return .paragraph(TextJoiner.joinLines(kept.map { $0.cells[0] }))
        }
    }

    /// Tabs and marker of a nested item ("\t- ").
    private static func nestedPrefix(_ item: String) -> String? {
        MarkdownBlock.nestedItem(item).map { String(repeating: "\t", count: $0.level) + $0.marker + " " }
    }

    /// Moves the cut between two stitched snaps to the nearest row that splits no block of
    /// either one. `cut` and the result are rows of the upper snap; without such a row the
    /// cut stays where it is and `trimmed` splits the block between two lines.
    static func alignedCut(_ cut: Double, upper: [PositionedBlock], lower: [PositionedBlock],
                           offset: Double, upperHeight: Double) -> Double {
        let slack = 3.0
        let spans = upper.map { ($0.top, $0.bottom) } + lower.map { ($0.top + offset, $0.bottom + offset) }
        let rows = [cut] + spans.flatMap { [$0.0 - slack, $0.1 + slack] }
        return rows.filter { row in
            row > offset + slack && row < upperHeight - slack
                && !spans.contains { $0.0 + slack < row && row < $0.1 - slack }
        }.min { abs($0 - cut) < abs($1 - cut) } ?? cut
    }

    var center: Double { (top + bottom) / 2 }
}
