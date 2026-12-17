import AppKit
import SwiftUI

/// Window previews follow the pointer from icon to icon. A system popover's
/// opening and closing animation adds latency on every icon change, so this one
/// does not animate. The anchor view has to stay in the icon's resting slot:
/// magnification shifts the artwork, and a popover tied to that artwork slides
/// with the pointer even when the pointer never leaves the icon.
struct DockPreviewPopover<Content: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    var edge: NSRectEdge
    @ViewBuilder var content: () -> Content
    func makeCoordinator() -> Presenter { Presenter() }
    func makeNSView(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.attached = { [weak presenter = context.coordinator] in presenter?.showIfReady() }
        return anchor
    }
    func updateNSView(_ anchor: Anchor, context: Context) {
        let presenter = context.coordinator
        presenter.binding = $isPresented; presenter.edge = edge; presenter.anchor = anchor
        if isPresented {
            if let hosting = presenter.hosting { hosting.rootView = content() }
            else {
                let hosting = NSHostingController(rootView: content())
                hosting.sizingOptions = [.preferredContentSize]
                presenter.hosting = hosting; presenter.popover.contentViewController = hosting
            }
            presenter.showIfReady()
        } else if presenter.popover.isShown { presenter.popover.close() }
    }
    static func dismantleNSView(_ anchor: Anchor, coordinator: Presenter) {
        anchor.attached = nil
        coordinator.popover.delegate = nil
        coordinator.popover.close()
    }
    final class Anchor: NSView {
        var attached: (() -> Void)?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); attached?() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    final class Presenter: NSObject, NSPopoverDelegate {
        let popover = NSPopover()
        weak var anchor: NSView?
        var hosting: NSHostingController<Content>?
        var binding: Binding<Bool>?
        var edge: NSRectEdge = .minY
        private var presentationVersion: UInt64 = 0
        override init() {
            super.init()
            popover.animates = false; popover.behavior = .transient
            popover.delegate = self
        }
        func showIfReady() {
            guard binding?.wrappedValue == true, !popover.isShown,
                  let anchor, anchor.window != nil, !anchor.bounds.isEmpty else { return }
            if let hosting {
                popover.contentSize = hosting.sizeThatFits(in: NSSize(width: 720, height: 600))
            }
            presentationVersion &+= 1
            popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: edge)
        }
        func popoverDidClose(_ notification: Notification) {
            // Defer writes out of NSViewRepresentable's update transaction.
            let version = presentationVersion
            DispatchQueue.main.async { [weak self] in
                guard let self, self.presentationVersion == version, !self.popover.isShown else { return }
                self.binding?.wrappedValue = false
                self.popover.contentViewController = nil; self.hosting = nil
            }
        }
    }
}
