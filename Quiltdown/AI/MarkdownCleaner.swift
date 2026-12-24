import Foundation
import FoundationModels

/// Cleanup of the serializer's blocks with the on-device model (FR21–FR25).
///
/// The model does not rewrite the text. It only answers which blocks are user-interface
/// clutter (menus, buttons, cookie banners…), as a short structured list of block
/// numbers, and Quiltdown removes those blocks itself. Words can therefore never change,
/// and a snap takes about a second instead of the many seconds it takes the small model
/// to retype the whole Markdown. Structure (headings, lists, tables) comes from the
/// deterministic serializer.
enum MarkdownCleaner {
    enum Availability {
        case available
        case unavailable(String)
    }

    static var availability: Availability {
        switch SystemLanguageModel.default.availability {
        case .available:
            return .available
        case let .unavailable(reason):
            switch reason {
            case .deviceNotEligible: return .unavailable("This Mac does not support Apple Intelligence")
            case .appleIntelligenceNotEnabled: return .unavailable("Apple Intelligence is turned off")
            case .modelNotReady: return .unavailable("The Apple Intelligence model is still downloading")
            @unknown default: return .unavailable("Apple Intelligence is unavailable")
            }
        }
    }

    /// Kept so the model stays requested after `prewarm` returns.
    @MainActor private static var prewarmed: LanguageModelSession?

    /// Loads the model into memory, so the first cleanup doesn't wait for it.
    @MainActor static func prewarm() {
        let session = LanguageModelSession(instructions: instructions)
        session.prewarm()
        prewarmed = session
    }

    @Generable
    struct Clutter {
        @Guide(description: "Numbers of the blocks that are user-interface text (menus, buttons, toolbars, navigation, cookie banners, page numbers, player controls), not part of the document. Empty if there are none.")
        var blocks: [Int]
    }

    private static let instructions = """
    You find user-interface clutter in text that OCR read from a screenshot of a document or web page.
    Clutter: menu bars ("File Edit View Help"), button and toolbar labels, navigation links, \
    cookie banners, page numbers ("Seite 12 von 40", "Page 3 of 9"), video player timestamps.
    Document content (headings, sentences, list items, table rows, captions) is never clutter.
    """

    /// Blocks per request; each is shown shortened, so the prompt stays small.
    private static let blocksPerRequest = 60
    private static let previewLength = 100

    /// Removes clutter from one snap's blocks. `rejectedChunks` counts model answers
    /// that were ignored as implausible (the blocks then stay as they are).
    static func cleanToBlocks(_ blocks: [MarkdownBlock]) async -> (blocks: [MarkdownBlock], rejectedChunks: Int) {
        // Page numbers and player timestamps are recognized without the model.
        var keep = blocks.map { !isObviousClutter($0) }
        var rejected = 0

        var start = 0
        while start < blocks.count {
            let range = start..<min(blocks.count, start + blocksPerRequest)
            start = range.upperBound
            let removable = Set(range.filter { keep[$0] && isRemovable(blocks[$0]) })
            guard !removable.isEmpty else { continue } // nothing the model could remove: skip the call

            let prompt = range.map { index in
                "[\(index - range.lowerBound)] \(String(blocks[index].markdown.prefix(previewLength)))"
            }.joined(separator: "\n")
            guard let answer = await clutter(in: prompt) else { rejected += 1; continue }

            let flagged = Set(answer.map { $0 + range.lowerBound }).filter(range.contains)
            // Only short plain lines can be clutter; a model that flags real content, or
            // much of the snap, is not trusted for this chunk.
            guard flagged.isSubset(of: removable), flagged.count <= range.count / 4 else {
                rejected += 1
                continue
            }
            for index in flagged { keep[index] = false }
        }
        return (blocks.indices.filter { keep[$0] }.map { blocks[$0] }, rejected)
    }

    /// Asks the model for a short note title (FR23). Returns nil on failure.
    static func title(for markdown: String) async -> String? {
        let excerpt = String(markdown.prefix(1_500))
        let session = LanguageModelSession(instructions: """
        You write short titles for notes. Reply with the title only: at most 8 words, \
        no quotes, no trailing punctuation, in the language of the note.
        """)
        do {
            let response = try await session.respond(
                to: "Note:\n\(excerpt)",
                options: GenerationOptions(temperature: 0.2, maximumResponseTokens: 30))
            let title = response.content
                .components(separatedBy: .newlines).first?
                .trimmingCharacters(in: CharacterSet(charactersIn: " \"'“”„#*.:"))
                ?? ""
            guard !title.isEmpty, title.count <= 80 else { return nil }
            return title
        } catch {
            return nil
        }
    }

    // MARK: - Private

    private static func clutter(in prompt: String) async -> [Int]? {
        let session = LanguageModelSession(instructions: instructions)
        do {
            let response = try await session.respond(
                to: prompt, generating: Clutter.self,
                options: GenerationOptions(temperature: 0, maximumResponseTokens: 200))
            return response.content.blocks
        } catch {
            return nil
        }
    }

    /// Clutter candidates: short plain paragraphs. Headings, lists and tables are content.
    private static func isRemovable(_ block: MarkdownBlock) -> Bool {
        guard case let .paragraph(text) = block else { return false }
        return text.count <= 60 && text.split(separator: " ").count <= 8
    }

    /// A bare "3/4" is not taken for a page number: it may be a date, a fraction or "24/7".
    nonisolated(unsafe) private static let pageNumber =
        /^(?i)(seite|page|p\.|s\.)\s*\d+(\s*(von|of|\/)\s*\d+)?$|^\d+\s*(von|of)\s*\d+$/
    nonisolated(unsafe) private static let timestamp = /^\d{1,2}:\d{2}(:\d{2})?\s*\/\s*\d{1,2}:\d{2}(:\d{2})?$/

    private static func isObviousClutter(_ block: MarkdownBlock) -> Bool {
        guard case let .paragraph(text) = block else { return false }
        let line = text.trimmingCharacters(in: .whitespaces)
        return line.wholeMatch(of: pageNumber) != nil || line.wholeMatch(of: timestamp) != nil
    }
}
