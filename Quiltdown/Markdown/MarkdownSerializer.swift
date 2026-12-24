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
        let right: Double
        let block: MarkdownBlock
        var rows: [(cells: [String], box: CGRect)] = []

        init(box: CGRect, block: MarkdownBlock, rows: [(cells: [String], box: CGRect)] = []) {
            self.rows = rows
            top = Double(box.maxY)
            bottom = Double(box.minY)
            left = Double(box.minX)
            right = Double(box.maxX)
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
    ///   - recovered: lines the document request missed, from a second look at the image.
    static func positionedBlocks(from documents: [DocumentObservation], imageWidth: Int, imageHeight: Int,
                                 recovered: [(text: String, box: CGRect)] = []) -> [PositionedBlock] {
        var elements: [Element] = []
        for (index, observation) in documents.enumerated() {
            elements += self.elements(from: observation.document, imageWidth: Double(imageWidth),
                                      recovered: index == 0 ? recovered : [])
        }
        // Reading order: top to bottom, then left to right for elements on the same band.
        elements.sort {
            abs($0.top - $1.top) < 0.004 ? $0.left < $1.left : $0.top > $1.top
        }
        elements = columnOrder(elements)
        let h = Double(imageHeight)
        let positioned = elements.map {
            PositionedBlock(block: $0.block, top: (1 - $0.top) * h, bottom: (1 - $0.bottom) * h, lines: $0.rows.map {
                PositionedBlock.Line(cells: $0.cells, top: (1 - Double($0.box.maxY)) * h, bottom: (1 - Double($0.box.minY)) * h,
                                     left: Double($0.box.minX), right: Double($0.box.maxX))
            })
        }
        return mergeParagraphs(positioned)
    }

    /// Side-by-side columns of running text are read one after the other. Only blocks of
    /// several lines count as columns, so loose table cells stay in rows. Blocks that span
    /// both columns (headline, wide table) separate the parts above and below them.
    private static func columnOrder(_ elements: [Element]) -> [Element] {
        func isText(_ e: Element) -> Bool { if case .paragraph = e.block { return e.rows.count >= 2 }; return false }
        var best: (x: Double, spanning: Int)?
        for x in Set(elements.filter(isText).map { $0.right + 0.005 }) {
            let left = elements.filter { $0.right <= x && isText($0) }, right = elements.filter { $0.left >= x && isText($0) }
            guard left.count >= 2, right.count >= 2,
                  left.map(\.bottom).min()! < right.map(\.top).max()!, right.map(\.bottom).min()! < left.map(\.top).max()! else { continue }
            let spanning = elements.filter { $0.left < x && $0.right > x }.count
            if spanning * 3 < left.count + right.count, spanning < best?.spanning ?? .max { best = (x, spanning) }
        }
        guard let x = best?.x else { return elements }
        var result: [Element] = [], left: [Element] = [], right: [Element] = []
        for e in elements {
            if e.right <= x { left.append(e) } else if e.left >= x { right.append(e) } else {
                result += left + right + [e]
                (left, right) = ([], [])
            }
        }
        return result + left + right
    }

    private static func elements(from container: DocumentObservation.Container, imageWidth: Double,
                                 recovered: [(text: String, box: CGRect)]) -> [Element] {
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
            var rowBoxes = [CGRect](repeating: .null, count: rowCount)
            for cell in cells {
                rowBoxes[cell.rowRange.lowerBound] = rowBoxes[cell.rowRange.lowerBound].union(cell.content.boundingRegion.boundingBox.cgRect)
            }
            let rows = zip(grid, rowBoxes).filter { !$0.0.allSatisfy(\.isEmpty) }.map { (cells: $0.0, box: $0.1) }
            grid.removeAll { $0.allSatisfy(\.isEmpty) }
            guard isRealTable(grid) else { continue }
            tableBoxes.append(box)
            elements.append(Element(box: box, block: .table(rows: grid), rows: rows))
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
        for (offset, line) in recovered.enumerated() {
            let center = CGPoint(x: line.box.midX, y: line.box.midY)
            guard !tableBoxes.contains(where: { $0.contains(center) }) else { continue }
            let paragraph = container.paragraphs.firstIndex { $0.boundingRegion.boundingBox.cgRect.contains(center) }
            lines.append(Line(text: line.text, box: line.box,
                              paragraph: paragraph ?? container.paragraphs.count + offset, isTitle: false))
        }

        // Code first: its lines must not be joined to paragraphs or taken for list items.
        let code = CodeDetector.extract(from: lines.map { (text: $0.text, box: $0.box) })
        elements += code.blocks.map { found in
            Element(box: found.rows.reduce(CGRect.null) { $0.union($1.box) },
                    block: .code(lines: found.rows.map(\.text)),
                    rows: found.rows.map { (cells: [$0.text], box: $0.box) })
        }
        lines = lines.indices.filter { !code.used.contains($0) }.map { lines[$0] }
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
        /// The line above, at the same left edge, is full: this line is its continuation even
        /// if it starts like a list item ("…am Mittwoch, dem / 12. März 2025", "… Probleme / – und").
        func isWrapped(_ line: Line) -> Bool {
            let column = lines.filter { abs($0.box.minX - line.box.minX) < 0.012 }
            func startsItem(_ text: String) -> Bool {
                text.firstMatch(of: numberedItem) != nil || text.firstMatch(of: bulletItem) != nil
            }
            guard line.text.first?.isNumber == true || "-–—".contains(line.text.first!),
                  let above = column.filter({ $0.box.minY >= line.box.midY && $0.box.minY - line.box.maxY < line.box.height })
                    .min(by: { $0.box.minY < $1.box.minY }),
                  !startsItem(above.text), TextJoiner.endsMidSentence(above.text),
                  // Two markers in a row are a list.
                  !column.contains(where: { $0.box.maxY <= line.box.midY && line.box.minY - $0.box.maxY < line.box.height && startsItem($0.text) })
            else { return false }
            let marker = Double(line.text.prefix { $0 != " " }.count + 1) * line.box.width / Double(line.text.count)
            return above.box.maxX + marker > lines.map(\.box.maxX).max()!
        }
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
                if !isWrapped(line), let item = itemStart(line, visionStart: listStarts[index]) {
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
            // "a. Preheat the oven": the letter is a marker, too.
            return (ordered, nil, line.text.firstMatch(of: letteredItem).map { String($0.2) } ?? line.text)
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
        /// Marker columns of the open list and of the lists nested in it.
        var levels: [Double] = []
        var lastItem: (box: CGRect, text: String, rows: [(cells: [String], box: CGRect)])?

        func flushItem() {
            guard let item = lastItem, let ordered = listOrdered else { return }
            elements.append(Element(box: item.box,
                                    block: .list(ordered: ordered, start: nextNumber - 1, items: [item.text]), rows: item.rows))
            lastItem = nil
        }
        func closeList() {
            flushItem()
            listOrdered = nil
        }
        func addItem(ordered: Bool, number: Int?, text: String, box: CGRect, markerLeft: Double, lines: [Line]) {
            if let marker = nestedMarker(ordered: ordered, number: number, lines: lines, markerLeft: markerLeft) {
                flushItem()
                let tabs = String(repeating: "\t", count: levels.count - 1)
                let item = tabs + marker + " " + text
                elements.append(Element(box: box, block: .list(ordered: listOrdered!, start: nextNumber, items: [item]),
                                        rows: itemRows(lines, text: text, ordered: ordered)))
                return
            }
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
            levels = [markerLeft]
            if ordered, let number { nextNumber = number }
            nextNumber += 1
            lastItem = (box, text, itemRows(lines, text: text, ordered: ordered))
        }
        /// The marker of an item that sits clearly further right than the open list's items,
        /// nil if it belongs to the list itself. Updates `levels`.
        func nestedMarker(ordered: Bool, number: Int?, lines: [Line], markerLeft: Double) -> String? {
            guard let listOrdered, let line = lines.first, !levels.isEmpty,
                  !(ordered && listOrdered && number == nextNumber && levels.count == 1) else { return nil }
            // Only a marker that was read tells where the item starts; "9." is also indented
            // against "10.", so more than two characters are needed.
            guard let marker = line.text.firstMatch(of: anyMarker) else { return nil }
            let step = 2.2 * Double(line.box.width) / Double(line.text.count)
            while levels.count > 1, markerLeft < levels.last! - step { levels.removeLast() }
            if markerLeft > levels.last! + step { levels.append(markerLeft) }
            guard levels.count > 1 else { return nil }
            return ordered ? String(marker.1) : "-"
        }
        func itemRows(_ lines: [Line], text: String, ordered: Bool) -> [(cells: [String], box: CGRect)] {
            var rows = lines.map { (cells: [$0.text], box: $0.box) }
            // The first line without its marker: what the later lines do not contain.
            if lines.count == 1 {
                rows[0].cells = [text]
            } else if let item = itemStart(lines[0], visionStart: ordered) {
                rows[0].cells = [item.text]
            }
            return rows
        }

        for (index, unit) in units.enumerated() {
            switch unit.kind {
            case let .item(ordered, number):
                addItem(ordered: ordered, number: number, text: unit.itemText, box: unit.box, markerLeft: unit.markerLeft, lines: unit.lines)
            case .text:
                let text = TextJoiner.joinLines(unit.lines.map(\.text))
                let indented = Double(unit.box.minX) > listMarkerLeft + 0.01
                if listOrdered == true, let match = text.firstMatch(of: numberedNoDot), Int(match.1) == nextNumber {
                    // "67 Nigeria": OCR lost the period.
                    addItem(ordered: true, number: nextNumber, text: String(match.2), box: unit.box, markerLeft: unit.markerLeft, lines: unit.lines)
                } else if listOrdered == true, indented, unit.lines.count == 1,
                          index + 1 < units.count, units[index + 1].number == nextNumber + 1 {
                    // The next item is numbered one too far: this line is the item whose marker OCR lost.
                    addItem(ordered: true, number: nextNumber, text: text, box: unit.box, markerLeft: listMarkerLeft, lines: unit.lines)
                } else if listOrdered != nil, indented, var item = lastItem,
                          TextJoiner.endsMidSentence(item.text) || TextJoiner.startsLowercase(text) {
                    // Wrapped item text that Vision put in its own paragraph.
                    item.text = TextJoiner.append(item.text, text)
                    item.box = item.box.union(unit.box)
                    item.rows += unit.lines.map { (cells: [$0.text], box: $0.box) }
                    lastItem = item
                } else {
                    closeList()
                    elements.append(Element(box: unit.box, block: textBlock(unit, text: text, bodySize: bodySize, imageWidth: imageWidth),
                                            rows: unit.lines.map { (cells: [$0.text], box: $0.box) }))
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
               !ordered || items[0].hasPrefix("\t") || (0...3).contains(start - lastStart - MarkdownBlock.numberedCount(lastItems)) {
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
        let allLines = blocks.flatMap(\.lines)
        /// The line above is full (the next word did not fit any more) and the next line sits
        /// right below it: the same paragraph, also when it goes on with a noun or a name.
        func isWrapped(_ last: PositionedBlock, _ item: PositionedBlock, _ next: String) -> Bool {
            guard let a = last.lines.last, let b = item.lines.first, abs(a.left - b.left) < 0.015 else { return false }
            let height = min(a.bottom - a.top, b.bottom - b.top)
            guard b.top - a.bottom < height * 0.8 else { return false }
            let right = allLines.filter { abs($0.left - a.left) < 0.015 }.map(\.right).max() ?? 1
            let firstWord = Double(next.prefix { $0 != " " }.count + 1) * (b.right - b.left) / Double(max(b.cells[0].count, 1))
            return a.right + firstWord * 0.9 > right
        }
        for item in blocks {
            if case let .paragraph(next) = item.block, let last = out.last, case let .paragraph(previous) = last.block,
               TextJoiner.endsMidSentence(previous), TextJoiner.startsLowercase(next) || isWrapped(last, item, next) {
                out[out.count - 1] = PositionedBlock(block: .paragraph(TextJoiner.append(previous, next)),
                                                     top: last.top, bottom: max(last.bottom, item.bottom),
                                                     lines: last.lines + item.lines)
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
    nonisolated(unsafe) private static let letteredItem = /^\(?([a-zA-Z])[.)]\s+(.+)$/
    nonisolated(unsafe) private static let anyMarker = /^(\(?\d{1,3}[.)]|\(?[a-zA-Z][.)]|[•●▪◦○■□➢►▸‣–—*-])\s/
    nonisolated(unsafe) private static let loneMarker = /^(\(?\d{1,3}[.)]|[•●▪◦○■□➢►▸‣–—*-])$/

    nonisolated(unsafe) private static let leadingMarker = /^(\(?\d{1,3}[.)]|[•●▪◦‣*–-])(\s|$)/

    /// Vision reports indented lists as tables with one filled cell per row, or with the
    /// numbers in their own column. A real table has several filled cells in most rows.
    private static func isRealTable(_ grid: [[String]]) -> Bool {
        guard !grid.isEmpty, (grid.map(\.count).max() ?? 0) >= 2 else { return false }
        let multiCell = grid.filter { $0.filter { !$0.isEmpty }.count >= 2 }.count
        let markerRows = grid.filter { row in
            guard let first = row.first(where: { !$0.isEmpty }) else { return false }
            guard first.firstMatch(of: leadingMarker) != nil else { return false }
            // "1." + text is a list; "12. März" + two columns, or "1." + two columns, is a table row.
            let filled = row.filter { !$0.isEmpty }.count - (first.firstMatch(of: loneMarker) != nil ? 1 : 0)
            return filled < 2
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
