import Foundation

/// Line and paragraph joining rules (FR19).
enum TextJoiner {
    /// Words after a trailing hyphen that mean the hyphen is a suspended compound
    /// ("Arbeits- und Lebenszeit", "pre- and post-processing"), not a line-break split.
    private static let conjunctions: Set<String> = ["und", "oder", "bzw", "bzw.", "sowie", "and", "or", "to", "bis"]

    /// Joins OCR lines of one paragraph into a single line, repairing hyphenation.
    static func joinLines(_ lines: [String]) -> String {
        var result = ""
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            result = append(result, line)
        }
        return collapseSpaces(result)
    }

    /// Appends `next` to `text` as the continuation of the same sentence.
    static func append(_ text: String, _ next: String) -> String {
        guard !text.isEmpty else { return next }
        guard !next.isEmpty else { return text }
        if text.hasSuffix("-"), !text.hasSuffix(" -"), !text.hasSuffix("--") {
            let firstWord = next.split(separator: " ").first.map(String.init) ?? ""
            let first = next.first!
            if conjunctions.contains(firstWord.lowercased()) {
                return text + " " + next           // "Arbeits- und"
            } else if first.isLowercase {
                return String(text.dropLast()) + next // "Doku-" + "mentation"
            } else {
                return text + next                  // "Software-" + "Entwicklung"
            }
        }
        if text.hasSuffix("\u{00AD}") { // soft hyphen
            return String(text.dropLast()) + next
        }
        return text + " " + next
    }

    /// Whether `text` ends mid-sentence, so a following block that starts lowercase continues it.
    static func endsMidSentence(_ text: String) -> Bool {
        guard let last = text.trimmingCharacters(in: .whitespaces).last else { return false }
        return !".!?:;)\"”“»«…".contains(last)
    }

    static func startsLowercase(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespaces).first?.isLowercase ?? false
    }

    static func collapseSpaces(_ text: String) -> String {
        text.replacingOccurrences(of: "[ \\t]{2,}", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// Lowercased letters and digits only, for fuzzy comparison.
    static func normalized(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    private static func digitRuns(_ text: String) -> [Substring] {
        text.split(whereSeparator: { !$0.isNumber })
    }

    /// Similarity in 0...1 based on Levenshtein distance of normalized strings.
    /// Lines that differ in their numbers ("Line 27" vs "Line 28", "€40" vs "€50") are
    /// never considered the same, however similar the rest is.
    static func similarity(_ a: String, _ b: String) -> Double {
        if digitRuns(a) != digitRuns(b) { return 0 }
        let x = Array(normalized(a)), y = Array(normalized(b))
        if x.isEmpty && y.isEmpty { return 1 }
        if x.isEmpty || y.isEmpty { return 0 }
        // Quick reject on very different lengths.
        let longer = max(x.count, y.count)
        if Double(abs(x.count - y.count)) / Double(longer) > 0.2 { return 0 }
        var previous = Array(0...y.count)
        var current = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            current[0] = i
            for j in 1...y.count {
                let cost = x[i - 1] == y[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
            }
            swap(&previous, &current)
        }
        return 1 - Double(previous[y.count]) / Double(longer)
    }
}
