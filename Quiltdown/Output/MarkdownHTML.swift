import Foundation

/// HTML for Apple Notes and rich-text copies. It is written from the blocks, not from
/// their Markdown, so text that looks like Markdown ("a | b", "*.txt") stays as it is.
enum MarkdownHTML {
    static func html(_ blocks: [MarkdownBlock]) -> String {
        blocks.map(html).joined(separator: "\n")
    }

    private static func html(_ block: MarkdownBlock) -> String {
        switch block {
        case let .heading(level, text):
            let tag = "h\(min(max(level, 1), 6))"
            return "<\(tag)>\(escape(text))</\(tag)>"
        case let .paragraph(text):
            return "<p>\(escape(text))</p>"
        case let .list(ordered, start, items):
            return list(ordered: ordered, start: start, items: items)
        case let .table(rows):
            let columns = rows.map(\.count).max() ?? 0
            let body = rows.enumerated().map { index, row in
                let tag = index == 0 ? "th" : "td"
                let cells = row + Array(repeating: "", count: columns - row.count)
                return "<tr>" + cells.map { "<\(tag)>\(escape($0))</\(tag)>" }.joined() + "</tr>"
            }.joined()
            return "<table border=\"1\" cellpadding=\"4\" style=\"border-collapse:collapse\">\(body)</table>"
        case let .code(lines):
            return "<pre>\(lines.map(escape).joined(separator: "\n"))</pre>"
        }
    }

    private static func list(ordered: Bool, start: Int, items: [String]) -> String {
        let tag = ordered ? "ol" : "ul"
        var html = "<\(tag)" + (ordered && start != 1 ? " start=\"\(start)\"" : "") + ">"
        var level = 0
        for (index, item) in items.enumerated() {
            let nested = MarkdownBlock.nestedItem(item)
            let itemLevel = index == 0 ? 0 : min(nested?.level ?? 0, level + 1)
            if itemLevel > level {
                html += "<ul>"
            } else if index > 0 {
                html += "</li>" + String(repeating: "</ul></li>", count: level - itemLevel)
            }
            level = itemLevel
            // Nested lists are bullets; other markers ("a.") stay part of the text.
            let marker = nested.map { $0.marker == "-" ? "" : $0.marker + " " } ?? ""
            html += "<li>" + escape(marker + (nested?.text ?? item))
        }
        return html + "</li>" + String(repeating: "</ul></li>", count: level) + "</\(tag)>"
    }

    static func escape(_ text: String) -> String {
        guard text.utf8.contains(where: { "&<>\"".utf8.contains($0) }) else { return text }
        return text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
