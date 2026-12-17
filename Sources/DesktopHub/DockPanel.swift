import AppKit
import SwiftUI

/// The bar is borderless, so AppKit would otherwise refuse it the keyboard.
/// Folder search turns `allowsKey` on; icon clicks leave it off and the front app keeps typing.
final class DockBarPanel: NSPanel {
    var allowsKey = false
    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }
}

@MainActor protocol DockDropRouting: AnyObject {
    var allowsDockDrop: Bool { get }
    func previewDrop(at point: CGPoint)
    func acceptBarDrop(_ pasteboard: NSPasteboard, at point: CGPoint) -> Bool
}

/// The plate is decoration; it must not compete with icon/cursor hit testing.
private final class DockGlassPlate: NSGlassEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The panel's content: a static glass plate for the bar, and a hosting view for the tiles.
///
/// They are siblings rather than the hosting view living inside the glass, for two reasons.
/// The window is taller than the bar, because a magnified icon grows up into the headroom;
/// and a `NSGlassEffectView` re-composites its backdrop whenever its content changes, so
/// keeping the animated tiles outside it lets the glass stay perfectly still while the lens
/// runs. That second point is the difference between a smooth magnification and a stuttering
/// one.
final class DockPanelContent: NSView {
    private let glass = DockGlassPlate(frame: .zero)
    private let rim = CAGradientLayer()
    private let rimMask = CAShapeLayer()
    private let outerRim = CAShapeLayer()
    private let plateShadow = CALayer()
    private let shadowMask = CAShapeLayer()
    private var hosting: NSHostingView<DockView>?
    private var barRect: NSRect = .zero
    private var plateOpacity: Double = 1.0
    weak var router: (any DockDropRouting)?
    private var cursorTracking: NSTrackingArea?
    /// Diagnostic: reproduce the pre-fix cursor behaviour (arrow only over the glass) so the
    /// fix can be measured instead of assumed. Off unless `DESKTOPHUB_CURSOR_PROBE=legacy`.
    var legacyCursorRects = BenchConfig.value("DESKTOPHUB_CURSOR_PROBE") == "legacy"
    static var legacyRegularPlate = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([DockDragHandleView.idType, .fileURL])
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        glass.wantsLayer = true
        glass.layer?.borderWidth = 0
        glass.layer?.borderColor = NSColor.clear.cgColor
        glass.style = Self.resolvedGlassStyle()
        let plate = NSView(frame: .zero)
        plate.wantsLayer = true
        plate.layer?.backgroundColor = NSColor.clear.cgColor
        glass.contentView = plate
        if #available(macOS 27.0, *) { glass.effectIsInteractive = false }
        glass.tintColor = nil
        shadowMask.fillRule = .evenOdd
        shadowMask.fillColor = NSColor.white.cgColor
        plateShadow.mask = shadowMask
        layer?.addSublayer(plateShadow)
        addSubview(glass)
        rim.mask = rimMask
        rim.startPoint = CGPoint(x: 0.5, y: 1); rim.endPoint = CGPoint(x: 0.5, y: 0)
        rim.locations = [0, 0.5, 1]
        rimMask.fillColor = nil
        rimMask.strokeColor = NSColor.white.cgColor
        outerRim.fillColor = nil
        layer?.addSublayer(outerRim)
        layer?.addSublayer(rim)
        updateDecorations()
    }
    required init?(coder: NSCoder) { nil }
    private static func resolvedGlassStyle() -> NSGlassEffectView.Style {
        LiquidGlassAppearance.shared.dockRecipe(opacity: 1.0, legacyRegular: legacyRegularPlate).style
    }
    func refreshGlassStyle() {
        updateDecorations()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateDecorations()
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); updateDecorations() }
    private func updateDecorations() {
        let recipe = LiquidGlassAppearance.shared.dockRecipe(opacity: plateOpacity, legacyRegular: Self.legacyRegularPlate)
        if glass.style != recipe.style { glass.style = recipe.style }
        glass.alphaValue = recipe.plateAlpha

        let empty = barRect.isEmpty
        let paintShadow = recipe.showsShadow && !empty
        plateShadow.mask = Self.legacyRegularPlate ? nil : shadowMask
        rim.isHidden = empty
        outerRim.isHidden = empty || recipe.style != .clear
        plateShadow.isHidden = !paintShadow
        guard !empty else { return }

        let scale = window?.backingScaleFactor ?? 2
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let radius = min(glass.cornerRadius, min(barRect.width, barRect.height) / 2)
        let rect = barRect.insetBy(dx: 0.5 / scale, dy: 0.5 / scale)
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        CATransaction.begin(); CATransaction.setDisableActions(true)

        if recipe.style == .clear {
            // Crisp Liquid Glass specular rim: luminous top/bottom highlight with an
            // ultra-subtle outer dark hairline so the clear capsule reads cleanly on
            // both rich wallpapers and pure white windows.
            rim.colors = [
                NSColor.white.withAlphaComponent(dark ? 0.42 : 0.68).cgColor,
                NSColor.white.withAlphaComponent(dark ? 0.12 : 0.18).cgColor,
                NSColor.white.withAlphaComponent(dark ? 0.24 : 0.36).cgColor
            ]
            outerRim.frame = bounds
            outerRim.path = CGPath(roundedRect: barRect.insetBy(dx: -0.5 / scale, dy: -0.5 / scale),
                                   cornerWidth: radius + 0.5 / scale, cornerHeight: radius + 0.5 / scale, transform: nil)
            outerRim.strokeColor = NSColor.black.withAlphaComponent(dark ? 0.24 : 0.11).cgColor
            outerRim.lineWidth = 1 / scale
            outerRim.opacity = Float(recipe.rimAlpha)
        } else if Self.legacyRegularPlate {
            rim.colors = [NSColor.white.withAlphaComponent(dark ? 0.26 : 0.42).cgColor,
                          NSColor.white.withAlphaComponent(dark ? 0.05 : 0.08).cgColor,
                          NSColor.white.withAlphaComponent(dark ? 0.10 : 0.16).cgColor]
        } else {
            rim.colors = [NSColor.white.withAlphaComponent(dark ? 0.24 : 0.38).cgColor,
                          NSColor.white.withAlphaComponent(dark ? 0.05 : 0.07).cgColor,
                          NSColor.white.withAlphaComponent(dark ? 0.12 : 0.20).cgColor]
        }
        rim.frame = bounds; rimMask.frame = bounds; rimMask.path = path; rimMask.lineWidth = 1.0 / scale
        rim.opacity = Float(recipe.rimAlpha)

        if paintShadow {
            let cutout = CGMutablePath()
            cutout.addRect(bounds.insetBy(dx: -32, dy: -32))
            cutout.addPath(CGPath(roundedRect: barRect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            plateShadow.frame = bounds; plateShadow.shadowPath = path
            shadowMask.frame = bounds; shadowMask.path = cutout
            plateShadow.shadowColor = NSColor.black.cgColor
            if Self.legacyRegularPlate {
                plateShadow.shadowOpacity = dark ? 0.50 : 0.38
                plateShadow.shadowRadius = 18; plateShadow.shadowOffset = CGSize(width: 0, height: -4)
            } else {
                plateShadow.shadowOpacity = dark ? 0.22 : 0.10
                plateShadow.shadowRadius = 8; plateShadow.shadowOffset = CGSize(width: 0, height: -2)
            }
            plateShadow.opacity = Float(recipe.rimAlpha)
        }
        CATransaction.commit()
    }

    /// Created once. Re-assigning `rootView` on every refresh would throw away the bar's
    /// view state (hover, drop targeting, scroll position).
    func install(_ rootView: DockView, frame: NSRect) {
        guard hosting == nil else { return }
        let view = NSHostingView(rootView: rootView)
        view.sizingOptions = []
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.clear.cgColor
        view.frame = frame
        view.autoresizingMask = [.width, .height]
        addSubview(view)
        hosting = view
    }

    /// Tint the native material so it matches the background it is sampling. The system
    /// Dock's plate is dark over a dark wallpaper; `NSGlassEffectView` alone follows the
    /// system appearance and stays light, which is what made the bar look washed out.
    func setTint(_ color: NSColor?) {
        if glass.tintColor != color { glass.tintColor = color }
    }
    /// Background opacity is a property of the plate, not of the window: fading the window
    /// took the icons with it, which is the bug this replaced.
    func apply(opacity: Double) {
        let clamped = max(0.2, min(1, opacity))
        guard abs(plateOpacity - clamped) > 0.0001 else { return }
        plateOpacity = clamped
        updateDecorations()
    }
    var barScreenRect: NSRect {
        guard !barRect.isEmpty, let window else { return .zero }
        return window.convertToScreen(barRect)
    }

    func apply(barRect: NSRect) {
        self.barRect = barRect
        guard glass.frame != barRect else { return }
        glass.frame = barRect
        updateDecorations()
        // AppKit already invalidates tracking areas and cursor rects when the view resizes,
        // and the tracking area uses `.inVisibleRect`, so re-installing them here only
        // added work to every tick of the icon-size slider.
    }

    override func resetCursorRects() {
        // The whole panel claims the arrow, not just the glass. The system Dock keeps a
        // screen-sized window at a lower layer, and its own cursor rects (including the
        // resize cursor over its separator) win wherever we do not claim the pointer —
        // which is why the cursor occasionally turned into the up/down resize arrow while
        // moving between icons or just above the bar.
        if !legacyCursorRects { addCursorRect(bounds, cursor: .arrow) }
        addCursorRect(barRect, cursor: .arrow)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let cursorTracking { removeTrackingArea(cursorTracking) }
        let area = NSTrackingArea(rect: .zero, options: [.cursorUpdate, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        cursorTracking = area; addTrackingArea(area)
    }
    override func cursorUpdate(with event: NSEvent) { NSCursor.arrow.set() }
    override func mouseEntered(with event: NSEvent) { NSCursor.arrow.set() }

    /// Icon gaps and padding use exactly the same router as icon destinations.
    /// In particular, an internal drag must never fall back to append-at-end.
    private func operation(_ sender: NSDraggingInfo) -> NSDragOperation {
        let local = convert(sender.draggingLocation, from: nil)
        let allowed = router?.allowsDockDrop == true
        let inside = barRect.contains(local)
        let mask = sender.draggingSourceOperationMask
        guard allowed, inside, let window else {
            if DockDragTrace.logging {
                let types = sender.draggingPasteboard.types?.map(\.rawValue).joined(separator: "|") ?? "nil"
                PerfLog.mark("drag.panel.reject", "allowed=\(allowed) inside=\(inside) local=\(Int(local.x)),\(Int(local.y)) bar=\(fmtRect(barRect)) mask=\(mask.rawValue) types=\(types)")
            }
            return []
        }
        if sender.draggingPasteboard.string(forType: DockDragHandleView.idType) != nil {
            router?.previewDrop(at: window.convertPoint(toScreen: sender.draggingLocation))
            if DockDragTrace.shouldLogHit() {
                PerfLog.mark("drag.panel.operation", "internal mask=\(mask.rawValue) local=\(Int(local.x)),\(Int(local.y))")
            }
            if mask.contains(.move) { return .move }
            return mask.contains(.copy) ? .copy : []
        }
        // A drag that did not start here: files from Finder, another app's payload.
        // It is accepted by type only; `hitTest` never routes it to the panel for us.
        if DockDragTrace.shouldLogHit() {
            PerfLog.mark("drag.panel.external", "mask=\(mask.rawValue) local=\(Int(local.x)),\(Int(local.y)) types=\(sender.draggingPasteboard.types?.map(\.rawValue).joined(separator: "|") ?? "nil")")
        }
        return sender.draggingPasteboard.availableType(from: [.fileURL]) != nil ? .copy : []
    }
    private func fmtRect(_ rect: NSRect) -> String { String(format: "%.0f,%.0f,%.0fx%.0f", rect.minX, rect.minY, rect.width, rect.height) }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let result = operation(sender)
        if DockDragTrace.logging { PerfLog.mark("drag.panel.entered", "result=\(result.rawValue)") }
        return result
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { operation(sender) }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let result = !operation(sender).isEmpty
        if DockDragTrace.logging { PerfLog.mark("drag.panel.prepare", "result=\(result)") }
        return result
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let allowed = !operation(sender).isEmpty
        if DockDragTrace.logging { PerfLog.mark("drag.panel.perform", "allowed=\(allowed)") }
        guard allowed, let window else { return false }
        return acceptDrop(sender.draggingPasteboard, at: window.convertPoint(toScreen: sender.draggingLocation))
    }
    func acceptDrop(_ pasteboard: NSPasteboard, at point: CGPoint) -> Bool {
        guard let router, router.allowsDockDrop else { return false }
        return router.acceptBarDrop(pasteboard, at: point)
    }

    var cornerRadius: CGFloat {
        get { glass.cornerRadius }
        set { if glass.cornerRadius != newValue { glass.cornerRadius = newValue; updateDecorations() } }
    }

    /// Only the bar itself takes mouse events. The transparent headroom exists so a grown
    /// icon has somewhere to go; it must not swallow clicks meant for the windows behind.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = superview.map { convert(point, from: $0) } ?? point
        let inside = barRect.contains(local)
        guard inside else {
            if DockDragTrace.shouldLogHit() {
                PerfLog.mark("drag.hit.outside", "local=\(Int(local.x)),\(Int(local.y)) bar=\(fmtRect(barRect))")
            }
            return nil
        }
        // While one of our own drags is in flight the destination must be this view.
        // It is the view registered for dragged types, and it resolves the drop by
        // geometry. Returning a nested view here meant a release that landed in the gap
        // between two icons found no destination at all, and the session ended with
        // operation 0 — a drop that never reached the code that reorders.
        if DockDragTrace.live {
            if DockDragTrace.shouldLogHit() {
                PerfLog.mark("drag.hit.panel", "local=\(Int(local.x)),\(Int(local.y)) reason=drag-in-flight")
            }
            return self
        }
        let result = super.hitTest(point)
        if DockDragTrace.shouldLogHit() {
            // Which view the drag loop would find. A destination must be a view that has
            // registered dragged types; a plain hosting view is not one.
            PerfLog.mark("drag.hit", "local=\(Int(local.x)),\(Int(local.y)) view=\(result.map { String(describing: type(of: $0)) } ?? "nil")")
        }
        return result
    }
}
