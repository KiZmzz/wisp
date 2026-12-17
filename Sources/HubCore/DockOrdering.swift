import Foundation

/// Ordering for the pinned apps in the app bar.
public enum DockOrdering {
    /// Moves `id` in front of `target`, or to the end when `target` is nil.
    /// Dragging an app that is already pinned therefore moves it rather than
    /// adding a second copy.
    public static func inserting(_ id: String, before target: String?, into ids: [String], after: Bool = false) -> [String] {
        // Dropping an icon onto itself must not move it to the end.
        if let target, target == id { return ids }
        var result = ids.filter { $0 != id }
        guard let target, let index = result.firstIndex(of: target) else {
            result.append(id); return result
        }
        result.insert(id, at: index + (after ? 1 : 0))
        return result
    }
}
