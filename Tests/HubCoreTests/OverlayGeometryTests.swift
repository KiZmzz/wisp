import XCTest
import CoreGraphics
@testable import HubCore

final class OverlayGeometryTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)

    func testDragProducesANormalisedRectAndClampsToTheScreen() {
        XCTAssertEqual(OverlayGeometry.rect(from: CGPoint(x: 100, y: 200), to: CGPoint(x: 400, y: 500), within: screen),
                       CGRect(x: 100, y: 200, width: 300, height: 300))
        // Dragging up and to the left gives the same rectangle.
        XCTAssertEqual(OverlayGeometry.rect(from: CGPoint(x: 400, y: 500), to: CGPoint(x: 100, y: 200), within: screen),
                       CGRect(x: 100, y: 200, width: 300, height: 300))
        // Off-screen drags are clamped, never negative.
        XCTAssertEqual(OverlayGeometry.rect(from: CGPoint(x: -50, y: -50), to: CGPoint(x: 2000, y: 2000), within: screen), screen)
    }

    func testHandleHitTestingPrefersCornersOverEdges() {
        let selection = CGRect(x: 100, y: 100, width: 200, height: 150)
        XCTAssertEqual(OverlayGeometry.handle(at: CGPoint(x: 100, y: 250), in: selection), .topLeft)
        XCTAssertEqual(OverlayGeometry.handle(at: CGPoint(x: 300, y: 100), in: selection), .bottomRight)
        XCTAssertEqual(OverlayGeometry.handle(at: CGPoint(x: 200, y: 250), in: selection), .top)
        XCTAssertEqual(OverlayGeometry.handle(at: CGPoint(x: 100, y: 175), in: selection), .left)
        XCTAssertNil(OverlayGeometry.handle(at: CGPoint(x: 200, y: 175), in: selection), "the middle draws instead of resizing")
        XCTAssertNil(OverlayGeometry.handle(at: CGPoint(x: 600, y: 600), in: selection))
        XCTAssertNil(OverlayGeometry.handle(at: .zero, in: .zero), "no selection, no handles")
    }

    func testResizeKeepsTheOppositeEdgeAndNeverInverts() {
        let selection = CGRect(x: 100, y: 100, width: 200, height: 150)
        let wider = OverlayGeometry.resize(selection, handle: .right, to: CGPoint(x: 500, y: 0), within: screen)
        XCTAssertEqual(wider, CGRect(x: 100, y: 100, width: 400, height: 150))
        let dragged = OverlayGeometry.resize(selection, handle: .topLeft, to: CGPoint(x: 50, y: 400), within: screen)
        XCTAssertEqual(dragged, CGRect(x: 50, y: 100, width: 250, height: 300))
        // Dragging the left edge past the right edge stops at the minimum width.
        let collapsed = OverlayGeometry.resize(selection, handle: .left, to: CGPoint(x: 900, y: 100), within: screen)
        XCTAssertEqual(collapsed.width, OverlayGeometry.minimumSelection)
        XCTAssertEqual(collapsed.maxX, selection.maxX, "the right edge must not move")
    }

    func testResizeClampsToTheScreen() {
        let selection = CGRect(x: 100, y: 100, width: 200, height: 150)
        let result = OverlayGeometry.resize(selection, handle: .topRight, to: CGPoint(x: 5000, y: 5000), within: screen)
        XCTAssertEqual(result.maxX, screen.maxX); XCTAssertEqual(result.maxY, screen.maxY)
    }

    /// The crop rect is the only place the y axis flips, so it gets its own test.
    func testCropRectFlipsYAndScalesToPixels() {
        // A 100x50 selection whose top edge is 100 points below the top of a 900 pt screen.
        let selection = CGRect(x: 20, y: 750, width: 100, height: 50)
        let crop = OverlayGeometry.cropRect(selection: selection, viewHeight: 900, scale: 2, imageSize: CGSize(width: 2880, height: 1800))
        XCTAssertEqual(crop, CGRect(x: 40, y: 200, width: 200, height: 100))
        // 900 - 800 = 100 points from the top, doubled.
        XCTAssertEqual(crop.minY, 200)
    }

    func testCropRectIsClippedToTheImage() {
        let selection = CGRect(x: 1430, y: 890, width: 40, height: 40)
        let crop = OverlayGeometry.cropRect(selection: selection, viewHeight: 900, scale: 1, imageSize: CGSize(width: 1440, height: 900))
        XCTAssertEqual(crop, CGRect(x: 1430, y: 0, width: 10, height: 10))
    }

    func testMarkPointsMoveIntoTheCroppedSpace() {
        let selection = CGRect(x: 100, y: 200, width: 300, height: 150)
        XCTAssertEqual(OverlayGeometry.markPoint(CGPoint(x: 100, y: 200), selection: selection, scale: 2), .zero)
        XCTAssertEqual(OverlayGeometry.markPoint(CGPoint(x: 250, y: 275), selection: selection, scale: 2), CGPoint(x: 300, y: 150))
        XCTAssertEqual(OverlayGeometry.markPoint(CGPoint(x: 400, y: 350), selection: selection, scale: 1), CGPoint(x: 300, y: 150))
    }

    func testMagnifierStaysOnScreen() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
        XCTAssertEqual(OverlayGeometry.magnifierSource(around: CGPoint(x: 500, y: 400), span: 24, within: bounds), CGRect(x: 488, y: 388, width: 24, height: 24))
        XCTAssertEqual(OverlayGeometry.magnifierSource(around: CGPoint(x: 2, y: 2), span: 24, within: bounds).origin, .zero)
        XCTAssertEqual(OverlayGeometry.magnifierSource(around: CGPoint(x: 999, y: 799), span: 24, within: bounds).maxX, 1000)
    }

    func testReadoutUsesPixels() {
        XCTAssertEqual(OverlayGeometry.readout(CGRect(x: 0, y: 0, width: 320, height: 180), scale: 2), "640 × 360")
        XCTAssertEqual(OverlayGeometry.readout(CGRect(x: 0, y: 0, width: 320, height: 180), scale: 1), "320 × 180")
    }

    func testReadoutMovesBelowTheSelectionWhenThereIsNoRoomAbove() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let size = CGSize(width: 80, height: 20)
        let low = OverlayGeometry.readoutOrigin(for: CGRect(x: 100, y: 100, width: 200, height: 150), size: size, within: bounds)
        XCTAssertEqual(low, CGPoint(x: 100, y: 256))
        let high = OverlayGeometry.readoutOrigin(for: CGRect(x: 100, y: 700, width: 200, height: 90), size: size, within: bounds)
        XCTAssertEqual(high.y, 674, "flips below the selection instead of running off the top")
        let right = OverlayGeometry.readoutOrigin(for: CGRect(x: 980, y: 100, width: 20, height: 20), size: size, within: bounds)
        XCTAssertEqual(right.x, 920, "stays inside the screen")
    }

    func testDimBandsCoverEverythingExceptTheSelection() {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let hole = CGRect(x: 100, y: 200, width: 300, height: 150)
        let bands = OverlayGeometry.dimBands(hole: hole, in: bounds)
        XCTAssertEqual(bands.count, 4)
        let covered = bands.reduce(hole.width * hole.height) { $0 + max(0, $1.width) * max(0, $1.height) }
        XCTAssertEqual(covered, bounds.width * bounds.height, accuracy: 0.1)
        XCTAssertFalse(bands.contains { $0.contains(CGPoint(x: hole.midX, y: hole.midY)) })
        for point in [CGPoint(x: 1, y: 1), CGPoint(x: 1430, y: 1), CGPoint(x: 1, y: 890), CGPoint(x: 1430, y: 890)] {
            XCTAssertTrue(bands.contains { $0.contains(point) })
        }
        XCTAssertEqual(OverlayGeometry.dimBands(hole: nil, in: bounds), [bounds])
        XCTAssertEqual(OverlayGeometry.dimBands(hole: CGRect(x: 0, y: 0, width: 1, height: 1), in: bounds), [bounds])
    }
}
