import AppKit
import HubCore
import QuartzCore

/// The card a closed window leaves behind: a field of soft specks drifts inside that
/// rectangle for about a fifth of a second, then is gone.
///
/// Counts and timing come from `SwitcherCloseDust`, measured on Glide3 3.2.9. This file
/// only draws them. The window being closed does not wait on the animation.
///
/// The field is a child window of the switcher, ordered above the panel. Animations are
/// armed from the layer's own clock: a new layer does not share `CACurrentMediaTime()`,
/// and scheduling against that clock left every speck at its model opacity.
@MainActor
final class CloseDissolveOverlay {
    static let shared = CloseDissolveOverlay()

    /// Closing several windows at once must dissolve all of them, not queue them.
    private let maxConcurrent = 6

    private var active: [NSWindow] = []
    private var timers: [Task<Void, Never>] = []

    /// Plays the dissolve over one card.
    ///
    /// `rect` is in Cocoa screen coordinates (origin bottom-left), the same space the
    /// switcher reports card frames in. `parent` is the switcher panel: the dust is
    /// parented above it so the glass cannot cover the field. Returns false when nothing
    /// was shown, so the caller can fall back to a fade instead of a one-frame pop.
    @discardableResult
    func play(in rect: CGRect, image: CGImage?, above parent: NSWindow?, reduceMotion: Bool) -> Bool {
        guard !reduceMotion, rect.width > 8, rect.height > 8 else { return false }
        guard active.count < maxConcurrent else { return false }

        let window = makeWindow(rect)
        guard let container = window.contentView?.layer else {
            detach(window)
            return false
        }
        if container.bounds.width < 1 || container.bounds.height < 1 {
            container.bounds = CGRect(origin: .zero, size: rect.size)
        }
        container.masksToBounds = true
        container.cornerRadius = 13

        let body = Self.dot(tinted: Self.bodyTint())
        let highlight = Self.dot(tinted: Self.highlightTint())
        let specks = SwitcherCloseDust.specks(width: rect.width, height: rect.height,
                                              seed: Self.seed(for: rect, image: image))
        guard !specks.isEmpty else {
            detach(window)
            return false
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for speck in specks {
            let layer = CALayer()
            layer.name = "speck"
            let bright = Self.sparkle(speck)
            let dot = bright ? highlight : body
            if let dot {
                layer.contents = dot
                layer.contentsGravity = .resize
            } else {
                layer.backgroundColor = (bright ? Self.highlightTint() : Self.bodyTint()).cgColor
                layer.cornerRadius = speck.diameter / 2
            }
            layer.bounds = CGRect(x: 0, y: 0, width: speck.diameter, height: speck.diameter)
            layer.position = Self.layerPoint(speck.origin, height: rect.height)
            layer.opacity = Self.peakOpacity(of: speck)
            container.addSublayer(layer)
        }
        CATransaction.commit()

        place(window, above: parent)
        window.orderFrontRegardless()
        // The layer clock is only meaningful once the window is in the render tree.
        // Sampling CACurrentMediaTime() before that schedules every fade in the future.
        CATransaction.flush()
        arm(container, specks: specks, height: rect.height)

        active.append(window)
        let total = SwitcherCloseDust.duration + 0.06
        let cleanup = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(total * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.detach(window)
        }
        timers.append(cleanup)
        return true
    }

    /// Starts the fade and the short drift on the layer's own clock.
    ///
    /// The fade follows `SwitcherCloseDust.opacity`: dense on the first frames, then
    /// thinning, gone by the end of the speck's life. A long hold at full opacity is what
    /// turned the field into a stamp. `fillMode .both` keeps the opening value up if the
    /// start time is still a moment ahead.
    private func arm(_ container: CALayer, specks: [CloseSpeck], height: CGFloat) {
        let clock = container.convertTime(CACurrentMediaTime(), from: nil)
        let layers = container.sublayers ?? []
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let dots = layers.filter { $0.name == "speck" }
        let curve = [0.0, 0.12, 0.35, 0.65, 1.0]
        for (layer, speck) in zip(dots, specks) {
            let start = clock + speck.delay
            let end = Self.layerPoint(speck.destination, height: height)
            let peak = Double(Self.peakOpacity(of: speck))

            layer.opacity = 0
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = curve.map { NSNumber(value: peak * SwitcherCloseDust.opacity(fraction: $0)) }
            fade.keyTimes = curve.map { NSNumber(value: $0) }
            fade.duration = speck.life
            fade.beginTime = start

            layer.position = end
            let move = CABasicAnimation(keyPath: "position")
            move.fromValue = NSValue(point: Self.layerPoint(speck.origin, height: height))
            move.toValue = NSValue(point: end)
            move.duration = speck.life
            move.beginTime = start
            move.timingFunction = CAMediaTimingFunction(name: .easeOut)

            layer.transform = CATransform3DMakeScale(0.84, 0.84, 1)
            let shrink = CABasicAnimation(keyPath: "transform.scale")
            shrink.fromValue = 1
            shrink.toValue = 0.84
            shrink.duration = speck.life
            shrink.beginTime = start
            shrink.timingFunction = CAMediaTimingFunction(name: .easeOut)

            for animation in [fade, move, shrink] as [CAAnimation] {
                animation.fillMode = .both
                animation.isRemovedOnCompletion = false
            }
            layer.add(fade, forKey: "fade")
            layer.add(move, forKey: "move")
            layer.add(shrink, forKey: "shrink")
        }
        CATransaction.commit()
    }

    /// A plain fade for the same rect: used when the dissolve is unavailable.
    func fade(in rect: CGRect, duration: CFTimeInterval = 0.16) {
        guard active.count < maxConcurrent + 1 else { return }
        let window = makeWindow(rect)
        guard let layer = window.contentView?.layer else { detach(window); return }
        let veil = CALayer()
        veil.frame = CGRect(origin: .zero, size: rect.size)
        veil.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.55).cgColor
        veil.cornerRadius = 12
        layer.addSublayer(veil)
        place(window, above: nil)
        window.orderFrontRegardless()
        CATransaction.flush()
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = duration
        fade.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil)
        fade.fillMode = .both
        fade.isRemovedOnCompletion = false
        veil.opacity = 0
        veil.add(fade, forKey: "fade")
        active.append(window)
        let cleanup = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((duration + 0.05) * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.detach(window)
        }
        timers.append(cleanup)
    }

    /// Drops the dissolve for one card. A refused close has to put that card back without
    /// cancelling the dissolves already running for the windows that did close.
    func cancel(in rect: CGRect) {
        let doomed = active.filter {
            abs($0.frame.midX - rect.midX) < 1.5 && abs($0.frame.midY - rect.midY) < 1.5
        }
        for window in doomed { detach(window) }
    }

    /// Removes every overlay immediately. Dismissing the panel must not leave specks
    /// from this session on the desktop.
    func cancelAll() {
        for timer in timers { timer.cancel() }
        timers.removeAll()
        let windows = active
        for window in windows { detach(window) }
    }

    var activeCount: Int { active.count }

    // MARK: - Pieces

    private func detach(_ window: NSWindow) {
        window.parent?.removeChildWindow(window)
        window.orderOut(nil)
        active.removeAll { $0 === window }
    }

    private func makeWindow(_ rect: CGRect) -> NSWindow {
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.animationBehavior = .none
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.sharingType = .readOnly
        let host = FlippedLayerView(frame: NSRect(origin: .zero, size: rect.size))
        host.wantsLayer = true
        window.contentView = host
        return window
    }

    /// Keeps the field above the switcher glass and above the hover preview.
    private func place(_ window: NSWindow, above parent: NSWindow?) {
        window.collectionBehavior = parent?.collectionBehavior
            ?? [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let base = max(parent?.level.rawValue ?? NSWindow.Level.floating.rawValue,
                       NSWindow.Level.popUpMenu.rawValue)
        window.level = NSWindow.Level(rawValue: base + 1)
        if let parent {
            parent.addChildWindow(window, ordered: .above)
        }
        // addChildWindow can pull the child back to the parent's level. Put it above
        // the hover preview again; that preview sits at .popUpMenu.
        window.level = NSWindow.Level(rawValue: base + 1)
    }

    /// Generator space is top-left. The layer's y axis points up, so a speck at the top
    /// of the card has to be placed at `height - y` or the field draws upside down.
    private static func layerPoint(_ point: CGPoint, height: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: height - point.y)
    }

    /// A soft grain. The edge is most of a 3–4 pt speck; a hard disc reads as pepper.
    private static func dot(tinted tint: NSColor) -> CGImage? {
        let side = 32
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: side * 4, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let solid = tint.usingColorSpace(.sRGB) ?? NSColor(white: 0.6, alpha: 1)
        let center = CGPoint(x: Double(side) / 2, y: Double(side) / 2)
        let colors = [solid.withAlphaComponent(0.90).cgColor,
                      solid.withAlphaComponent(0.42).cgColor,
                      solid.withAlphaComponent(0.10).cgColor,
                      solid.withAlphaComponent(0).cgColor] as CFArray
        guard let gradient = CGGradient(colorsSpace: colorSpace, colors: colors,
                                        locations: [0, 0.22, 0.5, 1]) else { return nil }
        context.drawRadialGradient(gradient, startCenter: center, startRadius: 0,
                                   endCenter: center, endRadius: Double(side) / 2, options: [])
        return context.makeImage()
    }

    /// Body of the field. The measured grains were neutral and sat near 150/255.
    /// Pushing them to 0.20 made a soot stain on this light glass.
    private static func bodyTint() -> NSColor {
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if dark { return NSColor(srgbRed: 0.90, green: 0.92, blue: 0.94, alpha: 1) }
        return NSColor(srgbRed: 0.55, green: 0.57, blue: 0.60, alpha: 1)
    }

    /// A few grains are nearly white, so the field has highlights instead of one flat tone.
    private static func highlightTint() -> NSColor {
        NSColor(srgbRed: 0.98, green: 0.98, blue: 1, alpha: 1)
    }

    /// Opening opacity, varied so the field is not a uniform stamp. Stable for a given speck.
    private static func peakOpacity(of speck: CloseSpeck) -> Float {
        let unit = unit(of: speck)
        return Float(0.32 + 0.40 * unit)
    }

    /// Whether this grain is one of the brighter highlights. About one in five.
    private static func sparkle(_ speck: CloseSpeck) -> Bool {
        unit(of: speck) > 0.82
    }

    private static func unit(of speck: CloseSpeck) -> Double {
        let raw = sin(speck.origin.x * 0.17 + speck.origin.y * 0.31 + speck.diameter * 1.7)
        return abs(raw)
    }

    /// Stable per-card seed so a replay (and a test) sees the same field.
    private static func seed(for rect: CGRect, image: CGImage?) -> UInt64 {
        var hasher = Hasher()
        hasher.combine(Int(rect.width.rounded()))
        hasher.combine(Int(rect.height.rounded()))
        hasher.combine(Int(rect.origin.x.rounded()))
        hasher.combine(Int(rect.origin.y.rounded()))
        hasher.combine(image?.width ?? 0)
        return UInt64(bitPattern: Int64(hasher.finalize()))
    }
}

/// Layer-backed host. `wantsUpdateLayer` is intentionally off: that path redraws the
/// view's own layer and the speck sublayers were not something it kept on screen.
private final class FlippedLayerView: NSView {
    override var isFlipped: Bool { true }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { super.init(coder: coder); wantsLayer = true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
