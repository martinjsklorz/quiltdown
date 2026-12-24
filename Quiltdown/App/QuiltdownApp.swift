import AppKit
import SwiftUI

@main
struct QuiltdownApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuContentView(session: appDelegate.session)
        } label: {
            MenuBarLabel(session: appDelegate.session)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(onNotchSettingChanged: { appDelegate.notch.layout() })
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let session = SessionController()
    lazy var notch = NotchPanelController(session: session)

    func applicationDidFinishLaunching(_ notification: Notification) {
        HotKeyManager.shared.registerAll()
        session.startMonitoring()
        notch.start()
        session.welcome()
        DocumentRecognizer.prewarm()
        // macOS may drop the recognition models while the Mac sleeps.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { _ in DocumentRecognizer.prewarm() }
    }

    /// Snaps exist only in memory, so quitting with an open session needs a decision.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard session.hasSession || session.isProcessing else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = session.isProcessing
            ? "Quiltdown is still finishing your session."
            : "Quit and discard \(session.snapCount == 1 ? "1 snap" : "\(session.snapCount) snaps")?"
        alert.informativeText = "The snaps of the open session are not saved anywhere."
        alert.addButton(withTitle: "Keep Session")
        alert.addButton(withTitle: "Quit and Discard").hasDestructiveAction = true
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn ? .terminateCancel : .terminateNow
    }
}

/// Menu bar icon. Without a (visible) notch it also shows the snap and stitched counts (FR11).
struct MenuBarLabel: View {
    let session: SessionController
    private let preferences = Preferences.shared

    var body: some View {
        let showCounts = session.hasSession && (!preferences.notchEnabled || DisplayState.shared.notch == nil)
        HStack(spacing: 3) {
            icon
            if showCounts {
                Text("\(session.snapCount)·\(session.stitchedCount)").monospacedDigit()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(session.hasSession
            ? "Quiltdown, \(session.snapCount) snaps, \(session.stitchedCount) stitched" : "Quiltdown")
    }

    /// Quiltdown's seam page (outline while watching, filled during a session);
    /// system symbols for the states that need attention.
    @ViewBuilder private var icon: some View {
        if session.message?.kind == .error {
            Image(systemName: "xmark.octagon")
        } else if session.message?.kind == .success, !session.hasSession {
            Image(systemName: "checkmark.circle") // the note or copy is done
        } else if session.isProcessing {
            Image(systemName: "hourglass")
        } else if !session.isMonitoring {
            Image(systemName: "pause.circle")
        } else if session.lastSnapWarning != nil || session.isClipboardDenied {
            Image(systemName: "exclamationmark.triangle")
        } else {
            Image(nsImage: QuiltIcon.image(size: 16, filled: session.hasSession))
        }
    }
}
