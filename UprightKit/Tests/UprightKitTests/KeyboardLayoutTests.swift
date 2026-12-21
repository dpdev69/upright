import XCTest
@testable import UprightKit
#if canImport(Carbon)
import Carbon
#endif

final class KeyboardLayoutTests: XCTestCase {
    // MARK: SystemAction classification

    func testCharacterBasedBuiltInActionsUseCharacterShortcuts() {
        let characterActions: [(SystemAction, String, KeyModifiers, UInt16, Bool)] = [
            (.navigateBack, "[", .command, KeyCode.leftBracket, true),
            (.navigateForward, "]", .command, KeyCode.rightBracket, true),
            (.copy, "c", .command, KeyCode.c, false),
            (.paste, "v", .command, KeyCode.v, false),
            (.undo, "z", .command, KeyCode.z, false),
            (.redo, "z", [.command, .shift], KeyCode.z, false),
            (.lockScreen, "q", [.control, .command], KeyCode.q, false),
        ]

        for (action, character, modifiers, fallback, allowsLocalization) in characterActions {
            let expected = ActionEffect.characterShortcut(
                CharacterShortcut(
                    character: character,
                    modifiers: modifiers,
                    fallbackKeyCode: fallback,
                    allowsLocalization: allowsLocalization
                )
            )
            XCTAssertEqual(action.effect, expected, action.rawValue)
            XCTAssertTrue(action.effect.requiresAccessibility, action.rawValue)
            XCTAssertTrue(action.effect.tracksButtonState, action.rawValue)
        }
    }

    func testLayoutIndependentBuiltInActionsStayPhysicalKeyCombos() {
        let physicalActions: [SystemAction] = [
            .previousTab, .nextTab, .spaceLeft, .spaceRight, .spotlight, .screenshot,
        ]
        for action in physicalActions {
            guard case .keyCombo = action.effect else {
                XCTFail("Expected physical keyCombo for \(action.rawValue), got \(action.effect)")
                continue
            }
            XCTAssertTrue(action.effect.requiresAccessibility, action.rawValue)
            XCTAssertTrue(action.effect.tracksButtonState, action.rawValue)
        }
    }

    func testCharacterKeysExcludeNonPrintableAndKeypadKeys() {
        let excluded: [UInt16] = [
            KeyCode.returnKey, KeyCode.tab, KeyCode.space, KeyCode.delete, KeyCode.escape,
            KeyCode.leftArrow, KeyCode.rightArrow, KeyCode.upArrow, KeyCode.downArrow,
            0x56, // keypad 4
            0x7A, // F1
        ]
        for keyCode in excluded {
            XCTAssertFalse(KeyCode.characterKeys.contains(keyCode), "Unexpected keyCode \(keyCode)")
        }
        let ordered = KeyCode.orderedCharacterKeys(startingWith: KeyCode.leftBracket)
        XCTAssertEqual(ordered.first, KeyCode.leftBracket)
        XCTAssertEqual(ordered.count, Set(ordered).count)
    }

    // MARK: Pure cross-platform resolution (runs on Linux and macOS)

    func testResolvesGermanQWERTZShortcutsAndLocalizedNavigation() {
        // German QWERTZ: Z sits on 0x10 (ANSI Y), 0x21 is ü, 0x1E is + (Zoom In in Safari),
        // [ / ] live behind Option+5 (0x17) / Option+6 (0x16), and macOS localizes ⌘[/⌘] to ⌘Ö/⌘Ä.
        let germanCmdLayer: [UInt16: String] = [
            0x08: "c", 0x09: "v", 0x0C: "q", 0x10: "z", 0x06: "y",
            0x21: "ü", 0x1E: "+", 0x29: "ö", 0x27: "ä",
        ]
        let germanCmdOptLayer: [UInt16: String] = [
            0x17: "[", 0x16: "]",
        ]
        let translate: (UInt16, KeyModifiers) -> String? = { kc, mods in
            if mods.contains(.option) { return germanCmdOptLayer[kc] }
            return germanCmdLayer[kc]
        }
        let localize: (CharacterShortcut) -> KeyCombo? = { shortcut in
            switch shortcut.character {
            case "[": return KeyCombo(keyCode: 0x29, modifiers: shortcut.modifiers) // ⌘Ö
            case "]": return KeyCombo(keyCode: 0x27, modifiers: shortcut.modifiers) // ⌘Ä
            default: return nil
            }
        }

        XCTAssertEqual(
            resolveAction(.navigateBack, translate: translate, localize: localize),
            KeyCombo(keyCode: 0x29, modifiers: .command)
        )
        XCTAssertEqual(
            resolveAction(.navigateForward, translate: translate, localize: localize),
            KeyCombo(keyCode: 0x27, modifiers: .command)
        )
        XCTAssertEqual(
            resolveAction(.undo, translate: translate, localize: localize),
            KeyCombo(keyCode: 0x10, modifiers: .command)
        )
        XCTAssertEqual(
            resolveAction(.redo, translate: translate, localize: localize),
            KeyCombo(keyCode: 0x10, modifiers: [.command, .shift])
        )
        XCTAssertEqual(
            resolveAction(.copy, translate: translate, localize: localize),
            KeyCombo(keyCode: 0x08, modifiers: .command)
        )
        XCTAssertEqual(
            resolveAction(.lockScreen, translate: translate, localize: localize),
            KeyCombo(keyCode: 0x0C, modifiers: [.control, .command])
        )
    }

    func testResolvesFrenchAZERTYWithoutClosingWindowOnUndo() {
        // French AZERTY: Z is 0x0D (ANSI W), Q is 0x00 (ANSI A), 0x06 is W (⌘W closes windows!).
        let frenchCmdLayer: [UInt16: String] = [
            0x08: "c", 0x09: "v", 0x0D: "z", 0x06: "w", 0x00: "q", 0x0C: "a",
            0x21: "^", 0x1E: "$",
        ]
        let frenchCmdShiftOptLayer: [UInt16: String] = [
            0x17: "[", 0x1B: "]",
        ]
        let translate: (UInt16, KeyModifiers) -> String? = { kc, mods in
            if mods.contains(.option) && mods.contains(.shift) { return frenchCmdShiftOptLayer[kc] }
            return frenchCmdLayer[kc]
        }

        XCTAssertEqual(resolveAction(.undo, translate: translate), KeyCombo(keyCode: 0x0D, modifiers: .command))
        XCTAssertEqual(resolveAction(.redo, translate: translate), KeyCombo(keyCode: 0x0D, modifiers: [.command, .shift]))
        XCTAssertEqual(resolveAction(.lockScreen, translate: translate), KeyCombo(keyCode: 0x00, modifiers: [.control, .command]))
        // Without a menu localizer, brackets fall back to the Option+Shift layer.
        XCTAssertEqual(
            resolveAction(.navigateBack, translate: translate),
            KeyCombo(keyCode: 0x17, modifiers: [.command, .shift, .option])
        )
        XCTAssertEqual(
            resolveAction(.navigateForward, translate: translate),
            KeyCombo(keyCode: 0x1B, modifiers: [.command, .shift, .option])
        )
    }

    func testResolvesDvorakAndTurkishFCharacters() {
        let dvorak: [UInt16: String] = [
            0x22: "c", 0x2F: "v", 0x2C: "z", 0x07: "q", 0x1B: "[", 0x18: "]",
        ]
        let translateDvorak: (UInt16, KeyModifiers) -> String? = { kc, mods in
            mods == .command ? dvorak[kc] : nil
        }
        XCTAssertEqual(resolveAction(.navigateBack, translate: translateDvorak), KeyCombo(keyCode: 0x1B, modifiers: .command))
        XCTAssertEqual(resolveAction(.navigateForward, translate: translateDvorak), KeyCombo(keyCode: 0x18, modifiers: .command))
        XCTAssertEqual(resolveAction(.copy, translate: translateDvorak), KeyCombo(keyCode: 0x22, modifiers: .command))
        XCTAssertEqual(resolveAction(.paste, translate: translateDvorak), KeyCombo(keyCode: 0x2F, modifiers: .command))
        XCTAssertEqual(resolveAction(.undo, translate: translateDvorak), KeyCombo(keyCode: 0x2C, modifiers: .command))
        XCTAssertEqual(resolveAction(.lockScreen, translate: translateDvorak), KeyCombo(keyCode: 0x07, modifiers: [.control, .command]))

        let turkishF: [UInt16: String] = [
            0x09: "c", 0x08: "v", 0x2D: "z", 0x18: "q",
        ]
        let translateTurkishF: (UInt16, KeyModifiers) -> String? = { kc, mods in
            mods == .command ? turkishF[kc] : nil
        }
        XCTAssertEqual(resolveAction(.copy, translate: translateTurkishF), KeyCombo(keyCode: 0x09, modifiers: .command))
        XCTAssertEqual(resolveAction(.paste, translate: translateTurkishF), KeyCombo(keyCode: 0x08, modifiers: .command))
        XCTAssertEqual(resolveAction(.undo, translate: translateTurkishF), KeyCombo(keyCode: 0x2D, modifiers: .command))
        XCTAssertEqual(resolveAction(.lockScreen, translate: translateTurkishF), KeyCombo(keyCode: 0x18, modifiers: [.control, .command]))
    }

    func testAllowsLocalizationOnlyAppliesWhenEnabled() {
        var localizedCalls: [String] = []
        let localize: (CharacterShortcut) -> KeyCombo? = { shortcut in
            localizedCalls.append(shortcut.character)
            return KeyCombo(keyCode: 0x29, modifiers: shortcut.modifiers)
        }
        let translate: (UInt16, KeyModifiers) -> String? = { kc, _ in
            kc == 0x10 ? "z" : nil
        }

        // Undo has allowsLocalization == false, so the menu localizer must not be consulted.
        let undo = resolveAction(.undo, translate: translate, localize: localize)
        XCTAssertEqual(undo, KeyCombo(keyCode: 0x10, modifiers: .command))
        XCTAssertTrue(localizedCalls.isEmpty)

        // Back has allowsLocalization == true, so the menu localizer runs first.
        let back = resolveAction(.navigateBack, translate: translate, localize: localize)
        XCTAssertEqual(back, KeyCombo(keyCode: 0x29, modifiers: .command))
        XCTAssertEqual(localizedCalls, ["["])
    }

    func testFallsBackToASCIILayoutThenUSANSI() {
        let nonLatin: (UInt16, KeyModifiers) -> String? = { _, _ in nil }
        let asciiFallback: (UInt16, KeyModifiers) -> String? = { kc, mods in
            mods == .command && kc == 0x10 ? "z" : nil
        }

        let undo = resolveAction(.undo, translate: nonLatin, asciiFallback: asciiFallback)
        XCTAssertEqual(undo, KeyCombo(keyCode: 0x10, modifiers: .command))

        let copy = resolveAction(.copy, translate: nonLatin, asciiFallback: asciiFallback)
        XCTAssertEqual(copy, KeyCombo(keyCode: KeyCode.c, modifiers: .command))
    }

    // MARK: Real macOS UCKeyboardLayout integration tests

    #if canImport(Carbon)
    func testRealMacOSLayoutsResolveExpectedKeys() throws {
        struct Expectation {
            let layoutID: String
            let copy: UInt16
            let paste: UInt16
            let undo: UInt16
            let lock: UInt16
            let directBack: UInt16?
            let directForward: UInt16?
        }

        let cases: [Expectation] = [
            Expectation(layoutID: "com.apple.keylayout.US", copy: 0x08, paste: 0x09, undo: 0x06, lock: 0x0C, directBack: 0x21, directForward: 0x1E),
            Expectation(layoutID: "com.apple.keylayout.German", copy: 0x08, paste: 0x09, undo: 0x10, lock: 0x0C, directBack: nil, directForward: nil),
            Expectation(layoutID: "com.apple.keylayout.French", copy: 0x08, paste: 0x09, undo: 0x0D, lock: 0x00, directBack: nil, directForward: nil),
            Expectation(layoutID: "com.apple.keylayout.Turkish-QWERTY-PC", copy: 0x08, paste: 0x09, undo: 0x06, lock: 0x0C, directBack: nil, directForward: nil),
            Expectation(layoutID: "com.apple.keylayout.Turkish", copy: 0x09, paste: 0x08, undo: 0x2D, lock: 0x18, directBack: nil, directForward: nil),
            Expectation(layoutID: "com.apple.keylayout.Dvorak", copy: 0x22, paste: 0x2F, undo: 0x2C, lock: 0x07, directBack: 0x1B, directForward: 0x18),
            Expectation(layoutID: "com.apple.keylayout.Russian", copy: 0x08, paste: 0x09, undo: 0x06, lock: 0x0C, directBack: 0x21, directForward: 0x1E),
        ]

        var tested = 0
        for item in cases {
            guard let data = layoutData(forInputSourceID: item.layoutID) else { continue }
            tested += 1
            let translate = makeUCTranslator(data: data)

            XCTAssertEqual(resolveAction(.copy, translate: translate).keyCode, item.copy, "\(item.layoutID) copy")
            XCTAssertEqual(resolveAction(.paste, translate: translate).keyCode, item.paste, "\(item.layoutID) paste")
            XCTAssertEqual(resolveAction(.undo, translate: translate).keyCode, item.undo, "\(item.layoutID) undo")
            XCTAssertEqual(resolveAction(.redo, translate: translate), KeyCombo(keyCode: item.undo, modifiers: [.command, .shift]), "\(item.layoutID) redo")
            XCTAssertEqual(resolveAction(.lockScreen, translate: translate), KeyCombo(keyCode: item.lock, modifiers: [.control, .command]), "\(item.layoutID) lock")

            if let directBack = item.directBack, let directForward = item.directForward {
                XCTAssertEqual(resolveAction(.navigateBack, translate: translate), KeyCombo(keyCode: directBack, modifiers: .command), "\(item.layoutID) back")
                XCTAssertEqual(resolveAction(.navigateForward, translate: translate), KeyCombo(keyCode: directForward, modifiers: .command), "\(item.layoutID) forward")
            } else {
                // On German/French/Turkish, physical 0x1E must NOT match "]" on the base Command layer
                // (on German 0x1E is "+", which triggers Safari Zoom In instead of Forward).
                XCTAssertNotEqual(translate(KeyCode.rightBracket, .command), "]", "\(item.layoutID) 0x1E should not be ]")
            }
        }
        XCTAssertGreaterThan(tested, 0, "Expected at least one built-in macOS keyboard layout")
    }

    private func layoutData(forInputSourceID id: String) -> Data? {
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        guard let sources = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource],
              let source = sources.first,
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        return Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
    }

    private func makeUCTranslator(data: Data) -> (UInt16, KeyModifiers) -> String? {
        let kbdType = UInt32(LMGetKbdType())
        return { keyCode, modifiers in
            var carbon = 0
            if modifiers.contains(.command) { carbon |= cmdKey }
            if modifiers.contains(.option) { carbon |= optionKey }
            if modifiers.contains(.shift) { carbon |= shiftKey }
            if modifiers.contains(.control) { carbon |= controlKey }
            let state = UInt32((carbon >> 8) & 0xFF)
            return data.withUnsafeBytes { rawBuffer -> String? in
                guard let layout = rawBuffer.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
                var deadKey: UInt32 = 0
                var chars = [UniChar](repeating: 0, count: 4)
                var length = 0
                let status = UCKeyTranslate(
                    layout,
                    keyCode,
                    UInt16(kUCKeyActionDisplay),
                    state,
                    kbdType,
                    OptionBits(kUCKeyTranslateNoDeadKeysMask),
                    &deadKey,
                    chars.count,
                    &length,
                    &chars
                )
                guard status == noErr, length > 0 else { return nil }
                return String(utf16CodeUnits: chars, count: length)
            }
        }
    }
    #endif

    // MARK: Helpers

    private func resolveAction(
        _ action: SystemAction,
        translate: (UInt16, KeyModifiers) -> String?,
        localize: ((CharacterShortcut) -> KeyCombo?)? = nil,
        asciiFallback: ((UInt16, KeyModifiers) -> String?)? = nil
    ) -> KeyCombo {
        guard case .characterShortcut(let shortcut) = action.effect else {
            XCTFail("Expected characterShortcut for \(action.rawValue)")
            return KeyCombo(keyCode: 0)
        }
        return CharacterShortcutResolver.resolve(
            shortcut,
            translate: translate,
            localizeMenuEquivalent: localize,
            translateASCIIFallback: asciiFallback
        )
    }
}
