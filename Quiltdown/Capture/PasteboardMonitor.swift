import AppKit

/// Polls the general pasteboard for new screenshots (FR1–FR4).
///
/// Only `changeCount` and the type list are inspected on every tick; the image data
/// is read only when a PNG or TIFF is present, so text copies are never touched.
@MainActor
final class PasteboardMonitor {
    /// Marker type Quiltdown attaches to everything it writes, so its own writes are ignored (FR2).
    static let ownMarkerType = NSPasteboard.PasteboardType("app.quiltdown.own-write")

    private let pasteboard = NSPasteboard.general
    private var timer: Timer?
    private var lastChangeCount: Int
    /// A change without readable content yet, and how often it was looked at.
    private var incomplete: (changeCount: Int, attempts: Int)?
    /// Bumped to drop snaps that are still being decoded.
    private var generation = 0

    /// Called on the main thread with the decoded snap.
    var onImage: ((SnapImage) -> Void)?
    /// Decoding runs in the background, one snap at a time so snaps keep their order.
    private var decodeChain: Task<Void, Never>?

    private(set) var isRunning = false

    /// During a session the next snap is expected any moment, so the clipboard is checked
    /// more often; otherwise less often, to save energy.
    var isSessionActive = false {
        didSet { if isRunning, isSessionActive != oldValue { scheduleTimer() } }
    }

    init() {
        lastChangeCount = NSPasteboard.general.changeCount
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        // Skip whatever is already on the clipboard when monitoring starts.
        lastChangeCount = pasteboard.changeCount
        scheduleTimer()
    }

    private func scheduleTimer() {
        timer?.invalidate()
        let interval = isSessionActive ? 0.1 : 0.25
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.tolerance = interval / 5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        isRunning = false
        timer?.invalidate()
        timer = nil
    }

    /// Call right after Quiltdown writes to the pasteboard.
    func ignoreCurrentChange() {
        lastChangeCount = pasteboard.changeCount
    }

    /// Whether macOS will block or prompt when Quiltdown reads the pasteboard.
    var accessBehavior: NSPasteboard.AccessBehavior {
        pasteboard.accessBehavior
    }

    /// Waits until everything copied so far has been handed to `onImage`, so finishing
    /// right after a snap includes it.
    func flush() async {
        if isRunning { tick() }
        await decodeChain?.value
    }

    /// Drops snaps that were copied but not handed over yet.
    func discardPending() {
        generation += 1
        if isRunning { lastChangeCount = pasteboard.changeCount }
    }

    private func tick() {
        let count = pasteboard.changeCount
        guard count != lastChangeCount else { return }

        let types = pasteboard.types ?? []
        let isSnap = Self.isSnap(types)
        let data = isSnap ? pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff) : nil
        // The change count goes up when the clipboard is cleared, before the new content is
        // there. Look again for about a second instead of missing the snap.
        if types.isEmpty || (isSnap && data == nil) {
            let attempts = incomplete?.changeCount == count ? incomplete!.attempts + 1 : 1
            incomplete = (count, attempts)
            if attempts < 10 { return }
        }
        incomplete = nil
        lastChangeCount = count
        guard let data else { return }

        // Decoding, grayscale conversion and hash happen off the main thread; the grayscale
        // image is cached for stitching.
        let previous = decodeChain
        let generation = generation
        decodeChain = Task { [weak self] in
            let decoded = await Task.detached(priority: .userInitiated) { SnapImage(data: data) }.value
            await previous?.value
            guard let self, self.generation == generation, let decoded else { return }
            self.onImage?(decoded)
        }
    }

    /// Whether the clipboard holds a plain picture. Files copied in Finder carry their icon,
    /// and spreadsheet cells or styled text carry a picture of themselves: not snaps.
    static func isSnap(_ types: [NSPasteboard.PasteboardType]) -> Bool {
        guard types.contains(.png) || types.contains(.tiff) else { return false }
        return !types.contains { notSnaps.contains($0) }
    }

    private static let notSnaps: Set<NSPasteboard.PasteboardType> = [
        ownMarkerType, .string, .rtf, .rtfd,
        NSPasteboard.PasteboardType("com.apple.icns"),
        NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"),
        NSPasteboard.PasteboardType("org.nspasteboard.TransientType"),
    ]
}
