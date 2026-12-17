import XCTest
import HubCore
@testable import DesktopHub

final class DockDragPresentationTests: XCTestCase {
    func testPreviewDoesNotWriteOrderAndCancellationRestoresOffsets() async {
        await MainActor.run {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let state = HubState(directory: root)
            let apps = [InstalledApp(id: "a", name: "A", url: URL(fileURLWithPath: "/tmp/A.app")), InstalledApp(id: "b", name: "B", url: URL(fileURLWithPath: "/tmp/B.app"))]
            state.apps = apps
            state.update { $0.dockItems = [DockItem(app: "a"), DockItem(app: "b")]; $0.dockAllScreens = false }
            let model = DockModel(); model.update(state, availableLength: 1200)
            let original = state.preferences.dockItems
            model.draggingID = "a"
            model.previewDrag(target: "b", after: true)
            XCTAssertLessThan(model.dragShifts["app:b"] ?? 0, 0)
            XCTAssertEqual(state.preferences.dockItems, original)
            model.draggingID = nil
            XCTAssertTrue(model.dragShifts.isEmpty)
            XCTAssertEqual(state.preferences.dockItems, original)
        }
    }
}
