import XCTest
@testable import HubCore

final class DockInteractionGeometryTests: XCTestCase {
    func testPointerAboveGlassOrInIndicatorStripCannotActivateLens() {
        let bar = CGRect(x: 100, y: 10, width: 600, height: 64)
        let band = DockInteractionGeometry.iconBand(bar: bar, iconSize: 40, vertical: false)
        XCTAssertTrue(band.contains(CGPoint(x: 300, y: 40)))
        XCTAssertFalse(band.contains(CGPoint(x: 300, y: 82))) // Former -24pt trigger margin.
        XCTAssertFalse(band.contains(CGPoint(x: 300, y: 18)))
        XCTAssertFalse(band.contains(CGPoint(x: 90, y: 40)))
    }
    func testSideBarDoesNotActivateFromOutsideItsIconBand() {
        let band = DockInteractionGeometry.iconBand(bar: CGRect(x: 10, y: 100, width: 64, height: 600), iconSize: 40, vertical: true)
        XCTAssertTrue(band.contains(CGPoint(x: 40, y: 300)))
        XCTAssertFalse(band.contains(CGPoint(x: 80, y: 300)))
    }
    func testIconBandIsCenteredInGlassAtDifferentSizes() {
        for size in [32.0, 40, 64] {
            let bar = CGRect(x: 100, y: 10, width: 600, height: DockBarLayout.barHeight(iconSize: size, reflections: false))
            let band = DockInteractionGeometry.iconBand(bar: bar, iconSize: size, vertical: false)
            XCTAssertEqual(band.midY, bar.midY, accuracy: 0.001)
            XCTAssertEqual(band.minY - bar.minY, bar.maxY - band.maxY, accuracy: 0.001)
        }
    }
    func testDropUsesGapPositionOnNegativeAndVerticalDisplays() {
        let horizontal = CGRect(x: -1920, y: 10, width: 500, height: 64)
        let slots = [(id: "wechat", center: 60.0), (id: "qq", center: 102.0), (id: "apps", center: 144.0)]
        let hit = DockInteractionGeometry.dropTarget(point: CGPoint(x: -1881, y: 40), bar: horizontal, vertical: false, candidates: slots)
        XCTAssertEqual(hit?.id, "wechat"); XCTAssertEqual(hit?.after, false)
        let side = CGRect(x: 10, y: 100, width: 64, height: 500)
        let vertical = DockInteractionGeometry.dropTarget(point: CGPoint(x: 40, y: 561), bar: side, vertical: true, candidates: slots)
        XCTAssertEqual(vertical?.id, "wechat"); XCTAssertEqual(vertical?.after, false)
    }
    func testDraggingRightOpensGapWithoutMovingUnrelatedSlots() {
        XCTAssertEqual(DockInteractionGeometry.dragShifts(widths: [40, 40, 40, 40], source: 0, insertion: 3, spacing: 2), [0, -42, -42, 0])
        XCTAssertEqual(DockInteractionGeometry.dragShifts(widths: [40, 40, 40, 40], source: 3, insertion: 1, spacing: 2), [0, 42, 42, 0])
    }
    func testSpacerUsesItsOwnWidthAndSelfDropDoesNotShift() {
        XCTAssertEqual(DockInteractionGeometry.dragShifts(widths: [20, 40, 40], source: 0, insertion: 3, spacing: 2), [0, -22, -22])
        XCTAssertEqual(DockInteractionGeometry.dragShifts(widths: [40, 40], source: 0, insertion: 1, spacing: 2), [0, 0])
    }
    /// Launcher, Trash and Settings are fixed tiles: they must never slide out of the way,
    /// and they must not count towards the insertion point.
    func testFixedTilesNeverMoveDuringDragPreview() {
        // [launcher, a, b, trash, settings]; dragging a onto b (after).
        let movable = [false, true, true, false, false]
        let shifts = DockInteractionGeometry.movableDragShifts(
            movable: movable, widths: [40, 40, 40, 40, 40], source: 1, targetIndex: 2, after: true, spacing: 2)
        XCTAssertEqual(shifts, [2: -42])
        // Dragging b in front of a shifts only a, and still leaves both fixed tiles alone.
        let back = DockInteractionGeometry.movableDragShifts(
            movable: movable, widths: [40, 40, 40, 40, 40], source: 2, targetIndex: 1, after: false, spacing: 2)
        XCTAssertEqual(back, [1: 42])
        // A fixed tile is not a valid drag source.
        XCTAssertTrue(DockInteractionGeometry.movableDragShifts(
            movable: movable, widths: [40, 40, 40, 40, 40], source: 3, targetIndex: 1, after: false, spacing: 2).isEmpty)
        // Dropping at the very end only shifts the items in between.
        let toEnd = DockInteractionGeometry.movableDragShifts(
            movable: [true, true, true, false], widths: [40, 40, 40, 40], source: 0, targetIndex: 3, after: true, spacing: 2)
        XCTAssertEqual(toEnd, [1: -42, 2: -42])
    }
}
