import XCTest
import HubCore
@testable import DesktopHub

@MainActor final class DockPlacementTests: XCTestCase {
    func testRawApplicationCanMoveAcrossSpacerAndFolderWithoutChangingIdentity() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = HubState(directory: root)
        let spacer = DockItem(spacer: .small), folder = DockItem(stack: "/tmp")
        state.update { $0.dockItems = [DockItem(app: "a"), spacer, folder, DockItem(app: "b")] }
        XCTAssertTrue(state.placeDockPayload("a", before: folder.id, after: true))
        XCTAssertEqual(state.preferences.dockItems.map(\.id), [spacer.id, folder.id, "app:a", "app:b"])
        XCTAssertTrue(state.placeDockPayload(folder.id, before: "app:b", after: true))
        XCTAssertEqual(state.preferences.dockItems.map(\.id), [spacer.id, "app:a", "app:b", folder.id])
        XCTAssertFalse(state.preferences.pinnedApps.contains(folder.id))
        XCTAssertTrue(state.placeDockPayload("b", before: spacer.id, after: false))
        XCTAssertEqual(state.preferences.dockItems.first?.value, "b")
    }
    func testMoveAcrossRunningNeighbourPersistsVisualOrderWithoutPinningNeighbour() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = HubState(directory: root)
        let folder = DockItem(stack: "/tmp")
        state.update { $0.dockItems = [DockItem(app: "a"), folder] }
        let visible = [DockItem(app: "a"), folder, DockItem(app: "running")]
        XCTAssertTrue(state.reorderDockPayload("a", before: "app:running", after: true, visible: visible))
        XCTAssertEqual(state.preferences.dockItemOrder, [folder.id, "app:running", "app:a"])
        XCTAssertEqual(state.preferences.pinnedApps, ["a"])
        XCTAssertEqual(state.preferences.dockItems, [folder, DockItem(app: "a")])
        let decoded = try JSONDecoder().decode(HubPreferences.self, from: JSONEncoder().encode(state.preferences))
        XCTAssertEqual(decoded.dockItemOrder, state.preferences.dockItemOrder)
    }
    func testLegacySceneDecodesAndVisualOrderSurvivesSceneSwitch() throws {
        let old = #"{"id":"B4A203DE-0AA4-435B-9EEF-0CFBA41B25D3","name":"Old","items":[],"appOrder":[]}"#.data(using: .utf8)!
        XCTAssertEqual(try JSONDecoder().decode(DockScene.self, from: old).itemOrder, [])
        var p = HubPreferences()
        p.dockItemOrder = ["app:b", "app:a"]
        p.createDockScene(name: "Second", originalName: "First")
        let first = p.dockScenes[0].id, second = p.dockScenes[1].id
        p.dockItemOrder = ["app:a", "app:b"]
        p.selectDockScene(first)
        XCTAssertEqual(p.dockItemOrder, ["app:b", "app:a"])
        p.selectDockScene(second)
        XCTAssertEqual(p.dockItemOrder, ["app:a", "app:b"])
    }
}
