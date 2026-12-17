import XCTest
import AppKit
import HubCore
@testable import DesktopHub

@MainActor private final class GapRouter: DockDropRouting {
    var allowsDockDrop = true
    let state: HubState
    let bar = CGRect(x: 100, y: 10, width: 420, height: 64)
    let candidates = [(id: "app:wechat", center: 60.0), (id: "app:qq", center: 102.0), (id: "stack:/Applications", center: 144.0)]
    init(state: HubState) { self.state = state }
    func previewDrop(at point: CGPoint) {}
    func acceptBarDrop(_ pasteboard: NSPasteboard, at point: CGPoint) -> Bool {
        guard let id = pasteboard.string(forType: DockDragHandleView.idType),
              let target = DockInteractionGeometry.dropTarget(point: point, bar: bar, vertical: false, candidates: candidates) else { return false }
        return state.reorderDockPayload(id, before: target.id, after: target.after,
            visible: [DockItem(app: "wechat"), DockItem(app: "qq"), DockItem(stack: "/Applications")])
    }
}

@MainActor final class DockGapDropTests: XCTestCase {
    func testNativeBarGapRoutesQQBeforeWeChatInsteadOfAppendingAfterApplications() {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = HubState(directory: root)
        state.update { $0.dockItems = [DockItem(app: "wechat"), DockItem(app: "qq"), DockItem(stack: "/Applications")] }
        let router = GapRouter(state: state)
        let view = DockPanelContent(frame: CGRect(x: 0, y: 0, width: 420, height: 120)); view.router = router
        XCTAssertTrue(view.registeredDraggedTypes.contains(DockDragHandleView.idType))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("qq", forType: DockDragHandleView.idType)
        // Empty space just before WeChat. Before this fix the whole-bar drop
        // bypassed the insertion router and appended QQ behind the folders.
        XCTAssertTrue(view.acceptDrop(pasteboard, at: CGPoint(x: 139, y: 40)))
        XCTAssertEqual(state.preferences.dockItemOrder, ["app:qq", "app:wechat", "stack:/Applications"])
        XCTAssertEqual(state.preferences.dockItems.map(\.id), state.preferences.dockItemOrder)
        state.flushPreferences()
        XCTAssertEqual(HubState(directory: root).preferences.dockItemOrder, state.preferences.dockItemOrder)
    }
    func testLockedBarAndOutsideDropLeaveOrderUntouched() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = HubState(directory: root)
        let router = GapRouter(state: state), view = DockPanelContent(frame: .zero)
        view.router = router
        let original = state.preferences
        let pasteboard = NSPasteboard.withUniqueName(); defer { pasteboard.releaseGlobally() }
        pasteboard.setString("qq", forType: DockDragHandleView.idType)
        XCTAssertFalse(view.acceptDrop(pasteboard, at: CGPoint(x: 90, y: 40)))
        router.allowsDockDrop = false
        XCTAssertFalse(view.acceptDrop(pasteboard, at: CGPoint(x: 139, y: 40)))
        XCTAssertEqual(state.preferences, original)
    }
}
