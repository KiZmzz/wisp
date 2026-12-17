import XCTest
@testable import HubCore

/// The lens maths is a faithful re-implementation of PrimoDock 0.12.0's
/// `DockMagnification` / `DockLens`, so it is pinned down here rather than trusted by eye.
/// Addresses and raw bytes for every constant are in
/// `docs/research/evidence/native/primodock/dock-core-engine.md` §2.14.
final class DockLensTests: XCTestCase {
    private let metrics = DockMetrics(iconSize: 44, iconSpacing: 4, magnifiedIconSize: 44 * 1.35)

    func testReachAndReachPoints() {
        XCTAssertEqual(DockMagnification.reach, 2.5)
        // reachPoints = 2.5 * (iconSize + iconSpacing)
        XCTAssertEqual(DockMagnification.reachPoints(metrics), 2.5 * 48, accuracy: 1e-9)
    }

    func testScaleIsTheRaisedCosineWindow() {
        let ratio = metrics.magnifiedIconSize / metrics.iconSize
        XCTAssertEqual(DockMagnification.scale(distance: 0, metrics: metrics), ratio, accuracy: 1e-12)
        // Halfway out the window is exactly (1 + cos(pi/2)) / 2 = 0.5.
        let half = DockMagnification.reachPoints(metrics) / 2
        XCTAssertEqual(DockMagnification.scale(distance: half, metrics: metrics), 1 + (ratio - 1) * 0.5, accuracy: 1e-12)
        // At and beyond the reach the window is closed.
        XCTAssertEqual(DockMagnification.scale(distance: DockMagnification.reachPoints(metrics), metrics: metrics), 1, accuracy: 1e-12)
        XCTAssertEqual(DockMagnification.scale(distance: 10_000, metrics: metrics), 1, accuracy: 1e-12)
    }

    func testScaleIsEvenAndMonotoneDecreasing() {
        var previous = Double.infinity
        for step in stride(from: 0.0, through: 400.0, by: 2.0) {
            let value = DockMagnification.scale(distance: step, metrics: metrics)
            XCTAssertEqual(value, DockMagnification.scale(distance: -step, metrics: metrics), accuracy: 1e-12)
            XCTAssertLessThanOrEqual(value, previous + 1e-12)
            previous = value
        }
    }

    func testScaleIsNeutralWithoutMagnification() {
        let flat = DockMetrics(iconSize: 44, iconSpacing: 4, magnifiedIconSize: 44)
        XCTAssertEqual(DockMagnification.scale(distance: 0, metrics: flat), 1)
        XCTAssertEqual(DockMagnification.displacement(distance: 12, metrics: flat), 0)
        let zero = DockMetrics(iconSize: 0, iconSpacing: 4, magnifiedIconSize: 128)
        XCTAssertEqual(DockMagnification.scale(distance: 0, metrics: zero), 1)
    }

    /// The point of the analytic form: the derivative of the displacement is exactly the
    /// growth of the window, so magnified icons never overlap.
    func testDisplacementDerivativeEqualsScaleMinusOne() {
        let reach = DockMagnification.reachPoints(metrics)
        let h = 1e-6
        for step in stride(from: 0.0, through: reach * 1.2, by: reach / 40) {
            let slope = (DockMagnification.displacement(distance: step + h, metrics: metrics)
                         - DockMagnification.displacement(distance: step - h, metrics: metrics)) / (2 * h)
            XCTAssertEqual(slope, DockMagnification.scale(distance: step, metrics: metrics) - 1, accuracy: 1e-5)
        }
    }

    func testDisplacementSaturatesAndIsOdd() {
        let reach = DockMagnification.reachPoints(metrics)
        let half = (metrics.magnifiedIconSize / metrics.iconSize - 1) * 0.5
        XCTAssertEqual(DockMagnification.displacement(distance: 0, metrics: metrics), 0, accuracy: 1e-12)
        XCTAssertEqual(DockMagnification.displacement(distance: reach, metrics: metrics), half * reach, accuracy: 1e-9)
        // Past the reach every icon shifts by the same constant: the cluster's extra
        // width is pushed outwards, half on each side.
        XCTAssertEqual(DockMagnification.displacement(distance: reach * 5, metrics: metrics),
                       DockMagnification.displacement(distance: reach, metrics: metrics), accuracy: 1e-9)
        XCTAssertEqual(DockMagnification.displacement(distance: -7, metrics: metrics),
                       -DockMagnification.displacement(distance: 7, metrics: metrics), accuracy: 1e-12)
    }

    func testScalesWithNoPointerRestEveryIcon() {
        XCTAssertEqual(DockMagnification.scales(centers: [0, 10, 20], pointerX: nil, metrics: metrics), [1, 1, 1])
        XCTAssertEqual(DockMagnification.displacements(centers: [0, 10], pointerX: nil, metrics: metrics), [0, 0])
        // 200 is past the 120-point reach, so the second icon is untouched.
        let scales = DockMagnification.scales(centers: [0, 200], pointerX: 0, metrics: metrics)
        XCTAssertEqual(scales[0], metrics.magnifiedIconSize / metrics.iconSize, accuracy: 1e-12)
        XCTAssertEqual(scales[1], 1, accuracy: 1e-12)
    }

    func testTileGeometryConstants() {
        XCTAssertEqual(DockTileGeometry.iconBodyRatio, 0.805, accuracy: 1e-12)
        XCTAssertEqual(DockTileGeometry.pitch(44), 44 * 1.0625, accuracy: 1e-12)
        XCTAssertEqual(DockTileGeometry.inset(44), 5.5, accuracy: 1e-12)
        XCTAssertEqual(DockTileGeometry.stride(44), 44 * 1.0625 + 44, accuracy: 1e-12)
    }

    func testIconCenterSnapsToTheTileUnderThePointer() {
        // Inside the first tile the centre does not move, and it advances by one stride
        // as the pointer crosses into the next one (inset 5.5 + stride 90.75 = 96.25).
        let first = DockTileGeometry.iconCenter(pointer: 0, dockStart: 0, tileSize: 44)
        XCTAssertEqual(DockTileGeometry.iconCenter(pointer: 10, dockStart: 0, tileSize: 44), first, accuracy: 1e-12)
        XCTAssertEqual(DockTileGeometry.iconCenter(pointer: 100, dockStart: 0, tileSize: 44),
                       first + DockTileGeometry.stride(44), accuracy: 1e-12)
        // Never negative, however far left the pointer goes.
        XCTAssertEqual(DockTileGeometry.iconCenter(pointer: -500, dockStart: 0, tileSize: 44), first, accuracy: 1e-12)
    }

    func testMetricsDerivedSizes() {
        let m = DockMetrics(iconSize: 44, verticalPadding: 4, bottomMargin: 8, indicatorSize: 3, magnifiedIconSize: 128)
        XCTAssertEqual(m.barHeight, 52, accuracy: 1e-12)
        XCTAssertEqual(m.reservedHeight, 68, accuracy: 1e-12)
        XCTAssertEqual(m.hiddenSlide, 74, accuracy: 1e-12)
        // max(128 - 44, 22) + 52 + 8 + 44 = 188
        XCTAssertEqual(m.windowHeight, 188, accuracy: 1e-12)
        XCTAssertTrue(m.magnifies)
        XCTAssertEqual(DockMetrics.labelHeadroom, 44, accuracy: 1e-12)
    }

    func testSpringConvergesAndReportsSettled() {
        var spring = SpringValue(value: 0, target: 100, response: 0.16, dampingRatio: 0.82)
        XCTAssertFalse(spring.isSettled)
        for _ in 0..<600 { spring.step(1.0 / 120) }
        XCTAssertEqual(spring.value, 100, accuracy: 0.05)
        XCTAssertTrue(spring.isSettled)
    }

    func testSpringStaysStableAcrossDampingRegimes() {
        for zeta in [0.2, 0.72, 1.0, 1.6] {
            var spring = SpringValue(value: 10, target: -5, response: 0.24, dampingRatio: zeta)
            for _ in 0..<1200 { spring.step(1.0 / 120) }
            XCTAssertEqual(spring.value, -5, accuracy: 0.05, "dampingRatio \(zeta) did not converge")
            XCTAssertTrue(spring.value.isFinite && spring.velocity.isFinite)
        }
    }

    func testSpringIgnoresNonPositiveTimeSteps() {
        var spring = SpringValue(value: 0, target: 100, response: 0.16, dampingRatio: 0.82)
        spring.step(0)
        spring.step(-1)
        XCTAssertEqual(spring.value, 0, accuracy: 1e-12)
        XCTAssertEqual(spring.velocity, 0, accuracy: 1e-12)
    }

    func testSpringSettleSnapsToTarget() {
        var spring = SpringValue(value: 3, target: 9, response: 0.16, dampingRatio: 0.82)
        spring.settle()
        XCTAssertEqual(spring.value, 9)
        XCTAssertTrue(spring.isSettled)
    }

    func testLensRestsAndThenFollows() {
        var lens = DockLens()
        XCTAssertTrue(lens.isSettled)
        XCTAssertEqual(lens.scale(center: 0, metrics: metrics), 1, accuracy: 1e-12)

        lens.follow(pointerX: 100)
        // The first sample jumps to the pointer so the lens does not sweep in from zero.
        XCTAssertEqual(lens.x.value, 100, accuracy: 1e-12)
        for _ in 0..<600 { lens.step(1.0 / 120) }
        XCTAssertTrue(lens.isSettled)
        XCTAssertEqual(lens.amount.value, 1, accuracy: 0.02)
        XCTAssertEqual(lens.scale(center: 100, metrics: metrics), metrics.magnifiedIconSize / metrics.iconSize, accuracy: 0.02)

        lens.follow(pointerX: nil)
        for _ in 0..<600 { lens.step(1.0 / 120) }
        XCTAssertEqual(lens.amount.value, 0, accuracy: 0.02)
        XCTAssertEqual(lens.scale(center: 100, metrics: metrics), 1, accuracy: 0.03)
    }

    func testLensRestIsImmediate() {
        var lens = DockLens()
        lens.follow(pointerX: 50)
        for _ in 0..<10 { lens.step(1.0 / 120) }
        lens.rest()
        XCTAssertTrue(lens.isSettled)
        XCTAssertFalse(lens.isFollowing)
    }

    func testLensDisplacementIsClampedBySeparators() {
        var lens = DockLens()
        lens.follow(pointerX: 0)
        for _ in 0..<600 { lens.step(1.0 / 120) }
        // A tile left of a separator 30 points away may not be pushed past it.
        let shift = lens.displacement(center: -10, separators: [-30], metrics: metrics)
        XCTAssertGreaterThanOrEqual(shift, -20 - 1e-9)
        XCTAssertEqual(lens.displacement(center: -10, separators: [], metrics: metrics),
                       lens.rawDisplacement(center: -10, metrics: metrics) * lens.amount.value, accuracy: 1e-9)
        // With no separators the lens is anchored on the pointer, otherwise on the
        // nearest separator to it.
        XCTAssertEqual(lens.anchor(separators: [], metrics: metrics), lens.x.value, accuracy: 1e-12)
        XCTAssertEqual(lens.anchor(separators: [-30, 400], metrics: metrics), -30, accuracy: 1e-12)
    }
}
