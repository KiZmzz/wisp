import XCTest
@testable import HubCore

final class SwitcherCardLabelTests: XCTestCase {
    func testATitleThatIsAnotherAppUsesTheOwner() {
        XCTAssertEqual(
            SwitcherCardLabel.text(appName: "WorkBuddy AI", title: "WorkBuddy", otherAppNames: ["WorkBuddy"]),
            "WorkBuddy AI")
    }

    func testTheAppsOwnNameIsNotTreatedAsACollision() {
        XCTAssertEqual(
            SwitcherCardLabel.text(appName: "WorkBuddy", title: "WorkBuddy", otherAppNames: ["WorkBuddy AI"]),
            "WorkBuddy")
    }

    func testADocumentTitleIsKept() {
        XCTAssertEqual(
            SwitcherCardLabel.text(appName: "WorkBuddy AI", title: "方案", otherAppNames: ["WorkBuddy"]),
            "方案")
    }

    func testAnEmptyTitleUsesTheApp() {
        XCTAssertEqual(SwitcherCardLabel.text(appName: "WorkBuddy AI", title: "  ", otherAppNames: []), "WorkBuddy AI")
    }

    func testCollisionIgnoresCase() {
        XCTAssertEqual(
            SwitcherCardLabel.text(appName: "WorkBuddy AI", title: "workbuddy", otherAppNames: ["WorkBuddy"]),
            "WorkBuddy AI")
    }
}
