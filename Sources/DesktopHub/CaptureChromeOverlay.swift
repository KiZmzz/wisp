import AppKit
import HubCore

/// Swallows implicit Core Animation so dragging a selection does not ease the
/// frame, the mask, or the loupe into place.
final class CaptureLayerActions: NSObject, CAAction {
    static let shared = CaptureLayerActions()
    static let suppressed: [String: CAAction] = {
        let keys = ["position", "bounds", "hidden", "opacity", "path", "contents", "backgroundColor",
                    "borderColor", "borderWidth", "sublayers", "onOrderIn", "onOrderOut",
                    "shadowColor", "shadowOpacity", "shadowOffset", "shadowRadius", "cornerRadius"]
        return Dictionary(uniqueKeysWithValues: keys.map { ($0, shared as CAAction) })
    }()
    func run(forKey event: String, object anObject: Any, arguments dict: [AnyHashable: Any]?) {}
}

/// Live shape preview. The annotation bitmap is only painted on mouse-up;
/// a drag updates this path, which is the size of the mark rather than the screen.
enum CaptureDraftPreview {
    struct Layout {
        var frame: CGRect
        var path: CGPath
        var stroke: CGColor
        var fill: CGColor?
        var lineWidth: CGFloat
    }

    static func usesShape(_ mark: Mark) -> Bool {
        switch mark.tool {
        case .rectangle, .ellipse, .arrow, .crop, .redact:
            return true
        case .mosaic:
            return mark.mosaicStyle != .brush
        default:
            return false
        }
    }

    static func layout(for mark: Mark) -> Layout? {
        guard usesShape(mark) else { return nil }
        let box = mark.bounds
        guard max(box.width, box.height) > 1 else { return nil }
        let pad = max(12, mark.width * 2)
        let frame = box.insetBy(dx: -pad, dy: -pad)
        guard frame.width > 1, frame.height > 1 else { return nil }
        let path = path(for: mark, origin: frame.origin)
        let stroke: CGColor
        let fill: CGColor?
        let width: CGFloat
        switch mark.tool {
        case .redact:
            stroke = mark.color.cgColor
            fill = mark.color.cgColor
            width = 0
        case .crop:
            stroke = mark.color.cgColor
            fill = nil
            width = 1
        case .mosaic:
            stroke = NSColor.white.cgColor
            fill = NSColor.white.withAlphaComponent(0.10).cgColor
            width = 1.5
        default:
            stroke = mark.color.cgColor
            fill = mark.fill == .filled ? mark.color.cgColor : nil
            width = max(1, mark.width)
        }
        return Layout(frame: frame, path: path, stroke: stroke, fill: fill, lineWidth: width)
    }

    private static func path(for mark: Mark, origin: CGPoint) -> CGPath {
        let rect = mark.rect.offsetBy(dx: -origin.x, dy: -origin.y)
        switch mark.tool {
        case .ellipse:
            return CGPath(ellipseIn: rect, transform: nil)
        case .arrow:
            let path = CGMutablePath()
            let start = CGPoint(x: mark.start.x - origin.x, y: mark.start.y - origin.y)
            let end = CGPoint(x: mark.end.x - origin.x, y: mark.end.y - origin.y)
            path.move(to: start)
            path.addLine(to: end)
            let angle = atan2(end.y - start.y, end.x - start.x)
            let length = max(16, mark.width * 3.4)
            for offset in [-0.55, 0.55] {
                path.move(to: end)
                path.addLine(to: CGPoint(x: end.x - cos(angle + offset) * length,
                                         y: end.y - sin(angle + offset) * length))
            }
            return path
        default:
            let radius: CGFloat = mark.tool == .rectangle ? 3 : 0
            return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        }
    }
}

/// Selection frame, guides, loupe, and size readout.
///
/// A full-screen shape layer re-rasterises its whole bounds whenever its path
/// changes. These pieces are solid strips and point-sized handles, so a drag
/// only moves existing layers.
final class CaptureChromeOverlay: NSView {
    private let hoverFill = CALayer()
    private let hoverOuter = (0..<4).map { _ in CALayer() }
    private let hoverInner = (0..<4).map { _ in CALayer() }
    private let outerEdges = (0..<4).map { _ in CALayer() }
    private let innerEdges = (0..<4).map { _ in CALayer() }
    private let handles = (0..<8).map { _ in CALayer() }
    private let horizontalGuides = [CAShapeLayer(), CAShapeLayer()]
    private let verticalGuides = [CAShapeLayer(), CAShapeLayer()]
    private let loupe = CaptureLoupeView()
    private let readout = CaptureReadoutView()
    private let draftLayer = CAShapeLayer()

    private var appliedScale: CGFloat = 0
    private var guideSpan = CGSize.zero
    private var lastSelection = CGRect.null
    private var selectionVisible = false
    private var guidesVisible = false
    private var lastHover: CGRect?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        canDrawSubviewsIntoLayer = false
        hoverFill.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.11).cgColor
        configure(hoverFill)
        for edge in hoverOuter {
            edge.backgroundColor = NSColor.black.withAlphaComponent(0.28).cgColor
            configure(edge)
        }
        for edge in hoverInner {
            edge.backgroundColor = NSColor.white.withAlphaComponent(0.95).cgColor
            configure(edge)
        }
        for edge in outerEdges {
            edge.backgroundColor = NSColor.black.withAlphaComponent(0.34).cgColor
            configure(edge)
        }
        for edge in innerEdges {
            edge.backgroundColor = NSColor.white.withAlphaComponent(0.96).cgColor
            configure(edge)
        }
        let handleOrder = OverlayHandle.allCases
        for (index, layer) in handles.enumerated() {
            let side: CGFloat = handleOrder[index].isCorner ? 8.5 : 7
            layer.bounds = CGRect(x: 0, y: 0, width: side, height: side)
            layer.cornerRadius = side / 2
            layer.backgroundColor = NSColor.white.cgColor
            layer.borderColor = NSColor.black.withAlphaComponent(0.26).cgColor
            layer.borderWidth = 0.85
            layer.shadowColor = NSColor.black.withAlphaComponent(0.36).cgColor
            layer.shadowOffset = CGSize(width: 0, height: -1)
            layer.shadowRadius = 2
            layer.shadowOpacity = 1
            layer.isHidden = true
            configure(layer)
        }
        for guide in horizontalGuides + verticalGuides {
            guide.fillColor = nil
            guide.strokeColor = NSColor.white.withAlphaComponent(0.34).cgColor
            guide.lineWidth = 1
            guide.lineDashPattern = [4, 4]
            guide.isHidden = true
            guide.actions = CaptureLayerActions.suppressed
            layer?.addSublayer(guide)
        }
        draftLayer.fillColor = nil
        draftLayer.lineCap = .round
        draftLayer.lineJoin = .round
        draftLayer.isHidden = true
        draftLayer.actions = CaptureLayerActions.suppressed
        layer?.addSublayer(draftLayer)
        for item in [hoverFill] + hoverOuter + hoverInner + outerEdges + innerEdges + handles {
            item.isHidden = true
            layer?.addSublayer(item)
        }
        addSubview(readout)
        addSubview(loupe)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isOpaque: Bool { false }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func present(active: Bool,
                 selection: CGRect,
                 hover: CGRect?,
                 cursor: CGPoint,
                 showsGuides: Bool,
                 image: CGImage,
                 imageScale: CGFloat,
                 viewHeight: CGFloat,
                 viewBounds: CGRect,
                 screenFrame: CGRect,
                 primaryHeight: CGFloat,
                 showsMagnifier: Bool,
                 draft: Mark?) {
        // No explicit transaction. The caller batches this with the dim bands
        // into the frame's implicit transaction; committing here would push a
        // second window-server update in the same turn.
        let scale = window?.backingScaleFactor ?? imageScale
        if abs(appliedScale - scale) > 0.01 {
            appliedScale = scale
            guideSpan = .zero
            for handle in handles { handle.contentsScale = scale }
            draftLayer.contentsScale = scale
        }

        guard active else {
            hideAll()
            return
        }

        let showSelection = selection.width > 0.5 && selection.height > 0.5
        let showGuides = showSelection && showsGuides
        if showSelection != selectionVisible || selection != lastSelection || showGuides != guidesVisible {
            lastSelection = selection
            selectionVisible = showSelection
            guidesVisible = showGuides
            updateSelection(selection, visible: showSelection, guides: showGuides, in: viewBounds)
        }

        let hoverRect = showSelection ? nil : hover
        if hoverRect != lastHover {
            lastHover = hoverRect
            updateHover(hoverRect)
        }

        updateDraft(active ? draft : nil)
        updateReadout(selection: showSelection ? selection : .zero,
                      viewBounds: viewBounds,
                      screenFrame: screenFrame,
                      primaryHeight: primaryHeight,
                      scale: imageScale)
        updateLoupe(shows: showsMagnifier,
                    cursor: cursor,
                    viewBounds: viewBounds,
                    image: image,
                    scale: imageScale,
                    viewHeight: viewHeight)
    }

    private func configure(_ layer: CALayer) {
        layer.actions = CaptureLayerActions.suppressed
    }

    private func hideAll() {
        for item in [hoverFill] + hoverOuter + hoverInner + outerEdges + innerEdges + handles + horizontalGuides + verticalGuides {
            item.isHidden = true
        }
        loupe.isHidden = true
        readout.isHidden = true
        draftLayer.isHidden = true
        selectionVisible = false
        guidesVisible = false
        lastSelection = .null
        lastHover = nil
    }

    private func updateSelection(_ selection: CGRect, visible: Bool, guides showGuides: Bool, in viewBounds: CGRect) {
        guard visible else {
            for item in outerEdges + innerEdges + handles + horizontalGuides + verticalGuides {
                item.isHidden = true
            }
            return
        }
        placeEdges(outerEdges, around: selection, thickness: 1, outside: true)
        placeEdges(innerEdges, around: selection, thickness: 1.5, outside: false)
        let order = OverlayHandle.allCases
        for (index, layer) in handles.enumerated() {
            let raw = AnnotationDrawing.handleRect(order[index], in: selection)
            layer.position = CGPoint(x: raw.midX, y: raw.midY)
            layer.isHidden = false
        }
        guard showGuides else {
            for guide in horizontalGuides + verticalGuides { guide.isHidden = true }
            return
        }
        ensureGuides(in: viewBounds)
        horizontalGuides[0].position = CGPoint(x: viewBounds.midX, y: selection.minY)
        horizontalGuides[1].position = CGPoint(x: viewBounds.midX, y: selection.maxY)
        verticalGuides[0].position = CGPoint(x: selection.minX, y: viewBounds.midY)
        verticalGuides[1].position = CGPoint(x: selection.maxX, y: viewBounds.midY)
        for guide in horizontalGuides + verticalGuides { guide.isHidden = false }
    }

    private func ensureGuides(in viewBounds: CGRect) {
        let span = CGSize(width: viewBounds.width, height: viewBounds.height)
        guard span != guideSpan, span.width > 1, span.height > 1 else { return }
        guideSpan = span
        let scale = appliedScale > 0 ? appliedScale : 2
        for guide in horizontalGuides {
            guide.bounds = CGRect(x: 0, y: 0, width: span.width, height: 3)
            guide.contentsScale = scale
            let path = CGMutablePath()
            path.move(to: CGPoint(x: 0, y: 1.5))
            path.addLine(to: CGPoint(x: span.width, y: 1.5))
            guide.path = path
        }
        for guide in verticalGuides {
            guide.bounds = CGRect(x: 0, y: 0, width: 3, height: span.height)
            guide.contentsScale = scale
            let path = CGMutablePath()
            path.move(to: CGPoint(x: 1.5, y: 0))
            path.addLine(to: CGPoint(x: 1.5, y: span.height))
            guide.path = path
        }
    }

    private func updateDraft(_ mark: Mark?) {
        guard let mark, let layout = CaptureDraftPreview.layout(for: mark) else {
            draftLayer.isHidden = true
            return
        }
        draftLayer.frame = layout.frame
        draftLayer.path = layout.path
        draftLayer.strokeColor = layout.stroke
        draftLayer.fillColor = layout.fill
        draftLayer.lineWidth = layout.lineWidth
        draftLayer.isHidden = false
    }

    private func updateHover(_ hover: CGRect?) {
        guard let hover, hover.width > 1, hover.height > 1 else {
            hoverFill.isHidden = true
            for edge in hoverOuter + hoverInner { edge.isHidden = true }
            return
        }
        hoverFill.frame = hover
        hoverFill.isHidden = false
        placeEdges(hoverOuter, around: hover, thickness: 1, outside: true)
        placeEdges(hoverInner, around: hover, thickness: 1.5, outside: false)
    }

    /// Top, right, bottom, left.
    private func placeEdges(_ layers: [CALayer], around rect: CGRect, thickness: CGFloat, outside: Bool) {
        let t = thickness
        let frames: [CGRect]
        if outside {
            frames = [
                CGRect(x: rect.minX - t, y: rect.maxY, width: rect.width + t * 2, height: t),
                CGRect(x: rect.maxX, y: rect.minY - t, width: t, height: rect.height + t * 2),
                CGRect(x: rect.minX - t, y: rect.minY - t, width: rect.width + t * 2, height: t),
                CGRect(x: rect.minX - t, y: rect.minY - t, width: t, height: rect.height + t * 2)
            ]
        } else {
            frames = [
                CGRect(x: rect.minX, y: rect.maxY - t, width: rect.width, height: t),
                CGRect(x: rect.maxX - t, y: rect.minY, width: t, height: rect.height),
                CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: t),
                CGRect(x: rect.minX, y: rect.minY, width: t, height: rect.height)
            ]
        }
        for (layer, frame) in zip(layers, frames) {
            layer.frame = frame
            layer.isHidden = frame.width < 0.4 || frame.height < 0.4
        }
    }

    private func updateReadout(selection: CGRect, viewBounds: CGRect, screenFrame: CGRect, primaryHeight: CGFloat, scale: CGFloat) {
        guard selection.width > 0.5, selection.height > 0.5 else {
            readout.isHidden = true
            return
        }
        let width = Int((selection.width * scale).rounded())
        let height = Int((selection.height * scale).rounded())
        let globalX = Int(((screenFrame.minX + selection.minX) * scale).rounded())
        let globalY = Int(((primaryHeight - screenFrame.minY - selection.maxY) * scale).rounded())
        let signature = "\(width)x\(height)@\(globalX),\(globalY)"
        let box: CGSize
        let text: NSAttributedString?
        if readout.currentSignature == signature, readout.cachedBox.width > 1 {
            box = readout.cachedBox
            text = nil
        } else {
            let primaryText = "\(width) × \(height)"
            let secondaryText = "  \(globalX), \(globalY) px"
            let combined = NSMutableAttributedString(
                string: primaryText,
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold),
                    .foregroundColor: NSColor.white.withAlphaComponent(0.96)
                ]
            )
            combined.append(NSAttributedString(
                string: secondaryText,
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular),
                    .foregroundColor: NSColor.white.withAlphaComponent(0.64)
                ]
            ))
            let size = combined.size()
            box = CGSize(width: ceil(size.width) + 18, height: ceil(size.height) + 8)
            text = combined
        }
        var origin = CGPoint(x: selection.minX, y: selection.maxY + 8)
        if origin.y + box.height > viewBounds.maxY - 6 {
            origin = CGPoint(x: selection.minX + 8, y: selection.maxY - box.height - 8)
        }
        origin.x = min(max(origin.x, viewBounds.minX + 6), viewBounds.maxX - box.width - 6)
        origin.y = min(max(origin.y, viewBounds.minY + 6), viewBounds.maxY - box.height - 6)
        let pad = CaptureReadoutView.pad
        let visual = CGRect(origin: origin, size: box)
        readout.frame = visual.insetBy(dx: -pad, dy: -pad)
        if let text { readout.show(text: text, signature: signature, box: box) }
        else { readout.isHidden = false }
    }

    private func updateLoupe(shows: Bool, cursor: CGPoint, viewBounds: CGRect, image: CGImage, scale: CGFloat, viewHeight: CGFloat) {
        guard shows, viewBounds.contains(cursor) else {
            loupe.isHidden = true
            return
        }
        let span = CaptureLoupeView.span
        let box = CaptureLoupeView.box
        let total = box + CaptureLoupeView.footer
        let pad = CaptureLoupeView.pad
        let source = OverlayGeometry.magnifierSource(around: cursor, span: span, within: viewBounds)
        var origin = CGPoint(x: cursor.x + 22, y: cursor.y - total - 22)
        if origin.x + box > viewBounds.maxX - 8 { origin.x = cursor.x - box - 22 }
        if origin.y < viewBounds.minY + 8 { origin.y = cursor.y + 22 }
        if origin.y + total > viewBounds.maxY - 8 { origin.y = viewBounds.maxY - total - 8 }
        origin.x = max(viewBounds.minX + 8, origin.x)
        let frame = CGRect(x: origin.x - pad, y: origin.y - pad, width: box + pad * 2, height: total + pad * 2)
        if loupe.frame != frame { loupe.frame = frame }
        loupe.update(focus: cursor, source: source, image: image, scale: scale, viewHeight: viewHeight)
    }
}

private final class CaptureReadoutView: NSView {
    static let pad: CGFloat = 12
    private var text = NSAttributedString()
    private var signature = ""
    private(set) var cachedBox = CGSize.zero
    var currentSignature: String { signature }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.actions = CaptureLayerActions.suppressed
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        canDrawSubviewsIntoLayer = false
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(text: NSAttributedString, signature: String, box: CGSize) {
        let wasHidden = isHidden
        isHidden = false
        cachedBox = box
        guard wasHidden || signature != self.signature else { return }
        self.signature = signature
        self.text = text
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: Self.pad, dy: Self.pad)
        guard rect.width > 1, rect.height > 1 else { return }
        // No shadow blur here. This view is sometimes redrawn into a parent
        // layer; a blur kernel would rasterise that whole layer.
        let shadow = NSBezierPath(roundedRect: rect.offsetBy(dx: 0, dy: -1), xRadius: 7, yRadius: 7)
        NSColor.black.withAlphaComponent(0.28).setFill()
        shadow.fill()
        let pill = NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7)
        NSColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 0.80).setFill()
        pill.fill()
        NSColor.white.withAlphaComponent(0.18).setStroke()
        let stroke = NSBezierPath(roundedRect: rect.insetBy(dx: 0.4, dy: 0.4), xRadius: 6.6, yRadius: 6.6)
        stroke.lineWidth = 0.8
        stroke.stroke()
        text.draw(at: CGPoint(x: rect.minX + 9, y: rect.minY + 4))
    }
}

private final class CaptureLoupeView: NSView {
    static let box: CGFloat = 116
    static let footer: CGFloat = 24
    static let span: CGFloat = 15
    static let pad: CGFloat = 18

    private var image: CGImage?
    private var scale: CGFloat = 2
    private var viewHeight: CGFloat = 0
    private var focus = CGPoint.zero
    private var source = CGRect.zero
    private var lastPixel = CGRect.null

    private var scratch: CGContext?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.actions = CaptureLayerActions.suppressed
        layerContentsRedrawPolicy = .never
        canDrawSubviewsIntoLayer = false
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(focus: CGPoint, source: CGRect, image: CGImage, scale: CGFloat, viewHeight: CGFloat) {
        let wasHidden = isHidden
        let pixel = CGRect(x: source.minX * scale,
                           y: (viewHeight - source.maxY) * scale,
                           width: max(1, source.width * scale),
                           height: max(1, source.height * scale)).integral
        let changed = wasHidden || self.image !== image || pixel != lastPixel
        self.focus = focus
        self.source = source
        self.image = image
        self.scale = scale
        self.viewHeight = viewHeight
        self.lastPixel = pixel
        isHidden = false
        // Drawn into a loupe-sized buffer. `draw(_:)` on this view can run
        // inside the screen-sized hosting layer, and a shadow blur there
        // rasterises the whole display on every pointer move.
        if changed { renderContents() }
    }

    private func renderContents() {
        guard image != nil else { return }
        let pixelScale = max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
        let width = max(1, Int(ceil((Self.box + Self.pad * 2) * pixelScale)))
        let height = max(1, Int(ceil((Self.box + Self.footer + Self.pad * 2) * pixelScale)))
        guard let context = reusableContext(width: width, height: height) else { return }
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.saveGState()
        context.scaleBy(x: pixelScale, y: pixelScale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        drawCard()
        NSGraphicsContext.restoreGraphicsState()
        context.restoreGState()
        layer?.contentsScale = pixelScale
        layer?.contents = context.makeImage()
    }

    private func reusableContext(width: Int, height: Int) -> CGContext? {
        if let scratch, scratch.width == width, scratch.height == height { return scratch }
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        scratch = context
        return context
    }

    private func drawCard() {
        guard let image else { return }
        let pad = Self.pad
        let box = Self.box
        let footerHeight = Self.footer
        let cardRect = CGRect(x: pad, y: pad, width: box, height: box + footerHeight)
        let previewRect = CGRect(x: cardRect.minX, y: cardRect.minY + footerHeight, width: box, height: box)
        let footerRect = CGRect(x: cardRect.minX, y: cardRect.minY, width: box, height: footerHeight)
        let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: 11, yRadius: 11)
        let context = NSGraphicsContext.current?.cgContext

        // The shadow stays inside this small buffer. The pad is larger than the blur.
        context?.saveGState()
        context?.setShadow(offset: CGSize(width: 0, height: -4), blur: 14, color: NSColor.black.withAlphaComponent(0.42).cgColor)
        NSColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 0.90).setFill()
        cardPath.fill()
        context?.restoreGState()

        NSGraphicsContext.saveGraphicsState()
        cardPath.addClip()
        let pixelSource = CGRect(x: source.minX * scale,
                                 y: (viewHeight - source.maxY) * scale,
                                 width: max(1, source.width * scale),
                                 height: max(1, source.height * scale))
        if let crop = image.cropping(to: pixelSource.integral), let context {
            context.interpolationQuality = .none
            context.draw(crop, in: previewRect)
        }
        let cell = box / Self.span
        let centerCell = CGRect(x: previewRect.midX - cell / 2, y: previewRect.midY - cell / 2, width: cell, height: cell)
        NSColor.black.withAlphaComponent(0.32).setStroke()
        let crossOuter = NSBezierPath()
        crossOuter.move(to: CGPoint(x: previewRect.minX, y: previewRect.midY)); crossOuter.line(to: CGPoint(x: centerCell.minX, y: previewRect.midY))
        crossOuter.move(to: CGPoint(x: centerCell.maxX, y: previewRect.midY)); crossOuter.line(to: CGPoint(x: previewRect.maxX, y: previewRect.midY))
        crossOuter.move(to: CGPoint(x: previewRect.midX, y: previewRect.minY)); crossOuter.line(to: CGPoint(x: previewRect.midX, y: centerCell.minY))
        crossOuter.move(to: CGPoint(x: previewRect.midX, y: centerCell.maxY)); crossOuter.line(to: CGPoint(x: previewRect.midX, y: previewRect.maxY))
        crossOuter.lineWidth = 1
        crossOuter.stroke()
        NSColor.white.withAlphaComponent(0.85).setStroke()
        let pixelBox = NSBezierPath(rect: centerCell)
        pixelBox.lineWidth = 1.25
        pixelBox.stroke()

        NSColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 0.88).setFill()
        footerRect.fill()
        NSColor.white.withAlphaComponent(0.12).setFill()
        CGRect(x: footerRect.minX, y: footerRect.maxY - 0.5, width: footerRect.width, height: 0.5).fill()
        if let colour = pixelColour(in: image)?.usingColorSpace(.sRGB) {
            let dotRect = CGRect(x: footerRect.minX + 9, y: footerRect.midY - 5, width: 10, height: 10)
            colour.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
            NSColor.white.withAlphaComponent(0.55).setStroke()
            let dotStroke = NSBezierPath(ovalIn: dotRect)
            dotStroke.lineWidth = 0.75
            dotStroke.stroke()
            let hex = String(format: "#%02X%02X%02X", Int(colour.redComponent * 255), Int(colour.greenComponent * 255), Int(colour.blueComponent * 255))
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium),
                .foregroundColor: NSColor.white.withAlphaComponent(0.92)
            ]
            let size = (hex as NSString).size(withAttributes: attributes)
            (hex as NSString).draw(at: CGPoint(x: dotRect.maxX + 7, y: footerRect.midY - size.height / 2), withAttributes: attributes)
        }
        NSGraphicsContext.restoreGraphicsState()

        NSColor.white.withAlphaComponent(0.28).setStroke()
        let bezel = NSBezierPath(roundedRect: cardRect.insetBy(dx: 0.5, dy: 0.5), xRadius: 10.5, yRadius: 10.5)
        bezel.lineWidth = 1
        bezel.stroke()
    }

    private func pixelColour(in image: CGImage) -> NSColor? {
        let x = Int(focus.x * scale)
        let y = Int((viewHeight - focus.y) * scale)
        guard x >= 0, y >= 0, x < image.width, y < image.height,
              let crop = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        let sampled = pixel.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                          bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard sampled else { return nil }
        return NSColor(srgbRed: CGFloat(pixel[0]) / 255, green: CGFloat(pixel[1]) / 255,
                       blue: CGFloat(pixel[2]) / 255, alpha: 1)
    }
}
