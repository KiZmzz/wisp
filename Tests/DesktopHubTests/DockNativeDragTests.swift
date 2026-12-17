import XCTest
import AppKit
import HubCore
@testable import DesktopHub

private final class DockMouseEvent: NSEvent {
    var point: NSPoint = .zero
    override var locationInWindow: NSPoint { point }
}
@MainActor private final class TestDockHandle: DockDragHandleView {
    var starts = 0
    override func startSession(with event: NSEvent) { starts += 1 }
}
final class DockNativeDragTests: XCTestCase {
    func testInternalReorderCompletesSynchronouslyDuringDrop() async {
        await MainActor.run {
            _ = NSApplication.shared
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            pasteboard.setString("com.example.dragged", forType: DockDragHandleView.idType)
            let view = TestDockHandle()
            var moved = false
            view.move = { id, after in
                XCTAssertEqual(id, "com.example.dragged"); XCTAssertTrue(after)
                moved = true; return true
            }
            view.accept = { _, _ in XCTFail("Internal movement must not wait on NSItemProvider"); return false }
            XCTAssertTrue(view.acceptPasteboard(pasteboard, after: true))
            XCTAssertTrue(moved)
        }
    }
    func testNativeFileURLPasteboardRemainsAFileDrop() async {
        let decoded = expectation(description: "Finder app URL decoded")
        let url = URL(fileURLWithPath: "/tmp/应用.app")
        await MainActor.run {
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            pasteboard.writeObjects([url as NSURL])
            let providers = DockDragHandleView.providers(from: pasteboard)
            XCTAssertTrue(FileDrop.urls(from: providers) { urls in
                XCTAssertEqual(urls, [url]); decoded.fulfill()
            })
        }
        await fulfillment(of: [decoded], timeout: 3)
    }
    func testReorderingUnpinnedRunningAppsPersistsTheirVisiblePosition() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        await MainActor.run {
            let state = HubState(directory: directory)
            state.update { $0.pinnedApps = ["a"] }
            state.pin(id: "b", before: "c", after: true, visibleOrder: ["a", "b", "c"])
            XCTAssertEqual(state.preferences.pinnedApps, ["a", "b"])
            XCTAssertEqual(state.preferences.dockAppOrder, ["a", "c", "b"])
            state.flushPreferences()
            XCTAssertEqual(HubState(directory: directory).preferences.dockAppOrder, ["a", "c", "b"])
        }
    }
    func testDraggingStartsAfterThresholdAndCannotAlsoActivateApp() async {
        await MainActor.run {
            _ = NSApplication.shared
            let view = TestDockHandle()
            var clicks = 0
            view.activate = { clicks += 1 }
            let event = DockMouseEvent()
            view.mouseDown(with: event)
            event.point = .init(x: 2, y: 0); view.mouseDragged(with: event)
            XCTAssertEqual(view.starts, 0)
            event.point = .init(x: 6, y: 0); view.mouseDragged(with: event)
            event.point = .init(x: 60, y: 0); view.mouseDragged(with: event)
            view.mouseUp(with: event)
            XCTAssertEqual(view.starts, 1); XCTAssertEqual(clicks, 0)
        }
    }
    /// The panel only answers as a drop destination while one of our own drags is running.
    ///
    /// Outside a session `hitTest` must return the icon's handle again, otherwise ordinary
    /// clicks would be routed to the panel and no icon would ever be clicked.
    func testPanelDropRoutingIsOffOutsideADragSession() {
        XCTAssertFalse(DockDragTrace.live, "a fresh process must not be in drag mode")
        DockDragTrace.active = false
        DockDragTrace.startedAt = CFAbsoluteTimeGetCurrent()
        XCTAssertFalse(DockDragTrace.live)
        // An expired session must not keep the bar in drag mode either.
        DockDragTrace.active = true
        DockDragTrace.startedAt = CFAbsoluteTimeGetCurrent() - 31
        XCTAssertFalse(DockDragTrace.live, "a session that never reported its end must expire")
        DockDragTrace.active = false
    }

    func testClickAndAccessibilityPressStillActivateWithoutDragging() async {
        await MainActor.run {
            _ = NSApplication.shared
            let view = TestDockHandle()
            var clicks = 0; view.activate = { clicks += 1 }
            let event = DockMouseEvent()
            view.mouseDown(with: event); view.mouseUp(with: event)
            XCTAssertEqual(clicks, 1); XCTAssertEqual(view.starts, 0)
            XCTAssertTrue(view.acceptsFirstMouse(for: event))
            XCTAssertTrue(view.accessibilityPerformPress()); XCTAssertEqual(clicks, 2)
        }
    }
    func testDedicatedApplicationPayloadWinsOverFileURLRepresentation() async {
        let decoded = expectation(description: "Native app id decoded")
        await MainActor.run {
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            let item = NSPasteboardItem()
            item.setString("com.example.dragged", forType: DockDragHandleView.idType)
            item.setString("file:///tmp/wrong.app", forType: .fileURL)
            pasteboard.writeObjects([item])
            let providers = DockDragHandleView.providers(from: pasteboard)
            XCTAssertEqual(providers.count, 1)
            XCTAssertTrue(LauncherDrag.id(from: providers) { id in
                XCTAssertEqual(id, "com.example.dragged"); decoded.fulfill()
            })
        }
        await fulfillment(of: [decoded], timeout: 3)
    }
}
