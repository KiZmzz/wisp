import AppKit
import ApplicationServices
import HubCore
import XCTest
@testable import DesktopHub

@MainActor final class SwitcherModelTests: XCTestCase {
    private func window(_ id: String, pid: pid_t = 1, app: String = "editor", title: String = "文档") -> HubWindow {
        HubWindow(id: id, pid: pid, appName: app, bundleID: app, appURL: nil, title: title,
                  element: AXUIElementCreateApplication(pid), frame: CGRect(x: 0, y: 0, width: 600, height: 400),
                  minimized: false, hidden: false, windowID: nil)
    }
    func testWarmReopenDoesNotRestartTheGrid() {
        let model = SwitcherModel()
        let list = [window("a", pid: 1), window("b", pid: 2), window("c", pid: 3)]
        model.prepare(list, frontPID: 1)
        model.isPresented = true
        let session = model.session
        let rebuilds = model.rebuilds
        model.prepare(list, frontPID: 1, preserveCaptures: true)
        XCTAssertEqual(model.session, session, "a warm reopen restarted thumbnail captures")
        XCTAssertEqual(model.rebuilds, rebuilds, "an identical reopen rebuilt the cards")
        XCTAssertFalse(model.animatesSelection)
        XCTAssertTrue(model.isCurrent(session))
        model.prepare(list, frontPID: 2)
        XCTAssertNotEqual(model.session, session)
    }
    func testPanelStaysWhereItWasPut() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = SwitcherPanelFrame.centered(in: visible)
        XCTAssertEqual(frame.width, min(1160, max(360, visible.width - 64)).rounded())
        XCTAssertEqual(frame.origin.x, (visible.midX - frame.width / 2).rounded())
        XCTAssertTrue(SwitcherPanelFrame.alreadyPlaced(frame, frame))
        var nudged = frame
        nudged.origin.x += 0.4
        XCTAssertTrue(SwitcherPanelFrame.alreadyPlaced(nudged, frame))
        nudged.origin.x = frame.origin.x + 2
        XCTAssertFalse(SwitcherPanelFrame.alreadyPlaced(nudged, frame))
    }
    func testInitialSelectionSkipsCurrentAppAndSurvivesColdSnapshot() {
        let model = SwitcherModel()
        model.prepare([], frontPID: 1)
        model.update([window("a"), window("b", pid: 2), window("c", pid: 3)])
        XCTAssertEqual(model.selected?.id, "b")
        model.move(1)
        model.update([window("c", pid: 3), window("a"), window("b", pid: 2)])
        XCTAssertEqual(model.selected?.id, "c")
    }
    func testGlobalSwitchingCanChooseAnotherWindowOfTheSameApplication() {
        let model = SwitcherModel()
        model.prepare([window("current"), window("previous"), window("other", pid: 2)], frontPID: 1, frontWindowID: "current")
        XCTAssertEqual(model.selected?.id, "previous")
        model.prepare([window("previous"), window("current"), window("other", pid: 2)], frontPID: 1, frontWindowID: "current")
        XCTAssertEqual(model.selected?.id, "previous")
    }
    func testVerticalNavigationHandlesAnIncompleteLastRow() {
        let model = SwitcherModel()
        model.prepare((0..<9).map { window("\($0)") }); model.columns = 4
        model.select(0); model.moveRow(-1); XCTAssertEqual(model.index, 8)
        model.moveRow(1); XCTAssertEqual(model.index, 0)
        model.select(7); model.moveRow(1); XCTAssertEqual(model.index, 8)
    }
    func testRefreshPreservesWindowIdentityNotItsArrayOffset() {
        let model = SwitcherModel(); let a = window("a"), b = window("b"), c = window("c")
        model.prepare([a, b, c]); model.select(id: "c")
        model.update([c, a, b])
        XCTAssertEqual(model.index, 0); XCTAssertEqual(model.selected?.id, "c")
        model.update([a, b]); XCTAssertEqual(model.selected?.id, "a")
    }
    func testSearchAndAppFilterComposeAndClearWithoutChangingSource() {
        let model = SwitcherModel()
        model.prepare([window("a", app: "编辑器", title: "开发文档"), window("b", app: "浏览器", title: "开发资料"), window("c", app: "编辑器", title: "任务")])
        model.query = "开发"; XCTAssertEqual(model.items.map(\.id), ["a", "b"])
        model.appFilter = "编辑器"; XCTAssertEqual(model.items.map(\.id), ["a"])
        model.query = ""; XCTAssertEqual(model.items.map(\.id), ["a", "c"])
        model.appFilter = nil; XCTAssertEqual(model.items.count, 3)
        XCTAssertEqual(model.applications.count, 2); XCTAssertEqual(model.count(for: "编辑器"), 2)
    }
    func testSameAppInvocationAndEmptySelectionAreSafe() {
        let model = SwitcherModel()
        model.prepare([window("a"), window("b"), window("c", pid: 2, app: "other")], frontPID: 1, app: "editor")
        XCTAssertEqual(model.selected?.id, "b")
        model.query = "does-not-exist"; model.move(-100); XCTAssertNil(model.selected)
        model.update([]); XCTAssertNil(model.selected)
    }
    func testReleaseConfirmationWaitsForAWindowAndNeverCommitsAfterDismissalOrSearch() {
        let model = SwitcherModel(); model.isPresented = true; model.releaseModifiers = .option
        XCTAssertFalse(model.shouldCommitRelease([]))
        model.update([window("a")]); XCTAssertTrue(model.shouldCommitRelease([]))
        XCTAssertFalse(model.shouldCommitRelease(.option))
        model.isPresented = false; XCTAssertFalse(model.shouldCommitRelease([]))
        model.isPresented = true; model.focusSearch(); XCTAssertFalse(model.shouldCommitRelease([]))
    }
    func testLayoutAdaptsToSmallDisplaysAndCardSizes() {
        XCTAssertEqual(SwitcherModel.columnCount(width: 300, size: "medium"), 1)
        XCTAssertEqual(SwitcherModel.columnCount(width: 900, size: "small"), 5)
        XCTAssertEqual(SwitcherModel.columnCount(width: 900, size: "large"), 3)
        XCTAssertEqual(SwitcherModel.columnCount(width: 0, size: "large"), 1)
    }
    func testSettingsRoundTripAndLegacyDefaultsKeepExistingShortcuts() throws {
        var prefs = try JSONDecoder().decode(HubPreferences.self, from: Data("{}".utf8))
        XCTAssertTrue(prefs.switcherConfirmOnRelease)
        XCTAssertEqual(prefs.shortcut(.switcher), ShortcutAction.switcher.defaultCombo)
        XCTAssertFalse(prefs.shortcut(.switcherApp).isBound); XCTAssertFalse(prefs.shortcut(.switcherSearch).isBound)
        prefs.switcherCardSize = "large"; prefs.switcherConfirmOnRelease = true; prefs.switcherGroupsApps = false
        let restored = try JSONDecoder().decode(HubPreferences.self, from: JSONEncoder().encode(prefs))
        XCTAssertEqual(restored, prefs)
    }
    func testNewSessionInvalidatesWorkFromThePreviousPresentation() {
        let model = SwitcherModel()
        model.prepare([window("a")]); model.isPresented = true
        let first = model.session
        XCTAssertTrue(model.isCurrent(first))
        model.prepare([window("b")]); model.isPresented = true
        XCTAssertFalse(model.isCurrent(first))
        XCTAssertTrue(model.isCurrent(model.session))
        model.isPresented = false
        XCTAssertFalse(model.isCurrent(model.session))
    }
    func testReleaseConfirmationUsesTheBindingNotThePhysicalKeyboard() {
        let model = SwitcherModel()
        // A tap short enough that the keys were already up when the panel appeared.
        model.prepare([window("a")], release: .option)
        model.isPresented = true
        XCTAssertTrue(model.shouldCommitRelease([]))
        XCTAssertFalse(model.shouldCommitRelease(.option))
    }
    func testTypingOrAnInputMethodPinsTheSessionAgainstReleaseConfirmation() {
        let model = SwitcherModel()
        model.prepare([window("a")], release: .option); model.isPresented = true
        model.query = "saf"
        XCTAssertFalse(model.shouldCommitRelease([]))
        model.prepare([window("a")], release: .option); model.isPresented = true
        model.pinInput()
        XCTAssertFalse(model.shouldCommitRelease([]))
    }
    func testSelectionFallsToTheSurvivingNeighbourWhenTheWindowDisappears() {
        let model = SwitcherModel()
        model.prepare([window("a"), window("b"), window("c")])
        model.select(id: "b")
        model.update([window("a"), window("c")])
        XCTAssertEqual(model.selected?.id, "c")
        model.select(id: "a")
        model.update([window("c")])
        XCTAssertEqual(model.selected?.id, "c")
    }
    func testShortcutModifiersConvertToRealEventFlags() {
        XCTAssertEqual(NSEvent.ModifierFlags(shortcut: [.option, .control]), [.option, .control])
        XCTAssertEqual(NSEvent.ModifierFlags(shortcut: []), [])
        // Carbon's ⌘ mask is 256; the event flag is 1 << 20. A raw-value cast would
        // produce an unrelated flag and break release-to-confirm.
        XCTAssertFalse(NSEvent.ModifierFlags(shortcut: .command).contains(.shift))
        XCTAssertTrue(NSEvent.ModifierFlags(shortcut: .command).contains(.command))
    }
}
