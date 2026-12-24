import CoreGraphics
import Foundation

/// Finds source code and terminal output among recognized text lines.
///
/// Vision returns code as ordinary paragraphs without indentation. Two things give it away
/// together: every character is equally wide, and the lines contain programming syntax.
/// Either alone is not enough (long prose lines have similar average widths, too). The
/// indentation is then rebuilt from each line's left edge.
enum CodeDetector {
    struct Row {
        var text: String
        var box: CGRect
    }

    /// Returns code blocks with indented lines, top to bottom, and the indices of the lines they use.
    /// Boxes are normalized with the origin at the bottom left.
    static func extract(from lines: [(text: String, box: CGRect)])
        -> (blocks: [(rows: [Row], indices: [Int])], used: Set<Int>) {
        var blocks: [(rows: [Row], indices: [Int])] = []
        for run in runs(visualRows(lines)) {
            guard isCode(run), let block = layOut(run) else { continue }
            blocks.append((block, run.flatMap(\.indices)))
        }
        return (blocks, Set(blocks.flatMap(\.indices)))
    }

    /// Replaces the text of a code block with a second reading of the same area. Lines the
    /// second reading missed are kept from the first. Returns nil if that leaves nothing usable.
    static func merge(_ rows: [Row], with reading: [Row]) -> [Row]? {
        let missed = rows.filter { row in
            !row.text.isEmpty && !reading.contains { $0.box.minY < row.box.midY && $0.box.maxY > row.box.midY }
        }
        let lines = (reading + missed).map {
            (text: $0.text.trimmingCharacters(in: .whitespaces), box: $0.box)
        }.filter { !$0.text.isEmpty }
        return layOut(visualRows(lines))
    }

    /// One line on screen, possibly read as several pieces ("x = 1" and "# comment").
    private struct VisualRow {
        var pieces: [(text: String, box: CGRect)]
        var indices: [Int]
        var box: CGRect { pieces.reduce(CGRect.null) { $0.union($1.box) } }
        /// Width per character of the longest piece, nil when it is too short to tell.
        var characterWidth: Double? {
            guard let longest = pieces.max(by: { $0.text.count < $1.text.count }), longest.text.count >= 6 else { return nil }
            return Double(longest.box.width) / Double(longest.text.count)
        }
    }

    private static func visualRows(_ lines: [(text: String, box: CGRect)]) -> [VisualRow] {
        var rows: [VisualRow] = []
        for index in lines.indices.sorted(by: { lines[$0].box.midY > lines[$1].box.midY }) {
            let line = lines[index]
            if let last = rows.last, abs(last.box.midY - line.box.midY) < min(last.box.height, line.box.height) * 0.4 {
                rows[rows.count - 1].pieces.append(line)
                rows[rows.count - 1].indices.append(index)
            } else {
                rows.append(VisualRow(pieces: [line], indices: [index]))
            }
        }
        for index in rows.indices { rows[index].pieces.sort { $0.box.minX < $1.box.minX } }
        return rows
    }

    /// Splits the rows where the character width changes or a large gap separates them.
    private static func runs(_ rows: [VisualRow]) -> [[VisualRow]] {
        var result: [[VisualRow]] = []
        for row in rows {
            guard let run = result.last, let last = run.last,
                  last.box.minY - row.box.maxY < max(last.box.height, row.box.height) * 2.2,
                  isSameFont(row, median(run.compactMap(\.characterWidth)))
            else {
                result.append([row])
                continue
            }
            result[result.count - 1].append(row)
        }
        return result
    }

    private static func isSameFont(_ row: VisualRow, _ width: Double?) -> Bool {
        guard let width, let own = row.characterWidth else { return true } // "}" says nothing about the font
        return abs(own / width - 1) < 0.07
    }

    private static func isCode(_ run: [VisualRow]) -> Bool {
        let widths = run.compactMap(\.characterWidth)
        guard run.count >= 3, widths.count >= 2, let width = median(widths) else { return false }
        // Equal character widths; prose in a proportional font varies more from line to line.
        let deviation = median(widths.map { abs($0 / width - 1) }) ?? 1
        guard deviation < 0.03 else { return false }
        let syntax = run.filter { row in row.pieces.contains { hasSyntax($0.text) } }.count
        return syntax >= 2 && Double(syntax) >= Double(run.count) * 0.4
    }

    /// Rebuilds indentation, columns and empty lines from the positions.
    private static func layOut(_ run: [VisualRow]) -> [Row]? {
        guard let width = columnWidth(run) else { return nil }
        let left = run.map(\.box.minX).min()!
        // The distance between two neighboring lines; an empty line shows up as twice that.
        let pitch = zip(run, run.dropFirst()).map { Double($0.box.midY - $1.box.midY) }.min() ?? 0
        let indentation = snapped(run.map { Double($0.pieces[0].box.minX - left) / width })
        var rows: [Row] = []
        for (index, row) in run.enumerated() {
            if index > 0, pitch > 0, (Double(run[index - 1].box.midY - row.box.midY) / pitch).rounded() >= 2 {
                let y = (run[index - 1].box.minY + row.box.maxY) / 2
                rows.append(Row(text: "", box: CGRect(x: left, y: y, width: 0, height: 0)))
            }
            var text = String(repeating: " ", count: indentation[index])
            for (number, piece) in row.pieces.enumerated() {
                let column = Int((Double(piece.box.minX - left) / width).rounded())
                if number > 0 { text += String(repeating: " ", count: max(1, column - text.count)) }
                text += corrected(piece.text, columns: Int((Double(piece.box.width) / width).rounded()))
            }
            rows.append(Row(text: text, box: row.box))
        }
        return rows
    }

    /// Measured indentation is up to a column off. Code is indented in steps of four or two,
    /// so the step that fits every line is used; otherwise each line is rounded on its own.
    private static func snapped(_ columns: [Double]) -> [Int] {
        for (step, tolerance) in [(4.0, 1.0), (2.0, 0.6)] {
            let steps = columns.map { ($0 / step).rounded() }
            if zip(columns, steps).allSatisfy({ abs($0 - $1 * step) <= tolerance }) { return steps.map { Int($0 * step) } }
        }
        return columns.map { Int($0.rounded()) }
    }

    /// Width of one character. Recognized boxes have a margin that makes short lines look
    /// wider, so the slope over all lines is used, not the average.
    private static func columnWidth(_ run: [VisualRow]) -> Double? {
        guard let rough = median(run.compactMap(\.characterWidth)) else { return nil }
        let points = run.flatMap(\.pieces).map { (count: Double($0.text.count), width: Double($0.box.width)) }
        let meanCount = points.reduce(0) { $0 + $1.count } / Double(points.count)
        let meanWidth = points.reduce(0) { $0 + $1.width } / Double(points.count)
        let variance = points.reduce(0) { $0 + ($1.count - meanCount) * ($1.count - meanCount) }
        guard variance > 0 else { return rough }
        let slope = points.reduce(0) { $0 + ($1.count - meanCount) * ($1.width - meanWidth) } / variance
        return abs(slope / rough - 1) < 0.1 ? slope : rough
    }

    private static let typographic: [Character: Character] = [
        "›": ">", "‹": "<", "“": "\"", "”": "\"", "„": "\"", "‘": "'", "’": "'", "‚": ",",
    ]

    /// Undoes what recognition does to code: typographic characters, and a space before
    /// "(" that the width of the line has no room for.
    private static func corrected(_ text: String, columns: Int) -> String {
        var text = String(text.map { typographic[$0] ?? $0 })
        while text.count > columns, let match = text.firstMatch(of: /\w( )\(/) {
            text.removeSubrange(match.1.startIndex..<match.1.endIndex)
        }
        return text
    }

    nonisolated(unsafe) private static let syntax =
        /[{};]\s*$|[({\[,]\s*$|^\s*[)}\]]|\w\(.*\)|\s[-+*\/%&|]?=\s|[=!<>]=|=>|->|::|&&|\|\||<\/?\w+[^<]*>|^\s*(\$|%|#!|\/\/|\/\*|--?\w)|^\s*["'][\w-]+["']\s*:|^\s*(- )?[a-z][\w.-]*\s?:(\s|$)|^\s*(#include|import|from|def|class|func|fn|let|var|const|return|struct|enum|public|private|static|elif|else|try|except|SELECT|FROM|WHERE|sudo|git|npm|brew|pip|cd|curl|docker|kubectl)\b/

    private static func hasSyntax(_ text: String) -> Bool { text.firstMatch(of: syntax) != nil }

    private static func median(_ values: [Double]) -> Double? {
        values.isEmpty ? nil : values.sorted()[values.count / 2]
    }
}
