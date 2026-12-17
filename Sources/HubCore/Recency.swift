import Foundation

/// Orders items by when they were last used. Items that were never used keep the
/// order they arrived in, so a list stays stable between refreshes instead of
/// reshuffling whenever the usage table changes.
public enum Recency {
    public static func ordered<T>(_ items: [T], id: (T) -> String, lastUsed: [String: Date]) -> [T] {
        guard !lastUsed.isEmpty else { return items }
        return items.enumerated().sorted { left, right in
            switch (lastUsed[id(left.element)], lastUsed[id(right.element)]) {
            case let (a?, b?): return a == b ? left.offset < right.offset : a > b
            case (_?, nil): return true
            case (nil, _?): return false
            default: return left.offset < right.offset
            }
        }.map(\.element)
    }
}
