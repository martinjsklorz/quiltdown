import AppKit
import ImageIO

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
    private var ignoredChangeCounts = Set<Int>()

    /// Called on the main thread with the decoded snap and its hash.
    var onImage: ((CGImage, PerceptualHash?) -> Void)?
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
        ignoredChangeCounts.insert(pasteboard.changeCount)
        lastChangeCount = pasteboard.changeCount
    }

    /// Whether macOS will block or prompt when Quiltdown reads the pasteboard.
    var accessBehavior: NSPasteboard.AccessBehavior {
        pasteboard.accessBehavior
    }

    private func tick() {
        let count = pasteboard.changeCount
        guard count != lastChangeCount else { return }
        lastChangeCount = count

        if ignoredChangeCounts.remove(count) != nil { return }

        guard let types = pasteboard.types else { return }
        if types.contains(Self.ownMarkerType) { return }
        guard types.contains(.png) || types.contains(.tiff) else { return }

        guard let data = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff) else { return }
        // Decode (PNG inflate of a Retina screenshot), grayscale conversion and hash
        // happen off the main thread; the grayscale image is cached for stitching.
        let previous = decodeChain
        decodeChain = Task { [weak self] in
            let decoded = await Task.detached(priority: .userInitiated) { () -> (CGImage, PerceptualHash?)? in
                let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
                guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let image = CGImageSourceCreateImageAtIndex(source, 0, options)
                else { return nil }
                return (image, PerceptualHash(image))
            }.value
            await previous?.value
            guard let self, self.isRunning, let (image, hash) = decoded else { return }
            self.onImage?(image, hash)
        }
    }
}
