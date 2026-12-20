import AppKit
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
    var onNotchSettingChanged: () -> Void

    var body: some View {
        Form {
            Section("Create note") {
                Picker("Target", selection: $preferences.noteTarget) {
                    ForEach(NoteTarget.allCases) { Text($0.title).tag($0) }
                }
                if preferences.noteTarget == .folder {
                    HStack {
                        Text(preferences.folderPath.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "No folder chosen")
                            .foregroundStyle(preferences.folderPath == nil ? .secondary : .primary)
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
            }

            Section("Status") {
                Toggle("Show status around the notch", isOn: $preferences.notchEnabled)
                    .onChange(of: preferences.notchEnabled) { onNotchSettingChanged() }
                if NotchGeometry.current() == nil {
                    Text("No notch detected: the menu bar item shows the snap and stitched counts.")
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
    @State private var refresh = 0

    var body: some View {
        Form {
            Section {
                ForEach(HotKeyAction.allCases) { action in
                    LabeledContent(action.title) {
                        ShortcutRecorder(action: action) { refresh += 1 }
                    }
                }
            } footer: {
                Text("Snap regions with the built-in ⌃⇧⌘4 (copy to clipboard). Click a shortcut, then press the new keys. Esc cancels.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                Button("Restore defaults") {
                    HotKeyManager.shared.resetToDefaults()
                    refresh += 1
                }
            }
        }
        .formStyle(.grouped)
        .id(refresh)
    }
}

/// Click to record a new global shortcut.
private struct ShortcutRecorder: View {
    let action: HotKeyAction
    var onChange: () -> Void

    @State private var isRecording = false
    @State private var monitor: Any?

    var body: some View {
        Button {
            isRecording ? stop() : start()
        } label: {
            Text(isRecording ? "Press keys…" : HotKeyManager.shared.combo(for: action).displayString)
                .font(.body.monospaced())
                .frame(minWidth: 110)
        }
        .onDisappear(perform: stop)
    }

    private func start() {
        isRecording = true
        HotKeyManager.shared.suspend()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { // Esc
                stop()
                return nil
            }
            if let combo = KeyCombo(event: event) {
                HotKeyManager.shared.setCombo(combo, for: action)
                stop()
                onChange()
            }
            return nil
        }
    }

    private func stop() {
        guard isRecording else { return }
        isRecording = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        HotKeyManager.shared.resume()
    }
}
