import XCTest
@testable import CokacRemoteViewer

/// Run on a Mac with `swift test`.
final class KeyRouterTests: XCTestCase {
    private typealias Flags = KeyRouter.Flags

    private let keyA: Int64 = 0
    private let keyV: Int64 = 9
    private let tab: Int64 = 48
    private let escape: Int64 = 53
    private let commandLeft: Int64 = 55
    private let capsLock: Int64 = 57
    /// A key code the host has no name for.
    private let unknownKey: Int64 = 160

    private let commandLeftDown = Flags(rawValue: 0x0010_0108)
    private let noModifiers = Flags(rawValue: 0x0000_0100)

    private func armedRouter() -> KeyRouter {
        var router = KeyRouter()
        router.setArmed(true)
        return router
    }

    private func codes(_ outcome: KeyRouter.Outcome) -> [String] {
        outcome.forwards.map { ($0.down ? "+" : "-") + $0.entry.code }
    }

    func testHeldKeyDoesNotRepeatIntoNextWindow() {
        var router = armedRouter()
        _ = router.route(.keyDown(keyCode: keyA, isRepeat: false), flags: noModifiers)
        XCTAssertEqual(router.releaseHeldKeys().map { $0.entry.code }, ["KeyA"])
        router.setArmed(false)
        router.setArmed(true)
        XCTAssertEqual(router.route(.keyDown(keyCode: keyA, isRepeat: true), flags: noModifiers), .swallow)
        XCTAssertTrue(router.route(.keyUp(keyCode: keyA), flags: noModifiers).forwards.isEmpty)
        XCTAssertEqual(codes(router.route(.keyDown(keyCode: keyA, isRepeat: false), flags: noModifiers)), ["+KeyA"])
    }

    func testUnarmedPassesEverything() {
        var router = KeyRouter()
        XCTAssertEqual(router.route(.keyDown(keyCode: keyA, isRepeat: false), flags: noModifiers), .pass)
        XCTAssertEqual(router.route(.keyUp(keyCode: keyA), flags: noModifiers), .pass)
        XCTAssertEqual(router.route(.flagsChanged(keyCode: commandLeft), flags: commandLeftDown), .pass)
        XCTAssertEqual(router.route(.media(nxKey: 0, down: true, isRepeat: false), flags: noModifiers), .pass)
    }

    func testArmedForwardsPressRepeatAndRelease() {
        var router = armedRouter()
        let down = router.route(.keyDown(keyCode: keyA, isRepeat: false), flags: noModifiers)
        XCTAssertTrue(down.consume)
        XCTAssertEqual(codes(down), ["+KeyA"])
        XCTAssertEqual(down.forwards.first?.isRepeat, false)

        let again = router.route(.keyDown(keyCode: keyA, isRepeat: true), flags: noModifiers)
        XCTAssertEqual(codes(again), ["+KeyA"])
        XCTAssertEqual(again.forwards.first?.isRepeat, true)

        let up = router.route(.keyUp(keyCode: keyA), flags: noModifiers)
        XCTAssertTrue(up.consume)
        XCTAssertEqual(codes(up), ["-KeyA"])
    }

    func testCommandTabGoesToTheHostEvenWhenCommandIsReleasedFirst() {
        var router = armedRouter()
        XCTAssertEqual(codes(router.route(.flagsChanged(keyCode: commandLeft), flags: commandLeftDown)), ["+MetaLeft"])
        XCTAssertEqual(codes(router.route(.keyDown(keyCode: tab, isRepeat: false), flags: commandLeftDown)), ["+Tab"])
        XCTAssertEqual(codes(router.route(.flagsChanged(keyCode: commandLeft), flags: noModifiers)), ["-MetaLeft"])
        let up = router.route(.keyUp(keyCode: tab), flags: noModifiers)
        XCTAssertTrue(up.consume)
        XCTAssertEqual(codes(up), ["-Tab"])
        XCTAssertTrue(router.forwardedDown.isEmpty)
    }

    func testReleaseFollowsAKeyPressedWhileArmed() {
        var router = armedRouter()
        _ = router.route(.keyDown(keyCode: keyA, isRepeat: false), flags: noModifiers)
        router.setArmed(false)
        let up = router.route(.keyUp(keyCode: keyA), flags: noModifiers)
        XCTAssertTrue(up.consume)
        XCTAssertEqual(codes(up), ["-KeyA"])
    }

    func testTracksOnlyKeysItTook() {
        var router = armedRouter()
        XCTAssertFalse(router.isTracking(.keyUp(keyCode: keyA)))
        _ = router.route(.keyDown(keyCode: keyA, isRepeat: false), flags: noModifiers)
        _ = router.route(.keyDown(keyCode: unknownKey, isRepeat: false), flags: noModifiers)
        XCTAssertTrue(router.isTracking(.keyUp(keyCode: keyA)))
        XCTAssertTrue(router.isTracking(.keyDown(keyCode: unknownKey, isRepeat: true)))
        XCTAssertFalse(router.isTracking(.media(nxKey: 0, down: false, isRepeat: false)))
        _ = router.route(.keyUp(keyCode: keyA), flags: noModifiers)
        XCTAssertFalse(router.isTracking(.keyUp(keyCode: keyA)))
    }

    func testReleaseOfAKeyPressedBeforeArmingIsLeftToMacOS() {
        var router = armedRouter()
        XCTAssertEqual(router.route(.keyUp(keyCode: keyA), flags: noModifiers), .pass)
    }

    func testKeysTheHostHasNoCodeForAreDropped() {
        var router = armedRouter()
        XCTAssertEqual(router.route(.keyDown(keyCode: unknownKey, isRepeat: false), flags: noModifiers), .swallow)
        XCTAssertEqual(router.route(.keyDown(keyCode: unknownKey, isRepeat: true), flags: noModifiers), .swallow)
        XCTAssertEqual(router.route(.keyUp(keyCode: unknownKey), flags: noModifiers), .swallow)
        XCTAssertEqual(router.route(.media(nxKey: 2, down: true, isRepeat: false), flags: noModifiers), .swallow)
    }

    func testReleaseChordHandsTheKeyboardBack() {
        var router = armedRouter()
        let all: Flags = [.command, .control, .option, .shift]
        let down = router.route(.keyDown(keyCode: escape, isRepeat: false), flags: all)
        XCTAssertTrue(down.consume)
        XCTAssertTrue(down.release)
        XCTAssertTrue(down.forwards.isEmpty)
        // The chord's own Escape never reaches macOS or the host.
        XCTAssertEqual(router.route(.keyUp(keyCode: escape), flags: all), .swallow)

        let three: Flags = [.command, .control, .option]
        let plain = router.route(.keyDown(keyCode: escape, isRepeat: false), flags: three)
        XCTAssertFalse(plain.release)
        XCTAssertEqual(codes(plain), ["+Escape"])
    }

    func testReleaseHeldKeysLetsGoOfEverythingOnce() {
        var router = armedRouter()
        _ = router.route(.flagsChanged(keyCode: commandLeft), flags: commandLeftDown)
        _ = router.route(.keyDown(keyCode: keyA, isRepeat: false), flags: commandLeftDown)
        let released = router.releaseHeldKeys()
        XCTAssertEqual(Set(released.map(\.entry.code)), ["KeyA", "MetaLeft"])
        XCTAssertTrue(released.allSatisfy { !$0.down })
        XCTAssertTrue(router.releaseHeldKeys().isEmpty)
        // Their physical release then belongs to macOS.
        XCTAssertEqual(router.route(.keyUp(keyCode: keyA), flags: noModifiers), .pass)
        XCTAssertEqual(router.route(.flagsChanged(keyCode: commandLeft), flags: noModifiers), .pass)
    }

    func testEveryCapsLockPressIsForwarded() {
        var router = armedRouter()
        // Consumed presses never change this Mac's lock, so each reports the same flags.
        let pressed = Flags(rawValue: 0x0001_0100)
        for _ in 0..<3 {
            let press = router.route(.flagsChanged(keyCode: capsLock), flags: pressed)
            XCTAssertTrue(press.consume)
            XCTAssertEqual(codes(press), ["+CapsLock", "-CapsLock"])
        }
        // The same when the lock was already on before capture started.
        XCTAssertEqual(codes(router.route(.flagsChanged(keyCode: capsLock), flags: noModifiers)), ["+CapsLock", "-CapsLock"])
        router.setArmed(false)
        XCTAssertEqual(router.route(.flagsChanged(keyCode: capsLock), flags: pressed), .pass)
    }

    func testRemappedCapsLockIsForwardedOncePerPress() {
        let standIn = KeyRouter.capsLockStandInKeyCode
        var router = armedRouter()
        XCTAssertEqual(codes(router.route(.keyDown(keyCode: standIn, isRepeat: false), flags: noModifiers)), ["+F20"])
        XCTAssertEqual(codes(router.route(.keyUp(keyCode: standIn), flags: noModifiers)), ["-F20"])
        router.capsLockRemapped = true
        for _ in 0..<2 {
            XCTAssertEqual(codes(router.route(.keyDown(keyCode: standIn, isRepeat: false), flags: noModifiers)), ["+CapsLock", "-CapsLock"])
            XCTAssertEqual(router.route(.keyDown(keyCode: standIn, isRepeat: true), flags: noModifiers), .swallow)
            XCTAssertEqual(router.route(.keyUp(keyCode: standIn), flags: noModifiers), .swallow)
        }
        router.setArmed(false)
        XCTAssertEqual(router.route(.keyDown(keyCode: standIn, isRepeat: false), flags: noModifiers), .pass)
    }

    func testOnlyPlainCommandVAsksForANativePaste() {
        var router = armedRouter()
        XCTAssertTrue(router.route(.keyDown(keyCode: keyV, isRepeat: false), flags: [.command]).nativePaste)
        _ = router.route(.keyUp(keyCode: keyV), flags: [.command])
        XCTAssertFalse(router.route(.keyDown(keyCode: keyV, isRepeat: false), flags: [.command, .shift]).nativePaste)
        _ = router.route(.keyUp(keyCode: keyV), flags: [.command, .shift])
        XCTAssertFalse(router.route(.keyDown(keyCode: keyV, isRepeat: false), flags: []).nativePaste)
    }

    func testMediaKeysIncludingAppleNextAndPrevious() {
        var router = armedRouter()
        XCTAssertEqual(codes(router.route(.media(nxKey: 0, down: true, isRepeat: false), flags: noModifiers)), ["+AudioVolumeUp"])
        XCTAssertEqual(codes(router.route(.media(nxKey: 16, down: false, isRepeat: false), flags: noModifiers)), ["-MediaPlayPause"])
        for nxKey in [17, 19] {
            XCTAssertEqual(codes(router.route(.media(nxKey: nxKey, down: true, isRepeat: false), flags: noModifiers)), ["+MediaTrackNext"])
        }
        for nxKey in [18, 20] {
            XCTAssertEqual(codes(router.route(.media(nxKey: nxKey, down: true, isRepeat: false), flags: noModifiers)), ["+MediaTrackPrevious"])
        }
    }

    func testLeftAndRightModifiersAreToldApart() {
        // Right Shift goes down while left Shift is already held, then left is released.
        XCTAssertEqual(KeyRouter.modifierIsDown(keyCode: 60, flags: Flags(rawValue: 0x0002_0106), wasDown: false), true)
        XCTAssertEqual(KeyRouter.modifierIsDown(keyCode: 56, flags: Flags(rawValue: 0x0002_0104), wasDown: true), false)
        XCTAssertEqual(KeyRouter.modifierIsDown(keyCode: 56, flags: Flags(rawValue: 0x0000_0100), wasDown: true), false)
        XCTAssertNil(KeyRouter.modifierIsDown(keyCode: 0, flags: [], wasDown: false))
    }
}
