import AppKit
import Carbon
import CoreGraphics
import os

/// Turns action effects into synthetic input. Keyboard, media-key and mouse events are posted
/// to the HID event tap, which requires Accessibility access.
@MainActor
final class SystemActionPerformer: ActionPerforming {
    private let source = CGEventSource(stateID: .hidSystemState)
    private let launcher = ProcessLauncher()
    private let logger = Logger(subsystem: "Upright", category: "Actions")

    /// How many held shortcuts currently need each modifier, so overlapping shortcuts that
    /// share a modifier release it only after the last one lets go.
    private var modifierHolds: [Int: Int] = [:]
    /// Resolved combos currently held for layout-dependent shortcuts, so a layout change
    /// mid-hold still releases the exact key and modifiers that went down.
    private var activeShortcuts: [CharacterShortcut: [KeyCombo]] = [:]
    private let layoutResolver = KeyboardLayoutResolver()
    /// Like `modifierHolds`, for synthetic mouse buttons and repeating media keys: two mice
    /// holding the same button (or key) post one press, and the last release ends it.
    private var mouseButtonHolds = HoldCounts<SyntheticMouseButton>()
    private var mediaKeyHolds = HoldCounts<MediaKey>()
    /// Buttons with at least one hold, in the order they went down.
    private var heldMouseButtons: [SyntheticMouseButton] = []
    private var lastClick: (button: SyntheticMouseButton, time: TimeInterval, location: CGPoint, count: Int64)?
    private var clickStates: [SyntheticMouseButton: Int64] = [:]
    private let dragRewriter = MouseDragRewriter()
    private var mediaRepeats: [MediaKey: Task<Void, Never>] = [:]

    private static let doubleClickDistance: CGFloat = 5
    private static let mediaRepeatDelay: UInt64 = 400_000_000
    private static let mediaRepeatInterval: UInt64 = 100_000_000

    func perform(_ effect: ActionEffect, phase: ActionPhase) {
        let down = phase == .down
        switch effect {
        case .keyCombo(let combo):
            down ? pressKey(combo) : releaseKey(combo)
        case .characterShortcut(let shortcut):
            if down {
                let combo = layoutResolver.resolve(shortcut)
                activeShortcuts[shortcut, default: []].append(combo)
                pressKey(combo)
            } else {
                guard var stack = activeShortcuts[shortcut], !stack.isEmpty else { return }
                let combo = stack.removeLast()
                activeShortcuts[shortcut] = stack.isEmpty ? nil : stack
                releaseKey(combo)
            }
        case .mouseButton(let button):
            postMouseButton(button, down: down)
        case .media(let key):
            if key.repeatsWhileHeld {
                down ? startRepeating(key) : stopRepeating(key)
            } else if down {
                postMediaKey(key)
            }
        case .missionControl(let mode):
            if down { openMissionControl(mode) }
        case .launchApp(let app):
            if down { launch(app) }
        case .openURL(let url):
            if down { NSWorkspace.shared.open(url) }
        case .runShortcut(let name):
            if down { launcher.run("/usr/bin/shortcuts", arguments: ["run", name]) }
        case .device:
            // Routed to the device by RemapEngine; nothing to post.
            break
        }
    }

    // MARK: Keys

    /// Posts real modifier presses before the key, like a keyboard does, so apps that track
    /// modifier state (rather than reading flags off the key event) see them too.
    private func pressKey(_ combo: KeyCombo) {
        for modifier in combo.modifiers.elements {
            let holds = modifierHolds[modifier.rawValue, default: 0]
            modifierHolds[modifier.rawValue] = holds + 1
            if holds == 0 { postModifier(modifier, down: true) }
        }
        postKey(combo, down: true)
    }

    private func releaseKey(_ combo: KeyCombo) {
        postKey(combo, down: false)
        for modifier in combo.modifiers.elements.reversed() {
            let holds = modifierHolds[modifier.rawValue, default: 0]
            guard holds > 0 else { continue }
            modifierHolds[modifier.rawValue] = holds == 1 ? nil : holds - 1
            if holds == 1 { postModifier(modifier, down: false) }
        }
    }

    private func postKey(_ combo: KeyCombo, down: Bool) {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(combo.keyCode), keyDown: down) else { return }
        var flags = heldModifierFlags.union(Self.flags(for: combo.modifiers))
        if combo.carriesFunctionFlag { flags.insert(.maskSecondaryFn) }
        if combo.carriesNumericPadFlag { flags.insert(.maskNumericPad) }
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }

    private func postModifier(_ modifier: KeyModifiers, down: Bool) {
        guard let keyCode = KeyCode.modifierKey(for: modifier),
              let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: down) else { return }
        // A modifier key reaches apps as flagsChanged, carrying the flags in effect after it.
        event.type = .flagsChanged
        event.flags = heldModifierFlags
        event.post(tap: .cghidEventTap)
    }

    private var heldModifierFlags: CGEventFlags {
        Self.flags(for: KeyModifiers(rawValue: modifierHolds.keys.reduce(0, |)))
    }

    private static func flags(for modifiers: KeyModifiers) -> CGEventFlags {
        var flags = CGEventFlags()
        if modifiers.contains(.command) { flags.insert(.maskCommand) }
        if modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if modifiers.contains(.control) { flags.insert(.maskControl) }
        if modifiers.contains(.shift) { flags.insert(.maskShift) }
        return flags
    }

    // MARK: Mouse buttons

    private func postMouseButton(_ button: SyntheticMouseButton, down: Bool) {
        // Only the first press and the last release reach the system; the ones in between are
        // another mouse holding the same button, or a release with nothing held.
        guard down ? mouseButtonHolds.acquire(button) : mouseButtonHolds.release(button) else { return }
        let location = CGEvent(source: nil)?.location ?? .zero
        guard let event = CGEvent(
            mouseEventSource: source,
            mouseType: down ? .otherMouseDown : .otherMouseUp,
            mouseCursorPosition: location,
            mouseButton: .center
        ) else { return }
        event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button.rawValue))
        event.setIntegerValueField(.mouseEventClickState, value: down ? nextClickState(button, at: location) : clickStates[button] ?? 1)
        event.flags = CGEventSource.flagsState(.combinedSessionState)

        heldMouseButtons.removeAll { $0 == button }
        if down {
            heldMouseButtons.append(button)
        } else {
            clickStates[button] = nil
        }
        // While a button is held, pointer movement must arrive as drags of that button.
        dragRewriter.setButton(heldMouseButtons.last.map { Int64($0.rawValue) })
        event.post(tap: .cghidEventTap)
    }

    private func nextClickState(_ button: SyntheticMouseButton, at location: CGPoint) -> Int64 {
        let now = ProcessInfo.processInfo.systemUptime
        var count: Int64 = 1
        if let last = lastClick, last.button == button,
           now - last.time <= NSEvent.doubleClickInterval,
           hypot(location.x - last.location.x, location.y - last.location.y) <= Self.doubleClickDistance {
            count = last.count + 1
        }
        lastClick = (button, now, location, count)
        clickStates[button] = count
        return count
    }

    // MARK: Media keys

    private func startRepeating(_ key: MediaKey) {
        // A second mouse holding the same key joins the repeat that is already running.
        guard mediaKeyHolds.acquire(key) else { return }
        postMediaKey(key)
        mediaRepeats[key] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.mediaRepeatDelay)
            while !Task.isCancelled, let self {
                self.postMediaKey(key)
                try? await Task.sleep(nanoseconds: Self.mediaRepeatInterval)
            }
        }
    }

    private func stopRepeating(_ key: MediaKey) {
        guard mediaKeyHolds.release(key) else { return }
        mediaRepeats.removeValue(forKey: key)?.cancel()
    }

    /// Media keys are NSSystemDefined events (subtype 8) carrying the NX_KEYTYPE in data1.
    private func postMediaKey(_ key: MediaKey) {
        for down in [true, false] {
            let state = down ? 0xA00 : 0xB00
            let event = NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state)),
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: (key.rawValue << 16) | state,
                data2: -1
            )
            event?.cgEvent?.post(tap: .cghidEventTap)
        }
    }

    // MARK: Apps and processes

    /// Mission Control.app, looked up once.
    private lazy var missionControlURL: URL? = {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.exposelauncher") {
            return url
        }
        let url = URL(fileURLWithPath: "/System/Applications/Mission Control.app")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }()

    private func openMissionControl(_ mode: MissionControlMode) {
        // Mission Control.app is arm64e-only. Executing it from this arm64 app is
        // killed immediately, so LaunchServices (NSWorkspace) has to start it.
        let arguments = mode.rawValue.isEmpty ? [] : [mode.rawValue]
        guard let url = missionControlURL else {
            let openArguments = ["-a", "Mission Control"] + (arguments.isEmpty ? [] : ["--args"] + arguments)
            launcher.run("/usr/bin/open", arguments: openArguments)
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = arguments
        configuration.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [logger] _, error in
            if let error {
                logger.error("Could not open Mission Control: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func launch(_ app: AppReference) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.bundleID) else {
            logger.error("No app with bundle ID \(app.bundleID, privacy: .public)")
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [logger] _, error in
            if let error {
                logger.error("Could not open \(app.bundleID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}

/// Resolves built-in `CharacterShortcut` actions against the active macOS keyboard layout,
/// caching results per input source ID and clearing on layout switches.
@MainActor
private final class KeyboardLayoutResolver {
    private var cachedLayoutID: String?
    private var cache: [CharacterShortcut: KeyCombo] = [:]
    private let observerToken = DistributedObserverToken()
    private let probeSource = CGEventSource(stateID: .privateState)

    init() {
        let name = Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)
        observerToken.set(DistributedNotificationCenter.default().addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActorDelivery.run { self?.invalidate() }
        })
    }

    func resolve(_ shortcut: CharacterShortcut) -> KeyCombo {
        let layoutID = Self.currentLayoutID()
        if layoutID != cachedLayoutID {
            cachedLayoutID = layoutID
            cache.removeAll(keepingCapacity: true)
        }
        if let cached = cache[shortcut] {
            return cached
        }

        let currentLayoutData = Self.currentLayoutData()
        let asciiFallbackData = Self.asciiFallbackLayoutData()
        let keyboardType = UInt32(LMGetKbdType())

        let resolved = CharacterShortcutResolver.resolve(
            shortcut,
            translate: { keyCode, modifiers in
                guard let currentLayoutData else { return nil }
                return Self.translate(layoutData: currentLayoutData, keyCode: keyCode, modifiers: modifiers, keyboardType: keyboardType)
            },
            localizeMenuEquivalent: { candidate in
                self.localizeViaMenu(candidate)
            },
            translateASCIIFallback: { keyCode, modifiers in
                guard let asciiFallbackData else { return nil }
                return Self.translate(layoutData: asciiFallbackData, keyCode: keyCode, modifiers: modifiers, keyboardType: keyboardType)
            }
        )
        cache[shortcut] = resolved
        return resolved
    }

    private func invalidate() {
        cachedLayoutID = nil
        cache.removeAll(keepingCapacity: true)
    }

    // MARK: AppKit automatic menu localization

    private final class ProbeTarget: NSObject {
        var matched = false
        @objc func fire(_ sender: Any?) { matched = true }
    }

    /// Probes an unattached NSMenu with `allowsAutomaticKeyEquivalentLocalization = true` so
    /// shortcuts like ⌘[ and ⌘] resolve to the exact key macOS remaps them to on the active
    /// layout (for example ⌘Ö / ⌘Ä on German or ⌘Ğ / ⌘Ü on Turkish Q). Never posts any event.
    private func localizeViaMenu(_ shortcut: CharacterShortcut) -> KeyCombo? {
        let target = ProbeTarget()
        let menu = NSMenu(title: "")
        menu.autoenablesItems = false
        let item = NSMenuItem(title: "", action: #selector(ProbeTarget.fire(_:)), keyEquivalent: shortcut.character)
        item.keyEquivalentModifierMask = Self.nsFlags(for: shortcut.modifiers)
        item.allowsAutomaticKeyEquivalentLocalization = true
        item.target = target
        item.isEnabled = true
        menu.addItem(item)

        let keys = KeyCode.orderedCharacterKeys(startingWith: shortcut.fallbackKeyCode)
        let extraPasses: [KeyModifiers] = [[], .option, .shift, [.shift, .option]]
        for extra in extraPasses {
            if !extra.isEmpty && shortcut.modifiers.isSuperset(of: extra) { continue }
            let combinedModifiers = shortcut.modifiers.union(extra)
            let flags = Self.cgFlags(for: combinedModifiers)
            for keyCode in keys {
                guard let cgEvent = CGEvent(keyboardEventSource: probeSource, virtualKey: CGKeyCode(keyCode), keyDown: true) else { continue }
                cgEvent.flags = flags
                guard let nsEvent = NSEvent(cgEvent: cgEvent) else { continue }
                target.matched = false
                if menu.performKeyEquivalent(with: nsEvent), target.matched {
                    return KeyCombo(keyCode: keyCode, modifiers: combinedModifiers)
                }
            }
        }
        return nil
    }

    // MARK: Carbon TIS / UCKeyTranslate

    private static func currentLayoutID() -> String? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
    }

    private static func currentLayoutData() -> Data? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else { return nil }
        return layoutData(for: source)
    }

    private static func asciiFallbackLayoutData() -> Data? {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue() else { return nil }
        return layoutData(for: source)
    }

    private static func layoutData(for source: TISInputSource) -> Data? {
        guard let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        return Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
    }

    private static func translate(layoutData: Data, keyCode: UInt16, modifiers: KeyModifiers, keyboardType: UInt32) -> String? {
        var carbonModifiers = 0
        if modifiers.contains(.command) { carbonModifiers |= cmdKey }
        if modifiers.contains(.option) { carbonModifiers |= optionKey }
        if modifiers.contains(.shift) { carbonModifiers |= shiftKey }
        if modifiers.contains(.control) { carbonModifiers |= controlKey }
        let modifierKeyState = UInt32((carbonModifiers >> 8) & 0xFF)

        return layoutData.withUnsafeBytes { rawBuffer -> String? in
            guard let layout = rawBuffer.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            var deadKeyState: UInt32 = 0
            var chars = [UniChar](repeating: 0, count: 4)
            var length = 0
            let status = UCKeyTranslate(
                layout,
                keyCode,
                UInt16(kUCKeyActionDisplay),
                modifierKeyState,
                keyboardType,
                OptionBits(kUCKeyTranslateNoDeadKeysMask),
                &deadKeyState,
                chars.count,
                &length,
                &chars
            )
            guard status == noErr, length > 0 else { return nil }
            return String(utf16CodeUnits: chars, count: length)
        }
    }

    private static func cgFlags(for modifiers: KeyModifiers) -> CGEventFlags {
        var flags = CGEventFlags()
        if modifiers.contains(.command) { flags.insert(.maskCommand) }
        if modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if modifiers.contains(.control) { flags.insert(.maskControl) }
        if modifiers.contains(.shift) { flags.insert(.maskShift) }
        return flags
    }

    private static func nsFlags(for modifiers: KeyModifiers) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if modifiers.contains(.command) { flags.insert(.command) }
        if modifiers.contains(.option) { flags.insert(.option) }
        if modifiers.contains(.control) { flags.insert(.control) }
        if modifiers.contains(.shift) { flags.insert(.shift) }
        return flags
    }
}

/// Holds a distributed-notification observer so `@MainActor` owners don't touch isolated state in `deinit`.
private final class DistributedObserverToken: @unchecked Sendable {
    private var token: NSObjectProtocol?

    func set(_ token: NSObjectProtocol) {
        if let existing = self.token {
            DistributedNotificationCenter.default().removeObserver(existing)
        }
        self.token = token
    }

    deinit {
        if let token {
            DistributedNotificationCenter.default().removeObserver(token)
        }
    }
}

/// How many holders currently need each key. `acquire` is true for the first holder and
/// `release` for the last, which are the only moments that change what the system sees.
fileprivate struct HoldCounts<Key: Hashable> {
    private var counts: [Key: Int] = [:]

    mutating func acquire(_ key: Key) -> Bool {
        let count = counts[key, default: 0] + 1
        counts[key] = count
        return count == 1
    }

    /// False while other holders remain, and for a key nobody holds.
    mutating func release(_ key: Key) -> Bool {
        guard let count = counts[key] else { return false }
        counts[key] = count == 1 ? nil : count - 1
        return count == 1
    }
}

/// Runs helper tools without a shell and keeps each `Process` alive until it exits, so it's
/// reaped instead of left as a zombie.
@MainActor
final class ProcessLauncher {
    private var running: [ObjectIdentifier: Process] = [:]
    private let logger = Logger(subsystem: "Upright", category: "Processes")

    func run(_ executable: String, arguments: [String], completion: (@MainActor @Sendable (Int32) -> Void)? = nil) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let id = ObjectIdentifier(process)
        process.terminationHandler = { [weak self] finished in
            let status = finished.terminationStatus
            Task { @MainActor in
                self?.running[id] = nil
                completion?(status)
            }
        }
        running[id] = process
        do {
            try process.run()
        } catch {
            running[id] = nil
            logger.error("Could not run \(executable, privacy: .public): \(error.localizedDescription, privacy: .public)")
            completion?(-1)
        }
    }
}

/// While a synthetic mouse button is held, rewrites pointer movement into drags of that button
/// with an active session event tap. The tap is created on the first press and then only
/// enabled while a button is held.
@MainActor
final class MouseDragRewriter {
    private var tap: DragEventTap?

    func setButton(_ buttonNumber: Int64?) {
        guard let buttonNumber else {
            tap?.disable()
            return
        }
        // A tap whose port macOS invalidated (e.g. after an Accessibility reset) is dropped; its run loop exits on its own once its only source is gone.
        if tap?.isValid != true {
            let tap = DragEventTap()
            guard tap.start() else { return }
            self.tap = tap
        }
        tap?.enable(button: buttonNumber)
    }
}

/// The drag tap. Runs on its own thread so pointer movement never waits on the main thread.
/// `start`, `enable` and `disable` are called from the main actor; the callback runs on the tap
/// thread. `button` is shared through its lock, so a release stops rewriting before the
/// synthetic mouse-up is posted. `port` is set on the tap thread before `start` returns and
/// never changes afterwards.
private final class DragEventTap: @unchecked Sendable {
    private let button = OSAllocatedUnfairLock<Int64?>(initialState: nil)
    private var port: CFMachPort?

    var isValid: Bool { port.map { CFMachPortIsValid($0) } ?? false }

    /// Creates the tap on a new thread and waits until it is listening. False when macOS refused.
    func start() -> Bool {
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            let mask = CGEventMask(1) << CGEventType.mouseMoved.rawValue
            guard let port = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: { _, type, event, userInfo in
                    guard let userInfo else { return Unmanaged.passUnretained(event) }
                    return Unmanaged<DragEventTap>.fromOpaque(userInfo).takeUnretainedValue().handle(type, event)
                },
                userInfo: Unmanaged.passUnretained(self).toOpaque()
            ) else {
                ready.signal()
                return
            }
            CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
            self.port = port
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "Upright drag tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        return port != nil
    }

    /// Enabling synchronously (rather than on the tap thread) means the tap is listening before
    /// the caller posts the synthetic mouse-down, so no early movement escapes as a plain move.
    func enable(button number: Int64) {
        button.withLock { $0 = number }
        if let port { CGEvent.tapEnable(tap: port, enable: true) }
    }

    func disable() {
        button.withLock { $0 = nil }
        if let port { CGEvent.tapEnable(tap: port, enable: false) }
    }

    // MARK: Tap thread

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            guard let port, button.withLock({ $0 }) != nil else { break }
            CGEvent.tapEnable(tap: port, enable: true)
            // Main may have released the button meanwhile; don't leave the tap on with nothing held.
            if button.withLock({ $0 }) == nil { CGEvent.tapEnable(tap: port, enable: false) }
        case .mouseMoved:
            if let number = button.withLock({ $0 }) {
                event.type = .otherMouseDragged
                event.setIntegerValueField(.mouseEventButtonNumber, value: number)
            }
        default:
            break
        }
        return Unmanaged.passUnretained(event)
    }
}
