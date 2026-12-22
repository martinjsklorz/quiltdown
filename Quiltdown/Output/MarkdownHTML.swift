import Foundation

/// Minimal Markdown → HTML conversion for Apple Notes (headings, paragraphs,
/// lists, pipe tables, bold, italic, inline code).
enum MarkdownHTML {
    // Compiling a regular expression takes far longer than matching a line, so each is built once.
    nonisolated(unsafe) private static let heading = /^(#{1,6})\s+(.*)$/
    nonisolated(unsafe) private static let tableSeparator = /^\|[\s:|-]+\|?$/
    nonisolated(unsafe) private static let bulletItem = /^[-*+]\s+(.*)$/
    nonisolated(unsafe) private static let numberedItem = /^\d{1,3}[.)]\s+(.*)$/
    nonisolated(unsafe) private static let code = /`([^`]+)`/
    nonisolated(unsafe) private static let bold = /\*\*([^*]+)\*\*/
    nonisolated(unsafe) private static let italic = /(^|[^\w*])\*([^*\s][^*]*)\*(?![\w*])/

    static func html(_ markdown: String) -> String {
        let lines = markdown.unicodeScalars.split(omittingEmptySubsequences: false) { newlines.contains($0) }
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
            let line = trim(raw)
            if line.isEmpty { flushAll(); continue }

            // The first character rules out most patterns before a regular expression runs.
            if line.hasPrefix("#"), let match = line.firstMatch(of: heading) {
                flushAll()
                let level = match.1.count
                html.append("<h\(level)>\(inline(String(match.2)))</h\(level)>")
            } else if line.hasPrefix("|") {
                flushParagraph(); flushList()
                if line.contains("-"), line.firstMatch(of: tableSeparator) != nil { continue } // separator row
                var cells = line.split(separator: "|", omittingEmptySubsequences: false).map {
                    $0.trimmingCharacters(in: .whitespaces)
                }
                if cells.first == "" { cells.removeFirst() }
                if cells.last == "" { cells.removeLast() }
                tableRows.append(cells)
            } else if "-*+".contains(line.first!), let match = line.firstMatch(of: bulletItem) {
                flushParagraph(); flushTable()
                if !listItems.isEmpty && listOrdered { flushList() }
                listOrdered = false
                listItems.append(String(match.1))
            } else if line.first!.isNumber, let match = line.firstMatch(of: numberedItem) {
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

    private static let newlines: Set<Unicode.Scalar> = ["\n", "\u{0B}", "\u{0C}", "\r", "\u{85}", "\u{2028}", "\u{2029}"]

    private static func trim(_ line: Substring.UnicodeScalarView) -> String {
        func isPlain(_ scalar: Unicode.Scalar?) -> Bool {
            guard let scalar else { return true }
            return scalar.value < 0x80 && scalar != " " && scalar != "\t"
        }
        let text = String(line)
        return isPlain(line.first) && isPlain(line.last) ? text : text.trimmingCharacters(in: .whitespaces)
    }

    static func escape(_ text: String) -> String {
        guard text.utf8.contains(where: { "&<>\"".utf8.contains($0) }) else { return text }
        return text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func inline(_ text: String) -> String {
        var s = escape(text)
        if s.utf8.contains(UInt8(ascii: "\\")) { s = s.replacingOccurrences(of: "\\|", with: "|") }
        if s.utf8.contains(UInt8(ascii: "`")) { s = s.replacing(code) { "<code>\($0.1)</code>" } }
        guard s.utf8.contains(UInt8(ascii: "*")) else { return s }
        s = s.replacing(bold) { "<b>\($0.1)</b>" }
        s = s.replacing(italic) { "\($0.1)<i>\($0.2)</i>" }
        return s
    }
}
