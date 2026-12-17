import XCTest
import CoreGraphics
@testable import HubCore

final class HubCoreTests: XCTestCase {
    func testReorderingDoesNotCreateFoldersAndCanMoveChildOutsideFolder() {
        let folder = LauncherItem(folder: "工作", children: [.init(appID: "a"), .init(appID: "b")])
        let moved = LauncherOrganizer.reorder("a", before: "c", items: [folder, .init(appID: "c")])
        XCTAssertEqual(moved.map(\.id), [folder.id, "a", "c"])
        XCTAssertEqual(moved[0].children?.compactMap(\.appID), ["b"])
        let out = LauncherOrganizer.reorder("b", before: nil, items: moved)
        XCTAssertEqual(out.compactMap(\.appID), ["a", "c", "b"])
        XCTAssertFalse(out.contains(where: \.isFolder))
    }
    func testReconcilePreservesFolderAndRemovesUninstalledDuplicates() {
        let folder = LauncherItem(folder: "工作", children: [.init(appID: "a"), .init(appID: "removed")])
        let result = LauncherOrganizer.reconcile([folder, .init(appID: "a"), .init(appID: "b")], available: ["c", "b", "a"])
        XCTAssertEqual(result.first?.id, folder.id)
        XCTAssertEqual(result.first?.children?.map(\.appID), ["a"])
        XCTAssertEqual(result.dropFirst().compactMap(\.appID), ["b", "c"])
    }
    func testMoveCreatesFolderAndDoesNotDuplicateApps() {
        let result = LauncherOrganizer.move("a", onto: "b", items: [.init(appID: "a"), .init(appID: "b"), .init(appID: "c")], folderName: "Folder")
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result[0].children?.compactMap(\.appID), ["b", "a"])
    }
    func testFolderDragReordersWithoutNesting() {
        let folder = LauncherItem(folder: "F", children: [.init(appID: "a")])
        let result = LauncherOrganizer.move(folder.id, onto: "b", items: [folder, .init(appID: "b")], folderName: "Unused")
        XCTAssertEqual(result.filter(\.isFolder).count, 1)
        XCTAssertEqual(result.flatMap { $0.children ?? [] }.count, 1)
    }
    func testMovingBetweenFoldersPrunesEmptySourceAndAvoidsNestedFolders() {
        let left = LauncherItem(folder: "L", children: [.init(appID: "a")])
        let right = LauncherItem(folder: "R", children: [.init(appID: "b"), .init(appID: "c")])
        let result = LauncherOrganizer.move("a", onto: "c", items: [left, right], folderName: "Unused")
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].id, right.id)
        XCTAssertEqual(result[0].children?.compactMap(\.appID), ["b", "a", "c"])
    }
    func testCoordinateConversionRoundTripsOnNegativeAndUpperDisplays() {
        for rect in [CGRect(x: -1400, y: 200, width: 800, height: 600), CGRect(x: 100, y: 1600, width: 800, height: 600)] {
            XCTAssertEqual(ScreenCoordinates.flip(ScreenCoordinates.flip(rect, primaryHeight: 1080), primaryHeight: 1080), rect)
        }
    }
    func testTilingFitsSecondaryDisplayWithCorrectGap() {
        let screen = CGRect(x: -1920, y: -200, width: 1920, height: 1080)
        let left = WindowPlacement.left.rect(in: screen, current: .zero, gap: 8)
        let right = WindowPlacement.right.rect(in: screen, current: .zero, gap: 8)
        XCTAssertEqual(right.minX - left.maxX, 8)
        XCTAssertEqual(left.minX, screen.minX + 8)
        XCTAssertEqual(right.maxX, screen.maxX - 8)
        for placement in [WindowPlacement.topLeft, .bottomRight, .leftThird, .rightThird] {
            XCTAssertTrue(screen.contains(placement.rect(in: screen, current: .zero, gap: 8)))
        }
    }
    func testPreferencesPersistEveryModuleAndChineseDefault() throws {
        var p = HubPreferences()
        XCTAssertEqual(p.language, "zh-Hans")
        XCTAssertFalse(p.enabled.contains(.mouse))
        p.enabled = Set(HubModule.allCases)
        XCTAssertEqual(try JSONDecoder().decode(HubPreferences.self, from: JSONEncoder().encode(p)), p)
    }
    func testAmbiguousWindowIdentityNeverUsesNearestWindow() {
        let rect = CGRect(x: 50, y: 40, width: 800, height: 600)
        let a = WindowIdentityObservation(id: 1, pid: 42, title: "Editor", frame: rect)
        let b = WindowIdentityObservation(id: 2, pid: 42, title: "Editor", frame: rect)
        XCTAssertNil(WindowIdentityMatcher.match(pid: 42, title: "Editor", frame: rect, observations: [a, b]))
        XCTAssertEqual(WindowIdentityMatcher.match(pid: 42, title: "Editor", frame: rect, observations: [a]), 1)
        XCTAssertNil(WindowIdentityMatcher.match(pid: 42, title: "Other", frame: rect, observations: [a]))
        XCTAssertNil(WindowIdentityMatcher.match(pid: 7, title: "Editor", frame: rect, observations: [a]))
    }
}
