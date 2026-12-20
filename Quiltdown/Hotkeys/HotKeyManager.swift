import AppKit
import Carbon.HIToolbox

/// The session actions (FR8).
enum HotKeyAction: String, CaseIterable, Identifiable, Codable {
    case createNote
    case copyMarkdown
    case copyImage
    case removeLastSnap
    case discardSession

    var id: String { rawValue }

    var title: String {
        switch self {
        case .createNote: return "Create note"
        case .copyMarkdown: return "Copy Markdown"
        case .copyImage: return "Copy image"
        case .removeLastSnap: return "Remove last snap"
        case .discardSession: return "Discard session"
        }
    }

    var defaultCombo: KeyCombo {
        let mods = UInt32(controlKey | optionKey | cmdKey)
        switch self {
        case .createNote: return KeyCombo(keyCode: UInt32(kVK_ANSI_N), modifiers: mods)
        case .copyMarkdown: return KeyCombo(keyCode: UInt32(kVK_ANSI_C), modifiers: mods)
        case .copyImage: return KeyCombo(keyCode: UInt32(kVK_ANSI_I), modifiers: mods)
        case .removeLastSnap: return KeyCombo(keyCode: UInt32(kVK_ANSI_Z), modifiers: mods)
        case .discardSession: return KeyCombo(keyCode: UInt32(kVK_Delete), modifiers: mods)
        }
    }
}

/// A key plus Carbon modifier flags.
struct KeyCombo: Codable, Equatable {
    var keyCode: UInt32
    var modifiers: UInt32

    init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var mods: UInt32 = 0
        if flags.contains(.command) { mods |= UInt32(cmdKey) }
        if flags.contains(.option) { mods |= UInt32(optionKey) }
        if flags.contains(.control) { mods |= UInt32(controlKey) }
        if flags.contains(.shift) { mods |= UInt32(shiftKey) }
        // Require at least one of ⌘ ⌥ ⌃ so plain typing is never captured.
        guard mods & UInt32(cmdKey | optionKey | controlKey) != 0 else { return nil }
        self.init(keyCode: UInt32(event.keyCode), modifiers: mods)
    }

    var displayString: String {
        var s = ""
        if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { s += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { s += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
        return s + Self.keyName(keyCode)
    }

    private static func keyName(_ code: UInt32) -> String {
        // F-key codes are not contiguous (F1 = 122, F20 = 90), so look them up.
        if let name = fKeys[Int(code)] { return name }
        switch Int(code) {
        case kVK_Delete: return "⌫"
        case kVK_ForwardDelete: return "⌦"
        case kVK_Return: return "↩"
        case kVK_Escape: return "⎋"
        case kVK_Space: return "Space"
        case kVK_Tab: return "⇥"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        default: break
        }
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let dataPtr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return "#\(code)" }
        let data = Unmanaged<CFData>.fromOpaque(dataPtr).takeUnretainedValue() as Data
        var deadKeyState: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var length = 0
        let status = data.withUnsafeBytes { raw -> OSStatus in
            UCKeyTranslate(
                raw.bindMemory(to: UCKeyboardLayout.self).baseAddress!,
                UInt16(code), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeyState, 4, &length, &chars)
        }
        guard status == noErr, length > 0 else { return "#\(code)" }
        return String(utf16CodeUnits: chars, count: length).uppercased()
    }

    private static let fKeys: [Int: String] = [
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
        kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17",
        kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
    ]
}

/// Registers global hotkeys with Carbon's `RegisterEventHotKey`, which needs no
/// Accessibility or Input Monitoring permission.
@MainActor
final class HotKeyManager {
    static let shared = HotKeyManager()

    var handler: ((HotKeyAction) -> Void)?

    private var refs: [HotKeyAction: EventHotKeyRef] = [:]
    private var eventHandler: EventHandlerRef?
    private let signature: OSType = 0x5154_4457 // 'QTDW'

    private init() {}

    func combo(for action: HotKeyAction) -> KeyCombo {
        if let data = UserDefaults.standard.data(forKey: key(action)),
           let combo = try? JSONDecoder().decode(KeyCombo.self, from: data) {
            return combo
        }
        return action.defaultCombo
    }

    func setCombo(_ combo: KeyCombo, for action: HotKeyAction) {
        if let data = try? JSONEncoder().encode(combo) {
            UserDefaults.standard.set(data, forKey: key(action))
        }
        registerAll()
    }

    func resetToDefaults() {
        HotKeyAction.allCases.forEach { UserDefaults.standard.removeObject(forKey: key($0)) }
        registerAll()
    }

    /// Temporarily disables hotkeys while the user records a new one.
    func suspend() { unregisterAll() }
    func resume() { registerAll() }

    func registerAll() {
        installHandlerIfNeeded()
        unregisterAll()
        for (index, action) in HotKeyAction.allCases.enumerated() {
            let combo = combo(for: action)
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: signature, id: UInt32(index + 1))
            let status = RegisterEventHotKey(combo.keyCode, combo.modifiers, id, GetEventDispatcherTarget(), 0, &ref)
            if status == noErr, let ref { refs[action] = ref }
        }
    }

    private func unregisterAll() {
        refs.values.forEach { UnregisterEventHotKey($0) }
        refs.removeAll()
    }

    private func key(_ action: HotKeyAction) -> String { "hotkey.\(action.rawValue)" }

    private func installHandlerIfNeeded() {
        guard eventHandler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetEventDispatcherTarget(), { _, event, _ -> OSStatus in
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            guard status == noErr else { return status }
            let index = Int(hotKeyID.id) - 1
            guard HotKeyAction.allCases.indices.contains(index) else { return noErr }
            let action = HotKeyAction.allCases[index]
            DispatchQueue.main.async {
                MainActor.assumeIsolated { HotKeyManager.shared.handler?(action) }
            }
            return noErr
        }, 1, &spec, nil, &eventHandler)
    }
}
