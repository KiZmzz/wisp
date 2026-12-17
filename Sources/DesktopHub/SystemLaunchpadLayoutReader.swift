import Foundation
import SQLite3
import HubCore

enum SystemLaunchpadLayoutReader {
    static func databaseURL() -> URL? {
        let length = confstr(_CS_DARWIN_USER_DIR, nil, 0)
        guard length > 0, length < 16384 else { return nil }
        var bytes = [CChar](repeating: 0, count: length)
        confstr(_CS_DARWIN_USER_DIR, &bytes, length)
        return URL(fileURLWithPath: String(cString: bytes), isDirectory: true).appendingPathComponent("com.apple.dock.launchpad/db/db")
    }
    static func read(_ url: URL, apps: [InstalledApp], pageSize: Int = 35) throws -> [LauncherItem] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }; throw CocoaError(.fileReadNoPermission)
        }
        defer { sqlite3_close(db) }; sqlite3_busy_timeout(db, 150)
        let sql = "SELECT i.rowid,i.type,i.parent_id,i.ordering,g.title,a.bundleid FROM items i LEFT JOIN groups g ON g.item_id=i.rowid LEFT JOIN apps a ON a.item_id=i.rowid ORDER BY i.ordering,i.rowid"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw CocoaError(.fileReadCorruptFile) }
        defer { sqlite3_finalize(statement) }
        func string(_ i: Int32) -> String { sqlite3_column_text(statement, i).map { String(cString: $0) } ?? "" }
        struct Node { let id: Int64; let type: Int; let parent: Int64; let order: Int; let title: String; let bundle: String }
        var nodes: [Node] = []
        var code = sqlite3_step(statement)
        while code == SQLITE_ROW {
            nodes.append(Node(id: sqlite3_column_int64(statement, 0), type: Int(sqlite3_column_int(statement, 1)), parent: sqlite3_column_int64(statement, 2), order: Int(sqlite3_column_int(statement, 3)), title: string(4), bundle: string(5)))
            guard nodes.count < 20000 else { throw CocoaError(.fileReadTooLarge) }; code = sqlite3_step(statement)
        }
        guard code == SQLITE_DONE else { throw CocoaError(.fileReadCorruptFile) }
        let children = Dictionary(grouping: nodes, by: \.parent), available = Set(apps.map(\.id))
        func descendants(_ node: Node, seen: Set<Int64> = []) -> [LauncherItem] {
            guard !seen.contains(node.id), seen.count < 10 else { return [] }
            if node.type == 4 { return available.contains(node.bundle) ? [LauncherItem(appID: node.bundle)] : [] }
            let nested = (children[node.id] ?? []).flatMap { descendants($0, seen: seen.union([node.id])) }
            if node.type == 2, !nested.isEmpty { return [LauncherItem(folder: node.title.isEmpty ? "Folder" : node.title, children: nested.flatMap { $0.children ?? [$0] })] }
            return nested
        }
        // macOS can retain multiple roots. Pick the connected layout with the
        // most installed applications, rather than assuming a fixed row id.
        let roots = nodes.filter { $0.type == 1 }
        func appCount(_ node: Node) -> Int { descendants(node).flatMap { $0.children ?? [$0] }.count }
        guard let root = roots.max(by: { appCount($0) < appCount($1) }) else { throw CocoaError(.fileReadCorruptFile) }
        var result: [LauncherItem] = []
        for page in (children[root.id] ?? []).filter({ $0.type == 3 }) {
            let pageItems = children[page.id] ?? []
            guard !pageItems.flatMap({ descendants($0) }).isEmpty else { continue }
            let start = result.count
            for item in pageItems {
                let imported = descendants(item)
                guard !imported.isEmpty else { continue }
                while result.count < start + min(max(0, item.order), pageSize - 1) { result.append(.emptySlot()) }
                result += imported
            }
            while result.count % pageSize != 0 { result.append(.emptySlot()) }
        }
        while result.last?.isEmptySlot == true { result.removeLast() }
        guard !result.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        // Reconcile also removes duplicate records left by older system migrations.
        return LauncherOrganizer.reconcile(result, available: apps.map(\.id))
    }
}
