import XCTest
@testable import HubCore

/// The dissolve's numbers were measured from a recording of the reference switcher; these
/// tests pin them so a later "tuning" pass cannot quietly drift away from the evidence.
final class SwitcherCloseDustTests: XCTestCase {

    /// The card is about 180×112 pt at the default card size (see `WindowSwitcher`, which
    /// fixes the height at 112 and lets the grid decide the width).
    func testParticleCountSitsInTheMeasuredBandForARealCard() {
        for width in [150.0, 180.0, 220.0, 260.0] {
            let count = SwitcherCloseDust.particleCount(width: width, height: 112)
            XCTAssertGreaterThanOrEqual(count, 200, "width \(width): the reference measured 200–340 specks")
            XCTAssertLessThanOrEqual(count, 340, "width \(width): never more than the reference peak")
        }
    }

    func testSmallCardsKeepEnoughSpecksToReadAsDustAndLargeOnesAreCapped() {
        XCTAssertEqual(SwitcherCloseDust.particleCount(width: 40, height: 30),
                       SwitcherCloseDust.minimumParticles)
        XCTAssertEqual(SwitcherCloseDust.particleCount(width: 900, height: 800),
                       SwitcherCloseDust.maximumParticles)
        XCTAssertEqual(SwitcherCloseDust.particleCount(width: 0, height: 100), 0)
    }

    func testTheRangesAreTheMeasuredOnes() {
        XCTAssertEqual(SwitcherCloseDust.lifetime.lowerBound, 0.15, accuracy: 0.0001)
        XCTAssertEqual(SwitcherCloseDust.lifetime.upperBound, 0.19, accuracy: 0.0001)
        XCTAssertEqual(SwitcherCloseDust.diameter.lowerBound, 3.2, accuracy: 0.0001)
        XCTAssertEqual(SwitcherCloseDust.diameter.upperBound, 4.4, accuracy: 0.0001)
        XCTAssertEqual(SwitcherCloseDust.delay.lowerBound, 0, accuracy: 0.0001)
        XCTAssertEqual(SwitcherCloseDust.delay.upperBound, 0.025, accuracy: 0.0001)
        XCTAssertEqual(SwitcherCloseDust.drift.upperBound, 4, accuracy: 0.0001)
        XCTAssertEqual(SwitcherCloseDust.maximumParticles, 340)
    }

    /// The measured field was over by 0.20 s and ended abruptly, so the whole effect —
    /// including the last speck's delay and a short tail — must stay well under a quarter
    /// of a second. The old oversized-shard version ran for 0.46 s.
    func testTheWholeEffectFitsInsideAQuarterOfASecond() {
        XCTAssertLessThanOrEqual(SwitcherCloseDust.duration, 0.27)
        XCTAssertGreaterThan(SwitcherCloseDust.duration, 0.20)
    }

    func testOpacityIsFullAtBirthFallsMonotonicallyAndReachesZero() {
        XCTAssertEqual(SwitcherCloseDust.opacity(fraction: 0), 1, accuracy: 0.0001)
        XCTAssertEqual(SwitcherCloseDust.opacity(fraction: 1), 0, accuracy: 0.0001)
        // Clamped at both ends: a caller cannot ask for more than visible or less than gone.
        XCTAssertEqual(SwitcherCloseDust.opacity(fraction: -1), 1, accuracy: 0.0001)
        XCTAssertEqual(SwitcherCloseDust.opacity(fraction: 2), 0, accuracy: 0.0001)
        var previous = 1.0
        for step in 1...100 {
            let value = SwitcherCloseDust.opacity(fraction: Double(step) / 100)
            XCTAssertLessThanOrEqual(value, previous, "opacity rose at \(step)%")
            previous = value
        }
        // Front-loaded: half the life is more than half faded (the measured field thinned
        // fastest immediately after the card vanished).
        XCTAssertLessThan(SwitcherCloseDust.opacity(fraction: 0.5), 0.5)
    }

    /// "Not one speck left the card" was the clearest measurement, so the drift budget has
    /// to fit inside the smallest card the switcher can draw.
    func testTheDriftBudgetFitsInsideTheSmallestCard() {
        XCTAssertTrue(SwitcherCloseDust.staysInside(card: (width: 120, height: 90),
                                                    diameter: SwitcherCloseDust.diameter.upperBound))
        XCTAssertTrue(SwitcherCloseDust.staysInside(card: (width: 180, height: 112),
                                                    diameter: SwitcherCloseDust.diameter.upperBound))
    }

    /// The default changed from the plain fade to the dissolve once the effect matched the
    /// measurements, so the shipped default has to be the dissolve.
    func testNewUsersMeetTheDissolveAsTheDefault() {
        XCTAssertEqual(HubPreferences().switcherCloseAnimation, "fragments")
    }

    // MARK: - The generated field

    /// Every speck has to start *and* end inside the card: "not one speck outside" was the
    /// single clearest thing the recording showed.
    func testEverySpeckStaysInsideTheCard() {
        for (width, height) in [(150.0, 112.0), (180.0, 112.0), (260.0, 145.0), (120.0, 90.0)] {
            let specks = SwitcherCloseDust.specks(width: width, height: height, seed: 42)
            XCTAssertFalse(specks.isEmpty, "\(width)×\(height) produced no specks")
            for speck in specks {
                let half = speck.diameter / 2
                XCTAssertGreaterThanOrEqual(speck.origin.x, 0)
                XCTAssertLessThanOrEqual(speck.origin.x, width)
                XCTAssertGreaterThanOrEqual(speck.origin.y, 0)
                XCTAssertLessThanOrEqual(speck.origin.y, height)
                // Destinations are clamped so the speck's own body stays on the card.
                XCTAssertGreaterThanOrEqual(speck.destination.x, half - 0.001, "\(width)×\(height): left the card")
                XCTAssertLessThanOrEqual(speck.destination.x, width - half + 0.001, "\(width)×\(height): left the card")
                XCTAssertGreaterThanOrEqual(speck.destination.y, half - 0.001, "\(width)×\(height): left the card")
                XCTAssertLessThanOrEqual(speck.destination.y, height - half + 0.001, "\(width)×\(height): left the card")
            }
        }
    }

    func testEverySpeckFitsTheMeasuredRangesAndEndsBeforeTheEffectDoes() {
        let specks = SwitcherCloseDust.specks(width: 180, height: 112, seed: 7)
        XCTAssertEqual(specks.count, SwitcherCloseDust.particleCount(width: 180, height: 112))
        for speck in specks {
            XCTAssertTrue(SwitcherCloseDust.diameter.contains(speck.diameter), "diameter \(speck.diameter)")
            XCTAssertTrue(SwitcherCloseDust.lifetime.contains(speck.life), "life \(speck.life)")
            XCTAssertTrue(SwitcherCloseDust.delay.contains(speck.delay), "delay \(speck.delay)")
            XCTAssertLessThanOrEqual(speck.ends, SwitcherCloseDust.duration, "speck outlives the effect")
        }
    }

    /// Drift is bounded: no speck may move further than the measured budget.
    func testNoSpeckTravelsFurtherThanTheMeasuredDrift() {
        for speck in SwitcherCloseDust.specks(width: 220, height: 112, seed: 99) {
            let dx = speck.destination.x - speck.origin.x
            let dy = speck.destination.y - speck.origin.y
            XCTAssertLessThanOrEqual((dx * dx + dy * dy).squareRoot(),
                                     SwitcherCloseDust.drift.upperBound + 0.001)
        }
    }

    /// The same card must dissolve the same way every time, or the effect cannot be
    /// inspected twice, and a different card must not reuse the field verbatim.
    func testTheFieldIsStableForACardAndDiffersForAnother() {
        let first = SwitcherCloseDust.specks(width: 180, height: 112, seed: 12345)
        let again = SwitcherCloseDust.specks(width: 180, height: 112, seed: 12345)
        XCTAssertEqual(first, again)
        let other = SwitcherCloseDust.specks(width: 180, height: 112, seed: 12346)
        XCTAssertNotEqual(first, other)
    }
}
