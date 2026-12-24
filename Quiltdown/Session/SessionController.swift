import AppKit
import Observation
import SwiftUI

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
/// 2. **Stitch check** – the snap is matched against the previous one. The match
///    tells where the two snaps overlap; the text blocks in the overlap are dropped
///    from one side, cut at the same whitespace row the image stitch uses.
/// 3. **Cleanup** – once a snap's text is known, Apple Intelligence cleans it in the
///    background (the last snap speculatively; redone only if a new snap changes it).
///
/// The finish hotkey then only waits for whatever is still running, joins the per-snap
/// text (removing duplicates at every seam) and writes the note. The finished session is
/// kept in memory until the next one starts, so it can be reopened.
@MainActor
@Observable
final class SessionController {
    enum Output { case note, markdown, richText }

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
    var pageCount: Int { snaps.filter { $0.status.startsPage }.count }
    var scannedCount: Int { snaps.filter { $0.ocr != nil }.count }
    var hasSession: Bool { !snaps.isEmpty }
    /// Background work (OCR or cleanup) is still running.
    var isScanning: Bool { scannedCount < snapCount || pendingCleanups > 0 }
    /// A snap's place on the pages is still being looked for.
    var isMatching: Bool { snaps.contains { $0.status == .checking } }
    /// The last error, until something else is tried: unlike `message` it does not time out.
    private(set) var lastError: String?
    /// macOS blocks Quiltdown from reading the clipboard.
    private(set) var isClipboardDenied = false
    var canRestore: Bool { snaps.isEmpty && !isProcessing && archive != nil }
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
    /// Where the text of two stitched snaps is cut, as rows of each.
    @ObservationIgnored private var seams: [PairKey: Seam] = [:]
    /// The session that was finished or discarded last.
    private var archive: Archive?
    /// Snaps that arrived while a finished session was being written.
    @ObservationIgnored private var queuedSnaps: [SnapImage] = []
    @ObservationIgnored private var acceptsSnaps = true
    /// Bumped when the session is cleared, so stale background results are dropped.
    @ObservationIgnored private var generation = 0
    /// How many recent snaps a new snap is compared with, newest first.
    private static let placementCandidates = 6
    @ObservationIgnored private var ocrTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var ocrChain: Task<Void, Never>?
    @ObservationIgnored private var cleanupChain: Task<Void, Never>?
    /// Trimmed text by snap and cut rows: every background result asks for all of them again.
    @ObservationIgnored private var trimmed: [TrimKey: TrimmedText] = [:]
    /// Cleaned blocks keyed by the Markdown of the input blocks.
    @ObservationIgnored private var cleaned: [String: [MarkdownBlock]] = [:]
    @ObservationIgnored private var queuedCleanups = Set<String>()
    @ObservationIgnored private var rejectedChunks = 0
    /// Background title, keyed by the cleaned first snap it was written from.
    @ObservationIgnored private var title: (key: String, text: String)?
    @ObservationIgnored private var titleTask: Task<Void, Never>?
    @ObservationIgnored private var messageTask: Task<Void, Never>?

    init() {
        monitor.onImage = { [weak self] image in self?.addSnap(image) }
        HotKeyManager.shared.handler = { [weak self] action in self?.perform(action) }
    }

    // MARK: Monitoring (FR1, FR4)

    func startMonitoring() {
        monitor.start()
        isMonitoring = true
        updateClipboardAccess()
        if isClipboardDenied {
            show(.error, "Allow clipboard access: System Settings › Privacy & Security", for: 6)
        }
    }

    /// Clipboard access can change in System Settings at any time.
    func updateClipboardAccess() {
        let isDenied = monitor.accessBehavior == .alwaysDeny
        if isDenied != isClipboardDenied { isClipboardDenied = isDenied }
    }

    func welcome() {
        guard !preferences.didWelcome, !isClipboardDenied else { return }
        preferences.didWelcome = true
        show(.info, "Ready · snap with ⌃⇧⌘4", for: 6)
    }

    func toggleMonitoring() {
        if isMonitoring {
            monitor.stop()
            isMonitoring = false
            show(.info, "Monitoring paused")
        } else {
            startMonitoring()
            if !isClipboardDenied { show(.info, "Monitoring resumed") }
        }
    }

    // MARK: Hotkeys (FR8)

    func perform(_ action: HotKeyAction) {
        switch action {
        case .createNote: finish(.note)
        case .copyMarkdown: finish(.markdown)
        case .copyRichText: finish(.richText)
        case .copyImage: copyImage()
        case .removeLastSnap: removeLastSnap()
        case .discardSession: discardSession()
        }
    }

    // MARK: Snaps (FR5–FR7)

    /// Adds image files as snaps, oldest first.
    func addImages(_ urls: [URL]) {
        func created(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
        }
        let dated: [(url: URL, date: Date)] = urls.map { ($0, created($0)) }
        let sorted = dated.sorted { a, b in
            if a.date != b.date { return a.date < b.date }
            return a.url.lastPathComponent.localizedStandardCompare(b.url.lastPathComponent) == .orderedAscending
        }
        Task {
            var unreadable = 0
            for (url, _) in sorted {
                if let image = await Task.detached(priority: .userInitiated, operation: { SnapImage(url: url) }).value {
                    addSnap(image)
                } else {
                    unreadable += 1
                }
            }
            if unreadable > 0 { show(.error, "\(unreadable) of \(sorted.count) images could not be read", for: 4) }
        }
    }

    private func addSnap(_ snapImage: SnapImage) {
        guard acceptsSnaps else {
            queuedSnaps.append(snapImage)
            return
        }
        let (image, hash) = (snapImage.image, snapImage.hash)
        let newestIndex = newestSnapID.flatMap { id in snaps.firstIndex { $0.id == id } }
        if let hash, let newestIndex, let previous = snaps[newestIndex].hash, hash.isDuplicate(of: previous) {
            show(.warning, "Duplicate · dropped")
            return
        }

        var snap = Snap(image: image, hash: hash, thumbnail: snapImage.thumbnail)
        if snaps.isEmpty {
            archive = nil
            lastError = nil
            snap.status = .first
            snap.placement = Placement(page: 0, y: 0, x: 0)
            snaps.append(snap)
            monitor.isSessionActive = true
            if aiActive { MarkdownCleaner.prewarm() } // loads while the first snap is read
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
        let gen = generation
        let task = Task { [weak self] in
            await previous?.value
            guard let self, gen == self.generation else { return }
            defer { if gen == self.generation { self.ocrTasks[id] = nil } } // or finish() would wait forever
            guard self.snaps.contains(where: { $0.id == id }) else { return }
            let result = await Task.detached(priority: .userInitiated) {
                try? await DocumentRecognizer.recognizePositioned(image)
            }.value
            guard gen == self.generation, let index = self.snaps.firstIndex(where: { $0.id == id }) else { return }
            self.snaps[index].ocr = result ?? []
            self.snaps[index].ocrFailed = result == nil
            if result == nil {
                self.show(.error, "Snap \(index + 1) could not be read", for: 4)
            } else if result!.isEmpty {
                self.show(.warning, "No text in snap \(index + 1)", for: 4)
            }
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
                Stitcher.neighbor(of: image, in: candidates.map(\.image), threshold: threshold)
            }.value
            guard gen == session.generation, let index = session.snaps.firstIndex(where: { $0.id == id }) else { return }
            var placement: Placement?
            if let neighbor = found.neighbor {
                let (candidate, match) = (candidates[neighbor.candidate], neighbor.match)
                let sign = neighbor.isAbove ? -1 : 1
                placement = Placement(page: candidate.placement.page,
                                      y: candidate.placement.y + sign * match.offset,
                                      x: candidate.placement.x + sign * match.xOffset)
                let key = neighbor.isAbove ? PairKey(upper: id, lower: candidate.id) : PairKey(upper: candidate.id, lower: id)
                session.pairCache[key] = .stitched(match)
            }
            let newPage = (session.snaps.compactMap { $0.placement?.page }.max() ?? -1) + 1
            session.snaps[index].placement = placement ?? Placement(page: newPage, y: 0, x: 0)
            session.snaps[index].pageReason = placement == nil ? (found.reason ?? .lowConfidence(0)) : nil
            await session.updateOrder(gen)
            guard gen == session.generation, id == session.newestSnapID else { return }
            if let reason = session.lastSnapWarning {
                session.show(.warning, reason.shortMessage, for: 3)
            } else if session.snaps.first(where: { $0.id == id })?.status == .covered {
                session.show(.info, "Already captured", for: 2)
            } else {
                session.show(.success, found.neighbor?.isAbove == true ? "Stitched above" : "Stitched", for: 1.2)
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
        let covered = Snap.coveredIDs(in: snaps)
        let visible = snaps.filter { !covered.contains($0.id) }
        var missing: [(key: PairKey, upper: CGImage, lower: CGImage)] = []
        for (upper, lower) in zip(visible, visible.dropFirst()) {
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
        let covered = Snap.coveredIDs(in: snaps)
        var upper: Snap?
        for index in snaps.indices {
            let snap = snaps[index]
            let status: Snap.Status
            if covered.contains(snap.id) {
                status = .covered
            } else if let placement = snap.placement {
                if upper == nil {
                    status = .first
                } else if upper?.placement?.page != placement.page {
                    status = .newPage(snap.pageReason ?? .lowConfidence(0))
                } else {
                    switch pairCache[PairKey(upper: upper!.id, lower: snap.id)] {
                    case let .stitched(match)?: status = .stitched(match)
                    case let .noOverlap(reason)?: status = .newPage(reason)
                    case nil: status = .checking // a later reorder fills it in
                    }
                }
            } else {
                status = .checking
            }
            if snaps[index].status != status { snaps[index].status = status }
            if status != .covered { upper = snap }
        }
    }

    /// The most recently captured snap (not necessarily the last one in reading order).
    private var newestSnapID: UUID? {
        snaps.max(by: { $0.capturedAt < $1.capturedAt })?.id
    }

    /// Removes the most recently captured snap (which may sit anywhere in reading order).
    func removeLastSnap() {
        Task {
            await monitor.flush() // the last snap may still be on its way
            guard !isProcessing else { return }
            guard let id = newestSnapID else { return show(.warning, Self.noSnaps) }
            removeSnap(id)
        }
    }

    func removeSnap(_ id: UUID) {
        guard !isProcessing, let index = snaps.firstIndex(where: { $0.id == id }) else { return }
        guard snaps.count > 1 else { return discardSession() }
        let isNewest = id == newestSnapID
        snaps.remove(at: index)
        applyStatuses()
        scheduleReorder() // the snap after it now follows a different one
        show(.info, isNewest ? "Last snap removed" : "Snap removed")
        scheduleCleanups() // its neighbors lose their trim
    }

    func discardSession() {
        guard !isProcessing else { return }
        guard !snaps.isEmpty else { return show(.warning, Self.noSnaps) }
        monitor.discardPending()
        clearSession()
        show(.info, "Session discarded")
    }

    /// Reopens the session that was finished or discarded last, e.g. to copy it in another format.
    func restoreSession() {
        guard canRestore, let archive else { return }
        self.archive = nil
        lastError = nil
        snaps = archive.snaps
        pairCache = archive.pairCache
        cleaned = archive.cleaned
        title = archive.title
        monitor.isSessionActive = true
        for snap in snaps where snap.ocr == nil { scheduleOCR(snap) }
        for snap in snaps where snap.placement == nil { schedulePlacement(snap.id) }
        scheduleReorder()
        show(.success, "Session restored")
    }

    private struct Archive {
        let snaps: [Snap]
        let pairCache: [PairKey: StitchOutcome]
        let cleaned: [String: [MarkdownBlock]]
        let title: (key: String, text: String)?
    }

    private static let noSnaps = "No snaps yet · ⌃⇧⌘4"

    // MARK: Per-snap text

    /// The snap's blocks with the overlap removed: blocks above the cut to the previous
    /// snap and below the cut to the next one belong to the neighbor. nil while the snap's
    /// OCR or a needed stitch check is still running. The last snap has no lower cut.
    private func trimmedText(at index: Int) -> TrimmedText? {
        let snap = snaps[index]
        guard let ocr = snap.ocr, snap.status != .checking else { return nil }
        if snap.status == .covered { return TrimmedText([]) }
        var lower = -Double.infinity
        var upper = Double.infinity
        if case let .stitched(match) = snap.status,
           let previous = snaps[..<index].last(where: { $0.status != .covered }) {
            guard let seam = seam(previous, snap, match) else { return nil }
            lower = seam.inLower
        }
        if let next = snaps[(index + 1)...].first(where: { $0.status != .covered }) {
            switch next.status {
            case .checking: return nil
            case let .stitched(match):
                guard let seam = seam(snap, next, match) else { return nil }
                upper = seam.inUpper
            default: break
            }
        }
        let key = TrimKey(snap: snap.id, lower: lower, upper: upper)
        if let known = trimmed[key] { return known }
        let text = TrimmedText(MarkdownSerializer.consolidateLists(
            ocr.compactMap { $0.trimmed(from: lower, to: upper) }))
        trimmed[key] = text
        return text
    }

    private struct Seam {
        let inUpper: Double
        let inLower: Double
    }

    /// The text cut between two stitched snaps, moved so it splits no block of either.
    /// nil until both snaps are read.
    private func seam(_ upper: Snap, _ lower: Snap, _ match: StitchMatch) -> Seam? {
        let key = PairKey(upper: upper.id, lower: lower.id)
        if let known = seams[key] { return known }
        guard let upperText = upper.ocr, let lowerText = lower.ocr else { return nil }
        let cut = PositionedBlock.alignedCut(Double(match.cutInPrevious), upper: upperText, lower: lowerText,
                                             offset: Double(match.offset), upperHeight: Double(upper.image.height))
        let seam = Seam(inUpper: cut, inLower: cut - Double(match.offset))
        seams[key] = seam
        return seam
    }

    private struct TrimKey: Hashable {
        let snap: UUID
        let lower: Double
        let upper: Double
    }

    /// A snap's blocks and their Markdown, which identifies them in the cleanup cache.
    private struct TrimmedText {
        let blocks: [MarkdownBlock]
        let markdown: String

        init(_ blocks: [MarkdownBlock]) {
            self.blocks = blocks
            markdown = MarkdownBlock.render(blocks)
        }
    }

    private var aiActive: Bool {
        guard preferences.aiCleanupEnabled, case .available = MarkdownCleaner.availability else { return false }
        return true
    }

    /// Queues background cleanup for every snap whose text is known and not cleaned yet.
    private func scheduleCleanups() {
        guard aiActive else { return }
        for index in snaps.indices {
            if let text = trimmedText(at: index) { enqueueCleanup(text) }
        }
        updateCleanupProgress()
        scheduleTitle()
    }

    private func enqueueCleanup(_ text: TrimmedText) {
        let key = text.markdown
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
            let result = await MarkdownCleaner.cleanToBlocks(text.blocks)
            self.cleaned[key] = result.blocks
            self.rejectedChunks += result.rejectedChunks
            self.updateCleanupProgress()
            if self.isProcessing { self.show(.progress, self.cleanupProgressText, for: nil) }
            self.scheduleTitle()
        }
    }

    private func updateCleanupProgress() {
        cleanedCount = snaps.indices.filter { index in
            guard let key = trimmedText(at: index)?.markdown else { return false }
            return key.isEmpty || cleaned[key] != nil
        }.count
    }

    var cleanupProgressText: String { "Cleaning up \(cleanedCount)/\(snapCount)…" }

    private func neededKeys() -> Set<String> {
        Set(snaps.indices.compactMap { trimmedText(at: $0)?.markdown })
    }

    /// Writes the title in the background once the first snap is cleaned (FR23).
    private func scheduleTitle() {
        guard titleTask == nil, !snaps.isEmpty, let key = trimmedText(at: 0)?.markdown else { return }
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
        // Say so now, not after the whole session was processed.
        if output == .note, preferences.noteTarget == .folder, let problem = NoteWriter.folderProblem(preferences.folderPath) {
            return show(.error, problem, for: 6)
        }
        run { await self.process(output) }
    }

    /// Runs `work` on the session. Snaps taken before this moment are waited for; snaps
    /// taken while it runs are kept and added afterwards.
    private func run(_ work: @escaping () async -> Void) {
        guard !isProcessing else { return }
        isProcessing = true
        lastError = nil
        Task {
            await monitor.flush()
            acceptsSnaps = false
            if snaps.isEmpty { show(.warning, Self.noSnaps) } else { await work() }
            isProcessing = false
            acceptsSnaps = true
            let queued = queuedSnaps
            queuedSnaps = []
            queued.forEach(addSnap)
        }
    }

    private func process(_ output: Output) async {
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
        let perSnap = snaps.indices.map { trimmedText(at: $0) ?? TrimmedText([]) }
        var parts = perSnap.map(\.blocks)
        let needsTitle = output == .note // copied Markdown has none, so don't wait for the model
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
                parts = perSnap.map { cleaned[$0.markdown] ?? $0.blocks }
                if needsTitle {
                    await titleTask?.value
                    if let title, title.key == perSnap.first?.markdown { noteTitle = title.text }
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
        if needsTitle, noteTitle == nil, aiActive {
            show(.progress, "Writing title…", for: nil)
            noteTitle = await MarkdownCleaner.title(for: markdown)
        }
        let finalTitle = noteTitle ?? Self.fallbackTitle(blocks: blocks, date: captureDate)

        // 4. Output.
        switch output {
        case .markdown:
            NoteWriter.copyToClipboard(markdown)
            monitor.ignoreCurrentChange()
            show(.success, "Markdown copied", for: 2)
            clearSession()
        case .richText:
            NoteWriter.copyRichText(blocks, markdown: markdown)
            monitor.ignoreCurrentChange()
            show(.success, "Rich text copied", for: 2)
            clearSession()
        case .note:
            do {
                switch preferences.noteTarget {
                case .appleNotes:
                    show(.progress, "Creating note…", for: nil)
                    let note = NoteContent(title: finalTitle, date: captureDate, blocks: blocks, pageImages: [])
                    try NoteWriter.writeToAppleNotes(note, open: preferences.openNoteAfterCreating)
                    show(.success, "Note created", for: 2)
                case .folder:
                    guard let path = preferences.folderPath else { throw NoteWriterError.noFolder }
                    let saveImages = preferences.saveImages
                    let snapshot = snaps
                    let images = saveImages
                        ? await Task.detached { Page.build(from: snapshot).compactMap { $0.render() } }.value
                        : []
                    let note = NoteContent(title: finalTitle, date: captureDate, blocks: blocks, pageImages: images)
                    // PNG encoding of tall pages takes a while: keep it off the main thread.
                    let url = try await Task.detached(priority: .userInitiated) {
                        try NoteWriter.writeToFolder(note, folder: URL(fileURLWithPath: path), saveImages: saveImages)
                    }.value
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
        run { [self] in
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

    /// Ends the session. It can be restored until the next one starts.
    private func clearSession() {
        archive = Archive(snaps: snaps, pairCache: pairCache, cleaned: cleaned, title: title)
        generation += 1
        placeChain = nil
        pendingChecks = 0
        ocrTasks.removeAll()
        pairCache.removeAll()
        seams.removeAll()
        snaps.removeAll()
        StitchCache.shared.removeAll()
        monitor.isSessionActive = false
        trimmed.removeAll()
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
        if kind == .error { lastError = text }
        if kind != .progress { AccessibilityNotification.Announcement(text).post() }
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
