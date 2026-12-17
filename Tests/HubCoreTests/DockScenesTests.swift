import XCTest
@testable import HubCore

final class DockScenesTests: XCTestCase {
    func testSceneSwitchSavesEditsAndKeepsOtherPreferences() throws {
        var p = HubPreferences()
        p.dockItems = [DockItem(app: "a"), DockItem(stack: "/tmp")]
        p.hidesSystemDock = true
        p.createDockScene(name: " 开发 ", originalName: "默认")
        let first = p.dockScenes[0].id, second = p.dockScenes[1].id
        p.dockItems = [DockItem(app: "b"), DockItem(spacer: .small)]
        p.dockAppOrder = ["b", "running"]
        p.selectDockScene(first)
        XCTAssertEqual(p.pinnedApps, ["a"])
        XCTAssertTrue(p.hidesSystemDock)
        p.selectDockScene(second)
        XCTAssertEqual(p.pinnedApps, ["b"])
        XCTAssertEqual(p.dockAppOrder, ["b", "running"])
        XCTAssertEqual(p.dockScenes[1].name, "开发")
        let decoded = try JSONDecoder().decode(HubPreferences.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(decoded.dockScenes, p.dockScenes)
        XCTAssertEqual(decoded.activeDockSceneID, second)
    }
    func testEmptyArrangementSurvivesRelaunchAndSceneSwitch() throws {
        var p = HubPreferences()
        p.createDockScene(name: "空白", originalName: "默认")
        let empty = try XCTUnwrap(p.activeDockSceneID)
        p.dockItems = []
        p = try JSONDecoder().decode(HubPreferences.self, from: JSONEncoder().encode(p))
        XCTAssertTrue(p.dockItems.isEmpty)
        p.selectDockScene(p.dockScenes[0].id)
        p.selectDockScene(empty)
        XCTAssertTrue(p.dockItems.isEmpty)
    }
    func testRemovingActiveSceneLoadsSurvivorAndCannotRemoveLast() {
        var p = HubPreferences()
        p.createDockScene(name: "娱乐", originalName: "默认")
        let original = p.dockScenes[0]
        p.dockItems = [DockItem(app: "temporary")]
        p.removeDockScene(p.dockScenes[1].id)
        XCTAssertEqual(p.dockItems, original.items)
        XCTAssertEqual(p.activeDockSceneID, original.id)
        p.removeDockScene(original.id)
        XCTAssertEqual(p.dockScenes.count, 1)
    }
    func testInvalidSceneInputsDoNotReplaceCurrentLayout() {
        var p = HubPreferences()
        let original = p.dockItems
        p.createDockScene(name: "  ", originalName: "默认")
        p.selectDockScene(UUID())
        XCTAssertTrue(p.dockScenes.isEmpty)
        XCTAssertEqual(p.dockItems, original)
    }
    func testAppearancePresetKeepsContentsAndSystemDockPreference() {
        var p = HubPreferences()
        let original = p.dockItems
        p.hidesSystemDock = true
        p.applyDockAppearance(.compact)
        XCTAssertEqual(p.dockItems, original)
        XCTAssertTrue(p.hidesSystemDock)
        XCTAssertEqual(p.dockIconSize, 40)
        XCTAssertEqual(p.dockSpacing, 2)
        XCTAssertFalse(p.dockReflections)
    }
    func testSmartClickAndPermissionFallback() {
        XCTAssertEqual(DockClickDecision.decide(mode: "smart", running: true, active: true, windowCount: 2, accessibility: true), .showAll)
        XCTAssertEqual(DockClickDecision.decide(mode: "smart", running: true, active: false, windowCount: 2, accessibility: true), .showAll)
        XCTAssertEqual(DockClickDecision.decide(mode: "smart", running: true, active: true, windowCount: 1, accessibility: true), .minimize)
        XCTAssertEqual(DockClickDecision.decide(mode: "smart", running: true, active: false, windowCount: 1, accessibility: true), .focus)
        XCTAssertEqual(DockClickDecision.decide(mode: "smart", running: true, active: true, windowCount: 3, accessibility: false), .showAll)
        XCTAssertEqual(DockClickDecision.decide(mode: "smart", running: true, active: false, windowCount: 0, accessibility: false), .showAll)
        XCTAssertEqual(DockClickDecision.decide(mode: "smart", running: true, active: true, windowCount: 0, accessibility: true), .showAll)
        XCTAssertEqual(DockClickDecision.decide(mode: "smart", running: true, active: false, windowCount: 0, accessibility: true), .showAll)
        XCTAssertEqual(DockClickDecision.decide(mode: "toggle", running: true, active: true, windowCount: 2, accessibility: true), .hide)
        XCTAssertEqual(DockClickDecision.decide(mode: "toggle", running: true, active: false, windowCount: 2, accessibility: true), .open)
        XCTAssertEqual(DockClickDecision.decide(mode: "activate", running: true, active: true, windowCount: 1, accessibility: true), .open)
        XCTAssertEqual(DockClickDecision.decide(mode: "smart", running: false, active: false, windowCount: 3, accessibility: true), .open)
    }
    func testBrowserMemoryWarningDoesNotPreventUniqueCaptureMatch() {
        let frame = CGRect(x: 20, y: 30, width: 800, height: 600)
        let observation = WindowIdentityObservation(id: 4, pid: 20, title: "Home - Microsoft Edge", frame: frame)
        let title = "Home - 内存使用量高 - 1.0 GB - Microsoft Edge"
        XCTAssertEqual(WindowIdentityMatcher.match(pid: 20, title: title, frame: frame, observations: [observation]), 4)
        XCTAssertNil(WindowIdentityMatcher.match(pid: 20, title: title, frame: frame, observations: [observation, .init(id: 5, pid: 20, title: observation.title, frame: frame)]))
    }
}
