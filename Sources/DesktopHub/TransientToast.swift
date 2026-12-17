import SwiftUI
import AppKit

/// A short, self-dismissing message near the top of the screen. A modal alert is
/// far too heavy for something that happens after every screenshot, and saying
/// nothing at all leaves the user wondering whether it worked.
@MainActor
enum TransientToast {
    private static var panel: NSPanel?
    private static var dismissTask: Task<Void, Never>?

    static func show(_ message: String, seconds: Double = 1.8) {
        dismissTask?.cancel()
        panel?.orderOut(nil)
        let size = NSSize(width: 360, height: 48)
        let host = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        host.level = .floating
        host.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        host.isOpaque = false; host.backgroundColor = .clear; host.hasShadow = true
        host.ignoresMouseEvents = true; host.isReleasedWhenClosed = false
        host.sharingType = .none
        host.contentView = NSHostingView(rootView: ToastBody(message: message))
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            host.setFrame(NSRect(x: visible.midX - size.width / 2, y: visible.maxY - size.height - 60, width: size.width, height: size.height), display: false)
        }
        host.orderFrontRegardless()
        panel = host
        dismissTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            host.orderOut(nil)
            if panel === host { panel = nil }
        }
    }
}

private struct ToastBody: View {
    let message: String
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.green)
            Text(message)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .frame(width: 360, height: 48)
        .modifier(ToastGlassSurface(reduceTransparency: reduceTransparency))
    }
}

private struct ToastGlassSurface: ViewModifier {
    let reduceTransparency: Bool
    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(Color(nsColor: .windowBackgroundColor), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.7))
        } else {
            content
                .glassEffect(.regular, in: .capsule)
        }
    }
}
