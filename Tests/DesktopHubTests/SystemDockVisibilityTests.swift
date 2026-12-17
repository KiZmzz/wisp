import XCTest
import HubCore
@testable import DesktopHub

final class SystemDockVisibilityTests: XCTestCase {
    func testHideIsIdempotentAndRestorePreservesMissingKeys() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var current = SystemDockSettings(autohide: nil, delay: nil)
        var reloads = 0
        let service = SystemDockVisibility(backupURL: root.appendingPathComponent("backup.json"), read: { current }, write: { current = $0 }, reload: { reloads += 1 })
        try service.setHidden(true); try service.setHidden(true)
        XCTAssertEqual(current, .hidden); XCTAssertEqual(reloads, 1)
        try service.setHidden(false); try service.setHidden(false)
        XCTAssertEqual(current, .init(autohide: nil, delay: nil)); XCTAssertEqual(reloads, 2)
    }
    func testCrashRecoveryUsesOriginalBackupAndKeepsExternalChanges() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let backup = root.appendingPathComponent("backup.json")
        var current = SystemDockSettings(autohide: false, delay: 0.35)
        let first = SystemDockVisibility(backupURL: backup, read: { current }, write: { current = $0 }, reload: {})
        try first.setHidden(true)
        let recovered = SystemDockVisibility(backupURL: backup, read: { current }, write: { current = $0 }, reload: {})
        try recovered.setHidden(true)
        current.autohide = false // Changed by the user, not owned by us anymore.
        try recovered.setHidden(false)
        XCTAssertEqual(current, .init(autohide: false, delay: 0.35))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
    }
    func testFailedReloadCanStillRestoreOnDisable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var current = SystemDockSettings(autohide: false, delay: nil)
        var fail = false
        let service = SystemDockVisibility(backupURL: root.appendingPathComponent("backup.json"), read: { current }, write: { current = $0 }, reload: { if fail { throw CocoaError(.fileWriteUnknown) } })
        try service.setHidden(false)
        fail = true
        XCTAssertThrowsError(try service.setHidden(true))
        fail = false
        try service.setHidden(false)
        XCTAssertEqual(current, .init(autohide: false, delay: nil))
    }
    func testOldPreferencesDefaultOffAndNewSettingRoundTrips() throws {
        var value = try JSONDecoder().decode(HubPreferences.self, from: Data("{}".utf8))
        XCTAssertFalse(value.hidesSystemDock)
        value.hidesSystemDock = true
        XCTAssertTrue(try JSONDecoder().decode(HubPreferences.self, from: JSONEncoder().encode(value)).hidesSystemDock)
    }
}
