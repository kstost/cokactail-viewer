/// Decides, for every keyboard event, whether macOS may see it or whether it goes to the
/// host. Pure Swift (no AppKit / CoreGraphics) so the rules can be unit tested anywhere.
///
/// Rule: while `armed`, nothing reaches macOS. Every key, modifier, Caps Lock, Fn and media
/// key is consumed; keys the host understands are forwarded, the rest are dropped. The one
/// exception is the release chord ⌃⌥⇧⌘⎋, which hands the keyboard back to macOS.
struct KeyRouter {
    /// CGEventFlags raw values, including the device-dependent left/right bits.
    struct Flags: OptionSet, Equatable {
        let rawValue: UInt64
        static let capsLock = Flags(rawValue: 0x0001_0000)
        static let shift = Flags(rawValue: 0x0002_0000)
        static let control = Flags(rawValue: 0x0004_0000)
        static let option = Flags(rawValue: 0x0008_0000)
        static let command = Flags(rawValue: 0x0010_0000)
        static let function = Flags(rawValue: 0x0080_0000)

        var isReleaseChord: Bool { contains([.command, .control, .option, .shift]) }
        /// The chord the viewer treats as a native paste (it then waits for a paste event).
        var isNativePasteChord: Bool {
            contains(.command) && !contains(.control) && !contains(.option) && !contains(.shift)
        }
    }

    enum Event: Equatable {
        case keyDown(keyCode: Int64, isRepeat: Bool)
        case keyUp(keyCode: Int64)
        case flagsChanged(keyCode: Int64)
        /// NX_SYSDEFINED aux-control-button event (volume, play, brightness, ...).
        case media(nxKey: Int, down: Bool, isRepeat: Bool)
    }

    struct Forward: Equatable {
        let entry: KeyMap.Entry
        let down: Bool
        let isRepeat: Bool
    }

    struct Outcome: Equatable {
        var consume = false
        var forwards: [Forward] = []
        /// The release chord was pressed: hand the keyboard back to macOS.
        var release = false
        /// Cmd+V was forwarded: the app should also trigger a native paste in the page.
        var nativePaste = false

        static let pass = Outcome()
        static let swallow = Outcome(consume: true)
    }

    static let releaseKeyCode: Int64 = 53 // Escape
    static let capsLockKeyCode: Int64 = 57
    static let fnKeyCode: Int64 = 63
    /// F20, the key Caps Lock is reported as while CapsLockRemap is on.
    static let capsLockStandInKeyCode: Int64 = 90
    static let vKeyCode: Int64 = 9

    private(set) var armed = false
    /// Caps Lock arrives as `capsLockStandInKeyCode`.
    var capsLockRemapped = false
    /// Keys whose press was forwarded: repeats and release follow, even after disarming.
    private(set) var forwardedDown = Set<Int64>()
    /// Keys whose press was eaten without forwarding: their repeats and release are eaten too.
    private(set) var swallowedDown = Set<Int64>()

    mutating func setArmed(_ value: Bool) {
        armed = value
    }

    /// Forgets keys whose release macOS will now deliver elsewhere (app went to the back).
    mutating func forgetSwallowedKeys() {
        swallowedDown.removeAll()
    }

    /// Whether the event belongs to a key whose press was forwarded or eaten, so that its
    /// repeats and release are this router's to handle even when not armed.
    func isTracking(_ event: Event) -> Bool {
        switch event {
        case let .keyDown(keyCode, _), let .keyUp(keyCode), let .flagsChanged(keyCode):
            return forwardedDown.contains(keyCode) || swallowedDown.contains(keyCode)
        case .media:
            return false
        }
    }

    /// Releases every key still held on the host (used when handing the keyboard back).
    mutating func releaseHeldKeys() -> [Forward] {
        let held = forwardedDown.sorted().compactMap { KeyMap.keys[$0] }
        forwardedDown.removeAll()
        return held.map { Forward(entry: $0, down: false, isRepeat: false) }
    }

    func isCapsLockStandIn(_ keyCode: Int64) -> Bool {
        armed && capsLockRemapped && keyCode == Self.capsLockStandInKeyCode
    }

    mutating func route(_ event: Event, flags: Flags) -> Outcome {
        switch event {
        case let .keyDown(keyCode, isRepeat) where isCapsLockStandIn(keyCode):
            return isRepeat ? .swallow : capsLockPress()
        case let .keyUp(keyCode) where isCapsLockStandIn(keyCode):
            return .swallow
        case let .keyDown(keyCode, isRepeat):
            return keyDown(keyCode, isRepeat: isRepeat, flags: flags)
        case let .keyUp(keyCode):
            return keyUp(keyCode)
        case let .flagsChanged(keyCode):
            return flagsChanged(keyCode, flags: flags)
        case let .media(nxKey, down, isRepeat):
            guard armed else { return .pass }
            guard let entry = KeyMap.media[nxKey] else { return .swallow }
            return Outcome(consume: true, forwards: [Forward(entry: entry, down: down, isRepeat: isRepeat)])
        }
    }

    private mutating func keyDown(_ keyCode: Int64, isRepeat: Bool, flags: Flags) -> Outcome {
        if forwardedDown.contains(keyCode), let entry = KeyMap.keys[keyCode] {
            return Outcome(consume: true, forwards: [Forward(entry: entry, down: true, isRepeat: true)])
        }
        if swallowedDown.contains(keyCode) { return .swallow }
        guard armed else { return .pass }

        // A repeat without a matching press belongs to the previous window.
        if isRepeat { return .swallow }
        if keyCode == Self.releaseKeyCode && flags.isReleaseChord {
            swallowedDown.insert(keyCode)
            return Outcome(consume: true, release: true)
        }
        guard let entry = KeyMap.keys[keyCode] else {
            // Keys the host has no code for (Mission Control, Launchpad, Dictation, ...)
            // are still kept away from macOS.
            swallowedDown.insert(keyCode)
            return .swallow
        }
        forwardedDown.insert(keyCode)
        return Outcome(consume: true,
                       forwards: [Forward(entry: entry, down: true, isRepeat: isRepeat)],
                       nativePaste: keyCode == Self.vKeyCode && !isRepeat && flags.isNativePasteChord)
    }

    private mutating func keyUp(_ keyCode: Int64) -> Outcome {
        if swallowedDown.remove(keyCode) != nil { return .swallow }
        if forwardedDown.remove(keyCode) != nil, let entry = KeyMap.keys[keyCode] {
            return Outcome(consume: true, forwards: [Forward(entry: entry, down: false, isRepeat: false)])
        }
        // A key pressed before arming: macOS saw its press, so let it see the release.
        return .pass
    }

    private mutating func flagsChanged(_ keyCode: Int64, flags: Flags) -> Outcome {
        if keyCode == Self.capsLockKeyCode {
            // macOS reports one event per press of Caps Lock, none for its release. Its flag
            // cannot tell presses apart: the event is consumed before macOS changes the lock,
            // so every press reports the same state. Forward each event as a full press.
            guard armed else { return .pass }
            return capsLockPress()
        }

        guard let down = Self.modifierIsDown(keyCode: keyCode, flags: flags,
                                             wasDown: forwardedDown.contains(keyCode)),
              let entry = KeyMap.keys[keyCode] else {
            return armed ? .swallow : .pass
        }
        if down {
            if forwardedDown.contains(keyCode) { return .swallow }
            guard armed else { return .pass }
            forwardedDown.insert(keyCode)
            return Outcome(consume: true, forwards: [Forward(entry: entry, down: true, isRepeat: false)])
        }
        if forwardedDown.remove(keyCode) != nil {
            return Outcome(consume: true, forwards: [Forward(entry: entry, down: false, isRepeat: false)])
        }
        return .pass
    }

    private func capsLockPress() -> Outcome {
        guard let entry = KeyMap.keys[Self.capsLockKeyCode] else { return .swallow }
        return Outcome(consume: true, forwards: [
            Forward(entry: entry, down: true, isRepeat: false),
            Forward(entry: entry, down: false, isRepeat: false),
        ])
    }

    private struct ModifierBits {
        let group: Flags
        let own: UInt64
        let pair: UInt64
    }

    /// NX_DEVICE*KEYMASK left/right bits (IOLLEvent.h).
    private static let modifierBits: [Int64: ModifierBits] = [
        55: ModifierBits(group: .command, own: 0x0008, pair: 0x0018),  // MetaLeft
        54: ModifierBits(group: .command, own: 0x0010, pair: 0x0018),  // MetaRight
        56: ModifierBits(group: .shift, own: 0x0002, pair: 0x0006),    // ShiftLeft
        60: ModifierBits(group: .shift, own: 0x0004, pair: 0x0006),    // ShiftRight
        58: ModifierBits(group: .option, own: 0x0020, pair: 0x0060),   // AltLeft
        61: ModifierBits(group: .option, own: 0x0040, pair: 0x0060),   // AltRight
        59: ModifierBits(group: .control, own: 0x0001, pair: 0x2001),  // ControlLeft
        62: ModifierBits(group: .control, own: 0x2000, pair: 0x2001),  // ControlRight
    ]

    /// Whether the modifier `keyCode` is held after this flagsChanged event; nil if the
    /// key code is not a modifier.
    static func modifierIsDown(keyCode: Int64, flags: Flags, wasDown: Bool) -> Bool? {
        if keyCode == fnKeyCode { return flags.contains(.function) }
        guard let bits = modifierBits[keyCode] else { return nil }
        if !flags.contains(bits.group) { return false }
        if flags.rawValue & bits.own != 0 { return true }
        if flags.rawValue & bits.pair != 0 { return false } // only the other side is held
        return !wasDown // keyboard without side bits: treat the event as a toggle
    }
}
