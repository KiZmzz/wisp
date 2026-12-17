import XCTest
import CoreGraphics
@testable import HubCore

final class SnapGeometryTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)

    func testEdgesAndCornersMapToPlacements() {
        XCTAssertEqual(SnapGeometry.placement(cursor: CGPoint(x: 1, y: 540), in: screen), .left)
        XCTAssertEqual(SnapGeometry.placement(cursor: CGPoint(x: 1919, y: 540), in: screen), .right)
        XCTAssertEqual(SnapGeometry.placement(cursor: CGPoint(x: 960, y: 1079), in: screen), .maximize)
        XCTAssertEqual(SnapGeometry.placement(cursor: CGPoint(x: 960, y: 1), in: screen), .bottom)
        XCTAssertEqual(SnapGeometry.placement(cursor: CGPoint(x: 2, y: 1078), in: screen), .topLeft)
        XCTAssertEqual(SnapGeometry.placement(cursor: CGPoint(x: 1918, y: 1078), in: screen), .topRight)
        XCTAssertEqual(SnapGeometry.placement(cursor: CGPoint(x: 2, y: 2), in: screen), .bottomLeft)
        XCTAssertEqual(SnapGeometry.placement(cursor: CGPoint(x: 1918, y: 2), in: screen), .bottomRight)
    }

    func testInteriorDoesNothing() {
        XCTAssertNil(SnapGeometry.placement(cursor: CGPoint(x: 960, y: 540), in: screen))
        XCTAssertNil(SnapGeometry.placement(cursor: CGPoint(x: 300, y: 800), in: screen))
    }

    /// A corner needs the pointer to be against an edge as well as near the side,
    /// otherwise half-screen drops would turn into quarter-screen ones.
    func testCornerRequiresTouchingTheTopOrBottomEdge() {
        XCTAssertEqual(SnapGeometry.placement(cursor: CGPoint(x: 2, y: 540), in: screen), .left)
        // Near the left side but clear of every edge: nothing should happen.
        XCTAssertNil(SnapGeometry.placement(cursor: CGPoint(x: 50, y: 300), in: screen))
    }

    func testSecondaryScreenWithNegativeOrigin() {
        let left = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        XCTAssertEqual(SnapGeometry.placement(cursor: CGPoint(x: -1919, y: 540), in: left), .left)
        XCTAssertEqual(SnapGeometry.placement(cursor: CGPoint(x: -1, y: 540), in: left), .right)
        XCTAssertNil(SnapGeometry.placement(cursor: CGPoint(x: -960, y: 540), in: left), "the middle of the display is not an edge")
    }

    func testDegenerateFrameIsIgnored() {
        XCTAssertNil(SnapGeometry.placement(cursor: .zero, in: .zero))
    }

    func testScreenSelectionFallsBackToTheNearestDisplay() {
        let frames = [CGRect(x: 0, y: 0, width: 1920, height: 1080), CGRect(x: 1920, y: 0, width: 1280, height: 800)]
        XCTAssertEqual(SnapGeometry.screen(for: CGPoint(x: 100, y: 100), among: frames), frames[0])
        XCTAssertEqual(SnapGeometry.screen(for: CGPoint(x: 2000, y: 100), among: frames), frames[1])
        XCTAssertEqual(SnapGeometry.screen(for: CGPoint(x: 960, y: 2000), among: frames), frames[0], "outside every display, the nearest one wins")
    }
}
