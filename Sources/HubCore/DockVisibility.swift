import Foundation

/// Immediate reveal, delayed hide. Repeated pointer events must not postpone the deadline.
public struct DockVisibility: Sendable {
    public private(set) var visible: Bool
    public private(set) var hideAt: TimeInterval?
    public init(visible: Bool = false) { self.visible = visible }
    public mutating func update(reveal: Bool, now: TimeInterval, delay: TimeInterval = 0.25) {
        if reveal { visible = true; hideAt = nil }
        else if visible {
            if hideAt == nil { hideAt = now + delay }
            if let deadline = hideAt, now >= deadline { visible = false; hideAt = nil }
        }
    }
}
