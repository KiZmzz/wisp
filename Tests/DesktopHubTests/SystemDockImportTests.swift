import XCTest
import HubCore
@testable import DesktopHub

private final class MirrorScript: @unchecked Sendable {
    var items: [DockItem]
    init(items: [DockItem]) { self.items = items }
    var result: SystemDockImportResult { SystemDockImportResult(items: items, apps: [], skipped: 0) }
}

/// The first reads throw, which is what a Dock restart looks like to the follower.
private final class FlakyDockReader: @unchecked Sendable {
    var failures: Int
    let script: MirrorScript
    init(failures: Int, script: MirrorScript) { self.failures = failures; self.script = script }
    func read() throws -> SystemDockImportResult {
        if failures > 0 { failures -= 1; throw SystemDockImportReader.ImportError.empty }
        return script.result
    }
}

@MainActor final class SystemDockImportTests: XCTestCase {
    func testManualImportPreservesCurrentSceneAndRegistersUnscannedApps() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = HubState(directory: root)
        let old = [DockItem(app: "old")]
        state.update { $0.dockItems = old; $0.dockItemOrder = old.map(\.id) }
        let app = InstalledApp(id: "new", name: "New", url: URL(fileURLWithPath: "/tmp/Imported.app"))
        let imported = [DockItem(app: "new"), DockItem(stack: "/tmp")]
        let service = SystemDockImportController(state: state, reader: { SystemDockImportResult(items: imported, apps: [app], skipped: 0) })
        await service.importLayout()?.value
        XCTAssertEqual(state.preferences.dockItems, imported)
        XCTAssertEqual(state.preferences.dockItemOrder, imported.map(\.id))
        XCTAssertEqual(state.appIndex["new"], app)
        XCTAssertEqual(state.preferences.dockScenes.count, 2)
        XCTAssertFalse(state.systemDockImportBusy)
        state.update { $0.selectDockScene($0.dockScenes[0].id) }
        XCTAssertEqual(state.preferences.dockItems, old)
        XCTAssertTrue(state.preferences.dockInitialLayoutResolved)
    }
    func testUpgradeDoesNotSilentlyReplaceCustomArrangement() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = HubState(directory: root)
        state.update { $0.dockItems = [DockItem(app: "custom")] }
        let service = SystemDockImportController(state: state, reader: { XCTFail("Must not read system Dock for a custom layout"); throw SystemDockImportReader.ImportError.empty })
        service.initializeIfNeeded()
        XCTAssertEqual(state.preferences.pinnedApps, ["custom"])
        XCTAssertTrue(state.preferences.dockInitialLayoutResolved)
        XCTAssertFalse(state.systemDockImportBusy)
    }
    func testReadFailureKeepsLayoutAndScenes() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = HubState(directory: root)
        let original = state.preferences
        let service = SystemDockImportController(state: state, reader: { throw SystemDockImportReader.ImportError.empty })
        await service.importLayout()?.value
        XCTAssertEqual(state.preferences, original)
        XCTAssertNotNil(state.systemDockImportMessage)
        XCTAssertFalse(state.systemDockImportBusy)
    }
    func testMirrorCopiesTheSystemDockAndKeepsTheOldRowAsOneScene() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = HubState(directory: root)
        let custom = [DockItem(app: "custom")]
        state.update { $0.dockItems = custom; $0.dockItemOrder = custom.map(\.id); $0.dockMirrorsSystemDock = true }
        let script = MirrorScript(items: [DockItem(app: "system"), DockItem(spacer: .small)])
        let service = SystemDockImportController(state: state, reader: { script.result })
        await service.applyMirror()
        XCTAssertEqual(state.preferences.pinnedApps, ["system"])
        XCTAssertEqual(state.preferences.dockScenes.map(\.items), [custom])
        XCTAssertNil(state.preferences.activeDockSceneID)
        XCTAssertTrue(state.preferences.dockMirrorBaselineSaved)
        let spacerID = state.preferences.dockItems.first { $0.kind == .spacer }?.id
        script.items = [DockItem(app: "system"), DockItem(app: "extra"), DockItem(spacer: .small)]
        await service.applyMirror()
        XCTAssertEqual(state.preferences.pinnedApps, ["system", "extra"])
        XCTAssertEqual(state.preferences.dockScenes.count, 1)
        XCTAssertEqual(state.preferences.dockItems.first { $0.kind == .spacer }?.id, spacerID)
    }
    func testMirrorRetriesWhenTheFirstReadFails() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = HubState(directory: root)
        let custom = [DockItem(app: "custom")]
        state.update { $0.dockItems = custom; $0.dockItemOrder = custom.map(\.id); $0.dockMirrorsSystemDock = true }
        let script = MirrorScript(items: [DockItem(app: "system"), DockItem(stack: "/Downloads")])
        let reader = FlakyDockReader(failures: 1, script: script)
        let service = SystemDockImportController(state: state, reader: { try reader.read() })
        service.startMirroring()
        try? await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(state.preferences.pinnedApps, ["system"])
        XCTAssertEqual(DockLayout.stackPaths(state.preferences.dockItems), ["/Downloads"])
        XCTAssertTrue(state.preferences.dockMirrorBaselineSaved)
        XCTAssertNil(state.preferences.activeDockSceneID)
        service.stop()
    }
    func testMirrorStaysOffWhenFollowingIsDisabled() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = HubState(directory: root)
        state.update { $0.dockItems = [DockItem(app: "custom")]; $0.dockMirrorsSystemDock = false }
        let service = SystemDockImportController(state: state, reader: { XCTFail("Must not read while following is off"); throw SystemDockImportReader.ImportError.empty })
        await service.applyMirror()
        XCTAssertEqual(state.preferences.pinnedApps, ["custom"])
        XCTAssertTrue(state.preferences.dockScenes.isEmpty)
    }
    func testFirstUseImportsOnceWithoutCreatingExtraScenes() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = HubState(directory: root)
        let imported = [DockItem(app: "imported")]
        let service = SystemDockImportController(state: state, reader: { SystemDockImportResult(items: imported, apps: [], skipped: 0) })
        service.initializeIfNeeded()
        await service.importLayout(asNewScene: false)?.value
        XCTAssertEqual(state.preferences.dockItems, imported)
        XCTAssertTrue(state.preferences.dockScenes.isEmpty)
        service.initializeIfNeeded()
        XCTAssertFalse(state.systemDockImportBusy)
    }
}
