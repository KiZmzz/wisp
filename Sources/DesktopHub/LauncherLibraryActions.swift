import AppKit
import UniformTypeIdentifiers
import SQLite3
import HubCore

struct ImportedLauncherLayout: Sendable {
    var items: [LauncherItem]
    var apps: [InstalledApp]
    var hidden: [String]
}

enum LaunchOSLayoutReader {
    /// A read-only SQLite connection includes committed WAL records. Never copy
    /// just the main file of a running Core Data store, or modify its metadata.
    static func read(_ url: URL, pageSize: Int = 35) throws -> ImportedLauncherLayout {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }; throw CocoaError(.fileReadNoPermission)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 150)
        var schema: OpaquePointer?
        var orderedRelationship = false
        if sqlite3_prepare_v2(db, "PRAGMA table_info(ZAPPENTITY)", -1, &schema, nil) == SQLITE_OK, let schema {
            while sqlite3_step(schema) == SQLITE_ROW {
                if let name = sqlite3_column_text(schema, 1), String(cString: name) == "Z_FOK_GROUP" { orderedRelationship = true }
            }
            sqlite3_finalize(schema)
        }
        let childOrder = orderedRelationship ? "COALESCE(a.Z_FOK_GROUP,a.ZORDER)" : "a.ZORDER"
        let sql = "SELECT g.Z_PK,g.ZISFOLDER,g.ZORDER,g.ZPAGE,g.ZNAME,a.ZBUNDLEID,a.ZNAME,a.ZURL,a.ZHIDDEN,a.ZORDER,a.ZALIAS FROM ZGROUPENTITY g LEFT JOIN ZAPPENTITY a ON a.ZGROUP=g.Z_PK ORDER BY g.ZPAGE,g.ZORDER,g.Z_PK,\(childOrder),a.Z_PK"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw CocoaError(.fileReadCorruptFile) }
        defer { sqlite3_finalize(statement) }
        func string(_ column: Int32) -> String { sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "" }
        struct Group { var folder: Bool; var order: Int; var page: Int; var name: String; var apps: [LauncherItem] }
        var groups: [Int: Group] = [:], groupIDs: [Int] = []
        var apps: [InstalledApp] = [], hidden: [String] = [], seen = Set<String>()
        var code = sqlite3_step(statement)
        while code == SQLITE_ROW {
            let key = Int(sqlite3_column_int64(statement, 0))
            if groups[key] == nil {
                guard groupIDs.count < 10000 else { throw CocoaError(.fileReadTooLarge) }
                groupIDs.append(key)
                groups[key] = Group(folder: sqlite3_column_int(statement, 1) != 0, order: Int(sqlite3_column_int(statement, 2)), page: Int(sqlite3_column_int(statement, 3)), name: string(4), apps: [])
            }
            let id = string(5), path = string(7)
            guard !id.isEmpty,
                  let url = URL(string: path), url.isFileURL, url.pathExtension.lowercased() == "app",
                  FileManager.default.fileExists(atPath: url.path), seen.insert(id).inserted else { code = sqlite3_step(statement); continue }
            let name = string(6)
            apps.append(InstalledApp(id: id, name: name.isEmpty ? url.deletingPathExtension().lastPathComponent : name, url: url))
            if sqlite3_column_int(statement, 8) != 0 { hidden.append(id) }
            var item = LauncherItem(appID: id)
            let alias = string(10)
            if !alias.isEmpty { item.title = alias }
            else if !name.isEmpty { item.title = name }
            groups[key]?.apps.append(item)
            guard apps.count <= 10000 else { throw CocoaError(.fileReadTooLarge) }
            code = sqlite3_step(statement)
        }
        guard code == SQLITE_DONE else { throw CocoaError(.fileReadCorruptFile) }
        guard !apps.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        var items: [LauncherItem] = []
        for key in groupIDs {
            guard let g = groups[key], !g.apps.isEmpty else { continue }
            // Keep LaunchOS's page/slot order, including intentionally empty slots.
            let slot = max(0, min(10_000, g.page * max(1, pageSize) + g.order % max(1, pageSize)))
            while items.count < slot { items.append(.emptySlot()) }
            if g.folder { items.append(LauncherItem(folder: g.name.isEmpty ? "Folder" : g.name, children: g.apps)) }
            else { items.append(contentsOf: g.apps) }
        }
        return ImportedLauncherLayout(items: items, apps: apps, hidden: hidden)
    }
}

@MainActor enum LauncherLibraryActions {
    static func snapshot(_ state: HubState) -> LauncherLayoutBackup {
        LauncherLayoutBackup(items: state.launcherItems, hiddenApps: state.preferences.hiddenApps, options: state.preferences.launcher)
    }
    /// Keep the current arrangement recoverable before any import or reorganization.
    static func checkpoint(_ state: HubState) throws {
        let root = state.directory.appendingPathComponent("Launcher Backups", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let name = String(Int(Date().timeIntervalSince1970 * 1000)) + "-" + UUID().uuidString.prefix(8) + ".json"
        try JSONEncoder().encode(snapshot(state)).write(to: root.appendingPathComponent(name), options: .atomic)
    }
    private static func present(_ panel: NSSavePanel, parent: NSWindow?, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        // Leave native menu tracking before attaching a sheet to the launcher.
        DispatchQueue.main.async {
            if let parent, parent.isVisible { panel.beginSheetModal(for: parent, completionHandler: completion) }
            else { panel.begin(completionHandler: completion) }
        }
    }
    static func export(_ state: HubState, parent: NSWindow? = nil) {
        let panel = NSSavePanel(); panel.allowedContentTypes = [.json]; panel.nameFieldStringValue = "Wisp-Launchpad.json"
        present(panel, parent: parent) { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try JSONEncoder().encode(snapshot(state)).write(to: url, options: .atomic)
                state.launcherDataNotice = state.text("已导出布局备份。", "Layout backup exported.")
            } catch { state.launcherDataNotice = error.localizedDescription }
        }
    }
    static func importBackup(_ state: HubState, parent: NSWindow? = nil) {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.json]; panel.allowsMultipleSelection = false
        present(panel, parent: parent) { response in
            guard response == .OK, let url = panel.url else { return }
            Task {
                do {
                    let value = try await Task.detached(priority: .userInitiated) {
                        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                        guard size <= 4 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
                        let backup = try JSONDecoder().decode(LauncherLayoutBackup.self, from: Data(contentsOf: url))
                        try backup.validate(); return backup
                    }.value
                    try checkpoint(state)
                    state.update { $0.launcher = value.options; $0.hiddenApps = value.hiddenApps }
                    state.saveLauncher(LauncherOrganizer.reconcile(value.items, available: state.launcherApps.map(\.id)))
                    state.launcherDataNotice = state.text("已导入布局备份，原布局已自动备份。", "Imported the backup. Your previous layout was backed up.")
                } catch { state.launcherDataNotice = error.localizedDescription }
            }
        }
    }
    static func importLaunchOS(_ state: HubState) {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/LaunchOS/LaunchOS.sqlite")
        Task {
            do {
                let imported = try await Task.detached(priority: .userInitiated) { try LaunchOSLayoutReader.read(url) }.value
                try checkpoint(state)
                state.registerApps(imported.apps)
                state.update { $0.hiddenApps = imported.hidden; $0.launcher.sort = .custom; $0.launcher.columns = 7; $0.launcher.rows = 5 }
                let available = (state.apps + imported.apps).map(\.id)
                state.saveLauncher(LauncherOrganizer.reconcile(imported.items, available: available))
                state.launcherDataNotice = state.text("已导入 LaunchOS 的排列与文件夹，原布局已自动备份。", "Imported LaunchOS order and folders. Your previous layout was backed up.")
            } catch { state.launcherDataNotice = state.text("无法读取 LaunchOS 布局：", "Could not read the LaunchOS layout: ") + error.localizedDescription }
        }
    }
    static func importSystem(_ state: HubState) {
        guard let url = SystemLaunchpadLayoutReader.databaseURL() else { return }
        let apps = state.launcherApps
        Task {
            do {
                let items = try await Task.detached(priority: .userInitiated) { try SystemLaunchpadLayoutReader.read(url, apps: apps) }.value
                try checkpoint(state)
                state.update { $0.launcher.sort = .custom; $0.launcher.columns = 7; $0.launcher.rows = 5 }
                state.saveLauncher(items)
                state.launcherDataNotice = state.text("已导入系统启动台排列，原布局已自动备份。", "Imported the system Launchpad layout. Your previous layout was backed up.")
            } catch { state.launcherDataNotice = state.text("无法读取系统启动台数据：", "Could not read system Launchpad data: ") + error.localizedDescription }
        }
    }
    static func addSource(coordinator: HubCoordinator) {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = true
        panel.begin { response in
            guard response == .OK else { return }
            coordinator.state.update { p in
                for url in panel.urls where !p.launcher.sourceFolders.contains(url.path) { p.launcher.sourceFolders.append(url.path) }
            }
            coordinator.catalog.refresh()
        }
    }
}
