import XCTest
@testable import HubCore

final class SwitcherCloseSettlementTests: XCTestCase {
    func testAWindowThatLeftTheWindowServerIsClosedEvenIfAccessibilityStillListsIt() {
        let reading = SwitcherCloseReading(processExited: false, windowServerGone: true, ax: .present, sheet: false)
        XCTAssertEqual(SwitcherCloseSettlement.verdict(reading), .closed)
    }

    func testADeadProcessIsClosed() {
        let reading = SwitcherCloseReading(processExited: true, windowServerGone: false, ax: .unreadable, sheet: false)
        XCTAssertEqual(SwitcherCloseSettlement.verdict(reading), .closed)
    }

    func testAnAccessibilityMissIsClosed() {
        let reading = SwitcherCloseReading(processExited: false, windowServerGone: false, ax: .gone, sheet: false)
        XCTAssertEqual(SwitcherCloseSettlement.verdict(reading), .closed)
    }

    func testASheetIsConfirmationOnlyWhileTheWindowRemains() {
        let asking = SwitcherCloseReading(processExited: false, windowServerGone: false, ax: .present, sheet: true)
        XCTAssertEqual(SwitcherCloseSettlement.verdict(asking), .confirmation)
        let alreadyGone = SwitcherCloseReading(processExited: false, windowServerGone: true, ax: .present, sheet: true)
        XCTAssertEqual(SwitcherCloseSettlement.verdict(alreadyGone), .closed)
    }

    func testStillOnScreenWithoutASheetIsARefusalNotASaveDialog() {
        let reading = SwitcherCloseReading(processExited: false, windowServerGone: false, ax: .present, sheet: false)
        XCTAssertEqual(SwitcherCloseSettlement.verdict(reading), .refused)
    }

    func testAnUnreadableListStaysUnconfirmed() {
        let reading = SwitcherCloseReading(processExited: false, windowServerGone: false, ax: .unreadable, sheet: false)
        XCTAssertEqual(SwitcherCloseSettlement.verdict(reading), .unconfirmed)
    }
}
