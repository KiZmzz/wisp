import XCTest
@testable import HubCore

final class DockPreviewHoverTests: XCTestCase {
    func testOldQueryCannotReopenPreviewAfterMovingToAnotherIcon() {
        var hover = DockPreviewHover()
        let old = hover.enter("wps")
        let current = hover.enter("chat")
        XCTAssertFalse(hover.accepts(old, id: "wps"))
        XCTAssertTrue(hover.accepts(current, id: "chat"))
        hover.leave("wps") // A delayed exit must not clear the new owner.
        XCTAssertTrue(hover.accepts(current, id: "chat"))
    }
    func testLeavingAndReturningInvalidatesEarlierQueryForSameApp() {
        var hover = DockPreviewHover()
        let old = hover.enter("app")
        hover.leave("app")
        let latest = hover.enter("app")
        XCTAssertFalse(hover.accepts(old, id: "app"))
        XCTAssertTrue(hover.accepts(latest, id: "app"))
    }
    func testCrossingIntoPreviewKeepsItOpenButSwitchingIconsDoesNot() {
        var hover = DockPreviewHover()
        hover.enter("wps"); hover.leave("wps")
        hover.preview("wps", inside: true)
        XCTAssertFalse(hover.mayDismiss("wps"))
        hover.enter("chat")
        XCTAssertTrue(hover.mayDismiss("wps"))
        hover.preview("wps", inside: false)
        XCTAssertEqual(hover.iconID, "chat")
    }
    func testClosingPopoverCannotLeaveItsHoverFlagStuck() {
        var hover = DockPreviewHover()
        hover.preview("wps", inside: true)
        hover.presentationChanged()
        XCTAssertTrue(hover.mayDismiss("wps"))
        let pending = hover.enter("wps")
        hover.reset()
        XCTAssertFalse(hover.accepts(pending, id: "wps"))
    }
    func testNewPreferencesUseShortDelayButPreserveCustomValue() throws {
        XCTAssertEqual(HubPreferences().dockPreviewDelay, 0.12)
        let p = try JSONDecoder().decode(HubPreferences.self, from: Data("{\"dockPreviewDelay\":0.8}".utf8))
        XCTAssertEqual(p.dockPreviewDelay, 0.8)
    }
}
