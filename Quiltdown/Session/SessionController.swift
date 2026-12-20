import AppKit
import Observation

/// A transient status line for the notch and menu bar.
struct StatusMessage: Equatable, Identifiable {
    enum Kind { case info, success, warning, error, progress }
    let id = UUID()
    let kind: Kind
    let text: String
}

/// Owns the capture session (FR5–FR8, FR10).
///
/// All heavy work happens in the background while the user keeps snapping:
///
/// 1. **OCR** – every snap is read with Vision as soon as it arrives (one at a time, in order).
/// 2. **Stitch check** – the snap is matched against the previous one (~75 ms). The match
///    tells where the two snaps overlap; the text blocks in the overlap are dropped
///    from one side, cut at the same whitespace row the image stitch uses.
/// 3. **Cleanup** – once a snap's text is known, Apple Intelligence cleans it in the
///    background (the last snap speculatively; redone only if a new snap changes it).
///
/// The finish hotkey then only waits for whatever is still running, joins the per-snap
/// text (removing duplicates at every seam) and writes the note.
@MainActor
@Observable
final class SessionController {
    enum Output { case note, clipboard }

    private(set) var snaps: [Snap] = []
    private(set) var isProcessing = false
    private(set) var message: StatusMessage?
    private(set) var isMonitoring = false
    /// Cleanup jobs queued or running in the background.
    private(set) var pendingCleanups = 0
    /// Snaps whose current text has been cleaned up (or has nothing to clean).
    private(set) var cleanedCount = 0

    var snapCount: Int { snaps.count }
    var stitchedCount: Int { snaps.filter { $0.status.isStitched }.count }
    var pageCount: Int { snaps.filter { !$0.status.isStitched }.count }
    var scannedCount: Int { snaps.filter { $0.ocr != nil }.count }
    var hasSession: Bool { !snaps.isEmpty }
    /// Background work (OCR or cleanup) is still running.
    var isScanning: Bool { scannedCount < snapCount || pendingCleanups > 0 }
    /// The latest snap did not overlap the previous one.
    var lastSnapWarning: NoOverlapReason? {
        guard let id = newestSnapID, let snap = snaps.first(where: { $0.id == id }), snap.placement != nil else { return nil }
        return snap.pageReason
    }

    @ObservationIgnored private let monitor = PasteboardMonitor()
    @ObservationIgnored private let preferences = Preferences.shared
    /// Serial chain of placement work (matching new snaps, re-sorting, pair checks).
    @ObservationIgnored private var placeChain: Task<Void, Never>?
    @ObservationIgnored private var pendingChecks = 0
    /// Stitch results by (upper, lower) snap pair.
    @ObservationIgnored private var pairCache: [PairKey: StitchOutcome] = [:]
    /// Bumped when the session is cleared, so stale background results are dropped.
    @ObservationIgnored private var generation = 0
    /// How many recent snaps a new snap is compared with, newest first.
    private static let placementCandidates = 6
    @ObservationIgnored private var ocrTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var ocrChain: Task<Void, Never>?
    @ObservationIgnored private var cleanupChain: Task<Void, Never>?
    /// Cleaned blocks keyed by the Markdown of the input blocks.
    @ObservationIgnored private var cleaned: [String: [MarkdownBlock]] = [:]
    @ObservationIgnored private var queuedCleanups = Set<String>()
    @ObservationIgnored private var rejectedChunks = 0
    /// Background title, keyed by the cleaned first snap it was written from.
    @ObservationIgnored private var title: (key: String, text: String)?
    @ObservationIgnored private var titleTask: Task<Void, Never>?
    @ObservationIgnored private var messageTask: Task<Void, Never>?

    init() {
        monitor.onImage = { [weak self] image, hash in self?.addSnap(image, hash: hash) }
        HotKeyManager.shared.handler = { [weak self] action in self?.perform(action) }
    }

    // MARK: Monitoring (FR1, FR4)

    func startMonitoring() {
        monitor.start()
        isMonitoring = true
        if monitor.accessBehavior == .alwaysDeny {
            show(.error, "Clipboard access is denied for Quiltdown in System Settings", for: 6)
        }
    }

    func toggleMonitoring() {
        if isMonitoring {
            monitor.stop()
            isMonitoring = false
            show(.info, "Monitoring paused")
        } else {
            startMonitoring()
            show(.info, "Monitoring resumed")
        }
    }

    // MARK: Hotkeys (FR8)

    func perform(_ action: HotKeyAction) {
        switch action {
        case .createNote: finish(.note)
        case .copyMarkdown: finish(.clipboard)
        case .copyImage: copyImage()
        case .removeLastSnap: removeLastSnap()
        case .discardSession: discardSession()
        }
    }

    // MARK: Snaps (FR5–FR7)

    private func addSnap(_ image: CGImage, hash: PerceptualHash?) {
        guard !isProcessing else {
            show(.warning, "Busy · snap ignored")
            return
        }
        let newestIndex = newestSnapID.flatMap { id in snaps.firstIndex { $0.id == id } }
        if let hash, let newestIndex, let previous = snaps[newestIndex].hash, hash.isDuplicate(of: previous) {
            show(.warning, "Duplicate · dropped")
            return
        }

        var snap = Snap(image: image, hash: hash)
        if snaps.isEmpty {
            snap.status = .first
            snap.placement = Placement(page: 0, y: 0, x: 0)
            snaps.append(snap)
            show(.info, "Session started")
        } else {
            snaps.append(snap) // .checking until placed
            schedulePlacement(snap.id)
        }
        scheduleOCR(snap)
    }

    /// Reads the snap's text in the background. Snaps are read one at a time, in order.
    private func scheduleOCR(_ snap: Snap) {
        let previous = ocrChain
        let id = snap.id
        let image = snap.image
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            defer { self.ocrTasks[id] = nil } // always deregister, or finish() would wait forever
            guard self.snaps.contains(where: { $0.id == id }) else { return }
            let result = await Task.detached(priority: .userInitiated) {
                try? await DocumentRecognizer.recognizePositioned(image)
            }.value
            guard let index = self.snaps.firstIndex(where: { $0.id == id }) else { return }
            self.snaps[index].ocr = result ?? []
            self.snaps[index].ocrFailed = result == nil
            if result == nil { self.show(.error, "Snap \(index + 1) unreadable", for: 4) }
            self.scheduleCleanups()
        }
        ocrTasks[id] = task
        ocrChain = task
    }

    private struct PairKey: Hashable {
        let upper: UUID
        let lower: UUID
    }

    /// Adds work to the serial placement chain.
    private func enqueuePlacementWork(_ work: @escaping @MainActor (SessionController, Int) async -> Void) {
        let previous = placeChain
        let gen = generation
        pendingChecks += 1
        placeChain = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            defer { if gen == self.generation { self.pendingChecks -= 1 } }
            guard gen == self.generation else { return }
            await work(self, gen)
        }
    }

    /// Finds where a new snap belongs: below or above one of the recent snaps (the user
    /// may scroll down, up, or jump back). Snaps are then kept sorted by position, so
    /// text and page images stay in reading order.
    private func schedulePlacement(_ id: UUID) {
        enqueuePlacementWork { session, gen in
            guard let snap = session.snaps.first(where: { $0.id == id }) else { return }
            let candidates = session.snaps
                .filter { $0.placement != nil && $0.id != id }
                .sorted { $0.capturedAt > $1.capturedAt }
                .prefix(Self.placementCandidates)
                .map { (id: $0.id, image: $0.image, placement: $0.placement!) }
            let threshold = session.preferences.stitchThreshold
            let image = snap.image
            let found = await Task.detached(priority: .userInitiated) {
                () -> (placement: Placement?, reason: NoOverlapReason?, key: PairKey?, outcome: StitchOutcome?) in
                // Both directions are scored and the most confident match wins: on
                // repetitive pages a wrong direction can pass with a small overlap.
                // Older snaps are only searched while no near-perfect match was found.
                var reason: NoOverlapReason?
                var best: (placement: Placement, key: PairKey, outcome: StitchOutcome, confidence: Double)?
                for candidate in candidates {
                    let p = candidate.placement
                    let below = Stitcher.match(previous: candidate.image, current: image, threshold: threshold)
                    if case let .stitched(m) = below, m.confidence > (best?.confidence ?? 0) {
                        best = (Placement(page: p.page, y: p.y + m.offset, x: p.x + m.xOffset),
                                PairKey(upper: candidate.id, lower: id), below, m.confidence)
                    }
                    if reason == nil, case let .noOverlap(r) = below { reason = r }
                    if let best, best.confidence >= 0.98 { break } // usual case: scrolled down
                    // Scrolled up: the new snap ends where the candidate begins.
                    let above = Stitcher.match(previous: image, current: candidate.image, threshold: threshold)
                    if case let .stitched(m) = above, m.confidence > (best?.confidence ?? 0) {
                        best = (Placement(page: p.page, y: p.y - m.offset, x: p.x - m.xOffset),
                                PairKey(upper: id, lower: candidate.id), above, m.confidence)
                    }
                    if let best, best.confidence >= 0.98 { break }
                }
                if let best { return (best.placement, nil, best.key, best.outcome) }
                return (nil, reason, nil, nil)
            }.value
            guard gen == session.generation, let index = session.snaps.firstIndex(where: { $0.id == id }) else { return }
            if let key = found.key, let outcome = found.outcome { session.pairCache[key] = outcome }
            let newPage = (session.snaps.compactMap { $0.placement?.page }.max() ?? -1) + 1
            session.snaps[index].placement = found.placement ?? Placement(page: newPage, y: 0, x: 0)
            session.snaps[index].pageReason = found.placement == nil ? (found.reason ?? .lowConfidence(0)) : nil
            await session.updateOrder(gen)
            guard gen == session.generation, id == session.newestSnapID else { return }
            if let reason = session.lastSnapWarning {
                session.show(.warning, reason.shortMessage, for: 3)
            } else {
                session.show(.success, found.key?.upper == id ? "Stitched above" : "Stitched", for: 1.2)
            }
        }
    }

    /// Re-sorts after a removal and fills in missing pair checks.
    private func scheduleReorder() {
        enqueuePlacementWork { session, gen in await session.updateOrder(gen) }
    }

    /// Sorts snaps by position and sets each snap's status from the pair check with its
    /// predecessor (computing missing pairs, e.g. when a snap landed between two others).
    private func updateOrder(_ gen: Int) async {
        sortSnaps()
        var missing: [(key: PairKey, upper: CGImage, lower: CGImage)] = []
        for index in snaps.indices.dropFirst() {
            let (upper, lower) = (snaps[index - 1], snaps[index])
            guard let page = lower.placement?.page, upper.placement?.page == page else { continue }
            let key = PairKey(upper: upper.id, lower: lower.id)
            if pairCache[key] == nil { missing.append((key, upper.image, lower.image)) }
        }
        if !missing.isEmpty {
            let threshold = preferences.stitchThreshold
            let results = await Task.detached(priority: .userInitiated) {
                missing.map { ($0.key, Stitcher.match(previous: $0.upper, current: $0.lower, threshold: threshold)) }
            }.value
            guard gen == generation else { return }
            for (key, outcome) in results { pairCache[key] = outcome }
            sortSnaps()
        }
        applyStatuses()
        scheduleCleanups()
    }

    private func sortSnaps() {
        let placed = snaps.filter { $0.placement != nil }.sorted { a, b in
            let pa = a.placement!, pb = b.placement!
            if pa.page != pb.page { return pa.page < pb.page }
            if pa.y != pb.y { return pa.y < pb.y }
            return a.capturedAt < b.capturedAt
        }
        let order = placed.map(\.id) + snaps.filter { $0.placement == nil }.map(\.id)
        if order != snaps.map(\.id) {
            snaps = placed + snaps.filter { $0.placement == nil }
        }
    }

    private func applyStatuses() {
        for index in snaps.indices {
            let snap = snaps[index]
            let status: Snap.Status
            if let placement = snap.placement {
                if index == 0 {
                    status = .first
                } else if snaps[index - 1].placement?.page != placement.page {
                    status = .newPage(snap.pageReason ?? .lowConfidence(0))
                } else {
                    switch pairCache[PairKey(upper: snaps[index - 1].id, lower: snap.id)] {
                    case let .stitched(match)?: status = .stitched(match)
                    case let .noOverlap(reason)?: status = .newPage(reason)
                    case nil: status = .checking // a later reorder fills it in
                    }
                }
            } else {
                status = .checking
            }
            if snaps[index].status != status { snaps[index].status = status }
        }
    }

    /// The most recently captured snap (not necessarily the last one in reading order).
    private var newestSnapID: UUID? {
        snaps.max(by: { $0.capturedAt < $1.capturedAt })?.id
    }

    /// Removes the most recently captured snap (which may sit anywhere in reading order).
    func removeLastSnap() {
        guard !isProcessing, let id = newestSnapID, let index = snaps.firstIndex(where: { $0.id == id }) else { return }
        snaps.remove(at: index)
        applyStatuses()
        scheduleReorder() // the snap after it now follows a different one
        show(.info, snaps.isEmpty ? "Session discarded" : "Last snap removed")
        if snaps.isEmpty { resetCaches() } else { scheduleCleanups() } // the new last snap loses its trim
    }

    func discardSession() {
        guard !isProcessing, !snaps.isEmpty else { return }
        clearSession()
        show(.info, "Session discarded")
    }

    // MARK: Per-snap text

    /// The snap's blocks with the overlap removed: blocks above the cut to the previous
    /// snap and below the cut to the next one belong to the neighbor. nil while the snap's
    /// OCR or a needed stitch check is still running. The last snap has no lower cut.
    private func trimmedBlocks(at index: Int) -> [MarkdownBlock]? {
        let snap = snaps[index]
        guard let ocr = snap.ocr, snap.status != .checking else { return nil }
        var lower = -Double.infinity
        var upper = Double.infinity
        if case let .stitched(match) = snap.status { lower = Double(match.cutInCurrent) }
        if index + 1 < snaps.count {
            switch snaps[index + 1].status {
            case .checking: return nil
            case let .stitched(match): upper = Double(match.cutInPrevious)
            default: break
            }
        }
        return MarkdownSerializer.consolidateLists(ocr.filter { $0.center >= lower && $0.center < upper }.map(\.block))
    }

    private var aiActive: Bool {
        guard preferences.aiCleanupEnabled, case .available = MarkdownCleaner.availability else { return false }
        return true
    }

    /// Queues background cleanup for every snap whose text is known and not cleaned yet.
    private func scheduleCleanups() {
        guard aiActive else { return }
        for index in snaps.indices {
            if let blocks = trimmedBlocks(at: index) { enqueueCleanup(blocks) }
        }
        updateCleanupProgress()
        scheduleTitle()
    }

    private func enqueueCleanup(_ blocks: [MarkdownBlock]) {
        let key = MarkdownBlock.render(blocks)
        guard !key.isEmpty, cleaned[key] == nil, !queuedCleanups.contains(key) else { return }
        queuedCleanups.insert(key)
        pendingCleanups += 1
        let previous = cleanupChain
        cleanupChain = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            defer {
                self.queuedCleanups.remove(key)
                self.pendingCleanups -= 1
            }
            // A newer snap may have changed this snap's text: skip work nobody needs.
            guard self.neededKeys().contains(key) else { return }
            let result = await MarkdownCleaner.cleanToBlocks(blocks)
            self.cleaned[key] = result.blocks
            self.rejectedChunks += result.rejectedChunks
            self.updateCleanupProgress()
            if self.isProcessing { self.show(.progress, self.cleanupProgressText, for: nil) }
            self.scheduleTitle()
        }
    }

    private func updateCleanupProgress() {
        cleanedCount = snaps.indices.filter { index in
            guard let blocks = trimmedBlocks(at: index) else { return false }
            let key = MarkdownBlock.render(blocks)
            return key.isEmpty || cleaned[key] != nil
        }.count
    }

    var cleanupProgressText: String { "Cleaning up \(cleanedCount)/\(snapCount)…" }

    private func neededKeys() -> Set<String> {
        Set(snaps.indices.compactMap { trimmedBlocks(at: $0) }.map(MarkdownBlock.render))
    }

    /// Writes the title in the background once the first snap is cleaned (FR23).
    private func scheduleTitle() {
        guard titleTask == nil, !snaps.isEmpty, let first = trimmedBlocks(at: 0) else { return }
        let key = MarkdownBlock.render(first)
        guard title?.key != key, let cleanedFirst = cleaned[key] else { return }
        let markdown = MarkdownBlock.render(cleanedFirst)
        titleTask = Task { [weak self] in
            let text = await MarkdownCleaner.title(for: markdown)
            guard let self else { return }
            self.titleTask = nil
            if let text { self.title = (key, text) }
        }
    }

    // MARK: Finish

    func finish(_ output: Output) {
        guard !isProcessing else { return }
        guard !snaps.isEmpty else {
            show(.warning, "No snaps yet · ⌃⇧⌘4")
            return
        }
        isProcessing = true
        Task { await process(output) }
    }

    private func process(_ output: Output) async {
        defer { isProcessing = false }

        // 1. Wait for OCR and stitch checks that are still running (usually just the last snap).
        while true {
            if pendingChecks > 0, let chain = placeChain {
                show(.progress, "Stitching…", for: nil)
                await chain.value
            } else if let pending = ocrTasks.values.first {
                show(.progress, "Reading \(min(scannedCount + 1, snapCount))/\(snapCount)…", for: nil)
                await pending.value
            } else {
                break
            }
        }

        let captureDate = snaps.first?.capturedAt ?? Date()
        let perSnap = snaps.indices.map { trimmedBlocks(at: $0) ?? [] }
        var parts = perSnap
        var noteTitle: String?

        // 2. Apple Intelligence cleanup (FR21–FR25): most snaps are already done.
        if preferences.aiCleanupEnabled {
            switch MarkdownCleaner.availability {
            case .available:
                perSnap.forEach(enqueueCleanup)
                if pendingCleanups > 0 {
                    updateCleanupProgress()
                    show(.progress, cleanupProgressText, for: nil)
                    await cleanupChain?.value
                }
                parts = perSnap.map { cleaned[MarkdownBlock.render($0)] ?? $0 }
                await titleTask?.value
                if let first = perSnap.first, let title, title.key == MarkdownBlock.render(first) {
                    noteTitle = title.text
                }
            case let .unavailable(reason):
                if !preferences.didAnnounceAIUnavailable {
                    preferences.didAnnounceAIUnavailable = true
                    show(.warning, "\(reason) — using basic Markdown", for: 3)
                    try? await Task.sleep(for: .seconds(1.5))
                }
            }
        }

        // 3. Join the snaps, removing text repeated at the seams.
        let blocks = DocumentAssembler.join(parts)
        guard !blocks.isEmpty else {
            show(.warning, "No text found", for: 4)
            return
        }
        let markdown = MarkdownBlock.render(blocks)
        if noteTitle == nil, aiActive {
            show(.progress, "Writing title…", for: nil)
            noteTitle = await MarkdownCleaner.title(for: markdown)
        }
        let finalTitle = noteTitle ?? Self.fallbackTitle(blocks: blocks, date: captureDate)

        // 4. Output.
        switch output {
        case .clipboard:
            NoteWriter.copyToClipboard(markdown)
            monitor.ignoreCurrentChange()
            show(.success, "Markdown copied", for: 2)
            clearSession()
        case .note:
            do {
                switch preferences.noteTarget {
                case .appleNotes:
                    show(.progress, "Creating note…", for: nil)
                    let note = NoteContent(title: finalTitle, date: captureDate, markdown: markdown, pageImages: [])
                    try NoteWriter.writeToAppleNotes(note, open: preferences.openNoteAfterCreating)
                    show(.success, "Note created", for: 2)
                case .folder:
                    guard let path = preferences.folderPath else { throw NoteWriterError.noFolder }
                    let saveImages = preferences.saveImages
                    let snapshot = snaps
                    let images = saveImages
                        ? await Task.detached { Page.build(from: snapshot).compactMap { $0.render() } }.value
                        : []
                    let note = NoteContent(title: finalTitle, date: captureDate, markdown: markdown, pageImages: images)
                    let url = try NoteWriter.writeToFolder(note, folder: URL(fileURLWithPath: path), saveImages: saveImages)
                    show(.success, "Saved \(url.lastPathComponent)", for: 2)
                    if preferences.openNoteAfterCreating { NSWorkspace.shared.open(url) }
                }
                clearSession()
            } catch {
                // Keep the session so nothing is lost; the user can fix the setting and retry.
                show(.error, error.localizedDescription, for: 6)
            }
        }
    }

    // MARK: Copy image

    /// Copies all pages as one stitched image. The session stays open, so the user can
    /// still create a note or copy the Markdown afterwards.
    func copyImage() {
        guard !isProcessing else { return }
        guard !snaps.isEmpty else {
            show(.warning, "No snaps yet · ⌃⇧⌘4")
            return
        }
        isProcessing = true
        Task {
            defer { isProcessing = false }
            while pendingChecks > 0, let chain = placeChain {
                show(.progress, "Stitching…", for: nil)
                await chain.value
            }
            show(.progress, "Rendering image…", for: nil)
            let snapshot = snaps
            let result = await Task.detached(priority: .userInitiated) { () -> (Data, Int, Int)? in
                guard let image = Page.combine(Page.build(from: snapshot)),
                      let png = NoteWriter.pngData(image) else { return nil }
                return (png, image.width, image.height)
            }.value
            guard let (png, width, height) = result else {
                show(.error, "Couldn't render the image", for: 3)
                return
            }
            NoteWriter.copyImageToClipboard(png: png)
            monitor.ignoreCurrentChange()
            show(.success, "Image copied · \(width)×\(height)", for: 2)
        }
    }

    private func clearSession() {
        generation += 1
        placeChain = nil
        pendingChecks = 0
        pairCache.removeAll()
        snaps.removeAll()
        resetCaches()
    }

    private func resetCaches() {
        cleaned.removeAll()
        cleanedCount = 0
        title = nil
        rejectedChunks = 0
    }

    private static func fallbackTitle(blocks: [MarkdownBlock], date: Date) -> String {
        for block in blocks {
            if case let .heading(_, text) = block { return String(text.prefix(80)) }
        }
        return "Quiltdown note \(date.formatted(date: .abbreviated, time: .shortened))"
    }

    // MARK: Messages

    private func show(_ kind: StatusMessage.Kind, _ text: String, for seconds: Double? = 2) {
        messageTask?.cancel()
        let message = StatusMessage(kind: kind, text: text)
        self.message = message
        guard let seconds else { return }
        messageTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, self.message?.id == message.id else { return }
            self.message = nil
        }
    }
}
