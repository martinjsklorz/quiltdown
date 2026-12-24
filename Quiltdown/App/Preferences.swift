import Foundation
import Observation

enum NoteTarget: String, CaseIterable, Identifiable {
    case appleNotes
    case folder

    var id: String { rawValue }

    var title: String {
        switch self {
        case .appleNotes: return "Apple Notes"
        case .folder: return "Markdown folder"
        }
    }
}

/// User settings, persisted in UserDefaults.
@MainActor
@Observable
final class Preferences {
    static let shared = Preferences()

    private let defaults = UserDefaults.standard

    var noteTarget: NoteTarget {
        didSet { defaults.set(noteTarget.rawValue, forKey: Keys.noteTarget) }
    }

    /// Destination folder for the `.folder` target (e.g. an Obsidian vault).
    var folderPath: String? {
        didSet { defaults.set(folderPath, forKey: Keys.folderPath) }
    }

    /// For the folder target: also save the stitched page images next to the note.
    var saveImages: Bool {
        didSet { defaults.set(saveImages, forKey: Keys.saveImages) }
    }

    /// Show the note (in Notes or the default Markdown app) right after creating it.
    var openNoteAfterCreating: Bool {
        didSet { defaults.set(openNoteAfterCreating, forKey: Keys.openNote) }
    }

    /// Use Apple Intelligence to clean up the serializer's Markdown.
    var aiCleanupEnabled: Bool {
        didSet { defaults.set(aiCleanupEnabled, forKey: Keys.aiCleanup) }
    }

    /// Show the session status around the notch (when the Mac has one).
    var notchEnabled: Bool {
        didSet { defaults.set(notchEnabled, forKey: Keys.notchEnabled) }
    }

    /// Minimum normalized cross-correlation for a stitch to count (FR15).
    var stitchThreshold: Double {
        didSet { defaults.set(stitchThreshold, forKey: Keys.stitchThreshold) }
    }

    /// FR25: say "Apple Intelligence unavailable" only once.
    var didAnnounceAIUnavailable: Bool {
        didSet { defaults.set(didAnnounceAIUnavailable, forKey: Keys.aiAnnounced) }
    }

    /// The first launch says how to start; a menu bar app shows nothing otherwise.
    var didWelcome: Bool {
        didSet { defaults.set(didWelcome, forKey: Keys.welcomed) }
    }

    private init() {
        noteTarget = NoteTarget(rawValue: defaults.string(forKey: Keys.noteTarget) ?? "") ?? .appleNotes
        folderPath = defaults.string(forKey: Keys.folderPath)
        saveImages = defaults.bool(forKey: Keys.saveImages)
        openNoteAfterCreating = defaults.object(forKey: Keys.openNote) as? Bool ?? true
        aiCleanupEnabled = defaults.object(forKey: Keys.aiCleanup) as? Bool ?? true
        notchEnabled = defaults.object(forKey: Keys.notchEnabled) as? Bool ?? true
        stitchThreshold = defaults.object(forKey: Keys.stitchThreshold) as? Double ?? 0.92
        didAnnounceAIUnavailable = defaults.bool(forKey: Keys.aiAnnounced)
        didWelcome = defaults.bool(forKey: Keys.welcomed)
    }

    private enum Keys {
        static let noteTarget = "noteTarget"
        static let folderPath = "folderPath"
        static let saveImages = "saveImages"
        static let openNote = "openNoteAfterCreating"
        static let aiCleanup = "aiCleanupEnabled"
        static let notchEnabled = "notchEnabled"
        static let stitchThreshold = "stitchThreshold"
        static let aiAnnounced = "didAnnounceAIUnavailable"
        static let welcomed = "didWelcome"
    }
}
