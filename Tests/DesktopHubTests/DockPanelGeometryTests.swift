import XCTest
import AppKit
import HubCore
@testable import DesktopHub

/// The bar's window is deliberately bigger than the bar. Both extra dimensions exist to
/// stop something being clipped, and both are easy to lose in a refactor, so they are
/// pinned here rather than left to the eye.
@MainActor
final class DockPanelGeometryTests: XCTestCase {
    private func model(_ configure: (inout HubPreferences) -> Void) -> (DockModel, HubState) {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dock-geometry-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let state = HubState(directory: directory)
        state.update(configure)
        let model = DockModel()
        model.update(state, availableLength: 1920)
        return (model, state)
    }

    /// A magnified icon grows upward from the bottom of its tile. If the window were only
    /// as tall as the bar, the top of it would be cut off — the "occlusion" that showed up
    /// on screen.
    func testWindowIsTallEnoughForTheMagnifiedIcon() {
        let (model, _) = model { $0.dockIconSize = 44; $0.dockHoverEffect = "magnify"; $0.dockHoverScale = 1.5 }
        let window = model.windowSize(available: CGSize(width: 1920, height: 1080))
        let bar = model.barSize(available: CGSize(width: 1920, height: 1080))
        XCTAssertGreaterThan(window.height, bar.height)
        // The top of the grown icon, measured from the bottom of the window.
        let metrics = model.metrics
        let top = metrics.bottomMargin + DockBarLayout.padding + DockBarLayout.indicatorRoom + metrics.magnifiedIconSize
        XCTAssertLessThanOrEqual(top, window.height, "a magnified icon would be clipped")
        // The width carries the lens margin instead, checked in the next test.
        XCTAssertEqual(window.width, bar.width + 2 * model.lensMargin, accuracy: 1e-9)
    }

    /// The lens pushes the outermost tiles sideways past the ends of the bar. The window
    /// has to leave that much transparent room on each side, or the first and last tiles
    /// are cut by the window edge as soon as the pointer comes near them.
    func testWindowLeavesTheLensMarginOnBothEnds() {
        let (model, _) = model { $0.dockIconSize = 44; $0.dockHoverEffect = "magnify"; $0.dockHoverScale = 1.5 }
        let window = model.windowSize(available: CGSize(width: 1920, height: 1080))
        let bar = model.barSize(available: CGSize(width: 1920, height: 1080))
        let saturation = DockMagnification.displacement(distance: .infinity, metrics: model.metrics)
        XCTAssertGreaterThan(saturation, 0)
        XCTAssertEqual(model.lensMargin, saturation.rounded(.up), accuracy: 1e-9)
        XCTAssertEqual(window.width, bar.width + 2 * model.lensMargin, accuracy: 1e-9)
        // A tile sitting at either end of the bar stays inside the window once pushed.
        XCTAssertGreaterThanOrEqual(model.lensMargin, saturation)
    }

    /// The saturation point is half the extra width the magnified cluster needs, which is
    /// why the margin is symmetric.
    func testLensSaturationIsHalfTheClusterGrowth() {
        let metrics = DockMetrics(iconSize: 44, iconSpacing: 4, magnifiedIconSize: 44 * 1.5)
        let reach = DockMagnification.reachPoints(metrics)
        let saturation = DockMagnification.displacement(distance: .infinity, metrics: metrics)
        XCTAssertEqual(saturation, (1.5 - 1) * reach / 2, accuracy: 1e-9)
    }

    /// A bar with no hover effect needs no room for one.
    func testAFlatBarAddsNoLensMargin() {
        let (model, _) = model { $0.dockHoverEffect = "none" }
        XCTAssertEqual(model.lensMargin, 0)
        let window = model.windowSize(available: CGSize(width: 1920, height: 1080))
        let bar = model.barSize(available: CGSize(width: 1920, height: 1080))
        XCTAssertEqual(window.width, bar.width, accuracy: 1e-9)
    }

    /// When the bar cannot fit, the icons shrink rather than the content overflowing and
    /// being clipped. `DockFit` also accounts for the lens margin the window reserves.
    func testNarrowScreenShrinksTheIconsInsteadOfOverflowing() {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dock-fit-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let state = HubState(directory: directory)
        state.update { $0.dockIconSize = 64; $0.dockHoverEffect = "magnify" }
        let model = DockModel()
        // A deliberately cramped display.
        model.update(state, availableLength: 420)
        XCTAssertTrue(model.isFitted, "the icons should have shrunk")
        XCTAssertLessThan(model.iconSize, model.preferredIconSize)
        XCTAssertGreaterThanOrEqual(model.iconSize, DockFit.minimumIconSize)
        let bar = model.barSize(available: CGSize(width: 420, height: 1080))
        XCTAssertLessThanOrEqual(bar.width, 420 + 1e-6)
    }

    /// The exact chain a drop runs: the tile's `move` closure gets the raw bundle
    /// identifier off the pasteboard, translates it, and the bar's order changes. This is
    /// the regression that made icon-to-icon dragging do nothing at all.
    func testDroppingAnIconOnAnotherReordersTheBar() {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dock-reorder-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let state = HubState(directory: directory)
        let a = InstalledApp(id: "com.example.a", name: "A", url: URL(fileURLWithPath: "/Applications/Safari.app"))
        let b = InstalledApp(id: "com.example.b", name: "B", url: URL(fileURLWithPath: "/Applications/Safari.app"))
        state.registerApp(a); state.registerApp(b)
        state.update { $0.dockItems = [DockItem(app: a.id), DockItem(app: b.id)] }
        XCTAssertEqual(DockLayout.appIDs(state.preferences.dockItems), [a.id, b.id])

        // What `DockDragHandleView` hands to `move`: the bare bundle identifier.
        let payload = b.id
        let itemID = DockLayout.appItemID(for: payload)
        XCTAssertTrue(state.preferences.dockItems.contains { $0.id == itemID })
        state.moveDockItem(id: itemID, before: DockLayout.appItemID(for: a.id), after: false)
        XCTAssertEqual(DockLayout.appIDs(state.preferences.dockItems), [b.id, a.id])

        // And dropping it past the other icon puts it back.
        state.moveDockItem(id: itemID, before: DockLayout.appItemID(for: a.id), after: true)
        XCTAssertEqual(DockLayout.appIDs(state.preferences.dockItems), [a.id, b.id])
    }

    /// Dropping a running app that was never pinned pins it where it was dropped.
    func testDroppingAnUnpinnedAppPinsItAtTheDropPoint() {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dock-insert-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let state = HubState(directory: directory)
        let a = InstalledApp(id: "com.example.a", name: "A", url: URL(fileURLWithPath: "/Applications/Safari.app"))
        let loose = InstalledApp(id: "com.example.loose", name: "Loose", url: URL(fileURLWithPath: "/Applications/Safari.app"))
        state.registerApp(a); state.registerApp(loose)
        state.update { $0.dockItems = [DockItem(app: a.id)] }
        // `loose` is registered but not on the bar.
        XCTAssertEqual(DockLayout.appIDs(state.preferences.dockItems), [a.id])
        state.insertApp(id: loose.id, before: DockLayout.appItemID(for: a.id), after: false)
        XCTAssertEqual(DockLayout.appIDs(state.preferences.dockItems), [loose.id, a.id])
    }

    /// The item list is one flat sequence and the model renders it in that order. The two
    /// apps are registered by hand so the result does not depend on what happens to be
    /// running on the machine.
    func testSlotOrderFollowsTheItemList() {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dock-order-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let state = HubState(directory: directory)
        let a = InstalledApp(id: "com.example.a", name: "A", url: URL(fileURLWithPath: "/Applications/Safari.app"))
        let b = InstalledApp(id: "com.example.b", name: "B", url: URL(fileURLWithPath: "/Applications/Safari.app"))
        state.registerApp(a); state.registerApp(b)
        state.update { preferences in
            preferences.dockItems = [DockItem(app: a.id), DockItem(spacer: .small), DockItem(app: b.id)]
        }
        let model = DockModel()
        model.update(state, availableLength: 1920)

        let kinds = model.slots.map(\.kind)
        XCTAssertEqual(kinds[0], .launcher)
        XCTAssertEqual(kinds[1], .app(a.id))
        XCTAssertEqual(kinds[2], .spacer(.small))
        XCTAssertEqual(kinds[3], .app(b.id))
        XCTAssertEqual(kinds[kinds.count - 2], .trash)
        XCTAssertEqual(kinds[kinds.count - 1], .settings)
        // A tile is one icon wide, a small spacer is half of one, and the order the model
        // lays them out is the order the item list gave.
        XCTAssertEqual(model.slots[1].slot.flex, 1, accuracy: 1e-9)
        XCTAssertEqual(model.slots[2].slot.flex, 0.5, accuracy: 1e-9)
        XCTAssertEqual(model.slots[3].slot.flex, 1, accuracy: 1e-9)
    }
}
