import XCTest
@testable import HubCore

final class DockDividerTests: XCTestCase {
    func testDividerSurvivesPreferencesAndSceneRoundTripAndCanBeMoved() throws {
        let line = DockItem(spacer: .divider)
        var p = HubPreferences()
        p.dockItems = [DockItem(app: "a"), line, DockItem(app: "b")]
        p.dockItemOrder = p.dockItems.map(\.id)
        p.createDockScene(name: "Scene", originalName: "Original")
        let decoded = try JSONDecoder().decode(HubPreferences.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(decoded.dockItems[1].spacer, .divider)
        XCTAssertEqual(decoded.dockScenes[0].items[1].spacer, .divider)
        let moved = DockLayout.moving(id: line.id, before: "app:a", after: false, into: decoded.dockItems)
        XCTAssertEqual(moved.first?.id, line.id)
        XCTAssertEqual(DockLayout.appIDs(moved), ["a", "b"])
    }
    func testDividerRemainsThinAtLargeIconSizesAndIsALensBoundary() {
        let line = DockBarSlot.spacer("line", .divider)
        XCTAssertEqual(line.width(iconSize: 32), line.width(iconSize: 96))
        XCTAssertLessThan(line.width(iconSize: 96), 20)
        XCTAssertEqual(line.kind, .separator)
        XCTAssertEqual(DockBarLayout.separatorCenters([.tile("app"), line], iconSize: 40).count, 1)
        XCTAssertNil(DockSpacer.divider.tileType) // It must never be written as a native spacer.
    }
    func testAutomaticAndManualDividersHaveEqualClearanceOnBothSides() {
        for icon in [24.0, 35.075, 64.0, 96.0] {
            for spacing in [0.0, 2.0, 24.0] {
                for line in [DockBarSlot.separator("auto"), .spacer("manual", .divider)] {
                    let slots = [DockBarSlot.tile("left"), line, .tile("right")]
                    let centers = DockBarLayout.centers(slots, iconSize: icon, spacing: spacing)
                    let before = centers[1] - 0.5 - (centers[0] + icon / 2)
                    let after = centers[2] - icon / 2 - (centers[1] + 0.5)
                    XCTAssertEqual(before, after, accuracy: 1e-9)
                    XCTAssertGreaterThanOrEqual(before, 5.5)
                    XCTAssertEqual(line.width(iconSize: icon), DockSpacer.divider.width(iconSize: icon))
                }
            }
        }
    }
}
