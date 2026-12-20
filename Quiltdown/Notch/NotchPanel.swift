import AppKit
import SwiftUI

/// Geometry of the camera housing on the built-in display.
struct NotchGeometry: Equatable {
    let screenFrame: CGRect
    let notchWidth: CGFloat
    let notchHeight: CGFloat

    /// The screen with a notch, if any (built-in display of notched MacBooks).
    static func current() -> NotchGeometry? {
        for screen in NSScreen.screens where screen.safeAreaInsets.top > 0 {
            guard let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea else { continue }
            let width = screen.frame.width - left.width - right.width
            guard width > 0 else { continue }
            return NotchGeometry(screenFrame: screen.frame, notchWidth: width, notchHeight: screen.safeAreaInsets.top)
        }
        return nil
    }
}

/// A click-through, non-activating panel wrapped around the notch that shows the
/// session status (FR10, FR11). It never becomes key or main and ignores the mouse.
@MainActor
final class NotchPanelController {
    /// Kept small: the shape should read as a slightly wider notch, not a banner.
    static let wingWidth: CGFloat = 52
    static let messageHeight: CGFloat = 18

    private var panel: NSPanel?
    private let session: SessionController
    private let preferences = Preferences.shared
    private var screenObserver: NSObjectProtocol?

    init(session: SessionController) {
        self.session = session
    }

    func start() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.layout() }
        }
        layout()
    }

    /// Creates, moves or hides the panel for the current screen setup.
    func layout() {
        guard preferences.notchEnabled, let geometry = NotchGeometry.current() else {
            panel?.orderOut(nil)
            return
        }
        let width = geometry.notchWidth + 2 * Self.wingWidth
        let height = geometry.notchHeight + Self.messageHeight + 4
        let frame = CGRect(
            x: geometry.screenFrame.midX - width / 2,
            y: geometry.screenFrame.maxY - height,
            width: width, height: height)

        let panel = self.panel ?? makePanel()
        panel.contentView = NSHostingView(rootView:
            NotchView(session: session, geometry: geometry)
                .frame(width: width, height: height, alignment: .top))
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        self.panel = panel
    }

    private func makePanel() -> NSPanel {
        let panel = StatusPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 2)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        return panel
    }
}

final class StatusPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The black shape around the notch: counts in the wings, a message line below.
struct NotchView: View {
    let session: SessionController
    let geometry: NotchGeometry

    private var isActive: Bool { session.hasSession || session.message != nil || session.isProcessing }

    var body: some View {
        let showWings = session.hasSession || session.isProcessing
        let wing = showWings ? NotchPanelController.wingWidth : 0
        let width = geometry.notchWidth + 2 * wing

        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if showWings {
                    leftWing.frame(width: wing)
                }
                Spacer(minLength: geometry.notchWidth)
                if showWings {
                    rightWing.frame(width: wing)
                }
            }
            .frame(height: geometry.notchHeight)

            if let message = session.message {
                MessageLine(message: message)
                    .frame(height: NotchPanelController.messageHeight)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 2)
                    .transition(.opacity)
            }
        }
        .frame(width: width)
        .background(
            UnevenRoundedRectangle(bottomLeadingRadius: 9, bottomTrailingRadius: 9)
                .fill(Color.black)
        )
        .opacity(isActive ? 1 : 0)
        .animation(.spring(duration: 0.3), value: session.message)
        .animation(.spring(duration: 0.3), value: showWings)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .environment(\.colorScheme, .dark)
    }

    private var leftWing: some View {
        HStack(spacing: 3) {
            if session.isScanning && !session.isProcessing {
                ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 10, height: 10).tint(.white) // reading text in the background
            } else {
                Image(systemName: "camera.viewfinder")
            }
            Text("\(session.snapCount)").monospacedDigit().contentTransition(.numericText())
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.trailing, 8)
    }

    private var rightWing: some View {
        HStack(spacing: 3) {
            if session.isProcessing {
                ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 10, height: 10).tint(.white)
            } else if session.lastSnapWarning != nil {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
            } else {
                Image(systemName: "link")
            }
            Text("\(session.stitchedCount)").monospacedDigit().contentTransition(.numericText())
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 8)
    }
}

private struct MessageLine: View {
    let message: StatusMessage

    var body: some View {
        HStack(spacing: 4) {
            icon
            Text(message.text)
                .lineLimit(1)
                .truncationMode(.tail)
                .minimumScaleFactor(0.85)
        }
        .font(.system(size: 10.5, weight: .medium))
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var icon: some View {
        switch message.kind {
        case .info: Image(systemName: "info.circle")
        case .success: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .warning: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
        case .error: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        case .progress: ProgressView().controlSize(.mini).scaleEffect(0.6).frame(width: 10, height: 10).tint(.white)
        }
    }
}
