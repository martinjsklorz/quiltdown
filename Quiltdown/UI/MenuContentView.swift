import SwiftUI

/// Menu bar popover: session status, actions, pause/resume, settings.
struct MenuContentView: View {
    let session: SessionController
    @Environment(\.openSettings) private var openSettings
    private let hotKeys = HotKeyManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Divider()
            sessionSummary
            actions
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 300)
        .onAppear { session.updateClipboardAccess() }
    }

    private var header: some View {
        HStack {
            Image(nsImage: QuiltIcon.image(size: 24))
                .renderingMode(.template)
                .foregroundStyle(.primary)
            VStack(alignment: .leading, spacing: 2) {
                Text("Quiltdown").font(.headline)
                Text(headline)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2, reservesSpace: true) // same height whether watching or paused
            }
            Spacer()
            Toggle("Watch the clipboard", isOn: Binding(
                get: { session.isMonitoring },
                set: { _ in session.toggleMonitoring() }))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .help(session.isMonitoring ? "Pause monitoring" : "Resume monitoring")
        }
    }

    private var headline: String {
        if !session.isMonitoring { return "Monitoring paused" }
        if session.isClipboardDenied { return "Clipboard access is denied in System Settings" }
        return "Watching the clipboard for ⌃⇧⌘4 snaps"
    }

    /// Fixed-height status area: rows never appear or disappear, so the popover keeps
    /// its size (a resizing menu bar window redraws badly).
    private var sessionSummary: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                if session.hasSession {
                    SnapStrip(session: session)
                } else {
                    Text(session.isMonitoring
                        ? "No active session. Snap a region with ⌃⇧⌘4 to start."
                        : "Paused. Turn on monitoring to start a session.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: SnapStrip.height)

            HStack(spacing: 16) {
                Label("\(session.snapCount) \(session.snapCount == 1 ? "snap" : "snaps")", systemImage: "camera.viewfinder")
                Label("\(session.stitchedCount) stitched", systemImage: "link")
                Label("\(session.pageCount) \(session.pageCount == 1 ? "page" : "pages")", systemImage: "doc")
            }
            .font(.callout)
            .opacity(session.hasSession ? 1 : 0)
            .accessibilityHidden(!session.hasSession)

            ZStack(alignment: .topLeading) {
                Text("Two lines").lineLimit(2, reservesSpace: true).hidden() // room for an error
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        statusLine
                            .lineLimit(showProgress ? 1 : 2)
                            .help(session.message?.text ?? session.lastError ?? "")
                        Spacer(minLength: 4)
                        if showProgress {
                            Text("\(progressDone)/\(session.snapCount)").monospacedDigit()
                        }
                    }
                    if showProgress {
                        ProgressView(value: progressFraction)
                            .progressViewStyle(.linear)
                            .controlSize(.small)
                    }
                }
            }
            .font(.caption)
        }
    }

    /// Most important status first: a fresh message, the last error, running work, the
    /// last snap's warning, then the resting state. Only the icon is colored: small
    /// orange text is hard to read on a light background.
    private var statusLine: some View {
        let (icon, color, text): (String?, Color, String) = {
            if let message = session.message { return (self.icon(for: message.kind), self.color(for: message.kind), message.text) }
            if let error = session.lastError { return (self.icon(for: .error), .red, error) }
            if session.isProcessing { return (self.icon(for: .progress), .secondary, "Finishing…") }
            if showProgress { return (nil, .secondary, isReading ? "Reading text in the background" : "Cleaning up in the background") }
            if session.isMatching { return (nil, .secondary, "Matching the last snap…") }
            if let warning = session.lastSnapWarning { return (self.icon(for: .warning), .orange, warning.message) }
            if session.hasSession { return (nil, .secondary, "Ready") }
            return (nil, .secondary, session.canRestore ? "The last session can be restored until the next snap." : "")
        }()
        return HStack(alignment: .firstTextBaseline, spacing: 4) {
            if let icon { Image(systemName: icon).foregroundStyle(color) }
            Text(text).foregroundStyle(icon == nil ? .secondary : .primary)
        }
    }

    private func color(for kind: StatusMessage.Kind) -> Color {
        switch kind {
        case .info, .progress: return .secondary
        case .success: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }

    private func icon(for kind: StatusMessage.Kind) -> String {
        switch kind {
        case .info: return "info.circle"
        case .success: return "checkmark.circle"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        case .progress: return "hourglass"
        }
    }

    private var showProgress: Bool { session.isScanning && !session.isProcessing }
    private var isReading: Bool { session.scannedCount < session.snapCount }
    private var progressDone: Int { min(isReading ? session.scannedCount : session.cleanedCount, session.snapCount) }
    private var progressFraction: Double { Double(progressDone) / Double(max(session.snapCount, 1)) }

    private var actions: some View {
        VStack(spacing: 4) {
            Group {
                actionRow(.createNote, systemImage: "note.text.badge.plus")
                actionRow(.copyMarkdown, systemImage: "doc.on.clipboard")
                actionRow(.copyRichText, systemImage: "doc.richtext")
                actionRow(.copyImage, systemImage: "photo")
                actionRow(.removeLastSnap, systemImage: "arrow.uturn.backward")
            }
            .disabled(!session.hasSession || session.isProcessing)
            // The two never apply at the same time, so they share a row.
            if session.canRestore {
                row("Restore last session", systemImage: "clock.arrow.circlepath") { session.restoreSession() }
            } else {
                actionRow(.discardSession, systemImage: "trash")
                    .disabled(!session.hasSession || session.isProcessing)
            }
            row("Add images…", systemImage: "photo.badge.plus", action: chooseImages)
        }
    }

    private func actionRow(_ action: HotKeyAction, systemImage: String) -> some View {
        row(action.title, systemImage: systemImage, shortcut: hotKeys.combo(for: action).displayString) {
            session.perform(action)
        }
    }

    private func row(_ title: String, systemImage: String, shortcut: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                // Symbols differ in width; a fixed width keeps the titles aligned.
                Label { Text(title) } icon: { Image(systemName: systemImage).frame(width: 20) }
                Spacer()
                if let shortcut {
                    Text(shortcut)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .padding(.vertical, 2)
    }

    private func chooseImages() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = "Choose screenshots. They are added oldest first, like snaps taken one after the other."
        NSApp.activate()
        if panel.runModal() == .OK { session.addImages(panel.urls) }
    }

    private var footer: some View {
        HStack {
            Button("Settings…") {
                NSApp.activate()
                openSettings()
            }
            Spacer()
            Button("Quit") { NSApp.terminate(nil) }
        }
        .buttonStyle(.borderless)
    }
}

/// The snaps in reading order. Hovering shows a button to remove one.
struct SnapStrip: View {
    static let height: CGFloat = 52
    let session: SessionController

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(Array(session.snaps.enumerated()), id: \.element.id) { index, snap in
                        SnapThumbnail(snap: snap, number: index + 1, canRemove: !session.isProcessing) {
                            session.removeSnap(snap.id)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .scrollIndicators(.never)
            .onAppear { proxy.scrollTo(session.snaps.last?.id, anchor: .trailing) }
            .onChange(of: session.snapCount) { proxy.scrollTo(session.snaps.last?.id, anchor: .trailing) }
        }
    }
}

private struct SnapThumbnail: View {
    let snap: Snap
    let number: Int
    let canRemove: Bool
    let remove: () -> Void
    @State private var isHovered = false

    var body: some View {
        ZStack {
            if let thumbnail = snap.thumbnail {
                Image(decorative: thumbnail, scale: 2).resizable().aspectRatio(contentMode: .fill)
            } else {
                Color.secondary.opacity(0.2)
            }
        }
        .frame(width: 60, height: SnapStrip.height - 4, alignment: .top)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.primary.opacity(0.2)))
        .overlay(alignment: .bottomLeading) { badge }
        .overlay(alignment: .topTrailing) {
            if isHovered && canRemove {
                Button(action: remove) {
                    Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.75))
                }
                .buttonStyle(.plain)
                .padding(2)
            }
        }
        .onHover { isHovered = $0 }
        .help(note ?? "Snap \(number)")
        .contextMenu { Button("Remove Snap", action: remove).disabled(!canRemove) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Snap \(number)")
        .accessibilityValue(note ?? "")
        .accessibilityAction(named: "Remove", remove)
    }

    private var badge: some View {
        HStack(spacing: 2) {
            Text("\(number)").monospacedDigit()
            if isProblem { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow) }
        }
        .font(.system(size: 9, weight: .semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 4)
        .padding(.vertical, 1)
        .background(Capsule().fill(.black.opacity(0.7)))
        .padding(3)
    }

    private var isProblem: Bool {
        if snap.ocrFailed || snap.hasNoText { return true }
        if case .newPage = snap.status { return true }
        return false
    }

    private var note: String? {
        if snap.ocrFailed { return "This snap could not be read" }
        if snap.hasNoText { return "No text found in this snap" }
        switch snap.status {
        case let .newPage(reason): return reason.message
        case .covered: return "Another snap already shows all of this"
        default: return nil
        }
    }
}
