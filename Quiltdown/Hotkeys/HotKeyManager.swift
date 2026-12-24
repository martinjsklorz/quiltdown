import AppKit
import Carbon.HIToolbox
import Observation

/// The session actions (FR8).
enum HotKeyAction: String, CaseIterable, Identifiable, Codable {
    case createNote
    case copyMarkdown
    case copyRichText
    case copyImage
    case removeLastSnap
    case discardSession

    var id: String { rawValue }

    var title: String {
        switch self {
        case .createNote: return "Create note"
        case .copyMarkdown: return "Copy Markdown"
        case .copyRichText: return "Copy rich text"
        case .copyImage: return "Copy image"
        case .removeLastSnap: return "Remove last snap"
        case .discardSession: return "Discard session"
        }
    }

    var defaultCombo: KeyCombo {
        let mods = UInt32(controlKey | optionKey | cmdKey)
        switch self {
        case .createNote: return KeyCombo(letter: "N", fallback: kVK_ANSI_N, modifiers: mods)
        case .copyMarkdown: return KeyCombo(letter: "C", fallback: kVK_ANSI_C, modifiers: mods)
        case .copyRichText: return KeyCombo(letter: "R", fallback: kVK_ANSI_R, modifiers: mods)
        case .copyImage: return KeyCombo(letter: "I", fallback: kVK_ANSI_I, modifiers: mods)
        case .removeLastSnap: return KeyCombo(letter: "Z", fallback: kVK_ANSI_Z, modifiers: mods)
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

    /// The key that types `letter` in the current layout: key codes are positions, and the
    /// "Z" position of a US keyboard is "Y" on a German one.
    init(letter: String, fallback: Int, modifiers: UInt32) {
        let code = (0..<UInt32(kVK_ANSI_KeypadDecimal)).first { Self.keyName($0) == letter }
        self.init(keyCode: code ?? UInt32(fallback), modifiers: modifiers)
    }

    /// nil for keys that must stay free: a global hotkey takes the keys away from every app,
    /// so ⌘C or a plain letter is not accepted. F-keys need no modifier.
    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var mods: UInt32 = 0
        if flags.contains(.command) { mods |= UInt32(cmdKey) }
        if flags.contains(.option) { mods |= UInt32(optionKey) }
        if flags.contains(.control) { mods |= UInt32(controlKey) }
        if flags.contains(.shift) { mods |= UInt32(shiftKey) }
        let isFunctionKey = Self.fKeys[Int(event.keyCode)] != nil
        guard isFunctionKey || mods.nonzeroBitCount >= 2 else { return nil }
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
@Observable
final class HotKeyManager {
    static let shared = HotKeyManager()

    @ObservationIgnored var handler: ((HotKeyAction) -> Void)?

    private var combos: [HotKeyAction: KeyCombo] = [:]
    /// Actions whose shortcut macOS refused, because another app holds it.
    private(set) var unavailable = Set<HotKeyAction>()
    @ObservationIgnored private var refs: [HotKeyAction: EventHotKeyRef] = [:]
    @ObservationIgnored private var eventHandler: EventHandlerRef?
    private let signature: OSType = 0x5154_4457 // 'QTDW'

    private init() { loadCombos() }

    private func loadCombos() {
        for action in HotKeyAction.allCases {
            let stored = UserDefaults.standard.data(forKey: key(action))
            combos[action] = stored.flatMap { try? JSONDecoder().decode(KeyCombo.self, from: $0) } ?? action.defaultCombo
        }
    }

    func combo(for action: HotKeyAction) -> KeyCombo { combos[action] ?? action.defaultCombo }

    /// Changes a shortcut. Returns the reason if it cannot be used; the old one then stays.
    func setCombo(_ combo: KeyCombo, for action: HotKeyAction) -> String? {
        if let other = HotKeyAction.allCases.first(where: { $0 != action && self.combo(for: $0) == combo }) {
            return "\(combo.displayString) is already used for “\(other.title)”"
        }
        let previous = self.combo(for: action)
        combos[action] = combo
        registerAll()
        if unavailable.contains(action) {
            combos[action] = previous
            registerAll()
            return "\(combo.displayString) is used by another app"
        }
        if let data = try? JSONEncoder().encode(combo) {
            UserDefaults.standard.set(data, forKey: key(action))
        }
        return nil
    }

    func resetToDefaults() {
        HotKeyAction.allCases.forEach { UserDefaults.standard.removeObject(forKey: key($0)) }
        loadCombos()
        registerAll()
    }

    /// Temporarily disables hotkeys while the user records a new one.
    func suspend() { unregisterAll() }
    func resume() { registerAll() }

    func registerAll() {
        installHandlerIfNeeded()
        unregisterAll()
        var refused = Set<HotKeyAction>()
        for (index, action) in HotKeyAction.allCases.enumerated() {
            let combo = combo(for: action)
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: signature, id: UInt32(index + 1))
            let status = RegisterEventHotKey(combo.keyCode, combo.modifiers, id, GetEventDispatcherTarget(), 0, &ref)
            if status == noErr, let ref { refs[action] = ref } else { refused.insert(action) }
        }
        if refused != unavailable { unavailable = refused }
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
