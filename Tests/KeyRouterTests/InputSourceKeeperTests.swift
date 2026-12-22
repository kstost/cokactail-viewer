import XCTest
@testable import CokacRemoteViewer

final class InputSourceKeeperTests: XCTestCase {
    private func keeper() -> InputSourceKeeper {
        var keeper = InputSourceKeeper()
        keeper.begin(current: "ko")
        return keeper
    }

    func testUndoesAChangeReportedAfterThePress() {
        var keeper = keeper()
        for time in [10.0, 10.4, 20.0] {
            XCTAssertNil(keeper.capsLockPressed(at: time))
            XCTAssertEqual(keeper.sourceChanged(to: "abc", at: time + 0.2, armed: true), "ko")
            XCTAssertNil(keeper.sourceChanged(to: "ko", at: time + 0.25, armed: true)) // the undo itself
        }
    }

    func testUndoesAChangeReportedBeforeThePress() {
        var keeper = keeper()
        XCTAssertNil(keeper.sourceChanged(to: "abc", at: 10, armed: true))
        XCTAssertEqual(keeper.capsLockPressed(at: 10.05), "ko")
        XCTAssertNil(keeper.sourceChanged(to: "ko", at: 10.1, armed: true))
    }

    func testUndoesTheChangeWhenCaptureEndedRightAfterThePress() {
        var keeper = keeper()
        XCTAssertNil(keeper.capsLockPressed(at: 10))
        XCTAssertEqual(keeper.sourceChanged(to: "abc", at: 10.3, armed: false), "ko")
    }

    func testLeavesOtherChangesAlone() {
        var keeper = keeper()
        XCTAssertNil(keeper.sourceChanged(to: "abc", at: 10, armed: true)) // from the menu bar
        XCTAssertNil(keeper.capsLockPressed(at: 20))
        XCTAssertEqual(keeper.sourceChanged(to: "ko", at: 20.1, armed: true), "abc")
        XCTAssertNil(keeper.sourceChanged(to: "ko", at: 30, armed: false))
    }
}
