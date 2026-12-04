import AppKit
import Carbon.HIToolbox

/// The keyboard shortcut that saves a clip.
struct Shortcut: Codable, Equatable {
    /// Which physical key, as a `kVK_…` number.
    var keyCode: Int
    /// The modifier keys, as `NSEvent.ModifierFlags` raw bits.
    var modifiers: UInt
    /// The character the key types, used to show the shortcut in the menu.
    var keyCharacter: String

    static let standard = Shortcut(
        keyCode: kVK_ANSI_C,
        modifiers: NSEvent.ModifierFlags([.control, .option, .command]).rawValue,
        keyCharacter: "c"
    )

    private static let key = "clipShortcut"
    private static let allowed: NSEvent.ModifierFlags = [.control, .option, .shift, .command]
    private static let namedKeys: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "Return", kVK_Tab: "Tab", kVK_Delete: "Delete",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
    ]

    static func load() -> Shortcut {
        guard let data = UserDefaults.standard.data(forKey: key),
            let shortcut = try? JSONDecoder().decode(Shortcut.self, from: data)
        else { return .standard }
        return shortcut
    }

    func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }

    /// Makes a shortcut from a key press. Returns nil when the press cannot be
    /// a global shortcut: a plain letter would fire every time you type it, so
    /// Control, Option or Command is required. Function keys work alone.
    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection(Self.allowed)
        let code = Int(event.keyCode)
        let isFunctionKey = Self.namedKeys[code]?.hasPrefix("F") ?? false
        guard isFunctionKey || !flags.intersection([.control, .option, .command]).isEmpty else { return nil }
        self.init(keyCode: code, modifiers: flags.rawValue, keyCharacter: event.charactersIgnoringModifiers?.lowercased() ?? "")
    }

    init(keyCode: Int, modifiers: UInt, keyCharacter: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.keyCharacter = keyCharacter
    }

    var modifierFlags: NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: modifiers).intersection(Self.allowed)
    }

    /// The same modifiers in the form the Carbon hot key API wants.
    var carbonModifiers: Int {
        var result = 0
        if modifierFlags.contains(.control) { result |= controlKey }
        if modifierFlags.contains(.option) { result |= optionKey }
        if modifierFlags.contains(.shift) { result |= shiftKey }
        if modifierFlags.contains(.command) { result |= cmdKey }
        return result
    }

    /// For example "⌃⌥⌘C".
    var display: String {
        var text = ""
        if modifierFlags.contains(.control) { text += "⌃" }
        if modifierFlags.contains(.option) { text += "⌥" }
        if modifierFlags.contains(.shift) { text += "⇧" }
        if modifierFlags.contains(.command) { text += "⌘" }
        return text + (Self.namedKeys[keyCode] ?? keyCharacter.uppercased())
    }
}
