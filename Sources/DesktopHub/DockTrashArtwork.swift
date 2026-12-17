import AppKit
import HubCore

/// Use AppKit's multi-resolution, appearance-aware icons instead of a private
/// Dock resource path. Resolve once, not during each lens animation frame.
@MainActor enum DockTrashArtwork {
    private static let empty = NSImage(named: NSImage.trashEmptyName)
        ?? NSImage(systemSymbolName: "trash", accessibilityDescription: nil)!
    private static let full = NSImage(named: NSImage.trashFullName)
        ?? NSImage(systemSymbolName: "trash.fill", accessibilityDescription: nil)!

    static func image(for state: TrashState) -> NSImage {
        // Unknown contents still use a recognizable native bin. The tooltip
        // describes the missing access; the data model stays .unreadable.
        state == .full ? full : empty
    }
}
