import XCTest
@testable import HubCore

final class WindowWorkAreaTests: XCTestCase {
    func testMaximizedWindowStopsAtCustomDockTop() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let area = WindowWorkArea.available(visible: visible, dock: CGRect(x: 300, y: 8, width: 800, height: 64), edge: "bottom")
        XCTAssertEqual(area, CGRect(x: 0, y: 72, width: 1440, height: 803))
    }
    func testSystemDockReservationIsNotAppliedTwice() {
        let visible = CGRect(x: 0, y: 90, width: 1440, height: 785)
        XCTAssertEqual(WindowWorkArea.available(visible: visible, dock: CGRect(x: 300, y: 8, width: 800, height: 64), edge: "bottom"), visible)
        XCTAssertEqual(WindowWorkArea.available(visible: visible, dock: nil, edge: "bottom"), visible)
    }
    func testSideDockOnNegativeOriginDisplay() {
        let visible = CGRect(x: -1440, y: 24, width: 1440, height: 876)
        let left = WindowWorkArea.available(visible: visible, dock: CGRect(x: -1432, y: 200, width: 64, height: 400), edge: "left")
        XCTAssertEqual(left.minX, -1368)
        XCTAssertEqual(left.maxX, 0)
        XCTAssertEqual(left.height, visible.height)
    }
    func testTextFieldsTabsAndContentCannotTriggerZoom() {
        let frame = CGRect(x: 100, y: 100, width: 800, height: 600)
        let point = CGPoint(x: 300, y: 118)
        XCTAssertTrue(WindowWorkArea.isTitlebar(point: point, window: frame, role: "AXWindow", isTitleElement: false))
        for role in ["AXButton", "AXTextField", "AXTabGroup", "AXGroup", "AXStaticText"] {
            XCTAssertFalse(WindowWorkArea.isTitlebar(point: point, window: frame, role: role, isTitleElement: false))
        }
        XCTAssertFalse(WindowWorkArea.isTitlebar(point: CGPoint(x: 300, y: 200), window: frame, role: "AXWindow", isTitleElement: false))
        XCTAssertFalse(WindowWorkArea.isTitlebar(point: CGPoint(x: 120, y: 118), window: frame, role: "AXWindow", isTitleElement: false))
        XCTAssertFalse(WindowWorkArea.isTitlebar(point: point, window: frame, role: "AXButton", isTitleElement: true))
    }
    func testDoubleClickRestoresOriginalEvenAfterDockSizeChanges() {
        var history = WindowZoomHistory()
        let original = CGRect(x: 200, y: 130, width: 800, height: 600)
        let first = CGRect(x: 0, y: 24, width: 1440, height: 800)
        let changed = CGRect(x: 0, y: 24, width: 1440, height: 780)
        XCTAssertEqual(history.toggle(id: "w", current: original, target: first), first)
        XCTAssertEqual(history.toggle(id: "w", current: first, target: changed), original)
    }
    func testPreferenceRoundTripAndIndependentSnapToggle() throws {
        var p = HubPreferences()
        p.snapOnDrag = false; p.titlebarDoubleClickZoom = true
        let decoded = try JSONDecoder().decode(HubPreferences.self, from: JSONEncoder().encode(p))
        XCTAssertFalse(decoded.snapOnDrag)
        XCTAssertTrue(decoded.titlebarDoubleClickZoom)
    }

    func testUnifiedToolbarLowerStripAndInteractiveControls() {
        let frame = CGRect(x: -1900, y: 50, width: 900, height: 600)
        let point = CGPoint(x: -1500, y: 89)
        for role in ["AXWindow", "AXToolbar", "AXTitleBar"] {
            XCTAssertTrue(WindowWorkArea.isTitlebar(point: point, window: frame, role: role, isTitleElement: false))
        }
        for role in ["AXButton", "AXGroup", "AXTextField", "AXTabGroup", "AXWebArea"] {
            XCTAssertFalse(WindowWorkArea.isTitlebar(point: point, window: frame, role: role, isTitleElement: false))
        }
        XCTAssertFalse(WindowWorkArea.isTitlebar(point: CGPoint(x: -1500, y: 96), window: frame, role: "AXWindow", isTitleElement: false))
    }

    func testSeparateMinimizedGroupIsOptIn() throws {
        var prefs = HubPreferences()
        XCTAssertFalse(prefs.dockShowsMinimized)
        prefs.dockShowsMinimized = true
        let saved = try JSONEncoder().encode(prefs)
        XCTAssertTrue(try JSONDecoder().decode(HubPreferences.self, from: saved).dockShowsMinimized)
    }
}
