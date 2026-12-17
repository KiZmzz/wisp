import AppKit
import ApplicationServices
import HubCore

/// Windows-style edge snapping for the layout module.
///
/// It installs **passive** observers only: a global monitor cannot modify or
/// swallow an event, so the worst a bug here can do is fail to snap. Nothing is
/// registered as an event tap, and no AX call happens until the pointer actually
/// reaches a screen edge during a drag.
@MainActor
final class SnapService {
    private let state: HubState
    private let windows: WindowService
    private var monitors: [Any] = []
    private var overlay: NSPanel?
    /// The window being dragged, captured once per gesture.
    private var candidate: (element: AXUIElement, id: String, pid: pid_t, frame: CGRect)?
    private var placement: WindowPlacement?
    private var running = false
    init(state: HubState, windows: WindowService) { self.state = state; self.windows = windows }

    func configure(_ p: HubPreferences) {
        if p.enabled.contains(.layout) && p.snapOnDrag && Permissions.accessibility { start() } else { stop() }
    }
    func start() {
        guard !running else { return }
        running = true
        let down = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.beginGesture() }
        }
        let dragged = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged]) { [weak self] event in
            Task { @MainActor in self?.updateGesture(event) }
        }
        let up = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] event in
            Task { @MainActor in self?.endGesture(event) }
        }
        monitors = [down, dragged, up].compactMap { $0 }
    }
    func stop() {
        running = false
        monitors.forEach { NSEvent.removeMonitor($0) }; monitors = []
        hidePreview(); candidate = nil; placement = nil
    }

    // MARK: - Gesture

    private func beginGesture() {
        candidate = nil; placement = nil
    }
    private func updateGesture(_ event: NSEvent) {
        // Checking the permission here as well as in `configure` matters: asking
        // for it mid-drag would otherwise pop the settings window on every drag.
        guard running, state.enabled(.layout), state.preferences.snapOnDrag, Permissions.accessibility else { return }
        let cursor = NSEvent.mouseLocation
        // A drag gesture that never moved is a click; nothing to do until the
        // pointer reaches an edge, which also keeps AX traffic near zero.
        let frames = NSScreen.screens.map(\.visibleFrame)
        guard let screen = SnapGeometry.screen(for: cursor, among: frames),
              let wanted = SnapGeometry.placement(cursor: cursor, in: screen) else {
            placement = nil; hidePreview(); return
        }
        if candidate == nil {
            guard let front = windows.frontWindow() else { return }
            let primary = NSScreen.screens.first?.frame.height ?? 0
            let appKit = ScreenCoordinates.flip(front.quartz, primaryHeight: primary)
            // Only a window the pointer is actually sitting in can be the one
            // being dragged.
            guard appKit.contains(cursor) else { return }
            candidate = (front.element, front.id, front.pid, front.quartz)
        }
        guard let candidate else { return }
        if state.preferences.snapRequiresOption, !event.modifierFlags.contains(.option) {
            placement = nil; hidePreview(); return
        }
        placement = wanted
        showPreview(wanted, in: screen, current: ScreenCoordinates.flip(candidate.frame, primaryHeight: NSScreen.screens.first?.frame.height ?? 0))
    }
    private func endGesture(_ event: NSEvent) {
        defer { candidate = nil; placement = nil; hidePreview() }
        guard let candidate, let placement else { return }
        if state.preferences.snapRequiresOption, !event.modifierFlags.contains(.option) { return }
        // Dragging a file or a selection to the screen edge must not tile a
        // window: only a window that actually moved counts as a window drag.
        guard let moved = axFrame(candidate.element), moved != candidate.frame else { return }
        windows.apply(placement, element: candidate.element, id: candidate.id, pid: candidate.pid, quartz: moved)
    }

    // MARK: - Preview

    private func showPreview(_ placement: WindowPlacement, in screen: CGRect, current: CGRect) {
        let rect = placement.rect(in: screen, current: current, gap: state.preferences.layoutGap)
        if overlay == nil {
            let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
            panel.ignoresMouseEvents = true; panel.isReleasedWhenClosed = false
            let view = NSView(); view.wantsLayer = true
            view.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.20).cgColor
            view.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.85).cgColor
            view.layer?.borderWidth = 2
            view.layer?.cornerRadius = 12
            view.layer?.masksToBounds = true
            panel.contentView = view
            overlay = panel
        }
        overlay?.setFrame(rect, display: true)
        overlay?.orderFrontRegardless()
    }
    private func hidePreview() { overlay?.orderOut(nil) }
}
