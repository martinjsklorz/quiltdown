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

        let documents = try await request.perform(on: image)
        return MarkdownSerializer.positionedBlocks(from: documents, imageWidth: image.width, imageHeight: image.height)
    }
}
