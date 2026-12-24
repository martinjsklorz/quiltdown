import AppKit
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    var onNotchSettingChanged: () -> Void = {}

    @State private var tab = SettingsTab.general

    var body: some View {
        TabView(selection: $tab) {
            GeneralSettings(onNotchSettingChanged: onNotchSettingChanged)
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(SettingsTab.general)
            HotKeySettings()
                .tabItem { Label("Hotkeys", systemImage: "keyboard") }
                .tag(SettingsTab.hotkeys)
            AboutSettings()
                .tabItem { Label("About", systemImage: "info.circle") }
                .tag(SettingsTab.about)
        }
        .frame(width: 480)
        .padding(.vertical, 8)
        .background(ToolbarFocusClearer(trigger: tab))
    }
}

private enum SettingsTab: Hashable { case general, hotkeys, about }

/// With Keyboard navigation turned on, macOS gives the selected toolbar tab
/// keyboard focus when the window opens or a tab is clicked. Its focus ring then
/// traces the symbol as a blurry blue halo. This clears that focus; pressing Tab
/// still brings the ring back for keyboard users.
private struct ToolbarFocusClearer: NSViewRepresentable {
    var trigger: SettingsTab

    func makeNSView(context: Context) -> NSView { FocusView() }

    func updateNSView(_ view: NSView, context: Context) {
        (view as? FocusView)?.clearFocus()
    }

    private final class FocusView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            clearFocus()
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            guard window == nil else { return }
            NotificationCenter.default.removeObserver(self)
        }

        func clearFocus() {
            guard let window else { return }
            NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(windowDidBecomeKey),
                                                   name: NSWindow.didBecomeKeyNotification, object: window)
            DispatchQueue.main.async { [weak window] in
                window?.makeFirstResponder(nil)
            }
        }

        @objc private func windowDidBecomeKey() {
            DispatchQueue.main.async { [weak self] in
                self?.window?.makeFirstResponder(nil)
            }
        }
    }
}

private struct GeneralSettings: View {
    @Bindable private var preferences = Preferences.shared
    @State private var opensAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginProblem: String?
    var onNotchSettingChanged: () -> Void

    var body: some View {
        Form {
            Section("Create note") {
                Picker("Target", selection: $preferences.noteTarget) {
                    ForEach(NoteTarget.allCases) { Text($0.title).tag($0) }
                }
                .onChange(of: preferences.noteTarget) { _, target in
                    if target == .folder, preferences.folderPath == nil { chooseFolder() }
                }
                if preferences.noteTarget == .folder {
                    HStack {
                        if NoteWriter.folderProblem(preferences.folderPath) != nil {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                                .accessibilityLabel("Folder missing")
                        }
                        Text(preferences.folderPath.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "No folder chosen")
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("Choose…", action: chooseFolder)
                    }
                    Toggle("Save stitched images next to the note", isOn: $preferences.saveImages)
                }
                Toggle("Open created note", isOn: $preferences.openNoteAfterCreating)
                if preferences.noteTarget == .appleNotes {
                    Text("Notes are created with AppleScript. macOS asks once for Automation access.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Processing") {
                Toggle("Clean up with Apple Intelligence", isOn: $preferences.aiCleanupEnabled)
                Text(aiStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                LabeledContent("Stitch confidence") {
                    HStack {
                        Slider(value: $preferences.stitchThreshold, in: 0.80...0.99)
                        Text(preferences.stitchThreshold, format: .number.precision(.fractionLength(2)))
                            .monospacedDigit()
                            .frame(width: 36)
                    }
                }
                Text("Lower joins more snaps, higher starts more new pages. Applies to new snaps. The default is \(0.92, format: .number).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Status") {
                Toggle("Show status messages at the top of the screen", isOn: $preferences.notchEnabled)
                    .onChange(of: preferences.notchEnabled) { onNotchSettingChanged() }
                Text(DisplayState.shared.notch == nil
                    ? "Messages appear briefly below the menu bar. The menu bar item shows the snap and stitched counts."
                    : "Messages and the snap and stitched counts appear around the notch.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("App") {
                Toggle("Open at login", isOn: $opensAtLogin)
                    .onChange(of: opensAtLogin) { _, isOn in setOpensAtLogin(isOn) }
                if let loginProblem {
                    Text(loginProblem)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var aiStatus: String {
        switch MarkdownCleaner.availability {
        case .available: return "On-device model ready. It removes interface clutter (menus, buttons, banners) and never changes words."
        case let .unavailable(reason): return "\(reason). Quiltdown uses its basic Markdown instead."
        }
    }

    private func setOpensAtLogin(_ isOn: Bool) {
        let service = SMAppService.mainApp
        guard isOn != (service.status == .enabled) else { return }
        loginProblem = nil
        do {
            if isOn { try service.register() } else { try service.unregister() }
        } catch {
            loginProblem = error.localizedDescription
        }
        if service.status == .requiresApproval {
            loginProblem = "Allow Quiltdown in System Settings › General › Login Items."
        }
        opensAtLogin = service.status == .enabled
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose where Quiltdown saves Markdown notes (for example an Obsidian vault)."
        NSApp.activate()
        if panel.runModal() == .OK, let url = panel.url {
            preferences.folderPath = url.path
        }
    }
}

private struct AboutSettings: View {
    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "Version \(short) (\(build))"
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(nsImage: QuiltIcon.image(size: 44))
                        .renderingMode(.template)
                        .foregroundStyle(.primary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Quiltdown").font(.title2.weight(.semibold))
                        Text(version)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                .padding(.vertical, 4)
                Text("Stitches screenshot snaps into one page and turns them into Markdown.")
                    .foregroundStyle(.secondary)
            }

            Section("Privacy") {
                Label("Runs fully on-device", systemImage: "laptopcomputer")
                Label("Makes no network calls", systemImage: "wifi.slash")
                Label("Collects no data", systemImage: "hand.raised")
            }
        }
        .formStyle(.grouped)
    }
}

private struct HotKeySettings: View {
    private let hotKeys = HotKeyManager.shared
    /// Only one shortcut is recorded at a time.
    @State private var recording: HotKeyAction?
    @State private var problem: (action: HotKeyAction, text: String)?
    @State private var monitor: Any?

    var body: some View {
        Form {
            Section {
                ForEach(HotKeyAction.allCases) { action in
                    LabeledContent {
                        Button {
                            recording == action ? stop() : start(action)
                        } label: {
                            Text(recording == action ? "Press keys…" : hotKeys.combo(for: action).displayString)
                                .font(.body.monospaced())
                                .frame(minWidth: 110)
                        }
                        .accessibilityLabel("\(action.title) shortcut")
                        .accessibilityValue(recording == action ? "Recording" : hotKeys.combo(for: action).displayString)
                    } label: {
                        Text(action.title)
                        if let text = problemText(action) {
                            Text("\(Image(systemName: "exclamationmark.triangle.fill")) \(text)")
                        }
                    }
                }
            } footer: {
                Text("Click a shortcut, then press the new keys. Use an F-key or at least two modifier keys. Esc cancels.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                Button("Restore defaults") {
                    stop()
                    problem = nil
                    hotKeys.resetToDefaults()
                }
            }
        }
        .formStyle(.grouped)
        .onDisappear(perform: stop)
        // Global hotkeys are off while recording, so never leave it running in the background.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in stop() }
    }

    private func problemText(_ action: HotKeyAction) -> String? {
        if let problem, problem.action == action { return problem.text }
        return recording == nil && hotKeys.unavailable.contains(action) ? "Used by another app" : nil
    }

    private func start(_ action: HotKeyAction) {
        stop()
        problem = nil
        recording = action
        hotKeys.suspend()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { // Esc
                stop()
            } else if let combo = KeyCombo(event: event) {
                stop()
                if let text = hotKeys.setCombo(combo, for: action) {
                    NSSound.beep()
                    problem = (action, text)
                }
            } else {
                NSSound.beep()
                problem = (action, "Use an F-key or at least two modifier keys")
            }
            return nil
        }
    }

    private func stop() {
        guard recording != nil else { return }
        recording = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        hotKeys.resume()
    }
}
