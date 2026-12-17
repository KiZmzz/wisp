import XCTest
@testable import HubCore

final class DockGeometryTests: XCTestCase {
    func testMinimizedGroupSeparatorFitsInBothOrientations() {
        for vertical in [false, true] {
            let a = DockGeometry.layout(items: 8, iconSize: 44, vertical: vertical, available: .init(width: 1920, height: 1080))
            let b = DockGeometry.layout(items: 8, iconSize: 44, vertical: vertical, available: .init(width: 1920, height: 1080), separators: 1)
            XCTAssertEqual(b.contentLength - a.contentLength, 3)
            XCTAssertEqual(vertical ? b.size.width : b.size.height, vertical ? a.size.width : a.size.height)
        }
    }
    func testBarFitsItsItemsRatherThanReservingFixedSpace() {
        let available = CGSize(width: 1920, height: 1080)
        let short = DockGeometry.layout(items: 3, iconSize: 44, vertical: false, available: available)
        let long = DockGeometry.layout(items: 12, iconSize: 44, vertical: false, available: available)
        XCTAssertEqual(short.size.width, 164); XCTAssertEqual(long.size.width, 614)
        XCTAssertEqual(short.size.height, long.size.height); XCTAssertFalse(long.scrolls)
    }
    func testOverflowIsClampedAndVerticalThicknessDoesNotGrowWithApps() {
        let available = CGSize(width: 500, height: 400)
        let h = DockGeometry.layout(items: 80, iconSize: 64, vertical: false, available: available)
        let v = DockGeometry.layout(items: 80, iconSize: 64, vertical: true, available: available)
        XCTAssertEqual(h.size.width, 484); XCTAssertEqual(v.size.height, 384)
        XCTAssertEqual(v.size.width, 84); XCTAssertTrue(h.scrolls); XCTAssertTrue(v.scrolls)
    }
    func testHidingTheSystemDockMovesTheWorkArea() {
        let reserved = CGRect(x: 0, y: 78, width: 1512, height: 900)
        let cleared = CGRect(x: 0, y: 0, width: 1512, height: 978)
        XCTAssertTrue(DockWorkArea.moved(reserved, cleared))
        XCTAssertFalse(DockWorkArea.moved(reserved, reserved.offsetBy(dx: 0.2, dy: -0.2)))
    }
    func testHiddenDockReclaimsTheStaleInsetWithoutCoveringTheMenuBar() {
        let display = CGRect(x: 0, y: 0, width: 1512, height: 1002)
        let stale = CGRect(x: 0, y: 78, width: 1512, height: 900)
        let cleared = DockWorkArea.clearingHiddenDock(reported: stale, display: display, edge: "bottom")
        XCTAssertEqual(cleared, CGRect(x: 0, y: 0, width: 1512, height: 978))
        XCTAssertEqual(DockWorkArea.clearingHiddenDock(reported: cleared, display: display, edge: "bottom"), cleared)
        XCTAssertEqual(DockWorkArea.clearingHiddenDock(reported: stale, display: display, edge: nil), stale)
        let hairline = CGRect(x: 0, y: 4, width: 1512, height: 974)
        XCTAssertEqual(DockWorkArea.clearingHiddenDock(reported: hairline, display: display, edge: "bottom"), hairline)
    }
    func testHiddenDockReclaimsLeftAndRightInsets() {
        let display = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let left = CGRect(x: 80, y: 0, width: 1840, height: 1056)
        XCTAssertEqual(DockWorkArea.clearingHiddenDock(reported: left, display: display, edge: "left"),
                       CGRect(x: 0, y: 0, width: 1920, height: 1056))
        let right = CGRect(x: 0, y: 0, width: 1840, height: 1056)
        XCTAssertEqual(DockWorkArea.clearingHiddenDock(reported: right, display: display, edge: "right"),
                       CGRect(x: 0, y: 0, width: 1920, height: 1056))
    }
    func testSizingIsContinuousAcrossSliderValues() {
        let sizes = (32...64).map { DockGeometry.layout(items: 10, iconSize: Double($0), vertical: false, available: .init(width: 1920, height: 1080)).size }
        for (a, b) in zip(sizes, sizes.dropFirst()) { XCTAssertEqual(b.width - a.width, 10); XCTAssertEqual(b.height - a.height, 1) }
    }
}
