import XCTest
@testable import HubCore

final class SystemDockLayoutTests: XCTestCase {
    private func tile(_ type: String, _ url: String, _ name: String = "App") -> [String: Any] {
        ["tile-type": type, "tile-data": ["file-label": name, "file-data": ["_CFURLString": url, "_CFURLStringType": 15]]]
    }
    func testKeepsAppsFoldersAndGapsInSystemOrder() throws {
        let root: [String: Any] = [
            "persistent-apps": [tile("file-tile", "file:///Applications/First.app/"), ["tile-type": "small-spacer-tile"], tile("file-tile", "file:///Applications/Second%20App.app/")],
            "persistent-others": [tile("directory-tile", "file:///Users/test/Downloads/", "Downloads")],
            "recent-apps": [tile("file-tile", "file:///Applications/Recent.app/")]
        ]
        let result = try SystemDockLayout.decode(root)
        XCTAssertEqual(result.tiles.map(\.kind), [.app, .spacer(.small), .app, .folder])
        XCTAssertEqual(result.tiles[2].url?.path, "/Applications/Second App.app")
        XCTAssertEqual(result.tiles[3].label, "Downloads")
        XCTAssertEqual(result.skipped, 0)
    }
    func testDecodesUnicodeAndAbsolutePathWithoutDoublePercentDecoding() throws {
        let result = try SystemDockLayout.decode(["persistent-apps": [tile("file-tile", "/Applications/企业微信.app"), tile("file-tile", "file:///Applications/Percent%2520.app")]])
        XCTAssertEqual(result.tiles.map { $0.url!.path }, ["/Applications/企业微信.app", "/Applications/Percent%20.app"])
    }
    func testSkipsUnsupportedFilesURLsAndMalformedTilesWithoutLosingValidApps() throws {
        let result = try SystemDockLayout.decode(["persistent-apps": [
            tile("file-tile", "file:///tmp/document.txt"), tile("url-tile", "https://example.com"),
            tile("file-tile", "https://example.com/app.app"), tile("file-tile", "file://server/share/app.app"),
            ["tile-type": "file-tile"], tile("file-tile", "file:///Applications/Valid.app")
        ]])
        XCTAssertEqual(result.skipped, 5)
        XCTAssertEqual(result.tiles.count, 1)
    }
    func testDuplicatePathsAreDeduplicatedButDistinctSpacersRemain() throws {
        let result = try SystemDockLayout.decode(["persistent-apps": [tile("file-tile", "file:///Applications/A.app/"), tile("file-tile", "file:///Applications/A.app"), ["tile-type": "spacer-tile"], ["tile-type": "spacer-tile"]]])
        XCTAssertEqual(result.tiles.count, 3)
    }
    func testMissingAndInvalidSectionsFailWithoutInventingAnArrangement() {
        XCTAssertThrowsError(try SystemDockLayout.decode([:]))
        XCTAssertThrowsError(try SystemDockLayout.decode(["persistent-apps": "invalid"]))
        XCTAssertNoThrow(try SystemDockLayout.decode(["persistent-apps": []]))
    }
    func testARereadKeepsSpacerIdentityWhenTheSystemDockDidNotChange() {
        let kept = DockItem(spacer: .flex)
        let incoming = [DockItem(app: "a"), DockItem(spacer: .flex), DockItem(stack: "/Downloads")]
        let reconciled = DockLayout.reconcilingSpacers(incoming, keeping: [DockItem(app: "a"), kept, DockItem(stack: "/Downloads")])
        XCTAssertEqual(reconciled.map(\.id), ["app:a", kept.id, "stack:/Downloads"])
        XCTAssertEqual(DockLayout.signature(incoming), DockLayout.signature(reconciled))
        XCTAssertNotEqual(incoming.map(\.id), reconciled.map(\.id))
    }
    func testNewRunningAppsAppearBeforeFoldersWithoutBecomingPinned() {
        let items = [DockItem(app: "fixed"), DockItem(stack: "/Downloads")]
        let result = DockLayout.presented(items, appIDs: ["fixed", "running"], order: items.map(\.id))
        XCTAssertEqual(result.map(\.id), ["app:fixed", "app:running", "stack:/Downloads"])
        XCTAssertEqual(items.count, 2)
    }
    func testManuallyPositionedRunningAppStaysInPlaceWhenAnotherAppStarts() {
        let items = [DockItem(app: "fixed"), DockItem(stack: "/Downloads")]
        let result = DockLayout.presented(items, appIDs: ["fixed", "running", "new"], order: ["app:running", "app:fixed", "stack:/Downloads"])
        XCTAssertEqual(result.map(\.id), ["app:running", "app:fixed", "app:new", "stack:/Downloads"])
    }
    func testInitializationFlagRoundTripsAndOldPreferencesRemainUnresolved() throws {
        XCTAssertFalse(try JSONDecoder().decode(HubPreferences.self, from: Data("{}".utf8)).dockInitialLayoutResolved)
        var p = HubPreferences(); p.dockInitialLayoutResolved = true
        XCTAssertTrue(try JSONDecoder().decode(HubPreferences.self, from: JSONEncoder().encode(p)).dockInitialLayoutResolved)
    }
}
