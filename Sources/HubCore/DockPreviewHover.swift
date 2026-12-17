import Foundation

/// One owner for the whole bar. Independent per-icon timers otherwise allow a
/// slow window query for A to reopen A after the pointer has already reached B.
public struct DockPreviewHover: Sendable {
    public private(set) var iconID: String?
    public private(set) var previewID: String?
    private var revision: UInt64 = 0
    public init() {}
    @discardableResult public mutating func enter(_ id: String) -> UInt64 {
        revision &+= 1; iconID = id; previewID = nil
        return revision
    }
    public mutating func leave(_ id: String) {
        guard iconID == id else { return }
        revision &+= 1; iconID = nil
    }
    public func accepts(_ ticket: UInt64, id: String) -> Bool { revision == ticket && iconID == id }
    public mutating func preview(_ id: String, inside: Bool) {
        if inside { previewID = id }
        else if previewID == id { previewID = nil }
    }
    public mutating func presentationChanged() { previewID = nil }
    public func mayDismiss(_ id: String) -> Bool { iconID != id && previewID != id }
    public mutating func reset() { revision &+= 1; iconID = nil; previewID = nil }
}
