import CoreGraphics
import Foundation
import Vision

/// Runs Vision's document recognition on a page image (FR17, FR20).
enum DocumentRecognizer {
    /// The first document request in a process loads Vision's models, which can take
    /// many seconds. Run a tiny request at launch so the first note isn't slow.
    static func prewarm() {
        Task.detached(priority: .background) {
            guard let ctx = CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 32))
            guard let image = ctx.makeImage() else { return }
            _ = try? await recognize(image)
        }
    }

    static func recognize(_ image: CGImage) async throws -> [MarkdownBlock] {
        try await recognizePositioned(image).map(\.block)
    }

    /// Blocks with their row positions in `image`.
    static func recognizePositioned(_ image: CGImage) async throws -> [PositionedBlock] {
        var request = RecognizeDocumentsRequest()
        var options = request.textRecognitionOptions
        let preferred: [Locale.Language] = [Locale.Language(identifier: "en-US"), Locale.Language(identifier: "de-DE")]
        let supported = Set(request.supportedRecognitionLanguages.map { $0.minimalIdentifier })
        let languages = preferred.filter { supported.contains($0.minimalIdentifier) }
        if !languages.isEmpty { options.recognitionLanguages = languages }
        options.automaticallyDetectLanguage = true
        options.useLanguageCorrection = true
        options.maximumCandidateCount = 1 // only the top transcript is used
        request.textRecognitionOptions = options
        request.barcodeDetectionOptions.enabled = false

        var blocks: [PositionedBlock] = []
        for rows in tiles(of: image) {
            guard let tile = rows.count == image.height ? image
                : image.cropping(to: CGRect(x: 0, y: rows.lowerBound, width: image.width, height: rows.count)) else { continue }
            blocks += try await read(tile, request).map { $0.moved(by: Double(rows.lowerBound)) }
        }
        return MarkdownSerializer.mergeParagraphs(blocks)
    }

    private static func read(_ image: CGImage, _ request: RecognizeDocumentsRequest) async throws -> [PositionedBlock] {
        var image = image
        var top = 0
        var documents = try await request.perform(on: image)
        if documents.allSatisfy({ $0.document.paragraphs.isEmpty }), let area = inkArea(of: image),
           let crop = image.cropping(to: area) {
            // Vision sometimes returns nothing at all for a perfectly readable image, but
            // reads it once the blank margins are gone.
            documents = try await request.perform(on: crop)
            (image, top) = (crop, Int(area.minY))
        }
        if hasFlippedText(documents), let padded = padded(image, by: 40),
           let retry = try? await request.perform(on: padded), !hasFlippedText(retry) {
            // Now and then Vision takes a table for upside-down text and returns garbage.
            // A margin around the same image is enough to make it look again.
            (image, top, documents) = (padded, top - 40, retry)
        }
        let recovered = await missedLines(in: image, documents)
        var blocks: [PositionedBlock] = []
        for block in MarkdownSerializer.positionedBlocks(from: documents, imageWidth: image.width,
                                                         imageHeight: image.height, recovered: recovered) {
            blocks.append(await rereadCode(block, in: image).moved(by: Double(top)))
        }
        return blocks
    }

    private static func hasFlippedText(_ documents: [DocumentObservation]) -> Bool {
        documents.contains { $0.document.paragraphs.contains { $0.lines.contains { $0.topLeft.y < $0.bottomLeft.y } } }
    }

    /// `image` with a margin in its background color.
    private static func padded(_ image: CGImage, by margin: Int) -> CGImage? {
        guard let gray = GrayImage.cached(image), let ctx = CGContext(
            data: nil, width: image.width + 2 * margin, height: image.height + 2 * margin, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(gray: CGFloat(gray.pixels[0]) / 255, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
        ctx.draw(image, in: CGRect(x: margin, y: margin, width: image.width, height: image.height))
        return ctx.makeImage()
    }

    /// The part of the image that is not blank, with a small margin.
    private static func inkArea(of image: CGImage) -> CGRect? {
        guard let gray = GrayImage.cached(image) else { return nil }
        let rows = (0..<gray.height).filter { gray.rowDeviation($0, columns: 0..<gray.width) > 3 }
        guard let first = rows.first, let last = rows.last, last - first > 8 else { return nil }
        // Columns differ from the background (the corner pixel) somewhere in those rows.
        let background = Int(gray.pixels[0])
        var (left, right) = (gray.width, 0)
        for y in stride(from: first, through: last, by: 2) {
            let row = y * gray.width
            if let x = (0..<left).first(where: { abs(Int(gray.pixels[row + $0]) - background) > 40 }) { left = x }
            if let x = (right..<gray.width).last(where: { abs(Int(gray.pixels[row + $0]) - background) > 40 }) { right = x }
        }
        guard right > left else { return nil }
        let area = CGRect(x: left, y: first, width: right - left + 1, height: last - first + 1).insetBy(dx: -24, dy: -24)
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return area.width < CGFloat(image.width) * 0.98 || area.height < CGFloat(image.height) * 0.98 ? area : nil
    }

    /// Vision silently skips a line now and then. Strips with ink that no recognized line
    /// covers are read again on their own.
    private static func missedLines(in image: CGImage, _ documents: [DocumentObservation]) async -> [(text: String, box: CGRect)] {
        let known = documents.flatMap { $0.document.text.lines + $0.document.paragraphs.flatMap(\.lines) }
            .map { $0.boundingRegion.boundingBox.cgRect }
        guard known.count >= 3, let gray = GrayImage.cached(image) else { return [] }
        let (width, height) = (CGFloat(image.width), CGFloat(image.height))
        let lineHeight = Int(known.map { $0.height * height }.sorted()[known.count / 2])
        let columns = max(0, Int(known.map(\.minX).min()! * width))..<min(gray.width, Int(known.map(\.maxX).max()! * width))
        guard lineHeight >= 8, columns.count > 16 else { return [] }

        var covered = [Bool](repeating: false, count: gray.height)
        for box in known {
            let rows = Int((1 - box.maxY) * height)...max(Int((1 - box.maxY) * height), Int((1 - box.minY) * height))
            for y in rows.clamped(to: 0...(gray.height - 1)) { covered[y] = true }
        }
        let deviations = (0..<gray.height).map { covered[$0] ? 0 : gray.rowDeviation($0, columns: columns) }
        let blank = (zip(deviations, covered).filter { !$0.1 }.map(\.0).min() ?? 0) * 1.5 + 3

        var strips: [Range<Int>] = []
        var start: Int?
        for y in 0...gray.height {
            let hasInk = y < gray.height && !covered[y] && deviations[y] > blank
            if hasInk { start = start ?? y } else if let first = start {
                // Thinner strips are rules and borders, much taller ones are pictures.
                if y - first >= lineHeight * 2 / 5, y - first <= lineHeight * 4 {
                    // Skipped lines that follow each other are read together.
                    if let last = strips.last, first - last.upperBound < lineHeight, !covered[last.upperBound..<first].contains(true) {
                        strips[strips.count - 1] = last.lowerBound..<y
                    } else {
                        strips.append(first..<y)
                    }
                }
                start = nil
            }
        }

        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        var lines: [(text: String, box: CGRect)] = []
        for strip in strips.prefix(12) {
            let area = CGRect(x: 0, y: strip.lowerBound - lineHeight / 2, width: image.width, height: strip.count + lineHeight)
                .intersection(CGRect(x: 0, y: 0, width: width, height: height))
            guard let crop = image.cropping(to: area), let found = try? await request.perform(on: crop) else { continue }
            for line in found {
                let box = line.boundingBox.cgRect
                let top = area.minY + (1 - box.maxY) * area.height, bottom = area.minY + (1 - box.minY) * area.height
                guard let text = line.topCandidates(1).first, text.confidence >= 0.3,
                      strip.contains(Int((top + bottom) / 2)) else { continue }
                lines.append((text.string, CGRect(x: box.minX, y: 1 - bottom / height, width: box.width, height: (bottom - top) / height)))
            }
        }
        return lines
    }

    /// Document recognition corrects towards natural language, which garbles code. Plain text
    /// recognition without that correction reads more code lines exactly, but skips others,
    /// so the two readings are combined.
    private static func rereadCode(_ block: PositionedBlock, in image: CGImage) async -> PositionedBlock {
        guard case .code = block.block else { return block }
        let (width, height) = (Double(image.width), Double(image.height))
        let left = (block.lines.map(\.left).min() ?? 0) * width
        let right = (block.lines.map(\.right).max() ?? 1) * width
        let area = CGRect(x: left, y: block.top, width: right - left, height: block.bottom - block.top)
            .insetBy(dx: -24, dy: -16).integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard let crop = image.cropping(to: area) else { return block }
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = false
        request.recognitionLanguages = [Locale.Language(identifier: "en-US")]
        guard let observations = try? await request.perform(on: crop) else { return block }

        // Pixels of the snap with the origin at the bottom left, so one character has the
        // same width in both readings.
        let reading = observations.compactMap { line -> CodeDetector.Row? in
            guard let text = line.topCandidates(1).first?.string else { return nil }
            let box = line.boundingBox.cgRect
            return CodeDetector.Row(text: text, box: CGRect(
                x: area.minX + box.minX * area.width, y: height - area.maxY + box.minY * area.height,
                width: box.width * area.width, height: box.height * area.height))
        }
        let known = block.lines.map {
            CodeDetector.Row(text: $0.cells[0], box: CGRect(x: $0.left * width, y: height - $0.bottom,
                                                            width: ($0.right - $0.left) * width, height: $0.bottom - $0.top))
        }
        guard let rows = CodeDetector.merge(known, with: reading) else { return block }
        return PositionedBlock(block: .code(lines: rows.map(\.text)), top: block.top, bottom: block.bottom, lines: rows.map {
            PositionedBlock.Line(cells: [$0.text], top: height - $0.box.maxY, bottom: height - $0.box.minY,
                                 left: $0.box.minX / width, right: $0.box.maxX / width)
        })
    }

    /// Vision scales its input down: above roughly 8 megapixels or 2,500 rows it silently skips more and more
    /// text and in the end returns nothing. Taller snaps are read in parts, cut in the
    /// tallest blank gap (between blocks rather than between the lines of a paragraph).
    private static func tiles(of image: CGImage) -> [Range<Int>] {
        let limit = min(2200, 7_000_000 / max(image.width, 1))
        guard image.height > 2400 || image.width * image.height > 8_000_000, let gray = GrayImage.cached(image) else { return [0..<image.height] }
        var result: [Range<Int>] = []
        var start = 0
        while image.height - start > limit {
            let window = (start + limit / 2)..<(start + limit)
            let deviations = window.map { gray.rowDeviation($0, columns: 0..<image.width) }
            let blank = max(2, (deviations.min() ?? 0) * 1.02 + 0.1)
            var best = (start: window.count - 1, length: 0), run = 0
            for (i, d) in deviations.enumerated() {
                run = d <= blank ? run + 1 : 0
                if run > best.length { best = (i - run + 1, run) }
            }
            let cut = window.lowerBound + best.start + best.length / 2
            result.append(start..<cut)
            start = cut
        }
        return result + [start..<image.height]
    }
}
