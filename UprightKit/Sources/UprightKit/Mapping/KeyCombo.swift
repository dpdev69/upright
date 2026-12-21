import Foundation

public struct KeyModifiers: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let control = KeyModifiers(rawValue: 1 << 0)
    public static let option = KeyModifiers(rawValue: 1 << 1)
    public static let shift = KeyModifiers(rawValue: 1 << 2)
    public static let command = KeyModifiers(rawValue: 1 << 3)

    public static let all: KeyModifiers = [.control, .option, .shift, .command]

    /// Each modifier on its own, in the order macOS menus show them: ⌃⌥⇧⌘.
    public var elements: [KeyModifiers] {
        [.control, .option, .shift, .command].filter { contains($0) }
    }

    /// Symbols in the order macOS menus show them: ⌃⌥⇧⌘.
    public var symbols: String {
        var result = ""
        if contains(.control) { result += "⌃" }
        if contains(.option) { result += "⌥" }
        if contains(.shift) { result += "⇧" }
        if contains(.command) { result += "⌘" }
        return result
    }
}

/// A keyboard shortcut: a virtual key code (Carbon kVK_* value) plus modifiers.
public struct KeyCombo: Codable, Hashable, Sendable {
    public var keyCode: UInt16
    public var modifiers: KeyModifiers
    /// What the key showed when it was recorded, so the shortcut reads naturally on any layout.
    public var keyLabel: String

    public init(keyCode: UInt16, modifiers: KeyModifiers = [], keyLabel: String? = nil) {
        self.keyCode = keyCode
        self.modifiers = modifiers.intersection(.all)
        self.keyLabel = keyLabel ?? Self.defaultLabel(for: keyCode)
    }

    private enum CodingKeys: String, CodingKey {
        case keyCode, modifiers, keyLabel
    }

    /// Only the key code is required; anything else missing or malformed falls back to a default.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let keyCode = try container.decode(UInt16.self, forKey: .keyCode)
        let modifiers = (try? container.decodeIfPresent(Int.self, forKey: .modifiers)).flatMap { $0 } ?? 0
        let label = (try? container.decodeIfPresent(String.self, forKey: .keyLabel)).flatMap { $0 }
        self.init(
            keyCode: keyCode,
            modifiers: KeyModifiers(rawValue: modifiers),
            keyLabel: label?.isEmpty == false ? label : nil
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(keyCode, forKey: .keyCode)
        try container.encode(modifiers.rawValue, forKey: .modifiers)
        try container.encode(keyLabel, forKey: .keyLabel)
    }

    public var displayString: String { modifiers.symbols + keyLabel }

    /// Arrow, navigation and function keys carry extra flags on real keyboards;
    /// some system shortcuts (like switching Spaces) only fire when they're present.
    public var isNavigationKey: Bool { KeyCode.navigationKeys.contains(keyCode) }

    /// Real keyboards set the Fn flag (NSEvent.ModifierFlags.function / CGEventFlags.maskSecondaryFn)
    /// for F-keys, Help, Forward Delete, Home, End, Page Up, Page Down and the arrow keys.
    public var carriesFunctionFlag: Bool {
        KeyCode.navigationKeys.contains(keyCode) || KeyCode.functionKeys[keyCode] != nil || keyCode == KeyCode.help
    }

    /// Real keyboards set the numeric-pad flag for keypad keys and the arrow keys.
    public var carriesNumericPadFlag: Bool {
        KeyCode.arrowKeys.contains(keyCode) || KeyCode.keypadKeys.contains(keyCode)
    }

    private static func defaultLabel(for keyCode: UInt16) -> String {
        KeyCode.label(for: keyCode) ?? "Key \(keyCode)"
    }
}

/// Carbon virtual key codes (kVK_*) Upright refers to by name.
public enum KeyCode {
    public static let a: UInt16 = 0x00
    public static let z: UInt16 = 0x06
    public static let c: UInt16 = 0x08
    public static let v: UInt16 = 0x09
    public static let q: UInt16 = 0x0C
    public static let w: UInt16 = 0x0D
    public static let t: UInt16 = 0x11
    public static let three: UInt16 = 0x14
    public static let four: UInt16 = 0x15
    public static let five: UInt16 = 0x17
    public static let rightBracket: UInt16 = 0x1E
    public static let leftBracket: UInt16 = 0x21
    public static let returnKey: UInt16 = 0x24
    public static let tab: UInt16 = 0x30
    public static let space: UInt16 = 0x31
    public static let delete: UInt16 = 0x33
    public static let escape: UInt16 = 0x35
    public static let help: UInt16 = 0x72
    public static let forwardDelete: UInt16 = 0x75
    public static let home: UInt16 = 0x73
    public static let end: UInt16 = 0x77
    public static let pageUp: UInt16 = 0x74
    public static let pageDown: UInt16 = 0x79
    public static let leftArrow: UInt16 = 0x7B
    public static let rightArrow: UInt16 = 0x7C
    public static let downArrow: UInt16 = 0x7D
    public static let upArrow: UInt16 = 0x7E

    /// Modifier keys (left-hand variants), used to post real modifier presses around a shortcut.
    public static let command: UInt16 = 0x37
    public static let shift: UInt16 = 0x38
    public static let option: UInt16 = 0x3A
    public static let control: UInt16 = 0x3B

    public static func modifierKey(for modifier: KeyModifiers) -> UInt16? {
        switch modifier {
        case .control: return control
        case .option: return option
        case .shift: return shift
        case .command: return command
        default: return nil
        }
    }

    static let arrowKeys: Set<UInt16> = [leftArrow, rightArrow, downArrow, upArrow]
    static let navigationKeys: Set<UInt16> = arrowKeys.union([home, end, pageUp, pageDown, forwardDelete])

    /// kVK_ANSI_Keypad* codes.
    static let keypadKeys: Set<UInt16> = [
        0x41, 0x43, 0x45, 0x47, 0x4B, 0x4C, 0x4E, 0x51,
        0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5B, 0x5C,
    ]

    static let functionKeys: [UInt16: String] = [
        0x7A: "F1", 0x78: "F2", 0x63: "F3", 0x76: "F4", 0x60: "F5", 0x61: "F6",
        0x62: "F7", 0x64: "F8", 0x65: "F9", 0x6D: "F10", 0x67: "F11", 0x6F: "F12",
        0x69: "F13", 0x6B: "F14", 0x71: "F15", 0x6A: "F16", 0x40: "F17", 0x4F: "F18", 0x50: "F19",
    ]

    static let ansiLetters: [UInt16: String] = [
        0x00: "A", 0x0B: "B", 0x08: "C", 0x02: "D", 0x0E: "E", 0x03: "F", 0x05: "G", 0x04: "H",
        0x22: "I", 0x26: "J", 0x28: "K", 0x25: "L", 0x2E: "M", 0x2D: "N", 0x1F: "O", 0x23: "P",
        0x0C: "Q", 0x0F: "R", 0x01: "S", 0x11: "T", 0x20: "U", 0x09: "V", 0x0D: "W", 0x07: "X",
        0x10: "Y", 0x06: "Z",
        0x1D: "0", 0x12: "1", 0x13: "2", 0x14: "3", 0x15: "4", 0x17: "5", 0x16: "6", 0x1A: "7",
        0x1C: "8", 0x19: "9",
        0x21: "[", 0x1E: "]", 0x29: ";", 0x27: "'", 0x2B: ",", 0x2F: ".", 0x2C: "/", 0x2A: "\\",
        0x1B: "-", 0x18: "=", 0x32: "`",
    ]

    /// Label for keys whose glyph doesn't depend on the keyboard layout (plus US-ANSI fallbacks).
    public static func label(for keyCode: UInt16) -> String? {
        switch keyCode {
        case returnKey: return "↩"
        case tab: return "⇥"
        case space: return "Space"
        case delete: return "⌫"
        case escape: return "⎋"
        case help: return "Help"
        case forwardDelete: return "⌦"
        case home: return "↖"
        case end: return "↘"
        case pageUp: return "⇞"
        case pageDown: return "⇟"
        case leftArrow: return "←"
        case rightArrow: return "→"
        case downArrow: return "↓"
        case upArrow: return "↑"
        default: return functionKeys[keyCode] ?? ansiLetters[keyCode]
        }
    }

    /// Keys that never carry a label from the layout (so the recorder must use `label(for:)`).
    public static func isLayoutIndependent(_ keyCode: UInt16) -> Bool {
        functionKeys[keyCode] != nil || [returnKey, tab, space, delete, escape, help].contains(keyCode) || navigationKeys.contains(keyCode)
    }

    /// Main-keyboard virtual key codes that can produce printable characters (ANSI/ISO main block
    /// first, then ISO Section and JIS punctuation keys). Excludes Return, Tab, Space, modifiers,
    /// navigation, function and keypad keys.
    public static let characterKeys: [UInt16] = {
        let excluded: Set<UInt16> = [0x0A, returnKey, tab, space]
        let mainBlock = (UInt16(0x00)...UInt16(0x32)).filter { !excluded.contains($0) }
        return mainBlock + [0x0A, 0x5D, 0x5E]
    }()

    /// `characterKeys` with `preferred` checked first, avoiding duplicates.
    public static func orderedCharacterKeys(startingWith preferred: UInt16) -> [UInt16] {
        var ordered = [preferred]
        ordered.reserveCapacity(characterKeys.count + 1)
        for keyCode in characterKeys where keyCode != preferred {
            ordered.append(keyCode)
        }
        return ordered
    }
}

/// A built-in character-based shortcut (such as ⌘[ for Back or ⌘Z for Undo) whose physical key
/// depends on the active keyboard layout. Resolved at execution time against the current layout,
/// falling back to the US-ANSI physical key (`fallbackKeyCode`) if resolution fails.
public struct CharacterShortcut: Hashable, Sendable {
    /// Lowercase US-English menu key equivalent character (e.g. "[", "]", "c", "v", "z", "q").
    public var character: String
    public var modifiers: KeyModifiers
    /// US-ANSI physical key used if the active layout cannot be queried or has no match.
    public var fallbackKeyCode: UInt16
    /// Whether macOS's automatic menu key-equivalent localization applies (e.g. ⌘[/⌘] remapping
    /// to ⌘Ö/⌘Ä on German or ⌘Ğ/⌘Ü on Turkish Q layouts).
    public var allowsLocalization: Bool

    public init(
        character: String,
        modifiers: KeyModifiers,
        fallbackKeyCode: UInt16,
        allowsLocalization: Bool = false
    ) {
        self.character = character
        self.modifiers = modifiers.intersection(.all)
        self.fallbackKeyCode = fallbackKeyCode
        self.allowsLocalization = allowsLocalization
    }

    public var fallbackCombo: KeyCombo {
        KeyCombo(keyCode: fallbackKeyCode, modifiers: modifiers)
    }
}

/// Pure resolution logic for `CharacterShortcut`, separated from Carbon/AppKit so it can be
/// tested on any platform and against synthetic or real keyboard layout tables.
public enum CharacterShortcutResolver {
    /// Resolves `shortcut` to the physical `KeyCombo` to post on the active keyboard layout.
    ///
    /// Order:
    /// 1. When `shortcut.allowsLocalization` is true and a platform menu localizer is provided
    ///    (macOS AppKit's `NSMenuItem.allowsAutomaticKeyEquivalentLocalization`), ask it first so
    ///    posted events match what Safari, Finder and other apps expect on international layouts.
    /// 2. Look up `shortcut.character` on the active layout's base Command layer (no extra Shift or
    ///    Option). This resolves letter shortcuts across QWERTZ, AZERTY, Dvorak, Colemak,
    ///    Turkish F and non-Latin layouts, plus brackets on layouts where they sit directly on
    ///    the Command layer.
    /// 3. If unmatched, try the active layout with extra Option / Shift modifiers.
    /// 4. If still unmatched, try the ASCII-capable fallback layout's base Command layer.
    /// 5. Finally, fall back to `shortcut.fallbackCombo`.
    public static func resolve(
        _ shortcut: CharacterShortcut,
        translate: (_ keyCode: UInt16, _ modifiers: KeyModifiers) -> String?,
        localizeMenuEquivalent: ((CharacterShortcut) -> KeyCombo?)? = nil,
        translateASCIIFallback: ((_ keyCode: UInt16, _ modifiers: KeyModifiers) -> String?)? = nil
    ) -> KeyCombo {
        if shortcut.allowsLocalization, let localized = localizeMenuEquivalent?(shortcut) {
            return localized
        }

        let target = shortcut.character.lowercased()
        let keys = KeyCode.orderedCharacterKeys(startingWith: shortcut.fallbackKeyCode)
        let baseLayer: KeyModifiers = shortcut.modifiers.contains(.command) ? .command : []

        if let keyCode = firstMatch(target: target, keys: keys, queryModifiers: baseLayer, translate: translate) {
            return KeyCombo(keyCode: keyCode, modifiers: shortcut.modifiers)
        }

        let extraModifierPasses: [KeyModifiers] = [.option, .shift, [.shift, .option]]
        for extra in extraModifierPasses {
            guard !shortcut.modifiers.isSuperset(of: extra) else { continue }
            if let keyCode = firstMatch(target: target, keys: keys, queryModifiers: baseLayer.union(extra), translate: translate) {
                return KeyCombo(keyCode: keyCode, modifiers: shortcut.modifiers.union(extra))
            }
        }

        if let translateASCIIFallback,
           let keyCode = firstMatch(target: target, keys: keys, queryModifiers: baseLayer, translate: translateASCIIFallback) {
            return KeyCombo(keyCode: keyCode, modifiers: shortcut.modifiers)
        }

        return shortcut.fallbackCombo
    }

    private static func firstMatch(
        target: String,
        keys: [UInt16],
        queryModifiers: KeyModifiers,
        translate: (_ keyCode: UInt16, _ modifiers: KeyModifiers) -> String?
    ) -> UInt16? {
        for keyCode in keys {
            if let produced = translate(keyCode, queryModifiers), produced.lowercased() == target {
                return keyCode
            }
        }
        return nil
    }
}
