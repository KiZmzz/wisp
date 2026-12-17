import XCTest
@testable import HubCore

final class LauncherPinchTests: XCTestCase {
    private func frame(_ count: Int, scale: Double = 1, dx: Double = 0, shiftIDs: Int = 0) -> [LauncherTouchPoint] {
        (0..<count).map { i in
            let angle = Double(i) * .pi * 2 / Double(count)
            return .init(id: i + shiftIDs, position: CGPoint(x: 0.5 + dx + cos(angle) * 0.25 * scale, y: 0.5 + sin(angle) * 0.25 * scale))
        }
    }
    func testThreeFingerPinchAndSpreadOnlyFireOncePerSequence() {
        var r = LauncherPinchRecognizer()
        XCTAssertNil(r.update(frame(3), mode: "three")); XCTAssertTrue(r.isArmed)
        XCTAssertNil(r.update(frame(3, scale: 0.9), mode: "three"))
        XCTAssertEqual(r.update(frame(3, scale: 0.7), mode: "three"), .open)
        XCTAssertNil(r.update(frame(3, scale: 1.5), mode: "three"))
        XCTAssertNil(r.update([], mode: "three")); XCTAssertFalse(r.isArmed)
        XCTAssertNil(r.update(frame(3), mode: "three"))
        XCTAssertEqual(r.update(frame(3, scale: 1.3), mode: "three"), .close)
    }
    func testTwoFingerZoomNeverArmsAnyMultiFingerMode() {
        for mode in ["off", "three", "fourOrFive", "five"] {
            var r = LauncherPinchRecognizer()
            XCTAssertNil(r.update(frame(2), mode: mode)); XCTAssertFalse(r.isArmed)
            XCTAssertNil(r.update(frame(2, scale: 0.3), mode: mode)); XCTAssertFalse(r.isArmed)
        }
    }
    func testFiveFingerModeWaitsForAllFiveContacts() {
        var r = LauncherPinchRecognizer()
        XCTAssertNil(r.update(frame(3), mode: "five")); XCTAssertFalse(r.isArmed)
        XCTAssertNil(r.update(frame(4), mode: "five")); XCTAssertFalse(r.isArmed)
        XCTAssertNil(r.update(frame(5), mode: "five")); XCTAssertTrue(r.isArmed)
        XCTAssertEqual(r.update(frame(5, scale: 0.7), mode: "five"), .open)
    }
    func testFourOrFiveRebasesWhenFifthFingerJoinsWithoutFalseTrigger() {
        var r = LauncherPinchRecognizer()
        XCTAssertNil(r.update(frame(4), mode: "fourOrFive"))
        XCTAssertNil(r.update(frame(5), mode: "fourOrFive"))
        XCTAssertEqual(r.update(frame(5, scale: 0.7), mode: "fourOrFive"), .open)
    }
    func testSwipeTranslationAndFingerReplacementAreRejectedUntilLift() {
        var r = LauncherPinchRecognizer()
        _ = r.update(frame(3), mode: "three")
        XCTAssertNil(r.update(frame(3, scale: 0.7, dx: 0.2), mode: "three")); XCTAssertFalse(r.isArmed)
        XCTAssertNil(r.update(frame(3, scale: 0.5), mode: "three"))
        _ = r.update([], mode: "three"); _ = r.update(frame(3), mode: "three")
        XCTAssertNil(r.update(frame(3, scale: 0.6, shiftIDs: 10), mode: "three")); XCTAssertFalse(r.isArmed)
    }
    func testLiftingAFingerCannotMasqueradeAsShrinkingSpread() {
        var r = LauncherPinchRecognizer()
        _ = r.update(frame(3), mode: "three")
        XCTAssertNil(r.update(frame(2, scale: 0.4), mode: "three")); XCTAssertFalse(r.isArmed)
        XCTAssertNil(r.update(frame(3, scale: 0.3), mode: "three"))
        _ = r.update([], mode: "three"); _ = r.update(frame(3), mode: "three")
        XCTAssertEqual(r.update(frame(3, scale: 0.7), mode: "three"), .open)
    }
    func testInvalidAndCoincidentTouchCoordinatesCannotTrigger() {
        var r = LauncherPinchRecognizer()
        let coincident = (0..<3).map { LauncherTouchPoint(id: $0, position: .zero) }
        _ = r.update(coincident, mode: "three")
        XCTAssertNil(r.update(frame(3), mode: "three")); XCTAssertFalse(r.isArmed)
        _ = r.update([], mode: "three")
        XCTAssertNil(r.update([.init(id: 0, position: .init(x: CGFloat.nan, y: 0)), .init(id: 1, position: .zero), .init(id: 2, position: .zero)], mode: "three"))
        XCTAssertFalse(r.isArmed)
    }
    func testKeyboardNavigationSkipsPageGapsAndClampsAtEnds() {
        let items = [LauncherItem.emptySlot(), .init(appID: "a"), .emptySlot(), .init(appID: "b"), .emptySlot()]
        XCTAssertEqual(LauncherKeyboardNavigation.next(current: nil, step: 1, items: items), 1)
        XCTAssertEqual(LauncherKeyboardNavigation.next(current: 1, step: 1, items: items), 3)
        XCTAssertEqual(LauncherKeyboardNavigation.next(current: 3, step: -1, items: items), 1)
        XCTAssertEqual(LauncherKeyboardNavigation.next(current: 3, step: 1, items: items), 3)
        XCTAssertNil(LauncherKeyboardNavigation.next(current: nil, step: 1, items: [.emptySlot()]))
    }
}
