import XCTest
@testable import HubCore

final class DockVisibilityTests: XCTestCase {
    func testRevealIsImmediateAndLeavingDoesNotFlashHidden() {
        var policy = DockVisibility()
        policy.update(reveal: true, now: 1)
        XCTAssertTrue(policy.visible)
        policy.update(reveal: false, now: 2)
        XCTAssertTrue(policy.visible); XCTAssertEqual(policy.hideAt, 2.25)
        policy.update(reveal: false, now: 2.1)
        XCTAssertEqual(policy.hideAt, 2.25, "Pointer events must not keep postponing hiding")
        policy.update(reveal: false, now: 2.25)
        XCTAssertFalse(policy.visible); XCTAssertNil(policy.hideAt)
    }
    func testPopoverOrPointerReentryCancelsPendingHide() {
        var policy = DockVisibility(visible: true)
        policy.update(reveal: false, now: 1)
        policy.update(reveal: true, now: 1.2)
        policy.update(reveal: true, now: 2)
        XCTAssertTrue(policy.visible); XCTAssertNil(policy.hideAt)
        policy.update(reveal: false, now: 3)
        XCTAssertEqual(policy.hideAt, 3.25)
    }
}
