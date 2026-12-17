import AppKit

@MainActor enum LauncherWindowPresentation {
    static func apply(to window: NSWindow, windowed: Bool) {
        let style: NSWindow.StyleMask = windowed ? [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView] : [.borderless]
        if window.styleMask != style { window.styleMask = style }
        if let panel = window as? KeyPanel {
            // Full-screen reveal avoids main-window/Space IPC. A regular window
            // must participate in normal focus, menus and keyboard navigation.
            panel.participatesAsMainWindow = windowed
            panel.hidesOnDeactivate = !windowed
        }
        let behavior: NSWindow.CollectionBehavior = windowed ? [.moveToActiveSpace] : [.canJoinAllSpaces, .fullScreenAuxiliary]
        if window.collectionBehavior != behavior { window.collectionBehavior = behavior }
        window.hasShadow = windowed
    }
}
