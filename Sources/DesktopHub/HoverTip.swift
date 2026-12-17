import AppKit
import SwiftUI

/// A single tooltip window shared by the capture overlay and the result pages.
///
/// AppKit's `.help` waits long enough to feel unrelated to the hovered control
/// and cannot show a shortcut consistently across SwiftUI/AppKit surfaces. This
/// panel never becomes key, ignores the mouse, stays out of screen captures and
/// is placed above the pointer (below it near the top edge) so it cannot cover
/// the button that produced it.
@MainActor
final class TooltipController {
    static let shared = TooltipController()
    /// Acceptance only: lets the review recorder see the tip. Product
    /// screenshots/recordings still exclude it via the capture filters.
    static var acceptanceSharingEnabled = false

    private var panel: NSPanel?
    private var hosting: NSHostingView<TooltipBubble>?
    private var mouseMonitor: Any?
    private var resignObserver: NSObjectProtocol?
    private var hideTask: Task<Void, Never>?

    private(set) var isVisible = false
    private(set) var lastTitle = ""
    private(set) var lastShortcut: String?
    private(set) var lastFrame = NSRect.zero
    var visibleWindowNumber: Int? { isVisible ? panel?.windowNumber : nil }

    func show(_ title: String, shortcut: String? = nil) {
        guard !title.isEmpty else { return }
        let point = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let bubble = TooltipBubble(title: title, shortcut: shortcut)
        let panel = self.panel ?? makePanel()
        self.panel = panel
        let host: NSHostingView<TooltipBubble>
        if let existing = self.hosting {
            existing.rootView = bubble
            host = existing
        } else {
            let created = NSHostingView(rootView: bubble)
            self.hosting = created
            panel.contentView = created
            host = created
        }
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        guard size.width > 2, size.height > 2 else { return }

        var origin = NSPoint(x: point.x - size.width / 2, y: point.y + 24)
        if origin.y + size.height > visible.maxY - 4 {
            origin.y = point.y - 24 - size.height
        }
        origin.x = min(max(origin.x, visible.minX + 6), visible.maxX - size.width - 6)
        origin.y = min(max(origin.y, visible.minY + 6), visible.maxY - size.height - 6)
        panel.sharingType = Self.acceptanceSharingEnabled ? .readOnly : .none
        panel.setFrame(NSRect(origin: origin, size: size), display: false)
        panel.orderFrontRegardless()
        lastFrame = panel.frame
        isVisible = true
        lastTitle = title
        lastShortcut = shortcut
        installDismissal()
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.hide()
        }
        PerfLog.mark("tooltip.show", "title=\(title) shortcut=\(shortcut ?? "-") frame=\(Int(origin.x)),\(Int(origin.y)),\(Int(size.width))x\(Int(size.height))")
    }

    func hide() {
        hideTask?.cancel(); hideTask = nil
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
        guard isVisible, let panel else { isVisible = false; return }
        PerfLog.mark("tooltip.hide", "title=\(lastTitle)")
        isVisible = false
        // Keep the lightweight panel pooled so hovering across capture toolbar
        // buttons never pays window creation/destruction overhead.
        panel.orderOut(nil)
    }

    private func makePanel() -> NSPanel {
        let host = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                           backing: .buffered, defer: false)
        host.level = .screenSaver
        host.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        host.isOpaque = false
        host.backgroundColor = .clear
        host.hasShadow = true
        host.hidesOnDeactivate = false
        host.isMovable = false
        host.ignoresMouseEvents = true
        host.sharingType = .none
        host.isReleasedWhenClosed = false
        host.animationBehavior = .none
        return host
    }

    private func installDismissal() {
        if mouseMonitor == nil {
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                self?.hide()
                return event
            }
        }
        if resignObserver == nil {
            resignObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
                                                                   object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.hide() }
            }
        }
    }
}

private struct TooltipBubble: View {
    let title: String
    let shortcut: String?

    var body: some View {
        HStack(spacing: 7) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
            if let shortcut, !shortcut.isEmpty {
                Text(shortcut)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.09), in: .rect(cornerRadius: 4))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .hubGlassSurface(in: RoundedRectangle(cornerRadius: 8, style: .continuous), showsRim: true, legibilityVeil: true)
        .fixedSize()
    }
}

private struct HoverTipModifier: ViewModifier {
    let title: String
    let shortcut: String?
    @State private var delayTask: Task<Void, Never>?

    private var label: String { shortcut.map { "\(title) \($0)" } ?? title }

    func body(content: Content) -> some View {
        content
            .onHover { inside in
                if inside {
                    delayTask?.cancel()
                    delayTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(420))
                        guard !Task.isCancelled else { return }
                        TooltipController.shared.show(title, shortcut: shortcut)
                    }
                } else {
                    delayTask?.cancel(); delayTask = nil
                    TooltipController.shared.hide()
                }
            }
            .onDisappear {
                delayTask?.cancel(); delayTask = nil
                TooltipController.shared.hide()
            }
            .help(label)
            .accessibilityLabel(label)
    }
}

extension View {
    /// Adds the product tooltip, the native help tag, and a matching
    /// accessibility label from one source string.
    func hoverTip(_ title: String, shortcut: String? = nil) -> some View {
        modifier(HoverTipModifier(title: title, shortcut: shortcut))
    }
}
