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
        var scalars = String.UnicodeScalarView()
        for scalar in text.lowercased().unicodeScalars where isAlphanumeric(scalar) { scalars.append(scalar) }
        return String(scalars)
    }

    private static let latinLimit = 0x300
    private static let latin = (0..<UInt32(latinLimit)).map { Unicode.Scalar($0)! }
    private static let latinAlphanumerics = latin.map(CharacterSet.alphanumerics.contains)
    private static let latinNumbers = latin.map { $0.properties.numericType != nil }
    /// Lowercase letter or digit, 0 for characters that normalization drops, nil for the
    /// one letter (İ) whose lowercase form is not a single Latin scalar.
    private static let latinNormalized: [UInt16?] = latin.map { scalar in
        guard latinAlphanumerics[Int(scalar.value)] else { return 0 }
        let lower = Array(scalar.properties.lowercaseMapping.unicodeScalars)
        return lower.count == 1 && lower[0].value < latinLimit ? UInt16(lower[0].value) : nil
    }

    private static func isAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value < latinLimit ? latinAlphanumerics[Int(scalar.value)] : CharacterSet.alphanumerics.contains(scalar)
    }

    /// The normalized scalars of a text whose letters are all Latin; nil for other texts.
    private static func normalizedLatin(_ text: String) -> [UInt16]? {
        var result: [UInt16] = []
        result.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            if scalar.value < latinLimit {
                guard let value = latinNormalized[Int(scalar.value)] else { return nil }
                if value != 0 { result.append(value) }
            } else if isAlphanumeric(scalar) {
                return nil
            }
        }
        return result
    }

    /// The runs of digits in `text`, separated by spaces.
    private static func numbers(in text: String) -> String {
        let hasNumber = text.unicodeScalars.contains {
            $0.value < latinLimit ? latinNumbers[Int($0.value)] : $0.properties.numericType != nil
        }
        return hasNumber ? text.split(whereSeparator: { !$0.isNumber }).joined(separator: " ") : ""
    }

    /// A line prepared for comparison, so comparing it with many others normalizes it once.
    struct ComparisonKey {
        /// Normalized characters. Below U+0300 (Latin without combining marks) every scalar
        /// is one character and is stored as its value.
        fileprivate enum Characters {
            case latin([UInt16])
            case other([Character])
        }

        fileprivate let characters: Characters
        fileprivate let numbers: String
        fileprivate let words: [String]
        /// "✓" and "✗" differ although normalization drops both.
        fileprivate let symbols: String
        /// Set when normalization drops most of the text ("C#", "✓"): compared as written.
        fileprivate let exact: String?

        /// Number of normalized characters.
        var count: Int {
            switch characters {
            case let .latin(values): return values.count
            case let .other(values): return values.count
            }
        }

        init(_ text: String) {
            characters = TextJoiner.normalizedLatin(text).map(Characters.latin)
                ?? .other(Array(TextJoiner.normalized(text)))
            numbers = TextJoiner.numbers(in: text)
            words = text.lowercased().split(separator: " ").map { TextJoiner.normalized(String($0)) }.filter { !$0.isEmpty }
            let raw = text.filter { !$0.isWhitespace }
            symbols = String(String.UnicodeScalarView(text.unicodeScalars.filter {
                [.otherSymbol, .mathSymbol].contains($0.properties.generalCategory)
            }))
            exact = TextJoiner.normalized(text).count < 4 ? raw : nil
        }

        fileprivate var asCharacters: [Character] {
            switch characters {
            case let .latin(values): return values.map { Character(Unicode.Scalar($0)!) }
            case let .other(values): return values
            }
        }
    }

    /// Similarity in 0...1 based on Levenshtein distance of normalized strings.
    /// Lines that differ in their numbers ("Line 27" vs "Line 28", "€40" vs "€50") are
    /// never considered the same, however similar the rest is.
    static func similarity(_ a: String, _ b: String) -> Double {
        similarity(ComparisonKey(a), ComparisonKey(b), atLeast: 0)
    }

    static func isSimilar(_ a: ComparisonKey, _ b: ComparisonKey) -> Bool {
        guard a.symbols == b.symbols, similarity(a, b, atLeast: 0.9) >= 0.9 else { return false }
        if a.exact != nil || b.exact != nil { return a.exact == b.exact }
        // A word that is longer or shorter by two letters is another word ("deaktiviert",
        // "unsupported"), not a misread one.
        guard a.words.count == b.words.count else { return true }
        return zip(a.words, b.words).allSatisfy { abs($0.count - $1.count) < 2 }
    }

    /// The similarity, or 0 as soon as it is known to be below `minimum`.
    private static func similarity(_ a: ComparisonKey, _ b: ComparisonKey, atLeast minimum: Double) -> Double {
        if a.numbers != b.numbers { return 0 }
        if case let .latin(x) = a.characters, case let .latin(y) = b.characters { return similarity(x, y, atLeast: minimum) }
        return similarity(a.asCharacters, b.asCharacters, atLeast: minimum)
    }

    private static func similarity<T: Equatable>(_ x: [T], _ y: [T], atLeast minimum: Double) -> Double {
        if x.isEmpty && y.isEmpty { return 1 }
        if x.isEmpty || y.isEmpty { return 0 }
        // Quick reject on very different lengths.
        let longer = max(x.count, y.count)
        if Double(abs(x.count - y.count)) / Double(longer) > 0.2 { return 0 }
        // One edit more than allowed absorbs rounding; callers compare the exact value.
        let limit = min(longer, Int(Double(longer) * (1 - minimum)) + 1)
        guard let distance = editDistance(x, y, limit: limit) else { return 0 }
        return 1 - Double(distance) / Double(longer)
    }

    /// Levenshtein distance, or nil if it exceeds `limit`. Only cells within `limit` of the
    /// diagonal can lie on such a path, so only those are computed.
    private static func editDistance<T: Equatable>(_ x: [T], _ y: [T], limit: Int) -> Int? {
        guard abs(x.count - y.count) <= limit else { return nil }
        if x == y { return 0 }
        let outside = limit + 1
        var previous = (0...y.count).map { min($0, outside) }
        var current = [Int](repeating: outside, count: y.count + 1)
        for i in 1...x.count {
            let from = max(1, i - limit), to = min(y.count, i + limit)
            guard from <= to else { return nil }
            current[from - 1] = from == 1 ? min(i, outside) : outside
            var rowMinimum = current[from - 1]
            for j in from...to {
                let cost = x[i - 1] == y[j - 1] ? 0 : 1
                // The cell above the band's right edge was never computed.
                let above = j == i + limit ? outside : previous[j]
                current[j] = min(above + 1, current[j - 1] + 1, previous[j - 1] + cost)
                rowMinimum = min(rowMinimum, current[j])
            }
            if rowMinimum > limit { return nil }
            swap(&previous, &current)
        }
        return previous[y.count] <= limit ? previous[y.count] : nil
    }
}
