import SwiftUI

/// Menu bar popover: session status, actions, pause/resume, settings.
struct MenuContentView: View {
    let session: SessionController
    @Environment(\.openSettings) private var openSettings
    @State private var hotKeys = HotKeyManager.shared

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
    }

    private var header: some View {
        HStack {
            Image(nsImage: QuiltIcon.image(size: 24))
                .renderingMode(.template)
                .foregroundStyle(.primary)
            VStack(alignment: .leading, spacing: 2) {
                Text("Quiltdown").font(.headline)
                Text(session.isMonitoring ? "Watching the clipboard for ⌃⇧⌘4 snaps" : "Monitoring paused")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2, reservesSpace: true) // same height whether watching or paused
            }
            Spacer()
            Toggle("", isOn: Binding(
                get: { session.isMonitoring },
                set: { _ in session.toggleMonitoring() }))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .help(session.isMonitoring ? "Pause monitoring" : "Resume monitoring")
        }
    }

    /// Fixed-height status area: rows never appear or disappear, so the popover keeps
    /// its size (a resizing menu bar window redraws badly).
    private var sessionSummary: some View {
        ZStack(alignment: .topLeading) {
            summaryLayout(counts: true, status: Text("Placeholder"), progress: 0, showProgress: true)
                .hidden() // reserves the full height in every state
            if session.hasSession || session.isProcessing {
                summaryLayout(counts: true, status: statusText, progress: progressFraction, showProgress: showProgress)
            } else {
                summaryLayout(counts: false, status: statusText, progress: 0, showProgress: false)
            }
        }
    }

    private func summaryLayout(counts: Bool, status: Text, progress: Double, showProgress: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if counts {
                HStack(spacing: 16) {
                    Label("\(session.snapCount) \(session.snapCount == 1 ? "snap" : "snaps")", systemImage: "camera.viewfinder")
                    Label("\(session.stitchedCount) stitched", systemImage: "link")
                    Label("\(session.pageCount) \(session.pageCount == 1 ? "page" : "pages")", systemImage: "doc")
                }
                .font(.callout)
            } else {
                Text("No active session. Snap a region with ⌃⇧⌘4 to start.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            HStack(spacing: 6) {
                status
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if showProgress {
                    Text("\(progressDone)/\(session.snapCount)").monospacedDigit()
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            ProgressView(value: progress)
                .progressViewStyle(.linear)
                .controlSize(.small)
                .opacity(showProgress ? 1 : 0)
        }
    }

    /// Most important status first: a fresh message, background progress, the last
    /// snap's warning, then the resting state.
    private var statusText: Text {
        if let message = session.message {
            let color: Color = message.kind == .error ? .red : message.kind == .warning ? .orange : .secondary
            return Text("\(Image(systemName: icon(for: message.kind))) \(message.text)").foregroundColor(color)
        }
        if showProgress {
            return Text(isReading ? "Reading text in the background" : "Cleaning up in the background")
        }
        if let warning = session.lastSnapWarning {
            return Text("\(Image(systemName: "exclamationmark.triangle.fill")) \(warning.message)")
                .foregroundColor(.orange)
        }
        return Text(session.hasSession ? "Ready" : " ")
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
            actionRow(.createNote, systemImage: "note.text.badge.plus")
            actionRow(.copyMarkdown, systemImage: "doc.on.clipboard")
            actionRow(.copyImage, systemImage: "photo")
            actionRow(.removeLastSnap, systemImage: "arrow.uturn.backward")
            actionRow(.discardSession, systemImage: "trash")
        }
        .disabled(!session.hasSession || session.isProcessing)
    }

    private func actionRow(_ action: HotKeyAction, systemImage: String) -> some View {
        Button {
            session.perform(action)
        } label: {
            HStack {
                Label(action.title, systemImage: systemImage)
                Spacer()
                Text(hotKeys.combo(for: action).displayString)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .padding(.vertical, 2)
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
