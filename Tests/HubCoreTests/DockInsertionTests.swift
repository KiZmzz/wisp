import XCTest
@testable import HubCore

final class DockInsertionTests: XCTestCase {
    func testOlderPreferencesKeepTheirSettingsWithoutOrderField() throws {
        let old = Data(#"{"dockIconSize":52,"dockAutoHide":false,"pinnedApps":["original"]}"#.utf8)
        let value = try JSONDecoder().decode(HubPreferences.self, from: old)
        XCTAssertEqual(value.dockIconSize, 52); XCTAssertFalse(value.dockAutoHide)
        XCTAssertEqual(value.pinnedApps, ["original"]); XCTAssertTrue(value.dockAppOrder.isEmpty)
    }
    func testMovingRightPastAdjacentIconChangesOrder() {
        XCTAssertEqual(DockOrdering.inserting("a", before: "b", into: ["a", "b", "c"], after: true), ["b", "a", "c"])
        XCTAssertEqual(DockOrdering.inserting("b", before: "a", into: ["a", "b", "c"]), ["b", "a", "c"])
    }
    func testAfterSelfDoesNotUnpinOrDuplicateAndUnknownTargetAppends() {
        XCTAssertEqual(DockOrdering.inserting("b", before: "b", into: ["a", "b", "c"], after: true), ["a", "b", "c"])
        XCTAssertEqual(DockOrdering.inserting("x", before: "a", into: ["a", "b"], after: true), ["a", "x", "b"])
        XCTAssertEqual(DockOrdering.inserting("x", before: "gone", into: ["a"], after: true), ["a", "x"])
    }
}
