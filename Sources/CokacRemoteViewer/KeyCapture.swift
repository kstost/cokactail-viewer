import AppKit
import ApplicationServices
import Carbon
import Darwin

/// Takes the keyboard away from macOS while the remote screen is in front.
///
/// "Armed" means: Accessibility granted, this app frontmost, the viewer window has the
/// keyboard (it is the key window, so not minimized or behind another window of this app),
/// the viewer is showing the remote screen (not the access-token form), and no local dialog
/// of this app is open. While armed, a HID-level event tap consumes every keyboard event (keys, modifiers,
/// Caps Lock, Fn, media keys) before WindowServer acts on it, and KeyRouter decides what to
/// forward to the host. The single exception is ⌃⌥⇧⌘⎋: it hands the keyboard back to macOS
/// and hides the app; activating the app again re-arms capture.
///
/// Secure Event Input (a focused password field, here or in another app) hides ordinary keys
/// from every event tap. Those keys then arrive as normal events of this app, where a menu
/// shortcut such as ⌘Q would act on this Mac. A local event monitor is the second line: it
/// sees every key event of this app before any menu or view does, and sends it down the
/// same path as the tap. Whatever the tap already consumed never gets that far.
///
/// All state is touched on the main thread: the tap's run loop source lives on the main run
/// loop, and every other caller is main-thread UI code.
final class KeyCapture: NSObject, @unchecked Sendable {
    static let shared = KeyCapture()
    static let releaseChordLabel = "⌃⌥⇧⌘⎋"

    enum Status {
        case needsPermission
        case secureInputBlocked
        case armed
        case localScreen
        case released
        case inactive
    }

    /// Receives a JavaScript snippet to run in the viewer page.
    var onForward: ((String) -> Void)?
    /// Asks the web view to perform a native paste (keeps the viewer's clipboard sync).
    var onNativePaste: (() -> Void)?
    /// The release chord was pressed: give focus back to macOS.
    var onRelease: (() -> Void)?
    var onStateChange: (() -> Void)?

    private(set) var armed = false
    private(set) var secureInputBlocked = false
    /// The app holding Secure Event Input, when it is not this one.
    private(set) var secureInputHolder: String?
    var tapInstalled: Bool { tap != nil }
    /// The page shows the remote screen and this app is in front.
    var remoteInFront: Bool { appActive && remoteShowing }

    private var router = KeyRouter()
    private var sourceKeeper = InputSourceKeeper()
    private let capsLockRemap = CapsLockRemap { Log.write($0) }
    private var appActive = false
    private var remoteShowing = false
    private var viewerFocused = false
    private var released = false
    /// Keys whose press was written to the log, so their release is written too.
    private var loggedDown = Set<Int64>()
    private var suspendCount = 0
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var localMonitor: Any?
    /// How often Secure Event Input was taken back from this app's own web view since
    /// capture was last armed (a bound, in case it keeps coming back).
    private var secureInputReleases = 0

    private static let systemDefinedType: UInt32 = 14 // NX_SYSDEFINED
    private static let auxControlButtonsSubtype: Int16 = 8 // NX_SUBTYPE_AUX_CONTROL_BUTTONS

    var status: Status {
        if tap == nil { return .needsPermission }
        if armed { return secureInputBlocked ? .secureInputBlocked : .armed }
        if released { return .released }
        if appActive && viewerFocused && (!remoteShowing || suspendCount > 0) { return .localScreen }
        return .inactive
    }

    private override init() { super.init() }

    // MARK: - Lifecycle

    /// Installs the event tap once Accessibility permission is granted.
    @discardableResult
    func installTapIfPossible(prompt: Bool) -> Bool {
        if tap != nil { return true }
        let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        guard AXIsProcessTrustedWithOptions(options) else {
            if prompt { Log.write("accessibility not granted: event tap not installed, keys stay local") }
            return false
        }

        guard let created = createTap() else {
            Log.write("event tap creation failed (HID and session)")
            return false
        }
        Log.write("event tap installed at \(created.atHID ? "HID" : "session") level, appActive=\(appActive)")
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, created.port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: created.port, enable: appActive)
        tap = created.port
        runLoopSource = source
        update()
        return true
    }

    private func createTap() -> (port: CFMachPort, atHID: Bool)? {
        let mask = (CGEventMask(1) << CGEventType.keyDown.rawValue)
            | (CGEventMask(1) << CGEventType.keyUp.rawValue)
            | (CGEventMask(1) << CGEventType.flagsChanged.rawValue)
            | (CGEventMask(1) << Self.systemDefinedType)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        // The HID tap sits where events enter WindowServer, before any system shortcut is
        // matched. The session tap is a fallback; system shortcuts are also switched off
        // while armed (SymbolicHotKeys), so either way macOS does not act on them.
        if let port = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask, callback: keyCaptureTapCallback, userInfo: refcon) {
            return (port, true)
        }
        if let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask, callback: keyCaptureTapCallback, userInfo: refcon) {
            return (port, false)
        }
        return nil
    }

    /// Taps at one location are called newest first. Another app that installed a keyboard
    /// tap after this one (a launcher, a window manager) would see each key before this app
    /// and could act on it. Every time this app comes to the front, put a fresh tap at the
    /// head and retire the old one. If the new one cannot be made, the old one stays.
    private func reinsertTapAtHead() {
        guard let old = tap, let oldSource = runLoopSource, let created = createTap() else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), oldSource, .commonModes)
        CGEvent.tapEnable(tap: old, enable: false)
        CFMachPortInvalidate(old)
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, created.port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        tap = created.port
        runLoopSource = source
        if !created.atHID { Log.write("event tap reinserted at session level (HID level refused)") }
    }

    /// Catches the keys the tap is not shown (Secure Event Input) before AppKit acts on them.
    func installLocalMonitor() {
        guard localMonitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [.keyDown, .keyUp, .flagsChanged, .systemDefined]
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [unowned self] event in
            self.handleLocal(event) ? nil : event
        }
    }

    /// Watches for input source changes, to undo the ones a captured Caps Lock press made.
    func watchInputSource() {
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(inputSourceChanged(_:)), name: InputSources.changed,
            object: nil, suspensionBehavior: .deliverImmediately)
    }

    @objc private func inputSourceChanged(_ notification: Notification) {
        guard let current = InputSources.currentID else { return }
        restoreInputSource(sourceKeeper.sourceChanged(
            to: current, at: ProcessInfo.processInfo.systemUptime, armed: armed))
    }

    private func restoreInputSource(_ source: String?) {
        guard let source else { return }
        let done = InputSources.select(source)
        Log.write("Caps Lock switched this Mac's input source: \(done ? "restored" : "could not restore") \(source)")
    }

    /// Periodic check: re-enables a tap macOS switched off and notices Secure Event Input
    /// (another app's secure keyboard entry blinds every event tap).
    func checkHealth() {
        if let port = tap, appActive, !CGEvent.tapIsEnabled(tap: port) {
            CGEvent.tapEnable(tap: port, enable: true)
        }
        var blocked = IsSecureEventInputEnabled()
        if blocked && armed && secureInputReleases < 16 && Self.secureInputOwnerPID() == getpid() {
            // WebKit switches Secure Event Input on for the host's password field, in this
            // process, and can leave it on after the sign-in form is gone. On the remote
            // screen nothing is typed into this Mac, and while it is on the tap cannot see
            // ordinary keys: another app's global shortcut (a window manager's ⌃⌥←, say)
            // would then act on this Mac. It is this process's own switch, so turn it off.
            _ = DisableSecureEventInput()
            secureInputReleases += 1
            blocked = IsSecureEventInputEnabled()
            Log.write("secure event input was held by this app's web view on the remote screen: released (\(secureInputReleases)), now \(blocked ? "still on" : "off")")
        }
        if blocked != secureInputBlocked {
            Log.write("secure event input \(blocked ? "ON (keys reach the app instead of the tap) owner: " + Self.secureInputOwner() : "off")")
            secureInputBlocked = blocked
            secureInputHolder = blocked ? Self.secureInputHolderName() : nil
            onStateChange?()
        }
    }

    /// The process that switched Secure Event Input on, for the log.
    private static func secureInputOwnerPID() -> pid_t? {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              let number = session["kCGSSessionSecureInputPID"] as? NSNumber else { return nil }
        return number.int32Value
    }

    private static func secureInputHolderName() -> String? {
        guard let pid = secureInputOwnerPID(), pid != getpid() else { return nil }
        return NSRunningApplication(processIdentifier: pid)?.localizedName
    }

    private static func secureInputOwner() -> String {
        guard let pid = secureInputOwnerPID() else { return "unknown" }
        if pid == getpid() { return "pid=\(pid) (this app)" }
        return "pid=\(pid) app=\(NSRunningApplication(processIdentifier: pid)?.localizedName ?? "?")"
    }

    /// The tap only runs while this app is frontmost: other apps' keystrokes never pass
    /// through this process. Going to the back first lets go of everything held on the host.
    func setAppActive(_ active: Bool) {
        let cameToFront = active && !appActive
        if active != appActive { Log.write("app \(active ? "active" : "inactive")") }
        appActive = active
        if active {
            released = false
            if cameToFront { reinsertTapAtHead() }
        } else {
            for forward in router.releaseHeldKeys() {
                send(forward, flags: [])
            }
            router.forgetSwallowedKeys()
            loggedDown.removeAll()
        }
        if let port = tap {
            CGEvent.tapEnable(tap: port, enable: active)
        }
        update()
    }

    /// Whether the page shows the remote screen (reported by the page bridge).
    func setRemoteShowing(_ showing: Bool) {
        if showing != remoteShowing { Log.write("remote screen \(showing ? "showing" : "not showing")") }
        remoteShowing = showing
        update()
    }

    /// Whether the window that shows the page is the key window. A minimized viewer, or one
    /// behind another window of this app, must not take keys the user cannot see land.
    func setViewerFocused(_ focused: Bool) {
        guard focused != viewerFocused else { return }
        Log.write("viewer window \(focused ? "has" : "lost") the keyboard")
        viewerFocused = focused
        update()
    }

    /// Hands the keyboard to a local dialog (connect sheet, open panel, alert) while it is open.
    func beginSuspend(_ reason: String) {
        suspendCount += 1
        Log.write("local dialog opened: \(reason) (suspend=\(suspendCount))")
        update()
    }

    func endSuspend(_ reason: String) {
        suspendCount = max(0, suspendCount - 1)
        Log.write("local dialog closed: \(reason) (suspend=\(suspendCount))")
        update()
    }

    /// Restores system shortcuts. Call on quit.
    func shutdown() {
        armed = false
        SymbolicHotKeys.restore()
        capsLockRemap.disable()
        capsLockRemap.finish()
    }

    /// Re-enables shortcuts a previous run left disabled (crash or force quit).
    func restoreLeftovers() {
        SymbolicHotKeys.restore()
        capsLockRemap.removeLeftover()
    }

    private func update() {
        let shouldArm = tap != nil && appActive && viewerFocused && remoteShowing && suspendCount == 0 && !released
        if shouldArm != armed {
            Log.write("armed=\(shouldArm) (tap=\(tap != nil) appActive=\(appActive) viewerFocused=\(viewerFocused) remoteShowing=\(remoteShowing) suspend=\(suspendCount) released=\(released))")
            armed = shouldArm
            router.setArmed(shouldArm)
            if shouldArm {
                sourceKeeper.begin(current: InputSources.currentID)
                remapCapsLock()
                SymbolicHotKeys.disable()
                secureInputReleases = 0
                checkHealth()
            } else {
                SymbolicHotKeys.restore()
                capsLockRemap.disable()
            }
        }
        onStateChange?()
    }

    /// Keeps this Mac from acting on Caps Lock, unless the key is set not to switch input
    /// sources here: then consuming its events is enough. Until the mapping is in place, or
    /// if it fails, the source keeper undoes a switch instead.
    private func remapCapsLock() {
        let setting = UserDefaults.standard.object(forKey: "TISRomanSwitchState") as? NSNumber
        guard setting?.boolValue != false else {
            router.capsLockRemapped = false
            return
        }
        router.capsLockRemapped = true
        capsLockRemap.enable { [weak self] done in
            DispatchQueue.main.async { self?.router.capsLockRemapped = done }
        }
    }

    private func releaseToMacOS() {
        Log.write("release chord: handing keyboard back to macOS")
        // Let go of everything still held on the host (the chord's own modifiers included).
        for forward in router.releaseHeldKeys() {
            send(forward, flags: [])
        }
        released = true
        update()
        onRelease?()
    }

    // MARK: - Event handling

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            Log.write("event tap disabled by macOS (\(type == .tapDisabledByTimeout ? "timeout" : "user input")), re-enabling=\(appActive)")
            if let port = tap, appActive { CGEvent.tapEnable(tap: port, enable: true) }
            return pass
        }

        let flags = KeyRouter.Flags(rawValue: event.flags.rawValue)
        let routed: KeyRouter.Event
        switch type {
        case .keyDown:
            routed = .keyDown(keyCode: event.getIntegerValueField(.keyboardEventKeycode),
                              isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
        case .keyUp:
            routed = .keyUp(keyCode: event.getIntegerValueField(.keyboardEventKeycode))
        case .flagsChanged:
            routed = .flagsChanged(keyCode: event.getIntegerValueField(.keyboardEventKeycode))
        default:
            guard type.rawValue == Self.systemDefinedType else { return pass }
            guard let media = Self.mediaKey(from: event) else {
                // Other system-defined events (power button, ...) are not keyboard keys.
                return pass
            }
            routed = media
        }

        return process(routed, flags: flags, viaApp: false) ? nil : pass
    }

    /// A key event that reached this app instead of being consumed by the tap. True if it
    /// was taken (sent to the host or dropped) and must not be dispatched any further.
    private func handleLocal(_ event: NSEvent) -> Bool {
        let routed: KeyRouter.Event
        switch event.type {
        case .keyDown:
            routed = .keyDown(keyCode: Int64(event.keyCode), isRepeat: event.isARepeat)
        case .keyUp:
            routed = .keyUp(keyCode: Int64(event.keyCode))
        case .flagsChanged:
            routed = .flagsChanged(keyCode: Int64(event.keyCode))
        case .systemDefined:
            guard let media = Self.mediaKey(from: event) else { return false }
            routed = media
        default:
            return false
        }
        // Not capturing and not a key this app is still holding on the host: the tap has
        // already let it pass, so leave it to the sign-in form or the local dialog.
        guard armed || router.isTracking(routed) else { return false }
        let raw = event.cgEvent?.flags.rawValue ?? UInt64(event.modifierFlags.rawValue)
        return process(routed, flags: KeyRouter.Flags(rawValue: raw), viaApp: true)
    }

    /// Routes one key event, from the tap or from the app's own event stream. True if the
    /// event was consumed.
    private func process(_ routed: KeyRouter.Event, flags: KeyRouter.Flags, viaApp: Bool) -> Bool {
        let outcome = router.route(routed, flags: flags)
        if shouldLog(routed, flags: flags) {
            Log.write("key \(routed) flags=0x\(String(flags.rawValue, radix: 16)) armed=\(armed) consume=\(outcome.consume) forwards=\(outcome.forwards.map { ($0.down ? "+" : "-") + $0.entry.code })\(viaApp ? " via=app" : "")")
        }
        for forward in outcome.forwards {
            send(forward, flags: flags)
        }
        if outcome.consume, routed == .flagsChanged(keyCode: KeyRouter.capsLockKeyCode) {
            restoreInputSource(sourceKeeper.capsLockPressed(at: ProcessInfo.processInfo.systemUptime))
        }
        if outcome.nativePaste {
            onNativePaste?()
        }
        if outcome.release {
            releaseToMacOS()
        }
        return outcome.consume
    }

    /// Logged: Cmd/Ctrl chords, modifier and media keys. Plain typing is never written to
    /// the log file (it may be a password typed on the host). The release of a key whose
    /// press was logged is logged too, even if the modifier was let go first, so the log
    /// shows every logged press ending.
    private func shouldLog(_ event: KeyRouter.Event, flags: KeyRouter.Flags) -> Bool {
        let chord = flags.contains(.command) || flags.contains(.control)
        switch event {
        case .flagsChanged, .media:
            return true
        case let .keyDown(keyCode, _) where router.isCapsLockStandIn(keyCode):
            return true
        case let .keyDown(keyCode, _):
            if chord { loggedDown.insert(keyCode) }
            return chord
        case let .keyUp(keyCode):
            return loggedDown.remove(keyCode) != nil || chord
        }
    }

    private static func mediaKey(from event: CGEvent) -> KeyRouter.Event? {
        guard let nsEvent = NSEvent(cgEvent: event) else { return nil }
        return mediaKey(from: nsEvent)
    }

    private static func mediaKey(from nsEvent: NSEvent) -> KeyRouter.Event? {
        guard nsEvent.subtype.rawValue == auxControlButtonsSubtype else { return nil }
        let data = nsEvent.data1
        let nxKey = (data & 0xFFFF_0000) >> 16
        let state = (data & 0xFF00) >> 8
        let isRepeat = (data & 0x1) != 0
        switch state {
        case 0x0A: return .media(nxKey: nxKey, down: true, isRepeat: isRepeat)
        case 0x0B: return .media(nxKey: nxKey, down: false, isRepeat: false)
        default: return nil
        }
    }

    private func send(_ forward: KeyRouter.Forward, flags: KeyRouter.Flags) {
        guard let onForward else { return }
        let entry = forward.entry
        let shift = flags.contains(.shift)
        let payload: [String: Any] = [
            "type": forward.down ? "keydown" : "keyup",
            "code": entry.code,
            "key": shift ? (entry.shiftedKey ?? entry.key) : entry.key,
            "keyCode": entry.legacyKeyCode,
            "location": entry.location,
            "repeat": forward.isRepeat,
            "meta": flags.contains(.command),
            "ctrl": flags.contains(.control),
            "alt": flags.contains(.option),
            "shift": shift,
            "caps": flags.contains(.capsLock),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        onForward(Self.dispatchFunction + "(" + json + ");")
    }

    /// Dispatches the key on the viewer's stage (focusing it first, so the viewer's own
    /// paste capture and focus checks behave exactly as for a typed key). The viewer reads
    /// `code` and the modifier flags, so the synthetic event is equivalent to a real one.
    private static let dispatchFunction =
        "(function(p){var s=document.getElementById('stage'),a=document.activeElement,t;"
        + "if(s){if(!(a&&s.contains(a))){try{s.focus({preventScroll:true});}catch(e){}a=document.activeElement;}"
        + "t=(a&&s.contains(a))?a:s;}else{t=a||document.body;}if(!t)return;"
        + "t.dispatchEvent(new KeyboardEvent(p.type,{code:p.code,key:p.key,keyCode:p.keyCode,which:p.keyCode,"
        + "location:p.location,repeat:p.repeat,metaKey:p.meta,ctrlKey:p.ctrl,altKey:p.alt,shiftKey:p.shift,"
        + "modifierCapsLock:p.caps,bubbles:true,cancelable:true,composed:true}));})"
}

private func keyCaptureTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let capture = Unmanaged<KeyCapture>.fromOpaque(refcon).takeUnretainedValue()
    return capture.handle(type: type, event: event)
}

// MARK: - System shortcuts

/// Turns off macOS "symbolic hot keys" (Cmd+Tab, Spotlight, Mission Control, Spaces,
/// screenshots, input source switching, ...) while armed, through the private CoreGraphics
/// call AltTab also uses. This backs up the HID tap. Only shortcuts that were enabled are
/// turned off. The ids are persisted (undone at next launch after a hard kill) and kept in
/// a fixed buffer so a crash signal handler can undo them immediately.
enum SymbolicHotKeys {
    fileprivate typealias SetEnabledFn = @convention(c) (UInt32, Bool) -> Int32
    private typealias IsEnabledFn = @convention(c) (UInt32) -> Bool

    private static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)

    private static func symbol<T>(_ name: String, as type: T.Type) -> T? {
        var pointer: UnsafeMutableRawPointer?
        if let handle = Self.skyLight { pointer = dlsym(handle, name) }
        if pointer == nil { pointer = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) } // RTLD_DEFAULT
        guard let pointer else { return nil }
        return unsafeBitCast(pointer, to: type)
    }

    fileprivate static let setEnabledFn = symbol("CGSSetSymbolicHotKeyEnabled", as: SetEnabledFn.self)
    private static let isEnabledFn = symbol("CGSIsSymbolicHotKeyEnabled", as: IsEnabledFn.self)

    /// Every com.apple.symbolichotkeys id, not a hand-picked list: a system shortcut left
    /// out would act on this Mac whenever the tap is not shown a key (Secure Event Input).
    /// Among them: 1, 2 Cmd+Tab; 27 next window; 64, 65 Spotlight; 32-37 Mission Control;
    /// 79-82 and 118-126 Spaces; 60, 61 input sources; 28-31, 184 screenshots; 7-13
    /// keyboard focus; 15-26 zoom and contrast; 52 Dock hiding; 59 VoiceOver; 160 Launchpad;
    /// 162 accessibility panel; 163 Notification Center; 175 Do Not Disturb. Ids that name
    /// no shortcut are harmless to switch off and are switched back on with the rest.
    private static let capacity = 256
    private static let ids: [UInt32] = Array(0..<UInt32(capacity))
    private static let defaultsKey = "disabledSymbolicHotKeys"

    /// Fixed buffer read by the crash handler (no allocation or locks inside a signal handler).
    fileprivate static let crashBuffer = UnsafeMutablePointer<UInt32>.allocate(capacity: capacity)
    fileprivate static var crashCount = 0

    /// Touches the lazily initialised statics so the crash handler never initialises them.
    static func prepare() {
        _ = setEnabledFn
        _ = isEnabledFn
        _ = crashBuffer
        crashCount = 0
    }

    static func disable() {
        guard let setEnabled = Self.setEnabledFn, let isEnabled = Self.isEnabledFn else {
            Log.write("CGSSetSymbolicHotKeyEnabled unavailable (set=\(setEnabledFn != nil) is=\(isEnabledFn != nil))")
            return
        }
        let defaults = UserDefaults.standard
        var disabled = Set(defaults.array(forKey: defaultsKey) as? [Int] ?? [])
        var failed: [UInt32] = []
        for id in ids where isEnabled(id) {
            if setEnabled(id, false) == 0 { disabled.insert(Int(id)) } else { failed.append(id) }
        }
        Log.write("symbolic hot keys disabled count=\(disabled.count) failed=\(failed.count) cmdTabStillEnabled=\(isEnabled(1))")
        defaults.set(Array(disabled), forKey: defaultsKey)
        defaults.synchronize()
        crashCount = 0
        for id in disabled.prefix(capacity) {
            crashBuffer[crashCount] = UInt32(id)
            crashCount += 1
        }
    }

    static func restore() {
        crashCount = 0
        let defaults = UserDefaults.standard
        let disabled = defaults.array(forKey: defaultsKey) as? [Int] ?? []
        guard !disabled.isEmpty else { return }
        guard let setEnabled = Self.setEnabledFn else { return }
        for id in disabled { _ = setEnabled(UInt32(id), true) }
        defaults.removeObject(forKey: defaultsKey)
        defaults.synchronize()
    }

    fileprivate static func restoreFromSignalHandler() {
        guard let setEnabled = setEnabledFn else { return }
        var index = 0
        while index < crashCount {
            _ = setEnabled(crashBuffer[index], true)
            index += 1
        }
        crashCount = 0
    }
}

/// Re-enables system shortcuts on a crash, then lets the crash proceed.
enum CrashGuard {
    static func install() {
        SymbolicHotKeys.prepare()
        for sig in [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE] {
            signal(sig, crashGuardSignalHandler)
        }
    }
}

private func crashGuardSignalHandler(_ sig: Int32) {
    SymbolicHotKeys.restoreFromSignalHandler()
    signal(sig, SIG_DFL)
    raise(sig)
}
