import Foundation

/// One entry on the shelf. A shelf holds *references* to files, not copies, so
/// dragging a 4 GB folder onto it costs nothing.
public struct ShelfItem: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let path: String
    public var name: String
    public var addedAt: Date
    public init(id: String = UUID().uuidString, path: String, name: String? = nil, addedAt: Date = Date()) {
        self.id = id; self.path = path
        self.name = name ?? (path as NSString).lastPathComponent
        self.addedAt = addedAt
    }
    public var url: URL { URL(fileURLWithPath: path) }
}

/// Pure list operations for the shelf, kept out of the UI so they can be tested.
public enum ShelfStore {
    /// Beyond this the shelf stops being a shelf and becomes a file manager.
    public static let limit = 60

    /// Adds paths newest first. Re-adding an existing path moves it to the front
    /// instead of duplicating it, which is what dragging the same file twice
    /// should do.
    public static func adding(_ paths: [String], to items: [ShelfItem]) -> [ShelfItem] {
        var result = items
        for path in paths where !path.isEmpty {
            result.removeAll { $0.path == path }
            result.insert(ShelfItem(path: path), at: 0)
        }
        return Array(result.prefix(limit))
    }

    public static func removing(_ ids: Set<String>, from items: [ShelfItem]) -> [ShelfItem] {
        items.filter { !ids.contains($0.id) }
    }

    /// Drops paths that are no longer readable, so a shelf does not silently
    /// accumulate dead entries.
    public static func pruning(_ items: [ShelfItem], exists: (String) -> Bool) -> [ShelfItem] {
        items.filter { exists($0.path) }
    }

    /// Moves an item in front of `target`, or to the end when `target` is nil.
    public static func moving(_ id: String, before target: String?, in items: [ShelfItem]) -> [ShelfItem] {
        guard id != target, let index = items.firstIndex(where: { $0.id == id }) else { return items }
        var result = items
        let moved = result.remove(at: index)
        guard let target, let destination = result.firstIndex(where: { $0.id == target }) else {
            result.append(moved); return result
        }
        result.insert(moved, at: destination)
        return result
    }
}
