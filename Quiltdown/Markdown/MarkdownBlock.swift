import Foundation

/// Structural Markdown element produced by the serializer.
enum MarkdownBlock: Equatable {
    case heading(level: Int, text: String)
    case paragraph(String)
    /// `start` is the number of the first item of an ordered list (lists cut by a snap edge keep their numbering).
    case list(ordered: Bool, start: Int = 1, items: [String])
    case table(rows: [[String]])

    var markdown: String {
        switch self {
        case let .heading(level, text):
            return String(repeating: "#", count: min(max(level, 1), 6)) + " " + text
        case let .paragraph(text):
            return text
        case let .list(ordered, start, items):
            return items.enumerated()
                .map { ordered ? "\(start + $0.offset). \($0.element)" : "- \($0.element)" }
                .joined(separator: "\n")
        case let .table(rows):
            guard let header = rows.first else { return "" }
            let columns = rows.map(\.count).max() ?? header.count
            func line(_ cells: [String]) -> String {
                let padded = cells + Array(repeating: "", count: max(0, columns - cells.count))
                return "| " + padded.map { $0.replacingOccurrences(of: "|", with: "\\|") }.joined(separator: " | ") + " |"
            }
            var out = [line(header), "|" + Array(repeating: " --- |", count: columns).joined()]
            out += rows.dropFirst().map(line)
            return out.joined(separator: "\n")
        }
    }

    /// Plain text used for seam comparison.
    var plainText: String {
        switch self {
        case let .heading(_, text), let .paragraph(text): return text
        case let .list(_, _, items): return items.joined(separator: "\n")
        case let .table(rows): return rows.map { $0.joined(separator: " ") }.joined(separator: "\n")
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

    var center: Double { (top + bottom) / 2 }
}
