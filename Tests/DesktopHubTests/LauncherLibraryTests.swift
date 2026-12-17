import XCTest
import SQLite3
import HubCore
@testable import DesktopHub

final class LauncherLibraryTests: XCTestCase {
    func testLaunchOSReadOnlyImportKeepsPagesFolderContentsAliasAndHiddenState() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["a", "b", "c"] { try FileManager.default.createDirectory(at: root.appendingPathComponent(name + ".app"), withIntermediateDirectories: true) }
        let url = root.appendingPathComponent("LaunchOS.sqlite")
        var db: OpaquePointer?; XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        let a = root.appendingPathComponent("a.app").absoluteString, b = root.appendingPathComponent("b.app").absoluteString, c = root.appendingPathComponent("c.app").absoluteString
        let sql = """
        CREATE TABLE ZGROUPENTITY(Z_PK INTEGER,ZISFOLDER INTEGER,ZORDER INTEGER,ZPAGE INTEGER,ZNAME TEXT);
        CREATE TABLE ZAPPENTITY(Z_PK INTEGER,ZGROUP INTEGER,ZBUNDLEID TEXT,ZNAME TEXT,ZURL TEXT,ZHIDDEN INTEGER,ZORDER INTEGER,ZALIAS TEXT);
        INSERT INTO ZGROUPENTITY VALUES(1,0,0,0,''),(2,1,1,0,'Tools'),(3,0,35,1,'');
        INSERT INTO ZAPPENTITY VALUES(1,1,'a','A','\(a)',0,0,'Alias'),(2,2,'b','B','\(b)',1,1,''),(3,2,'c','C','\(c)',0,0,''),(4,3,'missing','Gone','file:///does-not-exist.app',0,0,'');
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK); sqlite3_close(db)
        let before = try Data(contentsOf: url), imported = try LaunchOSLayoutReader.read(url)
        XCTAssertEqual(imported.items.count, 2); XCTAssertEqual(imported.items[0].appID, "a"); XCTAssertEqual(imported.items[0].title, "Alias")
        XCTAssertEqual(imported.items[1].title, "Tools"); XCTAssertEqual(imported.items[1].children?.compactMap(\.appID), ["c", "b"])
        XCTAssertEqual(imported.hidden, ["b"]); XCTAssertEqual(Set(imported.apps.map(\.id)), ["a", "b", "c"])
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "ALTER TABLE ZAPPENTITY ADD COLUMN Z_FOK_GROUP INTEGER; UPDATE ZAPPENTITY SET Z_FOK_GROUP=2048 WHERE ZBUNDLEID='b'; UPDATE ZAPPENTITY SET Z_FOK_GROUP=3072 WHERE ZBUNDLEID='c';", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let ordered = try LaunchOSLayoutReader.read(url)
        XCTAssertEqual(ordered.items[1].children?.compactMap(\.appID), ["b", "c"])
    }
    func testSystemLaunchpadImportChoosesConnectedRootAndKeepsNestedPageFolders() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("db")
        var db: OpaquePointer?; XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        let sql = """
        CREATE TABLE items(rowid INTEGER,type INTEGER,parent_id INTEGER,ordering INTEGER);
        CREATE TABLE groups(item_id INTEGER,title TEXT);
        CREATE TABLE apps(item_id INTEGER,bundleid TEXT);
        INSERT INTO items VALUES(1,1,0,0),(2,3,1,0),(3,4,2,0),(4,2,2,1),(5,3,4,0),(6,4,5,0),(7,4,5,1),(8,1,0,0),(9,3,8,0);
        INSERT INTO groups VALUES(4,'Tools');
        INSERT INTO apps VALUES(3,'a'),(6,'b'),(7,'removed');
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK); sqlite3_close(db)
        let apps = ["a", "b"].map { InstalledApp(id: $0, name: $0, url: root.appendingPathComponent($0 + ".app")) }
        let before = try Data(contentsOf: url), items = try SystemLaunchpadLayoutReader.read(url, apps: apps)
        XCTAssertEqual(items.count, 2); XCTAssertEqual(items[0].appID, "a"); XCTAssertEqual(items[1].title, "Tools"); XCTAssertEqual(items[1].children?.compactMap(\.appID), ["b"])
        XCTAssertEqual(try Data(contentsOf: url), before)
    }
    func testHotCornersRespectNegativeScreenOriginsAndDoNotTriggerAlongEdges() async {
        await MainActor.run {
            let screen = CGRect(x: -1920, y: -200, width: 1920, height: 1080)
            XCTAssertTrue(LauncherHotCorner.point(CGPoint(x: -1919, y: 879), isIn: "topLeft", screen: screen))
            XCTAssertTrue(LauncherHotCorner.point(CGPoint(x: -1, y: -199), isIn: "bottomRight", screen: screen))
            XCTAssertFalse(LauncherHotCorner.point(CGPoint(x: -1000, y: 879), isIn: "topLeft", screen: screen))
            XCTAssertFalse(LauncherHotCorner.point(CGPoint(x: -1919, y: 700), isIn: "topLeft", screen: screen))
        }
    }
    func testQueuedLauncherPersistenceFlushesLatestOrderAndKeepsAliases() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try await MainActor.run {
            let state = HubState(directory: root)
            state.saveLauncher([LauncherItem(appID: "old")])
            var app = LauncherItem(appID: "new"); app.title = "Alias"
            state.saveLauncher([app]); state.flushPreferences()
            let disk = try JSONDecoder().decode([LauncherItem].self, from: Data(contentsOf: root.appendingPathComponent("launchpad.json")))
            XCTAssertEqual(disk, [app])
            try LauncherLibraryActions.checkpoint(state)
            let files = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("Launcher Backups"), includingPropertiesForKeys: nil)
            XCTAssertEqual(files.count, 1)
            let backup = try JSONDecoder().decode(LauncherLayoutBackup.self, from: Data(contentsOf: files[0]))
            XCTAssertEqual(backup.items, [app])
        }
    }
    func testWindowedLauncherParticipatesInMainWindowFocusButFullScreenDoesNot() async {
        await MainActor.run {
            _ = NSApplication.shared
            let panel = KeyPanel(contentRect: .init(x: 0, y: 0, width: 900, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            LauncherWindowPresentation.apply(to: panel, windowed: true)
            XCTAssertTrue(panel.canBecomeKey); XCTAssertTrue(panel.canBecomeMain)
            XCTAssertTrue(panel.styleMask.contains(.miniaturizable)); XCTAssertTrue(panel.styleMask.contains(.resizable)); XCTAssertFalse(panel.hidesOnDeactivate)
            LauncherWindowPresentation.apply(to: panel, windowed: false)
            XCTAssertFalse(panel.canBecomeMain); XCTAssertEqual(panel.styleMask, .borderless); XCTAssertTrue(panel.hidesOnDeactivate)
            panel.close()
        }
    }
}
