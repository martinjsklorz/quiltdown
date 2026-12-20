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
        DocumentRecognizer.prewarm()
    }
}

/// Menu bar icon. Without a (visible) notch it also shows the snap and stitched counts (FR11).
struct MenuBarLabel: View {
    let session: SessionController
    private let preferences = Preferences.shared

    var body: some View {
        let showCounts = session.hasSession && (!preferences.notchEnabled || NotchGeometry.current() == nil)
        HStack(spacing: 3) {
            icon
            if showCounts {
                Text("\(session.snapCount)·\(session.stitchedCount)").monospacedDigit()
            }
        }
    }

    /// Quiltdown's seam page (outline while watching, filled during a session);
    /// system symbols for the states that need attention.
    @ViewBuilder private var icon: some View {
        if session.isProcessing {
            Image(systemName: "hourglass")
        } else if !session.isMonitoring {
            Image(systemName: "pause.circle")
        } else if session.lastSnapWarning != nil {
            Image(systemName: "exclamationmark.triangle")
        } else {
            Image(nsImage: QuiltIcon.image(size: 16, filled: session.hasSession))
        }
    }
}
