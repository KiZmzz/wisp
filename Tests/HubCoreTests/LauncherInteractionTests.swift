import XCTest
@testable import HubCore

final class LauncherInteractionTests: XCTestCase {
    func testLargeDisplaysUsePointThresholdsAndVerticalGesturesHaveTheirOwnThreshold() {
        var horizontal = LauncherPageMotion()
        horizontal.move(by: -60, elapsed: 0.5, width: 3840, page: 0, count: 5)
        XCTAssertEqual(horizontal.destination(page: 0, count: 5, width: 3840), 1)
        var vertical = LauncherPageMotion()
        vertical.move(by: -12, elapsed: 0.5, width: 1920, page: 0, count: 5)
        XCTAssertEqual(vertical.destination(page: 0, count: 5, width: 1920, threshold: 10), 1)
        XCTAssertEqual(vertical.destination(page: 0, count: 5, width: 1920), 0)
    }
    func testSmallSlowSwipeSnapsBackAndFullSwipeAdvancesOnlyOnePage() {
        var motion = LauncherPageMotion()
        motion.move(by: -20, elapsed: 0.2, width: 1000, page: 1, count: 5)
        XCTAssertEqual(motion.destination(page: 1, count: 5, width: 1000), 1)
        motion.move(by: -2500, elapsed: 0.2, width: 1000, page: 1, count: 5)
        XCTAssertEqual(motion.destination(page: 1, count: 5, width: 1000), 2)
    }
    func testQuickFlickUsesVelocityAndBoundsNeverWrap() {
        var flick = LauncherPageMotion()
        flick.move(by: -40, elapsed: 0.01, width: 1000, page: 2, count: 5)
        XCTAssertEqual(flick.destination(page: 2, count: 5, width: 1000), 3)
        var first = LauncherPageMotion()
        first.move(by: 400, elapsed: 0.1, width: 1000, page: 0, count: 5)
        XCTAssertLessThan(first.offset, 400)
        XCTAssertEqual(first.destination(page: 0, count: 5, width: 1000), 0)
        var last = LauncherPageMotion()
        last.move(by: -400, elapsed: 0.1, width: 1000, page: 4, count: 5)
        XCTAssertEqual(last.destination(page: 4, count: 5, width: 1000), 4)
    }
    func testDragInsertionSupportsBothSidesAndKeepsFolderContents() {
        let folder = LauncherItem(folder: "工作", children: [.init(appID: "a"), .init(appID: "b"), .init(appID: "c")])
        let before = LauncherOrganizer.reorder("c", before: "a", items: [folder])
        XCTAssertEqual(before[0].children?.compactMap(\.appID), ["c", "a", "b"])
        let after = LauncherOrganizer.reorder("a", after: "b", items: [folder])
        XCTAssertEqual(after[0].children?.compactMap(\.appID), ["b", "a", "c"])
        XCTAssertEqual(after[0].id, folder.id)
        let outside = LauncherOrganizer.reorder("b", after: "z", items: [folder, .init(appID: "z")])
        XCTAssertEqual(outside.map(\.id), [folder.id, "z", "b"])
        XCTAssertEqual(outside[0].children?.compactMap(\.appID), ["a", "c"])
    }
    func testInvalidOrSelfTargetsLeaveLayoutUntouched() {
        let items: [LauncherItem] = [.init(appID: "a"), .init(appID: "b")]
        XCTAssertEqual(LauncherOrganizer.reorder("a", after: "a", items: items), items)
        XCTAssertEqual(LauncherOrganizer.reorder("a", after: "missing", items: items), items)
    }
}
