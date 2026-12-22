import CoreGraphics
import Foundation
import Vision

/// Deterministic conversion of Vision's document structure into Markdown blocks (FR18).
///
/// Vision's paragraphs, title and tables are used directly. Lists are rebuilt from the
/// text lines instead of Vision's list containers: on real screenshots those often
/// overlap each other or a "table" of the same lines, skip items, and swallow section
/// headers. Lines are read once each, so nothing is emitted twice.
enum MarkdownSerializer {
    private struct Element {
        let top: Double      // normalized, 1 = top of image
        let bottom: Double   // normalized
        let left: Double
        let block: MarkdownBlock

        init(box: CGRect, block: MarkdownBlock) {
            top = Double(box.maxY)
            bottom = Double(box.minY)
            left = Double(box.minX)
            self.block = block
        }
    }

    /// One recognized text line.
    private struct Line {
        var text: String
        var box: CGRect
        var paragraph: Int
        let isTitle: Bool
    }

    /// A paragraph run or one list item, in reading order.
    private struct Unit {
        enum Kind {
            case text
            case item(ordered: Bool, number: Int?)
        }

        var kind: Kind
        var lines: [Line]
        /// Item text without its marker (items only).
        var itemText: String = ""

        var box: CGRect { lines.dropFirst().reduce(lines[0].box) { $0.union($1.box) } }
        var markerLeft: Double { Double(lines[0].box.minX) }
        var isItem: Bool { if case .item = kind { return true } else { return false } }
        var number: Int? { if case let .item(_, number) = kind { return number } else { return nil } }
    }

    /// Blocks in reading order, without positions.
    static func blocks(from documents: [DocumentObservation], imageWidth: Int) -> [MarkdownBlock] {
        consolidateLists(positionedBlocks(from: documents, imageWidth: imageWidth, imageHeight: 1).map(\.block))
    }

    /// Blocks in reading order with their vertical extent in pixel rows (top row = 0),
    /// so overlapping parts of consecutive snaps can be dropped. List items are returned
    /// one per block so a cut can fall inside a list; call `consolidateLists` after cutting.
    /// - Parameters:
    ///   - documents: Vision results for one image.
    ///   - imageWidth: pixel width, to compare text sizes.
    ///   - imageHeight: pixel height, to convert positions to rows.
    static func positionedBlocks(from documents: [DocumentObservation], imageWidth: Int, imageHeight: Int) -> [PositionedBlock] {
        var elements: [Element] = []
        for observation in documents {
            elements += self.elements(from: observation.document, imageWidth: Double(imageWidth))
        }
        // Reading order: top to bottom, then left to right for elements on the same band.
        elements.sort {
            abs($0.top - $1.top) < 0.004 ? $0.left < $1.left : $0.top > $1.top
        }
        let h = Double(imageHeight)
        let positioned = elements.map {
            PositionedBlock(block: $0.block, top: (1 - $0.top) * h, bottom: (1 - $0.bottom) * h)
        }
        return mergeParagraphs(positioned)
    }

    private static func elements(from container: DocumentObservation.Container, imageWidth: Double) -> [Element] {
        var elements: [Element] = []

        // Body text size: median glyph width over all lines. Line box heights are too
        // noisy (they vary with ascenders/descenders); average character width tracks font size.
        let allLines = container.paragraphs.flatMap(\.lines)
        let bodySize = median(allLines.compactMap { glyphWidth($0, imageWidth) }) ?? 0

        // Title. Vision sometimes labels the first line of a mid-document tile as the
        // title, so only trust it when its text is clearly larger than the body text.
        var titleBox: CGRect?
        if let title = container.title {
            var text = TextJoiner.joinLines(title.lines.map(\.transcript))
            if text.isEmpty { text = TextJoiner.joinLines(title.transcript.components(separatedBy: .newlines)) }
            // Vision often returns the title without its lines: then measure the lines inside its box.
            let box = title.boundingRegion.boundingBox.cgRect.insetBy(dx: -0.002, dy: -0.002)
            var titleLines = title.lines
            if titleLines.isEmpty {
                titleLines = allLines.filter {
                    let b = $0.boundingRegion.boundingBox.cgRect
                    return box.contains(CGPoint(x: b.midX, y: b.midY))
                }
            }
            let size = median(titleLines.compactMap { glyphWidth($0, imageWidth) })
            // Only a title whose text is clearly larger than the body; without any size
            // information, only a short line that is not cut off mid-sentence.
            let isLarger: Bool
            if let size, bodySize > 0 {
                isLarger = size >= bodySize * 1.18
            } else {
                isLarger = text.count <= 80 && !TextJoiner.endsMidSentence(text)
            }
            if !text.isEmpty && isLarger {
                let box = title.boundingRegion.boundingBox.cgRect
                titleBox = box
                elements.append(Element(box: box, block: .heading(level: 1, text: text)))
            }
        }

        // Tables: only real ones. Vision also reports indented lists as tables with
        // one filled cell per row; those are read as lines below.
        var tableBoxes: [CGRect] = []
        for table in container.tables {
            let box = table.boundingRegion.boundingBox.cgRect
            let cells = table.rows.flatMap { $0 }
            guard !cells.isEmpty else { continue }
            let rowCount = (cells.map { $0.rowRange.upperBound }.max() ?? 0) + 1
            let columnCount = (cells.map { $0.columnRange.upperBound }.max() ?? 0) + 1
            var grid = Array(repeating: Array(repeating: "", count: columnCount), count: rowCount)
            for cell in cells {
                let text = TextJoiner.joinLines(cell.content.text.lines.map(\.transcript))
                grid[cell.rowRange.lowerBound][cell.columnRange.lowerBound] = text
            }
            grid.removeAll { $0.allSatisfy(\.isEmpty) }
            guard isRealTable(grid) else { continue }
            tableBoxes.append(box)
            elements.append(Element(box: box, block: .table(rows: grid)))
        }

        // Lines outside the title and real tables.
        var lines: [Line] = []
        for (index, paragraph) in container.paragraphs.enumerated() {
            for line in paragraph.lines {
                let box = line.boundingRegion.boundingBox.cgRect
                let center = CGPoint(x: box.midX, y: box.midY)
                if let titleBox, titleBox.insetBy(dx: -0.002, dy: -0.002).contains(center) { continue }
                if tableBoxes.contains(where: { $0.insetBy(dx: -0.002, dy: -0.002).contains(center) }) { continue }
                let text = line.transcript.trimmingCharacters(in: .whitespaces)
                guard !text.isEmpty else { continue }
                lines.append(Line(text: text, box: box, paragraph: index, isTitle: line.isTitle))
            }
        }
        lines = attachLoneMarkers(lines)

        // First line of each item of a Vision list: catches bullets OCR did not read.
        let listStarts = visionListStarts(container.lists, lines: lines)

        let units = makeUnits(lines, listStarts: listStarts)
        elements += buildElements(units, bodySize: bodySize, imageWidth: imageWidth)
        return elements
    }

    // MARK: Lines → units

    /// A marker read as its own line ("1." left of "Zimbabwe") is joined to the text on its right.
    private static func attachLoneMarkers(_ lines: [Line]) -> [Line] {
        var lines = lines
        var index = 0
        while index < lines.count {
            let marker = lines[index]
            guard marker.text.firstMatch(of: loneMarker) != nil else { index += 1; continue }
            let candidates = lines.indices.filter { other in
                other != index
                    && lines[other].box.minX > marker.box.midX
                    && verticalOverlap(lines[other].box, marker.box) >= 0.5
            }
            guard let target = candidates.min(by: { lines[$0].box.minX < lines[$1].box.minX }) else {
                index += 1
                continue
            }
            lines[target].text = marker.text + " " + lines[target].text
            lines[target].box = lines[target].box.union(marker.box)
            lines.remove(at: index)
        }
        return lines
    }

    private static func visionListStarts(_ lists: [DocumentObservation.Container.List], lines: [Line]) -> [Int: Bool] {
        var starts: [Int: Bool] = [:]
        for list in lists {
            for item in list.items {
                let box = item.content.boundingRegion.boundingBox.cgRect.insetBy(dx: -0.003, dy: -0.003)
                let inside = lines.indices.filter { box.contains(CGPoint(x: lines[$0].box.midX, y: lines[$0].box.midY)) }
                guard let first = inside.max(by: { lines[$0].box.maxY < lines[$1].box.maxY }) else { continue }
                starts[first] = isOrdered(item.markerType)
            }
        }
        return starts
    }

    /// Splits each paragraph into text runs and list items, then sorts them into reading order.
    private static func makeUnits(_ lines: [Line], listStarts: [Int: Bool]) -> [Unit] {
        var units: [Unit] = []
        let byParagraph = Dictionary(grouping: lines.indices, by: { lines[$0].paragraph })
        for key in byParagraph.keys.sorted() {
            let indices = byParagraph[key]!.sorted {
                abs(lines[$0].box.maxY - lines[$1].box.maxY) < 0.004
                    ? lines[$0].box.minX < lines[$1].box.minX
                    : lines[$0].box.maxY > lines[$1].box.maxY
            }
            var current: Unit?
            for index in indices {
                let line = lines[index]
                if let item = itemStart(line, visionStart: listStarts[index]) {
                    if let current { units.append(current) }
                    current = Unit(kind: .item(ordered: item.ordered, number: item.number), lines: [line], itemText: item.text)
                } else if var unit = current, unit.isItem, Double(line.box.minX) > unit.markerLeft + 0.01 {
                    // Wrapped item text (indented under the marker).
                    unit.lines.append(line)
                    unit.itemText = TextJoiner.joinLines([unit.itemText, line.text])
                    current = unit
                } else if var unit = current, !unit.isItem {
                    unit.lines.append(line)
                    current = unit
                } else {
                    if let current { units.append(current) }
                    current = Unit(kind: .text, lines: [line])
                }
            }
            if let current { units.append(current) }
        }
        units.sort {
            let a = $0.box, b = $1.box
            return abs(a.maxY - b.maxY) < 0.004 ? a.minX < b.minX : a.maxY > b.maxY
        }
        return units
    }

    private static func itemStart(_ line: Line, visionStart: Bool?) -> (ordered: Bool, number: Int?, text: String)? {
        if let match = line.text.firstMatch(of: numberedItem) {
            return (true, Int(match.1), String(match.2))
        }
        if let match = line.text.firstMatch(of: bulletItem) {
            return (false, nil, String(match.1))
        }
        // A short section letter ("S") is never a list item.
        if let ordered = visionStart, line.text.count > 2 {
            return (ordered, nil, line.text)
        }
        return nil
    }

    // MARK: Units → blocks

    private static func buildElements(_ units: [Unit], bodySize: Double, imageWidth: Double) -> [Element] {
        var elements: [Element] = []
        // The open list: its kind, marker column and the number its next item should have.
        var listOrdered: Bool?
        var listMarkerLeft = 0.0
        var nextNumber = 1
        var lastItem: (box: CGRect, text: String)?

        func flushItem() {
            guard let item = lastItem, let ordered = listOrdered else { return }
            elements.append(Element(box: item.box,
                                    block: .list(ordered: ordered, start: nextNumber - 1, items: [item.text])))
            lastItem = nil
        }
        func closeList() {
            flushItem()
            listOrdered = nil
        }
        func addItem(ordered: Bool, number: Int?, text: String, box: CGRect, markerLeft: Double) {
            let continues = listOrdered == ordered
                && (!ordered || number == nil || (number! >= nextNumber && number! <= nextNumber + 3))
            if continues {
                flushItem()
            } else {
                closeList()
                listOrdered = ordered
                listMarkerLeft = markerLeft
                nextNumber = number ?? 1
            }
            if ordered, let number { nextNumber = number }
            nextNumber += 1
            lastItem = (box, text)
        }

        for (index, unit) in units.enumerated() {
            switch unit.kind {
            case let .item(ordered, number):
                addItem(ordered: ordered, number: number, text: unit.itemText, box: unit.box, markerLeft: unit.markerLeft)
            case .text:
                let text = TextJoiner.joinLines(unit.lines.map(\.text))
                let indented = Double(unit.box.minX) > listMarkerLeft + 0.01
                if listOrdered == true, let match = text.firstMatch(of: numberedNoDot), Int(match.1) == nextNumber {
                    // "67 Nigeria": OCR lost the period.
                    addItem(ordered: true, number: nextNumber, text: String(match.2), box: unit.box, markerLeft: unit.markerLeft)
                } else if listOrdered == true, indented, unit.lines.count == 1,
                          index + 1 < units.count, units[index + 1].number == nextNumber + 1 {
                    // The next item is numbered one too far: this line is the item whose marker OCR lost.
                    addItem(ordered: true, number: nextNumber, text: text, box: unit.box, markerLeft: listMarkerLeft)
                } else if listOrdered != nil, indented, var item = lastItem,
                          TextJoiner.endsMidSentence(item.text) || TextJoiner.startsLowercase(text) {
                    // Wrapped item text that Vision put in its own paragraph.
                    item.text = TextJoiner.append(item.text, text)
                    item.box = item.box.union(unit.box)
                    lastItem = item
                } else {
                    closeList()
                    elements.append(Element(box: unit.box, block: textBlock(unit, text: text, bodySize: bodySize, imageWidth: imageWidth)))
                }
            }
        }
        closeList()
        return elements
    }

    private static func textBlock(_ unit: Unit, text: String, bodySize: Double, imageWidth: Double) -> MarkdownBlock {
        // A lone capital letter between lists is a section letter (A–Z indexes).
        if text.count == 1, text.first!.isUppercase { return .heading(level: 3, text: text) }
        let sizes = unit.lines.compactMap { line -> Double? in
            let count = line.text.filter { !$0.isWhitespace }.count
            guard count >= 3 else { return nil }
            return Double(line.box.width) * imageWidth / Double(count)
        }
        let size = median(sizes) ?? bodySize
        if let level = headingLevel(text: text, lineCount: unit.lines.count, size: size, body: bodySize,
                                    isTitle: unit.lines.contains(where: \.isTitle)) {
            return .heading(level: level, text: text)
        }
        return .paragraph(text)
    }

    private static func headingLevel(text: String, lineCount: Int, size: Double, body: Double, isTitle: Bool) -> Int? {
        guard lineCount <= 2, text.count <= 120 else { return nil }
        // Sentences are not headings.
        if text.hasSuffix(".") && !text.hasSuffix("..") && text.split(separator: " ").count > 4 { return nil }
        guard body > 0 else { return isTitle ? 2 : nil }
        let ratio = size / body
        // Vision's title flag alone is not enough: it also marks body lines.
        if ratio >= 1.45 || (isTitle && ratio >= 1.1) { return 2 }
        if ratio >= 1.18 { return 3 }
        return nil
    }

    // MARK: Post-processing

    /// Joins consecutive list blocks that continue each other (per-item blocks from
    /// `positionedBlocks`, or a list split by a cut).
    static func consolidateLists(_ blocks: [MarkdownBlock]) -> [MarkdownBlock] {
        var out: [MarkdownBlock] = []
        for block in blocks {
            if case let .list(ordered, start, items) = block,
               case let .list(lastOrdered, lastStart, lastItems)? = out.last,
               ordered == lastOrdered,
               !ordered || (start >= lastStart + lastItems.count && start <= lastStart + lastItems.count + 3) {
                out[out.count - 1] = .list(ordered: ordered, start: lastStart, items: lastItems + items)
            } else {
                out.append(block)
            }
        }
        return out
    }

    /// Merges consecutive paragraphs that Vision split mid-sentence.
    static func mergeParagraphs(_ blocks: [MarkdownBlock]) -> [MarkdownBlock] {
        mergeParagraphs(blocks.map { PositionedBlock(block: $0, top: 0, bottom: 0) }).map(\.block)
    }

    static func mergeParagraphs(_ blocks: [PositionedBlock]) -> [PositionedBlock] {
        var out: [PositionedBlock] = []
        for item in blocks {
            if case let .paragraph(next) = item.block, let last = out.last, case let .paragraph(previous) = last.block,
               TextJoiner.endsMidSentence(previous), TextJoiner.startsLowercase(next) {
                out[out.count - 1] = PositionedBlock(block: .paragraph(TextJoiner.append(previous, next)),
                                                     top: last.top, bottom: max(last.bottom, item.bottom))
            } else {
                out.append(item)
            }
        }
        return out
    }

    // MARK: Helpers

    nonisolated(unsafe) private static let numberedItem = /^\(?(\d{1,3})[.)]\s+(.+)$/
    nonisolated(unsafe) private static let numberedNoDot = /^(\d{1,3})\s+(\p{L}.*)$/
    nonisolated(unsafe) private static let bulletItem = /^[•●▪◦○■□➢►▸‣–—*-]\s+(.+)$/
    nonisolated(unsafe) private static let loneMarker = /^(\(?\d{1,3}[.)]|[•●▪◦○■□➢►▸‣–—*-])$/

    nonisolated(unsafe) private static let leadingMarker = /^(\(?\d{1,3}[.)]|[•●▪◦‣*–-])(\s|$)/

    /// Vision reports indented lists as tables with one filled cell per row, or with the
    /// numbers in their own column. A real table has several filled cells in most rows.
    private static func isRealTable(_ grid: [[String]]) -> Bool {
        guard !grid.isEmpty, (grid.map(\.count).max() ?? 0) >= 2 else { return false }
        let multiCell = grid.filter { $0.filter { !$0.isEmpty }.count >= 2 }.count
        let markerRows = grid.filter { row in
            guard let first = row.first(where: { !$0.isEmpty }) else { return false }
            return first.firstMatch(of: leadingMarker) != nil
        }.count
        return Double(multiCell) >= Double(grid.count) * 0.6 && Double(markerRows) < Double(grid.count) * 0.3
    }

    private static func isOrdered(_ marker: DocumentObservation.Container.List.Marker?) -> Bool {
        switch marker {
        case .decimal?, .decorativeDecimal?, .compositeDecimal?, .lowercaseLatin?, .uppercaseLatin?: return true
        default: return false
        }
    }

    private static func verticalOverlap(_ a: CGRect, _ b: CGRect) -> Double {
        let overlap = min(a.maxY, b.maxY) - max(a.minY, b.minY)
        let smaller = min(a.height, b.height)
        return smaller > 0 ? Double(max(0, overlap) / smaller) : 0
    }

    /// Average width of a non-space character in pixels: a proxy for font size.
    private static func glyphWidth(_ line: RecognizedTextObservation, _ imageWidth: Double) -> Double? {
        let count = line.transcript.filter { !$0.isWhitespace }.count
        guard count >= 3 else { return nil }
        return Double(line.boundingRegion.boundingBox.width) * imageWidth / Double(count)
    }

    private static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }
}
