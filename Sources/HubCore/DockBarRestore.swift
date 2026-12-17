import Foundation

/// The persisted bar configuration an acceptance run may temporarily edit.
public struct DockBarSnapshot: Equatable, Sendable {
    public var items: [DockItem]
    public var itemOrder: [String]
    public var appOrder: [String]

    public init(items: [DockItem], itemOrder: [String], appOrder: [String]) {
        self.items = items
        self.itemOrder = itemOrder
        self.appOrder = appOrder
    }
}

public enum DockBarSnapshotField: String, Sendable, CaseIterable {
    case items
    case itemOrder
    case appOrder
}

/// Decides whether a test may restore a bar snapshot.
///
/// The bar has three related persisted fields. Comparing only the visible item list lets a
/// user edit to `dockItemOrder` or `dockAppOrder` be overwritten, and treating every item
/// missing from the baseline as "ours" also removes items the user added during the run.
/// The run therefore records the exact state it produced (`applied`) and restores only when
/// all three fields still match it.
public enum DockBarRestoreGuard {
    public static func changedFields(current: DockBarSnapshot, applied: DockBarSnapshot) -> [DockBarSnapshotField] {
        var changed: [DockBarSnapshotField] = []
        if current.items != applied.items { changed.append(.items) }
        if current.itemOrder != applied.itemOrder { changed.append(.itemOrder) }
        if current.appOrder != applied.appOrder { changed.append(.appOrder) }
        return changed
    }

    public static func canRestore(current: DockBarSnapshot, applied: DockBarSnapshot) -> Bool {
        changedFields(current: current, applied: applied).isEmpty
    }
}
