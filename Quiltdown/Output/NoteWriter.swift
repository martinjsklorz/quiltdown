import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct NoteContent {
    let title: String
    let date: Date
    let markdown: String
    let pageImages: [CGImage]
}

enum NoteWriterError: LocalizedError {
    case noFolder
    case appleScript(String)
    case write(String)

    var errorDescription: String? {
        switch self {
        case .noFolder: return "Choose a notes folder in Settings first"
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
        \(MarkdownHTML.html(stripLeadingTitle(note.markdown, title: note.title)))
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
                throw NoteWriterError.appleScript("allow Quiltdown in System Settings › Privacy & Security › Automation")
            }
            throw NoteWriterError.appleScript(message)
        }
    }

    // MARK: Folder

    /// Writes `<title>.md` (and optionally page images) into `folder`. Returns the note's URL.
    static func writeToFolder(_ note: NoteContent, folder: URL, saveImages: Bool) throws -> URL {
        let fm = FileManager.default
        let base = uniqueBaseName(sanitize(note.title), in: folder)
        var body = stripLeadingTitle(note.markdown, title: note.title)

        if saveImages && !note.pageImages.isEmpty {
            let assets = folder.appendingPathComponent("\(base) images", isDirectory: true)
            try fm.createDirectory(at: assets, withIntermediateDirectories: true)
            var links: [String] = []
            for (index, image) in note.pageImages.enumerated() {
                let name = "page-\(index + 1).png"
                try writePNG(image, to: assets.appendingPathComponent(name))
                let path = "\(base) images/\(name)".addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
                links.append("![Page \(index + 1)](\(path))")
            }
            body += "\n\n---\n\n" + links.joined(separator: "\n\n")
        }

        let iso = ISO8601DateFormatter().string(from: note.date)
        let text = """
        ---
        title: "\(note.title.replacingOccurrences(of: "\"", with: "\\\""))"
        captured: \(iso)
        source: Quiltdown
        ---

        # \(note.title)

        *Captured \(dateString(note.date))*

        \(body)

        """
        let url = folder.appendingPathComponent("\(base).md")
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            throw NoteWriterError.write("Could not write \(url.lastPathComponent): \(error.localizedDescription)")
        }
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

    /// The Markdown usually starts with the same `#` title; avoid printing it twice.
    private static func stripLeadingTitle(_ markdown: String, title: String) -> String {
        let lines = markdown.components(separatedBy: "\n")
        guard let first = lines.first, first.hasPrefix("# ") else { return markdown }
        let heading = String(first.dropFirst(2))
        guard TextJoiner.similarity(heading, title) > 0.85 else { return markdown }
        return lines.dropFirst().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func appleScriptEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func sanitize(_ title: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>\n\r\t")
        let cleaned = title.components(separatedBy: invalid).joined(separator: " ")
        let trimmed = TextJoiner.collapseSpaces(cleaned)
        return trimmed.isEmpty ? "Quiltdown note" : String(trimmed.prefix(100))
    }

    private static func uniqueBaseName(_ base: String, in folder: URL) -> String {
        var name = base
        var counter = 2
        while FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(name).md").path) {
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
