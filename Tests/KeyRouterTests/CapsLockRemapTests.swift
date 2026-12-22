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
        try installTool(perService: true)
        try set([])
    }

    /// Answers `--get` as macOS 27 does (a row for each service), or as earlier versions do.
    private func installTool(perService: Bool) throws {
        let script = #"""
        #!/bin/sh
        state='STATE'
        if [ "$2" = --set ]; then printf '%s' "$3" > "$state"; exit 0; fi
        list() {
            grep -o '[0-9][0-9]*' "$state" | while read -r src && read -r dst; do
                echo "        {"
                echo "        HIDKeyboardModifierMappingDst = $dst;"
                echo "        HIDKeyboardModifierMappingSrc = $src;"
                echo "    }"
            done
            echo ")"
        }
        if [ PER_SERVICE = false ]; then echo "("; list; exit 0; fi
        echo "RegistryID  Key                   Value"
        echo "100000baa   UserKeyMapping   (null)"
        for id in 1000007ee 1000009fd; do echo "$id   UserKeyMapping   ("; list; done

        """#
            .replacingOccurrences(of: "STATE", with: state.path)
            .replacingOccurrences(of: "PER_SERVICE", with: String(perService))
        try script.write(toFile: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool)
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
        for perService in [true, false] {
            try installTool(perService: perService)
            for original in [[], [own]] {
                try set(original)
                let remap = CapsLockRemap(tool: tool) { _ in }
                for _ in 0..<2 {
                    XCTAssertTrue(enable(remap))
                    XCTAssertEqual(try current(), CapsLockRemap.json(original + [CapsLockRemap.standIn]))
                    remap.disable()
                    remap.finish()
                    XCTAssertEqual(try current(), CapsLockRemap.json(original))
                }
            }
        }
    }

    func testLeavesKeyboardsWithDifferentMappingsAlone() throws {
        func row(_ pair: CapsLockRemap.Pair) -> String {
            "1 UserKeyMapping (\n{\nHIDKeyboardModifierMappingDst = \(pair.destination);\nHIDKeyboardModifierMappingSrc = \(pair.source);\n}\n)\n"
        }
        let answer = row(own) + row(.init(source: 0x7_0000_0004, destination: 0x7_0000_0005))
        XCTAssertEqual(CapsLockRemap.parse(answer)?.count, 2)
        try "#!/bin/sh\n[ \"$2\" = --set ] && echo changed > '\(state.path)'\ncat <<'X'\n\(answer)X\n"
            .write(toFile: tool, atomically: false, encoding: .utf8)
        XCTAssertFalse(enable(CapsLockRemap(tool: tool) { _ in }))
        XCTAssertEqual(try current(), empty)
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
        let table = """
        RegistryID  Key                   Value
        100000baa   UserKeyMapping   (null)
        1000007ee   UserKeyMapping   (
                {
                HIDKeyboardModifierMappingDst = 30064771183;
                HIDKeyboardModifierMappingSrc = 30064771129;
            },
                {
                HIDKeyboardModifierMappingSrc = 30064771172;
                HIDKeyboardModifierMappingDst = 30064771125;
            }
        )
        10000090e   UserKeyMapping   (
        )
        """
        XCTAssertEqual(CapsLockRemap.parse(table), [[CapsLockRemap.standIn, own]])
        XCTAssertEqual(CapsLockRemap.parse("RegistryID  Key  Value\n1   UserKeyMapping   (null)\n"), [])
        XCTAssertEqual(CapsLockRemap.parse("(null)\n"), [])
        XCTAssertEqual(CapsLockRemap.parse("(\n)\n"), [])
        XCTAssertNil(CapsLockRemap.parse("(\n  {\n Something = 1;\n }\n)"))
        XCTAssertNil(CapsLockRemap.parse("(\n  {\n HIDKeyboardModifierMappingSrc = 1;\n }\n)"))
        XCTAssertNil(CapsLockRemap.parse("1   UserKeyMapping   (\n"))
        XCTAssertNil(CapsLockRemap.parse("some new format"))
    }
}
