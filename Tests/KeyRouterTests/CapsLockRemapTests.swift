import XCTest
@testable import CokacRemoteViewer

/// Uses a stand-in for hidutil that keeps the mapping in a file.
final class CapsLockRemapTests: XCTestCase {
    private var folder: URL!
    private var state: URL { folder.appendingPathComponent("state") }
    private var tool: String { folder.appendingPathComponent("hidutil").path }
    private let empty = CapsLockRemap.json([])
    private let own = CapsLockRemap.Pair(source: 0x7_0000_0064, destination: 0x7_0000_0035)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // --get answers in hidutil's old-style property list.
        let script = """
        #!/bin/sh
        if [ "$2" = --set ]; then printf '%s' "$3" > '\(state.path)'; exit 0; fi
        sed -e 's/^{"UserKeyMapping":\\[/(/' -e 's/\\]}$/)/' -e 's/"//g' -e 's/:/ = /g' \\
            -e 's/,HIDKeyboardModifierMappingDst/; HIDKeyboardModifierMappingDst/g' -e 's/}/;}/g' '\(state.path)'
        """
        try script.write(toFile: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool)
        try set([])
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    private func set(_ pairs: [CapsLockRemap.Pair]) throws {
        try CapsLockRemap.json(pairs).write(to: state, atomically: true, encoding: .utf8)
    }
    private func current() throws -> String { try String(contentsOf: state, encoding: .utf8) }

    private func enable(_ remap: CapsLockRemap) -> Bool {
        var result = false
        remap.enable { result = $0 }
        remap.finish()
        return result
    }

    func testKeepsTheUsersMappingAndPutsItBack() throws {
        try set([own])
        let remap = CapsLockRemap(tool: tool) { _ in }
        for _ in 0..<2 {
            XCTAssertTrue(enable(remap))
            XCTAssertEqual(try current(), CapsLockRemap.json([own, CapsLockRemap.standIn]))
            remap.disable()
            remap.finish()
            XCTAssertEqual(try current(), CapsLockRemap.json([own]))
        }
    }

    func testLeavesACapsLockMappingOfTheUserAlone() throws {
        let toEscape = CapsLockRemap.Pair(source: 0x7_0000_0039, destination: 0x7_0000_0029)
        try set([toEscape])
        XCTAssertFalse(enable(CapsLockRemap(tool: tool) { _ in }))
        XCTAssertEqual(try current(), CapsLockRemap.json([toEscape]))
    }

    func testRemovesALeftover() throws {
        try set([own, CapsLockRemap.standIn])
        let remap = CapsLockRemap(tool: tool) { _ in }
        remap.removeLeftover()
        remap.finish()
        XCTAssertEqual(try current(), CapsLockRemap.json([own]))
    }

    func testParsesHidutilOutput() {
        XCTAssertEqual(CapsLockRemap.parse("(null)\n"), [])
        XCTAssertEqual(CapsLockRemap.parse("(\n)\n"), [])
        XCTAssertEqual(CapsLockRemap.parse("""
        (
                {
                HIDKeyboardModifierMappingDst = 30064771183;
                HIDKeyboardModifierMappingSrc = 30064771129;
            }
        )
        """), [CapsLockRemap.standIn])
        XCTAssertNil(CapsLockRemap.parse("(\n  { Something = 1; }\n)"))
        XCTAssertNil(CapsLockRemap.parse("error {"))
    }
}
