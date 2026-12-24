import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct NoteContent {
    let title: String
    let date: Date
    let blocks: [MarkdownBlock]
    let pageImages: [CGImage]
}

enum NoteWriterError: LocalizedError {
    case noFolder
    case folderMissing
    case appleScript(String)
    case write(String)

    var errorDescription: String? {
        switch self {
        case .noFolder: return "Choose a notes folder in Settings first"
        case .folderMissing: return "Notes folder not found. Choose it again in Settings"
        case let .appleScript(message): return "Apple Notes: \(message)"
        case let .write(message): return message
        }
    }
}

/// Writes the finished note to the configured target (FR26–FR28).
enum NoteWriter {
    // MARK: Apple Notes

    @MainActor
    static func writeToAppleNotes(_ note: NoteContent, open: Bool) throws {
        let body = """
        <h1>\(MarkdownHTML.escape(note.title))</h1>
        <p><i>Captured \(MarkdownHTML.escape(dateString(note.date)))</i></p>
        \(MarkdownHTML.html(withoutTitle(note)))
        """
        let show = open ? "\n    show newNote\n    activate" : ""
        let script = """
        tell application "Notes"
            set newNote to make new note with properties {body:"\(appleScriptEscape(body))"}\(show)
        end tell
        """
        var error: NSDictionary?
        guard let appleScript = NSAppleScript(source: script) else {
            throw NoteWriterError.appleScript("could not build script")
        }
        appleScript.executeAndReturnError(&error)
        if let error {
            let message = error[NSAppleScript.errorMessage] as? String ?? "unknown error"
            let code = error[NSAppleScript.errorNumber] as? Int ?? 0
            if code == -1743 {
                throw NoteWriterError.appleScript("allow access in System Settings › Privacy & Security › Automation")
            }
            throw NoteWriterError.appleScript(message)
        }
    }

    // MARK: Folder

    /// Writes `<title>.md` (and optionally page images) into `folder`. Returns the note's URL.
    static func writeToFolder(_ note: NoteContent, folder: URL, saveImages: Bool) throws -> URL {
        let fm = FileManager.default
        if folderProblem(folder.path) != nil { throw NoteWriterError.folderMissing }
        let base = uniqueBaseName(sanitize(note.title), in: folder)
        var body = MarkdownBlock.render(withoutTitle(note))
        let assets = folder.appendingPathComponent("\(base) images", isDirectory: true)
        var isWritten = false
        // Leave nothing behind when writing fails, or every retry would add a folder.
        defer { if !isWritten { try? fm.removeItem(at: assets) } }

        if saveImages && !note.pageImages.isEmpty {
            try fm.createDirectory(at: assets, withIntermediateDirectories: true)
            var links: [String] = []
            for (index, image) in note.pageImages.enumerated() {
                let name = "page-\(index + 1).png"
                try writePNG(image, to: assets.appendingPathComponent(name))
                let path = "\(base) images/\(name)".addingPercentEncoding(withAllowedCharacters: linkCharacters) ?? name
                links.append("![Page \(index + 1)](\(path))")
            }
            body += "\n\n---\n\n" + links.joined(separator: "\n\n")
        }

        let iso = ISO8601DateFormatter().string(from: note.date)
        let text = """
        ---
        title: "\(yamlEscape(note.title))"
        captured: \(iso)
        source: Quiltdown
        ---

        \(MarkdownBlock.heading(level: 1, text: note.title).markdown)

        *Captured \(dateString(note.date))*

        \(body)

        """
        let url = folder.appendingPathComponent("\(base).md")
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            throw NoteWriterError.write("Could not write \(url.lastPathComponent): \(error.localizedDescription)")
        }
        isWritten = true
        return url
    }

    // MARK: Clipboard

    @MainActor
    static func copyToClipboard(_ markdown: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.declareTypes([.string, PasteboardMonitor.ownMarkerType], owner: nil)
        pasteboard.setString(markdown, forType: .string)
        pasteboard.setString("1", forType: PasteboardMonitor.ownMarkerType)
    }

    /// Copies formatted text for apps like Mail, Word or Pages. Apps that only take plain
    /// text get the Markdown.
    @MainActor
    static func copyRichText(_ blocks: [MarkdownBlock], markdown: String) {
        let html = "<meta charset=\"utf-8\">" + MarkdownHTML.html(blocks)
        let text = NSAttributedString(html: Data(html.utf8), documentAttributes: nil)
        let rtf = text.flatMap { $0.rtf(from: NSRange(location: 0, length: $0.length)) }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.declareTypes([.html, .rtf, .string, PasteboardMonitor.ownMarkerType], owner: nil)
        pasteboard.setString(html, forType: .html)
        if let rtf { pasteboard.setData(rtf, forType: .rtf) }
        pasteboard.setString(markdown, forType: .string)
        pasteboard.setString("1", forType: PasteboardMonitor.ownMarkerType)
    }

    /// Puts the stitched image on the clipboard as PNG, e.g. to paste into a chat with an AI model.
    @MainActor
    static func copyImageToClipboard(png: Data) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.declareTypes([.png, PasteboardMonitor.ownMarkerType], owner: nil)
        pasteboard.setData(png, forType: .png)
        pasteboard.setString("1", forType: PasteboardMonitor.ownMarkerType)
    }

    static func pngData(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    // MARK: Helpers

    static func dateString(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    /// What is wrong with the chosen notes folder, nil if it can be used.
    static func folderProblem(_ path: String?) -> String? {
        guard let path else { return NoteWriterError.noFolder.errorDescription }
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
        return exists && isDirectory.boolValue ? nil : NoteWriterError.folderMissing.errorDescription
    }

    /// The text usually starts with the note's title as its heading; avoid printing it twice.
    private static func withoutTitle(_ note: NoteContent) -> [MarkdownBlock] {
        guard case let .heading(1, text)? = note.blocks.first,
              TextJoiner.normalized(text) == TextJoiner.normalized(note.title) else { return note.blocks }
        return Array(note.blocks.dropFirst())
    }

    /// Parentheses would end a Markdown link early.
    private static let linkCharacters = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "()"))

    private static func yamlEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func appleScriptEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func sanitize(_ title: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>\n\r\t")
        let cleaned = title.components(separatedBy: invalid).joined(separator: " ")
        // Finder hides files that start with a dot.
        let trimmed = String(TextJoiner.collapseSpaces(cleaned).drop { $0 == "." || $0 == " " })
        return trimmed.isEmpty ? "Quiltdown note" : String(trimmed.prefix(100))
    }

    private static func uniqueBaseName(_ base: String, in folder: URL) -> String {
        var name = base
        var counter = 2
        // A renamed note leaves its images behind: never write into those.
        while ["\(name).md", "\(name) images"].contains(where: {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
        }) {
            name = "\(base) \(counter)"
            counter += 1
        }
        return name
    }

    private static func writePNG(_ image: CGImage, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw NoteWriterError.write("Could not create \(url.lastPathComponent)")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw NoteWriterError.write("Could not write \(url.lastPathComponent)")
        }
    }
}
