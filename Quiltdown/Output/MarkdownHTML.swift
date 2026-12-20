import Foundation

/// Minimal Markdown → HTML conversion for Apple Notes (headings, paragraphs,
/// lists, pipe tables, bold, italic, inline code).
enum MarkdownHTML {
    static func html(_ markdown: String) -> String {
        let lines = markdown.components(separatedBy: .newlines)
        var html: [String] = []
        var paragraph: [String] = []
        var listItems: [String] = []
        var listOrdered = false
        var tableRows: [[String]] = []

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            html.append("<p>\(inline(paragraph.joined(separator: " ")))</p>")
            paragraph = []
        }
        func flushList() {
            guard !listItems.isEmpty else { return }
            let tag = listOrdered ? "ol" : "ul"
            html.append("<\(tag)>" + listItems.map { "<li>\(inline($0))</li>" }.joined() + "</\(tag)>")
            listItems = []
        }
        func flushTable() {
            guard !tableRows.isEmpty else { return }
            var out = "<table border=\"1\" cellpadding=\"4\" style=\"border-collapse:collapse\">"
            for (index, row) in tableRows.enumerated() {
                let tag = index == 0 ? "th" : "td"
                out += "<tr>" + row.map { "<\(tag)>\(inline($0))</\(tag)>" }.joined() + "</tr>"
            }
            html.append(out + "</table>")
            tableRows = []
        }
        func flushAll() { flushParagraph(); flushList(); flushTable() }

        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { flushAll(); continue }

            if let match = line.firstMatch(of: /^(#{1,6})\s+(.*)$/) {
                flushAll()
                let level = match.1.count
                html.append("<h\(level)>\(inline(String(match.2)))</h\(level)>")
            } else if line.hasPrefix("|") {
                flushParagraph(); flushList()
                if line.firstMatch(of: /^\|[\s:|-]+\|?$/) != nil, line.contains("-") { continue } // separator row
                var cells = line.split(separator: "|", omittingEmptySubsequences: false).map {
                    $0.trimmingCharacters(in: .whitespaces)
                }
                if cells.first == "" { cells.removeFirst() }
                if cells.last == "" { cells.removeLast() }
                tableRows.append(cells)
            } else if let match = line.firstMatch(of: /^[-*+]\s+(.*)$/) {
                flushParagraph(); flushTable()
                if !listItems.isEmpty && listOrdered { flushList() }
                listOrdered = false
                listItems.append(String(match.1))
            } else if let match = line.firstMatch(of: /^\d{1,3}[.)]\s+(.*)$/) {
                flushParagraph(); flushTable()
                if !listItems.isEmpty && !listOrdered { flushList() }
                listOrdered = true
                listItems.append(String(match.1))
            } else {
                flushList(); flushTable()
                paragraph.append(line)
            }
        }
        flushAll()
        return html.joined(separator: "\n")
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func inline(_ text: String) -> String {
        var s = escape(text).replacingOccurrences(of: "\\|", with: "|")
        s = s.replacing(/`([^`]+)`/) { "<code>\($0.1)</code>" }
        s = s.replacing(/\*\*([^*]+)\*\*/) { "<b>\($0.1)</b>" }
        s = s.replacing(/(^|[^\w*])\*([^*\s][^*]*)\*(?![\w*])/) { "\($0.1)<i>\($0.2)</i>" }
        return s
    }
}
