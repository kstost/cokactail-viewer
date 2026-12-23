import XCTest
@testable import CokacRemoteViewer

final class LibraryTests: XCTestCase {
    func testSavedComputersSurviveRelaunchWithoutSecrets() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = Library(defaults: defaults)
        let url = try XCTUnwrap(URL(string: "https://user:password@one.example:7443/path?token=secret#fragment"))
        let first = try XCTUnwrap(Computer(url, name: " Office "))
        XCTAssertEqual(first.address, "https://one.example:7443/")
        XCTAssertEqual(first.name, "Office")
        library.save(first)
        let second = try XCTUnwrap(Computer(XCTUnwrap(ViewerController.normalize("two.example")), name: ""))
        XCTAssertEqual(second.name, "two.example")
        library.save(second)
        let renamed = try XCTUnwrap(Computer(url, name: "Home"))
        library.save(renamed)
        let restored = Library(defaults: defaults)
        XCTAssertEqual(restored.computers, [renamed, second])
        restored.remove(renamed)
        XCTAssertEqual(Library(defaults: defaults).computers, [second])
    }
}
