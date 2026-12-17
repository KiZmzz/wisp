import XCTest
import HubCore
@testable import DesktopHub

final class PerformanceStateTests: XCTestCase {
    func testPersistedApplicationIndexHasNamesAndPinyinBeforeScanning() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DesktopHubIndex-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = InstalledApp(id: "test.calculator", name: "计算器", url: root.appendingPathComponent("Calculator.app"))
        try JSONEncoder().encode([app]).write(to: root.appendingPathComponent("application-index.json"))
        await MainActor.run {
            let state = HubState(directory: root)
            XCTAssertEqual(state.appIndex[app.id]?.name, "计算器")
            XCTAssertTrue(state.apps.first?.matches("jisuanqi") == true)
            XCTAssertFalse(state.isScanning)
        }
    }
    func testRapidPreferenceChangesFlushOnlyLatestValue() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DesktopHubPrefs-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        await MainActor.run {
            let state = HubState(directory: root)
            for size in 32...64 { state.update { $0.dockIconSize = Double(size) } }
            state.flushPreferences()
        }
        let saved = try JSONDecoder().decode(HubPreferences.self, from: Data(contentsOf: root.appendingPathComponent("preferences.json")))
        XCTAssertEqual(saved.dockIconSize, 64)
    }
}
