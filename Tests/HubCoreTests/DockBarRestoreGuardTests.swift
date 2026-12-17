import XCTest
@testable import HubCore

final class DockBarRestoreGuardTests: XCTestCase {
    private func snapshot(
        items: [DockItem] = [DockItem(app: "finder"), DockItem(app: "edge")],
        itemOrder: [String] = ["app:finder", "app:edge"],
        appOrder: [String] = ["finder", "edge"]
    ) -> DockBarSnapshot {
        DockBarSnapshot(items: items, itemOrder: itemOrder, appOrder: appOrder)
    }

    func testRestoresOnlyWhileEveryBarFieldMatchesTheAppliedState() {
        let applied = snapshot()
        XCTAssertTrue(DockBarRestoreGuard.canRestore(current: applied, applied: applied))
        XCTAssertEqual(DockBarRestoreGuard.changedFields(current: applied, applied: applied), [])
    }

    func testEachConcurrentFieldChangeSkipsRestore() {
        let applied = snapshot()

        var itemsChanged = applied
        itemsChanged.items.append(DockItem(app: "user-added"))
        XCTAssertFalse(DockBarRestoreGuard.canRestore(current: itemsChanged, applied: applied))
        XCTAssertEqual(DockBarRestoreGuard.changedFields(current: itemsChanged, applied: applied), [.items])

        var orderChanged = applied
        orderChanged.itemOrder = ["app:edge", "app:finder"]
        XCTAssertFalse(DockBarRestoreGuard.canRestore(current: orderChanged, applied: applied))
        XCTAssertEqual(DockBarRestoreGuard.changedFields(current: orderChanged, applied: applied), [.itemOrder])

        var appsChanged = applied
        appsChanged.appOrder = ["edge", "finder"]
        XCTAssertFalse(DockBarRestoreGuard.canRestore(current: appsChanged, applied: applied))
        XCTAssertEqual(DockBarRestoreGuard.changedFields(current: appsChanged, applied: applied), [.appOrder])
    }

    func testMultipleConcurrentChangesAreAllReported() {
        var current = snapshot(items: [DockItem(app: "user-added")], itemOrder: [], appOrder: ["finder", "edge", "user"])
        XCTAssertEqual(DockBarRestoreGuard.changedFields(current: current, applied: snapshot()), [.items, .itemOrder, .appOrder])
    }
}
