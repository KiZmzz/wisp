import SwiftUI
import AppKit
import ScreenCaptureKit
import HubCore

struct OverlayScreen {
    let id: UInt32
    let frame: CGRect
    let scale: CGFloat
    /// The screenshot exactly as ScreenCaptureKit returned it. The overlay's
    /// background layer is fed this image directly: round-tripping through
    /// `NSImage` produced a second full-resolution buffer and made CoreAnimation
    /// copy it again on every present.
    let cgImage: CGImage
    let image: NSImage
    /// Built off the main thread; nil until the shrunken copies are ready.
    let mosaic: MosaicSlot?
    let primaryHeight: CGFloat
    /// Identifies this frozen frame so the host can skip re-assigning the layer
    /// contents when SwiftUI re-runs the view for an unrelated state change.
    let token: Int
    var size: CGSize { frame.size }

    static func placeholder(id: UInt32 = 0, frame: CGRect, scale: CGFloat, primaryHeight: CGFloat) -> OverlayScreen {
        let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        let pixel = context?.makeImage() ?? NSImage(size: NSSize(width: 1, height: 1))
            .cgImage(forProposedRect: nil, context: nil, hints: nil)!
        return OverlayScreen(id: id, frame: frame, scale: scale, cgImage: pixel,
                             image: NSImage(size: NSSize(width: 1, height: 1)),
                             mosaic: nil, primaryHeight: primaryHeight, token: -1)
    }
}

enum CaptureOverlayAction: Sendable { case copy, save, pin, ocr, translate, confirm, longCapture }

enum CaptureOverlayResult {
    case cancelled
    case failed(String)
    case captured(NSImage, CaptureOverlayAction)
    case longCapture(OverlayScreen, CGRect)
}

enum CaptureOverlayMode { case area, window, screen }

@MainActor
final class CaptureOverlaySession: ObservableObject {
    enum Phase: Equatable { case idle, selecting, movingSelection, resizingSelection, drawing, movingMark, resizingMark, editing }

    @Published private(set) var screens: [OverlayScreen]
    let state: HubState
    @Published var activeIndex: Int?
    /// Not `@Published`. While `phase == .selecting` the toolbar is hidden, and
    /// notifying SwiftUI on every drag pixel rebuilt that glass strip and the
    /// full-screen host. Chrome and the dim hole read this rect directly.
    private var selectionStorage = CGRect.zero
    var selection: CGRect {
        get { selectionStorage }
        set {
            guard selectionStorage != newValue else { return }
            switch phase {
            case .selecting, .resizingSelection, .movingSelection:
                // The toolbar reads the rect when the gesture ends (`phase`
                // publishes). Publishing mid-drag rebuilt the full-screen
                // glass strip on every sampled frame.
                break
            default:
                objectWillChange.send()
            }
            selectionStorage = newValue
        }
    }
    /// Not published. The window highlight is drawn by the chrome overlay;
    /// publishing rebuilt the full-screen host every time the pointer crossed a window.
    var hover: CGRect?
    /// Silent while a mark is being dragged. The canvas invalidates that mark's
    /// bounds itself; publishing here rebuilt the toolbar on every pointer event.
    private var marksStorage: [Mark] = []
    var marks: [Mark] {
        get { marksStorage }
        set {
            if phase != .movingMark && phase != .resizingMark { objectWillChange.send() }
            marksStorage = newValue
            annotationRevision &+= 1
        }
    }
    private var draftStorage: Mark?
    var draft: Mark? {
        get { draftStorage }
        set {
            if phase != .drawing { objectWillChange.send() }
            draftStorage = newValue
        }
    }
    @Published var phase: Phase = .idle
    /// Kept non-`@Published` on purpose. The loupe reads it directly, so pointer
    /// movement never invalidates SwiftUI's toolbar or property panel.
    var cursor = CGPoint.zero
    @Published var tool: AnnotationTool = .select
    @Published var color: Color = Color(nsColor: AnnotationPalette.colors[0])
    @Published var text = ""
    @Published var lineWidth: CGFloat = 6
    @Published var fontSize: CGFloat = 16
    @Published var fill: AnnotationFill = .outline
    @Published var fontName = ""
    @Published var mosaicEffect: MosaicEffect = .pixelate
    @Published var mosaicStrength: MosaicStrength = .medium
    @Published var mosaicStyle: MosaicStyle = .region
    /// Counts mouse-downs that reached the canvas. Tests use it to tell
    /// "the drag was accepted" from "the drag landed somewhere else".
    private(set) var inputDowns = 0
    func noteInputDown() { inputDowns += 1 }
    @Published var selectedMarkID: UUID? {
        didSet { if oldValue != selectedMarkID { annotationRevision &+= 1 } }
    }
    @Published var editingMarkID: UUID?
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    private var history = AnnotationHistory()
    private(set) var mode: CaptureOverlayMode = .area
    var excludedWindowNumbers: Set<Int> = []
    var ownWindowFrames: [Int: CGRect] = [:]
    var onUndoOverride: (() -> Void)?
    var onRedoOverride: (() -> Void)?
    var onCheckpointOverride: (() -> Void)?

    func setExternalHistoryState(canUndo: Bool, canRedo: Bool) {
        if self.canUndo != canUndo { self.canUndo = canUndo }
        if self.canRedo != canRedo { self.canRedo = canRedo }
    }

    /// Reuse one session object across captures: replacing the screens in
    /// place keeps SwiftUI's view graph and AppKit's hosting views stable,
    /// which is what repeated open/cancel cycles need to stay flat in memory.
    /// Replaces the frozen frames with 1×1 placeholders. The overlay is hidden
    /// when this runs; the next capture installs fresh pixels through `reuse`.
    func releaseFrozenImages() {
        guard screens.contains(where: { $0.token >= 0 }) else { return }
        screens = screens.map {
            OverlayScreen.placeholder(id: $0.id, frame: $0.frame, scale: $0.scale, primaryHeight: $0.primaryHeight)
        }
        PerfLog.mark("capture.frozen.release", "screens=\(screens.count)")
    }

    func reuse(screens: [OverlayScreen], mode: CaptureOverlayMode, activeIndex: Int) {
        self.screens = screens
        self.mode = mode
        activeIndex_ = activeIndex
        selection = .zero
        marks = []; draft = nil; hover = nil
        selectedMarkID = nil; editingMarkID = nil
        tool = .select; phase = .idle
        history.reset(); refreshHistoryState()
    }
    private var activeIndex_: Int = 0

    /// The selected object drives the active tool and property page, so the
    /// overlay does not need a separate pointer mode.
    var displayedTool: AnnotationTool { selectedMark?.tool ?? tool }
    var propertyTool: AnnotationTool? {
        let shown = displayedTool
        return (shown == .select || shown == .crop) ? nil : shown
    }
    var selectedText: String { selectedMark?.text ?? text }
    var selectedColor: Color { Color(nsColor: selectedMark?.color ?? NSColor(color)) }
    var selectedWidth: CGFloat { selectedMark?.width ?? lineWidth }
    var selectedFontSize: CGFloat { selectedMark?.fontSize ?? fontSize }
    var selectedFill: AnnotationFill { selectedMark?.fill ?? fill }
    var selectedFontName: String { selectedMark?.fontName ?? fontName }
    var selectedMosaicEffect: MosaicEffect { selectedMark?.mosaicEffect ?? mosaicEffect }
    var selectedMosaicStrength: MosaicStrength { selectedMark?.mosaicStrength ?? mosaicStrength }
    var selectedMosaicStyle: MosaicStyle { selectedMark?.mosaicStyle ?? mosaicStyle }
    func usesBrushStroke(for tool: AnnotationTool) -> Bool {
        tool == .pen || (tool == .mosaic && mosaicStyle == .brush)
    }

    func chooseTool(_ next: AnnotationTool) {
        let started = PerfLog.enabled ? CFAbsoluteTimeGetCurrent() : 0
        if selectedMarkID != nil { selectedMarkID = nil }
        if tool != next { tool = next }
        if let mark = marks.last(where: { $0.tool == next }) {
            let nextColor = Color(nsColor: mark.color)
            if color != nextColor { color = nextColor }
            if lineWidth != mark.width { lineWidth = mark.width }
            if fontSize != mark.fontSize { fontSize = mark.fontSize }
            if fontName != mark.fontName { fontName = mark.fontName }
            if fill != mark.fill { fill = mark.fill }
            if mosaicEffect != mark.mosaicEffect { mosaicEffect = mark.mosaicEffect }
            if mosaicStrength != mark.mosaicStrength { mosaicStrength = mark.mosaicStrength }
            if mosaicStyle != mark.mosaicStyle { mosaicStyle = mark.mosaicStyle }
        }
        if PerfLog.enabled { PerfLog.since(started, "capture.tool.click", "tool=\(next.rawValue)") }
    }
    func select(_ mark: Mark) {
        if selectedMarkID != mark.id { selectedMarkID = mark.id }
        let nextColor = Color(nsColor: mark.color)
        if color != nextColor { color = nextColor }
        if lineWidth != mark.width { lineWidth = mark.width }
        if fontSize != mark.fontSize { fontSize = mark.fontSize }
        if fontName != mark.fontName { fontName = mark.fontName }
        if fill != mark.fill { fill = mark.fill }
        if mosaicEffect != mark.mosaicEffect { mosaicEffect = mark.mosaicEffect }
        if mosaicStrength != mark.mosaicStrength { mosaicStrength = mark.mosaicStrength }
        if mosaicStyle != mark.mosaicStyle { mosaicStyle = mark.mosaicStyle }
    }
    func clearSelection(keepTool: Bool = false) {
        selectedMarkID = nil
        if !keepTool { tool = .select }
    }
    func makeMark(tool: AnnotationTool, start: CGPoint, end: CGPoint, points: [CGPoint] = []) -> Mark {
        Mark(tool: tool, start: start, end: end, points: points, color: NSColor(color), text: text,
             width: lineWidth, fontSize: fontSize, fill: fill, fontName: fontName,
             mosaicEffect: mosaicEffect, mosaicStrength: mosaicStrength, mosaicStyle: mosaicStyle)
    }

    init(screens: [OverlayScreen], state: HubState, mode: CaptureOverlayMode) {
        self.screens = screens; self.state = state; self.mode = mode
    }
    deinit { PerfLog.mark("capture.session.deinit", "") }
    var active: OverlayScreen? { activeIndex.flatMap { screens.indices.contains($0) ? screens[$0] : nil } }
    var activeBounds: CGRect { active.map { CGRect(origin: .zero, size: $0.size) } ?? .zero }
    var selectedMark: Mark? { selectedMarkID.flatMap { id in marks.first { $0.id == id } } }
    var nextTagNumber: Int { (marks.compactMap(\.tagNumber).max() ?? 0) + 1 }

    private func refreshHistoryState() {
        guard onUndoOverride == nil else { return }
        canUndo = history.canUndo; canRedo = history.canRedo
    }
    func checkpoint() {
        if let onCheckpointOverride { onCheckpointOverride(); return }
        history.record(marks); refreshHistoryState()
    }
    func undo() {
        if let onUndoOverride { onUndoOverride(); return }
        guard let previous = history.undo(current: marks) else { return }
        marks = previous
        if let id = selectedMarkID, !marks.contains(where: { $0.id == id }) { selectedMarkID = nil }
        draft = nil; refreshHistoryState()
    }
    func redo() {
        if let onRedoOverride { onRedoOverride(); return }
        guard let next = history.redo(current: marks) else { return }
        marks = next
        if let id = selectedMarkID, !marks.contains(where: { $0.id == id }) { selectedMarkID = nil }
        draft = nil; refreshHistoryState()
    }
    func clearAnnotations() {
        guard !marks.isEmpty || selectedMarkID != nil else { return }
        marks = []; selectedMarkID = nil; draft = nil; history.reset(); refreshHistoryState()
    }
    func clearHistory() { history.reset(); refreshHistoryState() }
    func commit(_ mark: Mark, recordingHistory: Bool = true) {
        if recordingHistory { checkpoint() }
        marks.append(mark)
    }
    func replace(_ mark: Mark, recordingHistory: Bool) {
        guard let index = marks.firstIndex(where: { $0.id == mark.id }) else { return }
        if recordingHistory { checkpoint() }
        marks[index] = mark
    }
    func deleteSelected() {
        guard let id = selectedMarkID, let index = marks.firstIndex(where: { $0.id == id }) else { return }
        checkpoint(); marks.remove(at: index); selectedMarkID = nil
    }
    func setColor(_ next: Color) {
        color = next
        guard var mark = selectedMark else { return }
        mark.color = NSColor(next)
        replace(mark, recordingHistory: true)
    }
    func setLineWidth(_ next: CGFloat) {
        lineWidth = next
        guard var mark = selectedMark, mark.tool != .text else { return }
        mark.width = next
        replace(mark, recordingHistory: true)
    }
    func setFontSize(_ next: CGFloat) {
        fontSize = next
        guard var mark = selectedMark, mark.tool == .text || mark.tool == .tag else { return }
        mark.fontSize = next
        replace(mark, recordingHistory: true)
    }
    func setFill(_ next: AnnotationFill) {
        fill = next
        guard var mark = selectedMark, mark.tool.hasFill else { return }
        mark.fill = next
        replace(mark, recordingHistory: true)
    }
    func setFontName(_ next: String) {
        fontName = next
        guard var mark = selectedMark, mark.tool.hasTextStyle else { return }
        mark.fontName = next
        replace(mark, recordingHistory: true)
    }
    func setMosaicEffect(_ next: MosaicEffect) {
        mosaicEffect = next
        guard var mark = selectedMark, mark.tool == .mosaic else { return }
        mark.mosaicEffect = next
        replace(mark, recordingHistory: true)
    }
    func setMosaicStrength(_ next: MosaicStrength) {
        mosaicStrength = next
        guard var mark = selectedMark, mark.tool == .mosaic else { return }
        mark.mosaicStrength = next
        replace(mark, recordingHistory: true)
    }
    func setMosaicStyle(_ next: MosaicStyle) {
        mosaicStyle = next
        guard let mark = selectedMark, mark.tool == .mosaic, mark.mosaicStyle != next else { return }
        // Box and brush are different shapes. Arm the next stroke instead of
        // turning an existing rectangle into a diagonal smear.
        selectedMarkID = nil
    }
    func setShapeType(_ next: AnnotationTool) {
        guard next == .rectangle || next == .ellipse else { return }
        tool = next
        guard var mark = selectedMark, mark.tool == .rectangle || mark.tool == .ellipse else { return }
        mark.tool = next
        replace(mark, recordingHistory: true)
    }
    func text(for mark: Mark) -> String { mark.text }

    /// Only mark writes and changes in selection affect the annotation bitmap.
    /// Tool switches must not hash every stroke or convert every mark's color.
    private(set) var annotationRevision = 0
}

/// Decides when a pooled per-display canvas has to redraw. A display that is
/// not being annotated keeps its last pixels unless it stops being active or
/// receives a new frozen frame; otherwise a mosaic drawn on the previous
/// capture stays visible on that screen.
struct CanvasAnnotationRefresh: Equatable {
    var token: Int
    var active: Bool
    var revision: Int

    static func needsDisplay(previous: Self?, next: Self) -> Bool {
        guard let previous else { return true }
        if previous.token != next.token { return true }
        if previous.active != next.active { return true }
        if next.active && previous.revision != next.revision { return true }
        return false
    }
}

/// The frozen screen is a layer, never a drawn image.
///
/// Three things used to make the first frame expensive: the 4K bitmap went
/// through `NSImage` before reaching the layer, the layer contents were
/// re-assigned on every SwiftUI update, and the dimming mask was filled by the
/// canvas on the CPU for every mouse move. Now the contents are assigned once
/// per frozen frame from the original `CGImage`, and the mask is a shape layer
/// the compositor fills.
private final class FrozenLayerView: NSView {
    private var token = -1
    private var image: CGImage?
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.contentsGravity = .resize
        layer?.magnificationFilter = .linear
        layer?.minificationFilter = .linear
        layer?.isOpaque = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.contents = image }

    /// Drops the frozen bitmap once the overlay is gone. The pooled views stay
    /// attached, but their 4K layer contents no longer keep the capture alive.
    func clear() {
        token = -1
        image = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = nil
        CATransaction.commit()
    }

    /// Assigns the frame only when it actually changed: SwiftUI re-runs this
    /// view for every selection tweak, and a needless `contents` write makes
    /// CoreAnimation copy 33 MB per display each time.
    func apply(_ next: CGImage, token: Int) {
        guard token != self.token else { return }
        self.token = token
        image = next
        let started = CFAbsoluteTimeGetCurrent()
        if let layer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.contents = next
            CATransaction.commit()
        } else {
            needsDisplay = true
        }
        PerfLog.since(started, "capture.layer.contents", "bytes=\(next.width * next.height * 4)")
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Four solid colour bands around the selection. A full-screen even-odd shape
/// layer re-rasterises the whole display every time the hole moves.
final class DimLayerView: NSView {
    private let bands = (0..<4).map { _ in CALayer() }
    private var hole: CGRect?
    private var placedHole: CGRect?
    private var placedBounds = CGRect.null

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        let color = NSColor.black.withAlphaComponent(0.42).cgColor
        for band in bands {
            band.backgroundColor = color
            band.actions = CaptureLayerActions.suppressed
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func makeBackingLayer() -> CALayer {
        let backing = CALayer()
        backing.masksToBounds = true
        for band in bands { backing.addSublayer(band) }
        return backing
    }

    override func layout() {
        super.layout()
        place(force: false)
    }

    /// `hole == nil` dims the whole display.
    func apply(hole: CGRect?) {
        let next = hole.flatMap { $0.width > 1 && $0.height > 1 ? $0 : nil }
        guard next != self.hole else { return }
        self.hole = next
        place(force: true)
    }

    private func place(force: Bool) {
        guard force || bounds != placedBounds || hole != placedHole else { return }
        placedBounds = bounds
        placedHole = hole
        let frames = OverlayGeometry.dimBands(hole: hole, in: bounds)
        for index in bands.indices {
            let frame = index < frames.count ? frames[index] : .zero
            bands[index].frame = frame
            bands[index].isHidden = frame.width < 0.5 || frame.height < 0.5
        }
    }
}

final class CaptureCanvasHostView: NSView {
    private let imageView = FrozenLayerView()
    private let dimView = DimLayerView()
    private let canvas: CaptureCanvasView
    private var token = -1
    private var annotationRefresh: CanvasAnnotationRefresh?

    init(session: CaptureOverlaySession, index: Int, controller: CaptureOverlayController) {
        canvas = CaptureCanvasView(session: session, index: index)
        super.init(frame: .zero)
        canvas.onConfirm = { [weak controller] in controller?.deliver(.confirm) }
        canvas.onRequestOCR = { [weak controller] in controller?.deliver(.ocr) }
        canvas.dimView = dimView
        addSubview(imageView)
        addSubview(dimView)
        addSubview(canvas)
        controller.attach(host: self, index: index)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        imageView.frame = bounds
        dimView.frame = bounds
        canvas.frame = bounds
    }

    func update(screen: OverlayScreen) {
        guard screen.token != token else { return }
        token = screen.token
        imageView.apply(screen.cgImage, token: screen.token)
        // The pooled canvas keeps its last drawing in its own layer. Drop that
        // bitmap when the frozen frame changes so the previous screen's mosaic
        // is gone before the panel becomes opaque. The next draw paints only
        // what belongs on this display.
        discardCanvasDrawing()
        syncDim()
        needsLayout = true
    }

    func syncAnnotations(token: Int, active: Bool, revision: Int) {
        let next = CanvasAnnotationRefresh(token: token, active: active, revision: revision)
        let previous = annotationRefresh
        annotationRefresh = next
        guard CanvasAnnotationRefresh.needsDisplay(previous: previous, next: next) else { return }
        let frameChanged = previous?.token != next.token
        let leftScreen = previous?.active == true && !next.active
        if frameChanged || leftScreen {
            discardCanvasDrawing()
        } else if canvas.tracksAnnotationIncrementally {
            // The drag already invalidated the mark's old and new bounds.
        } else {
            canvas.needsDisplay = true
        }
    }

    func refreshChrome() {
        canvas.refreshChrome()
    }

    /// Removes the annotation bitmap without redrawing the full display. AppKit
    /// refills the layer on the next display pass.
    private func discardCanvasDrawing() {
        canvas.needsDisplay = true
        guard let layer = canvas.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = nil
        CATransaction.commit()
    }

    func syncDim() {
        let active = canvas.isActiveDisplay
        let selection = canvas.currentSelection
        dimView.apply(hole: active && selection.width > 1 ? selection : nil)
    }

    func clearImage() {
        token = -1
        annotationRefresh = nil
        imageView.clear()
        discardCanvasDrawing()
    }
}

struct OverlayCanvasHost: NSViewRepresentable {
    @ObservedObject var session: CaptureOverlaySession
    let index: Int
    let controller: CaptureOverlayController
    func makeNSView(context: Context) -> CaptureCanvasHostView {
        CaptureCanvasHostView(session: session, index: index, controller: controller)
    }
    func updateNSView(_ view: CaptureCanvasHostView, context: Context) {
        guard session.screens.indices.contains(index) else { return }
        let screen = session.screens[index]
        view.update(screen: screen)
        view.syncDim()
        view.refreshChrome()
        view.syncAnnotations(token: screen.token, active: session.activeIndex == index, revision: session.annotationRevision)
    }
}

final class CaptureCanvasView: NSView {
    let session: CaptureOverlaySession
    let index: Int
    var onConfirm: (() -> Void)?
    var onRequestOCR: (() -> Void)?
    weak var dimView: DimLayerView?
    private var anchor = CGPoint.zero
    private var pendingHover: CGRect?
    private var selectionHandle: OverlayHandle?
    private var initialSelection = CGRect.zero
    private var selectionDragOrigin = CGPoint.zero
    private var originalMark: Mark?
    private var markHandle: OverlayHandle?
    private var markEditRecorded = false
    private var textEditor: InlineTextEditor?
    private var editingMarkID: UUID?
    private var editingStart = CGPoint.zero
    private var gestureMoved = false
    private var gestureStartedOnBlank = false
    private enum CursorKind: Equatable { case crosshair, resizeH, resizeV, iBeam, arrow, openHand }
    private var lastCursorKind: CursorKind?
    private let chrome = CaptureChromeOverlay()
    private var hoverQueryInFlight = false
    private var hoverQueryAt: CFAbsoluteTime = 0
    /// One chrome/loupe/dim update per display refresh. Pointer events only
    /// store state; doing the layer work on each event made a high-rate mouse
    /// recommit the screen-sized window several times a frame.
    private var frameLink: CADisplayLink?
    private var frameClock: FrameClock?
    private var visualDirty = false
    private var idleFrameTicks = 0
    private var pendingAnnotation = CGRect.null

    private final class FrameClock: NSObject {
        weak var canvas: CaptureCanvasView?
        @objc func tick(_ link: CADisplayLink) { canvas?.flushOnFrame(link) }
    }

    deinit { frameLink?.invalidate() }

    init(session: CaptureOverlaySession, index: Int) {
        self.session = session
        self.index = index
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        canDrawSubviewsIntoLayer = false
        addSubview(chrome)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private var isActive: Bool { session.activeIndex == index }
    var isActiveDisplay: Bool { isActive }
    var currentSelection: CGRect { session.selection }
    private var screen: OverlayScreen { session.screens[index] }
    private var viewBounds: CGRect { CGRect(origin: .zero, size: screen.size) }

    override func layout() {
        super.layout()
        if chrome.frame != bounds { chrome.frame = bounds }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    private func point(_ event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: min(max(p.x, viewBounds.minX), viewBounds.maxX), y: min(max(p.y, viewBounds.minY), viewBounds.maxY))
    }

    private func clampedToSelection(_ p: CGPoint) -> CGPoint {
        OverlayGeometry.clampPoint(p, to: session.selection)
    }

    private var showsMagnifier: Bool {
        let magnifierPhases: [CaptureOverlaySession.Phase] = [.selecting, .resizingSelection, .movingSelection, .resizingMark]
        return magnifierPhases.contains(session.phase) || (session.selection.width == 0 && session.phase == .idle)
    }

    // MARK: - Mouse

    override func mouseMoved(with event: NSEvent) {
        let p = point(event)
        session.cursor = p
        if session.selection.width == 0 {
            if session.activeIndex != index { session.activeIndex = index }
            scheduleHoverHighlight()
            updateCursor(at: p)
            // The loupe follows the pointer until a selection exists.
            scheduleVisualUpdate()
        } else {
            updateCursor(at: p)
            if session.hover != nil {
                session.hover = nil
                scheduleVisualUpdate()
            }
        }
    }

    private func setCursor(_ kind: CursorKind) {
        guard lastCursorKind != kind else { return }
        lastCursorKind = kind
        switch kind {
        case .crosshair: NSCursor.crosshair.set()
        case .resizeH: NSCursor.resizeLeftRight.set()
        case .resizeV: NSCursor.resizeUpDown.set()
        case .iBeam: NSCursor.iBeam.set()
        case .arrow: NSCursor.arrow.set()
        case .openHand: NSCursor.openHand.set()
        }
    }

    private func updateCursor(at point: CGPoint) {
        guard isActive else { return }
        if session.selection.width > 0 {
            if let handle = OverlayGeometry.handle(at: point, in: session.selection) {
                switch handle {
                case .left, .right: setCursor(.resizeH)
                case .top, .bottom: setCursor(.resizeV)
                default: setCursor(.crosshair)
                }
                return
            }
            if session.selection.contains(point), let hit = mark(at: point) {
                if hit.tool == .text || hit.tool == .tag { setCursor(.iBeam) }
                else if hit.tool == .select { setCursor(.arrow) }
                else { setCursor(.openHand) }
                return
            }
            if session.selection.contains(point), session.tool == .select { setCursor(.openHand); return }
            if session.selection.contains(point), session.tool == .text || session.tool == .tag { setCursor(.iBeam); return }
        }
        setCursor(.crosshair)
    }

    override func mouseDown(with event: NSEvent) {
        session.noteInputDown()
        window?.makeFirstResponder(self)
        let p = point(event)
        session.cursor = p
        PerfLog.mark("capture.mouseDown", "screen=\(index) active=\(session.activeIndex.map(String.init) ?? "none") phase=\(session.phase) point=\(Int(p.x)),\(Int(p.y))")
        gestureMoved = false
        gestureStartedOnBlank = false
        if textEditor != nil { return }

        if session.activeIndex != index {
            session.activeIndex = index
            session.selection = .zero
            session.marks = []
            session.selectedMarkID = nil
            session.clearHistory()
        }
        guard session.activeIndex == index else { return }

        if event.clickCount >= 2, session.selection.width > 1 {
            session.draft = nil
            if let hit = mark(at: p) {
                if hit.tool == .text || hit.tool == .tag { beginEditing(hit) }
                else { session.select(hit) }
                return
            }
            onConfirm?(); return
        }

        if session.selection.width < OverlayGeometry.minimumSelection {
            pendingHover = session.hover ?? Self.window(under: event, screen: screen, session: session, ownPID: ProcessInfo.processInfo.processIdentifier)
            session.hover = nil
            let hadAnnotations = !session.marks.isEmpty || session.draft != nil
            session.marks = []; session.selectedMarkID = nil; session.clearHistory()
            session.selection = CGRect(origin: p, size: .zero)
            session.phase = .selecting
            anchor = p
            if hadAnnotations { needsDisplay = true }
            flushVisualNow()
            return
        }

        if let handle = OverlayGeometry.handle(at: p, in: session.selection) {
            selectionHandle = handle
            initialSelection = session.selection
            session.phase = .resizingSelection
            flushVisualNow()
            return
        }

        guard session.selection.contains(p) else {
            pendingHover = Self.window(under: event, screen: screen, session: session, ownPID: ProcessInfo.processInfo.processIdentifier)
            let hadAnnotations = !session.marks.isEmpty || session.draft != nil
            session.marks = []; session.selectedMarkID = nil; session.clearHistory()
            session.selection = CGRect(origin: p, size: .zero)
            session.phase = .selecting
            anchor = p
            if hadAnnotations { needsDisplay = true }
            flushVisualNow()
            return
        }

        // A mark is always selectable first, whatever tool is active. Holding
        // Option bypasses this so a new mark can be drawn over an existing one.
        if !event.modifierFlags.contains(.option), let hit = mark(at: p) {
            session.select(hit)
            originalMark = hit
            if let handle = OverlayGeometry.handle(at: p, in: hit.bounds.insetBy(dx: -1, dy: -1)) {
                markHandle = handle
                session.phase = .resizingMark
            } else {
                markHandle = nil
                session.phase = .movingMark
            }
            markEditRecorded = false
            selectionDragOrigin = p
            noteAnnotation(hit.bounds)
            flushVisualNow()
            return
        }

        if session.tool == .select {
            gestureStartedOnBlank = true
            session.selectedMarkID = nil
            initialSelection = session.selection
            selectionDragOrigin = p
            session.phase = .movingSelection
        } else {
            gestureStartedOnBlank = true
            session.selectedMarkID = nil
            switch session.tool {
            case .text: beginNewText(at: clampedToSelection(p))
            case .tag:
                let radius = max(10, session.lineWidth * 1.8)
                let inset = min(radius, min(session.selection.width, session.selection.height) / 2)
                let safe = session.selection.insetBy(dx: inset, dy: inset)
                let center = OverlayGeometry.clampPoint(p, to: safe.isEmpty ? session.selection : safe)
                let tag = session.makeMark(tool: .tag, start: center, end: center)
                var numbered = tag
                numbered.tagNumber = session.nextTagNumber
                session.commit(numbered)
                session.select(numbered)
            case .crop:
                break
            case .select:
                break
            default:
                let clamped = clampedToSelection(p)
                let points = (session.usesBrushStroke(for: session.tool) || session.tool != .mosaic) ? [clamped] : []
                session.draft = session.makeMark(tool: session.tool, start: clamped, end: clamped, points: points)
                session.phase = .drawing
            }
        }
        if let draft = session.draft, !CaptureDraftPreview.usesShape(draft) {
            noteAnnotation(draft.bounds)
        }
        flushVisualNow()
    }

    override func mouseDragged(with event: NSEvent) {
        let p = point(event)
        session.cursor = p
        if hypot(p.x - anchor.x, p.y - anchor.y) > 1 || session.phase == .movingMark || session.phase == .resizingMark {
            gestureMoved = true
        }
        switch session.phase {
        case .selecting:
            session.selection = OverlayGeometry.rect(from: anchor, to: p, within: viewBounds)
        case .resizingSelection:
            if let selectionHandle {
                session.selection = OverlayGeometry.resize(initialSelection, handle: selectionHandle, to: p, within: viewBounds)
            }
        case .movingSelection:
            let delta = CGSize(width: p.x - selectionDragOrigin.x, height: p.y - selectionDragOrigin.y)
            session.selection = CaptureGeometry.nudged(initialSelection, dx: delta.width, dy: delta.height, within: viewBounds)
        case .drawing:
            guard var draft = session.draft else { break }
            let previous = draft.bounds
            let clamped = clampedToSelection(p)
            let brush = draft.tool == .pen || (draft.tool == .mosaic && draft.mosaicStyle == .brush)
            if brush {
                let last = draft.points.last ?? draft.start
                draft.end = clamped
                if hypot(clamped.x - last.x, clamped.y - last.y) >= 0.75 {
                    draft.points.append(clamped)
                }
                session.draft = draft
                let reach = max(draft.width, 8)
                let segment = CGRect(x: min(last.x, clamped.x), y: min(last.y, clamped.y),
                                     width: abs(clamped.x - last.x), height: abs(clamped.y - last.y))
                noteAnnotation(segment.insetBy(dx: -reach, dy: -reach))
            } else if CaptureDraftPreview.usesShape(draft) {
                // Rectangle, ellipse, arrow, and region mosaic stay on a shape
                // layer until mouse-up. The bitmap is not touched while the
                // pointer is moving.
                draft.end = clamped
                session.draft = draft
            } else {
                draft.end = clamped
                session.draft = draft
                noteAnnotation(previous.union(draft.bounds))
            }
        case .movingMark:
            guard let originalMark else { break }
            let previous = session.marks.first { $0.id == originalMark.id }?.bounds ?? originalMark.bounds
            if !markEditRecorded, hypot(p.x - selectionDragOrigin.x, p.y - selectionDragOrigin.y) > 1 {
                session.checkpoint(); markEditRecorded = true
            }
            let rawDelta = CGSize(width: p.x - selectionDragOrigin.x, height: p.y - selectionDragOrigin.y)
            let delta = OverlayGeometry.clampedTranslation(for: originalMark.bounds, delta: rawDelta, within: session.selection)
            var moved = originalMark
            moved.move(by: delta)
            session.replace(moved, recordingHistory: false)
            noteAnnotation(previous.union(moved.bounds))
        case .resizingMark:
            guard let originalMark, let markHandle else { break }
            let previous = session.marks.first { $0.id == originalMark.id }?.bounds ?? originalMark.bounds
            if !markEditRecorded { session.checkpoint(); markEditRecorded = true }
            let bounds = originalMark.bounds
            let target = OverlayGeometry.resize(bounds, handle: markHandle, to: p, within: session.selection, minimum: 4)
            var resized = originalMark
            resized.scale(from: bounds, to: target)
            session.replace(resized, recordingHistory: false)
            noteAnnotation(previous.union(resized.bounds))
        case .editing, .idle:
            break
        }
        scheduleVisualUpdate()
    }

    override func mouseUp(with event: NSEvent) {
        let p = point(event)
        if session.phase == .editing {
            flushVisualNow()
            needsDisplay = true
            return
        }
        let painted = session.phase == .drawing || session.phase == .movingMark || session.phase == .resizingMark
        var paintedBounds = CGRect.null
        if session.phase == .movingMark || session.phase == .resizingMark, let originalMark {
            paintedBounds = session.marks.first { $0.id == originalMark.id }?.bounds ?? originalMark.bounds
        }
        switch session.phase {
        case .selecting:
            let small = session.selection.width < OverlayGeometry.minimumSelection || session.selection.height < OverlayGeometry.minimumSelection
            if small {
                if let hover = pendingHover, hover.width > 8, hover.height > 8 { session.selection = hover }
                else { session.selection = .zero }
            }
            pendingHover = nil
        case .drawing:
            if var mark = session.draft {
                let before = mark.bounds
                mark.end = clampedToSelection(p)
                paintedBounds = before.union(mark.bounds)
                if mark.tool == .mosaic, mark.mosaicStyle == .region {
                    mark.points = []
                    if mark.rect.width > 2, mark.rect.height > 2 {
                        session.commit(mark)
                        session.select(mark)
                    } else if !gestureMoved {
                        session.clearSelection()
                    }
                } else {
                    let moved = abs(mark.end.x - mark.start.x) > 2 || abs(mark.end.y - mark.start.y) > 2 || mark.points.count > 2
                    let isStroke = mark.tool == .pen
                    if moved && (isStroke || mark.tool == .arrow || mark.bounds.width > 2 || mark.bounds.height > 2) {
                        session.commit(mark)
                        session.select(mark)
                    } else if !gestureMoved {
                        session.clearSelection()
                    }
                }
            }
            session.draft = nil
        case .movingMark, .resizingMark:
            originalMark = nil; markHandle = nil
        case .movingSelection:
            selectionHandle = nil
            if !gestureMoved {
                session.selectedMarkID = nil
                session.tool = .select
            }
        case .resizingSelection:
            selectionHandle = nil
            if let id = session.selectedMarkID, !session.marks.contains(where: { $0.id == id }) { session.selectedMarkID = nil }
        case .editing, .idle:
            break
        }
        session.phase = .idle
        if painted {
            if paintedBounds.isNull || paintedBounds.isEmpty {
                needsDisplay = true
            } else {
                noteAnnotation(paintedBounds)
            }
        }
        // Phase is idle, so the shape preview hides and the bitmap paints the
        // committed mark in the same frame.
        flushVisualNow()
    }

    /// True while a stroke or mark is being dragged. The bitmap is invalidated
    /// incrementally for that change, so the SwiftUI refresh must not repaint
    /// the whole display on top of it.
    var tracksAnnotationIncrementally: Bool {
        switch session.phase {
        case .drawing, .movingMark, .resizingMark: return true
        default: return false
        }
    }

    func refreshChrome() {
        guard session.screens.indices.contains(index) else { return }
        if chrome.frame != bounds { chrome.frame = bounds }
        let sizing = session.phase == .selecting || session.phase == .resizingSelection || session.phase == .movingSelection
        chrome.present(active: isActive,
                       selection: session.selection,
                       hover: session.hover,
                       cursor: session.cursor,
                       showsGuides: sizing,
                       image: screen.cgImage,
                       imageScale: screen.scale,
                       viewHeight: viewBounds.height,
                       viewBounds: viewBounds,
                       screenFrame: screen.frame,
                       primaryHeight: screen.primaryHeight,
                       showsMagnifier: isActive && showsMagnifier,
                       draft: session.phase == .drawing ? session.draft : nil)
        dimView?.apply(hole: isActive && session.selection.width > 1 ? session.selection : nil)
    }

    private func invalidateAnnotations(_ rect: CGRect) {
        guard !rect.isNull, !rect.isInfinite else { return }
        let dirty = rect.insetBy(dx: -28, dy: -28).intersection(bounds)
        guard dirty.isNull == false, dirty.width > 0.5, dirty.height > 0.5 else { return }
        setNeedsDisplay(dirty)
    }

    private func noteAnnotation(_ rect: CGRect) {
        guard !rect.isNull, !rect.isInfinite else { return }
        pendingAnnotation = pendingAnnotation.isNull ? rect : pendingAnnotation.union(rect)
    }

    /// Stores the latest pointer state and paints it on the next display refresh.
    private func scheduleVisualUpdate() {
        guard !visualDirty else { return }
        visualDirty = true
        idleFrameTicks = 0
        guard ensureFrameClock() else {
            flushVisualNow()
            return
        }
    }

    /// Click and mouse-up paint immediately so the first and last frame are not
    /// deferred to the following refresh.
    private func flushVisualNow() {
        applyPendingVisuals()
    }

    fileprivate func flushOnFrame(_ link: CADisplayLink) {
        guard visualDirty else {
            idleFrameTicks += 1
            if idleFrameTicks > 12 { stopFrameClock() }
            return
        }
        idleFrameTicks = 0
        applyPendingVisuals()
    }

    private func applyPendingVisuals() {
        visualDirty = false
        let dirty = pendingAnnotation
        pendingAnnotation = .null
        refreshChrome()
        if !dirty.isNull { invalidateAnnotations(dirty) }
    }

    private func ensureFrameClock() -> Bool {
        if frameLink != nil { return true }
        guard let screen = window?.screen ?? NSScreen.main else { return false }
        let clock = FrameClock()
        clock.canvas = self
        let link = screen.displayLink(target: clock, selector: #selector(FrameClock.tick(_:)))
        frameClock = clock
        frameLink = link
        link.add(to: .main, forMode: .common)
        PerfLog.mark("capture.frame.clock", "on")
        return true
    }

    private func stopFrameClock() {
        frameLink?.invalidate()
        frameLink = nil
        frameClock = nil
        idleFrameTicks = 0
    }

    /// Copying the on-screen window list takes long enough to hitch a pointer
    /// move. Do it off the main thread, and not on every event.
    private func scheduleHoverHighlight() {
        let now = CFAbsoluteTimeGetCurrent()
        guard !hoverQueryInFlight, now - hoverQueryAt >= 0.08 else { return }
        hoverQueryInFlight = true
        hoverQueryAt = now
        let screen = self.screen
        let session = self.session
        let pid = ProcessInfo.processInfo.processIdentifier
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
            DispatchQueue.main.async {
                guard let self else { return }
                self.hoverQueryInFlight = false
                guard self.session.selection.width == 0, self.session.activeIndex == self.index else { return }
                let hover = Self.window(under: nil, screen: screen, session: session, ownPID: pid, windows: list)
                if self.session.hover != hover {
                    self.session.hover = hover
                    self.scheduleVisualUpdate()
                }
            }
        }
    }

    private func mark(at point: CGPoint) -> Mark? {
        session.marks.reversed().first { $0.contains(point) }
    }

    static func window(under event: NSEvent?, screen: OverlayScreen, session: CaptureOverlaySession, ownPID: pid_t, windows: [[String: Any]]? = nil) -> CGRect? {
        let mouse = NSEvent.mouseLocation
        guard let nsScreen = NSScreen.screens.first(where: { ns in
            (ns.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == screen.id
        }), nsScreen.frame.contains(mouse) else { return nil }
        let list: [[String: Any]]
        if let windows {
            list = windows
        } else if let copied = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            list = copied
        } else {
            return nil
        }
        let local = CaptureGeometry.localPoint(fromQuartz: CGPoint(x: mouse.x, y: screen.primaryHeight - mouse.y),
                                               screenFrame: nsScreen.frame, primaryHeight: screen.primaryHeight)
        let screenBounds = CGRect(origin: .zero, size: nsScreen.frame.size)
        for info in list {
            let windowNumber = info[kCGWindowNumber as String] as? Int ?? 0
            if session.excludedWindowNumbers.contains(windowNumber) { continue }
            let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t ?? 0
            if ownerPID == ownPID {
                guard let appKitFrame = session.ownWindowFrames[windowNumber] else { continue }
                let candidate = CGRect(x: appKitFrame.minX - nsScreen.frame.minX,
                                       y: appKitFrame.minY - nsScreen.frame.minY,
                                       width: appKitFrame.width,
                                       height: appKitFrame.height).intersection(screenBounds)
                if candidate.width > 24, candidate.height > 24, candidate.contains(local) { return candidate }
                continue
            }
            guard (info[kCGWindowLayer as String] as? Int ?? 0) == 0,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
                  let dictionary = info[kCGWindowBounds as String] as? NSDictionary,
                  let quartzFrame = CGRect(dictionaryRepresentation: dictionary),
                  quartzFrame.width > 40, quartzFrame.height > 40 else { continue }
            let candidate = CaptureGeometry.localRect(fromQuartz: quartzFrame, screenFrame: nsScreen.frame, primaryHeight: screen.primaryHeight)
            if candidate.contains(local) { return candidate }
        }
        return nil
    }

    // MARK: - Text

    private func beginNewText(at point: CGPoint) {
        let clamped = clampedToSelection(point)
        editingStart = clamped
        editingMarkID = nil
        session.selectedMarkID = nil
        let container = session.selection.width > 1 ? session.selection : viewBounds
        let width = min(280, max(100, container.maxX - clamped.x - 8))
        let height: CGFloat = min(64, max(28, container.height - 8))
        let desired = CGRect(x: clamped.x, y: clamped.y - height, width: width, height: height)
        let frame = OverlayGeometry.clampedRect(desired, within: container, padding: 4)
        editingStart = CGPoint(x: frame.minX, y: frame.maxY)
        presentTextEditor(frame: frame, text: session.text, markID: nil)
    }

    private func beginEditing(_ mark: Mark) {
        session.select(mark)
        editingStart = CGPoint(x: mark.start.x, y: mark.start.y)
        editingMarkID = mark.id
        let container = session.selection.width > 1 ? session.selection : viewBounds
        let width = max(120, min(320, mark.textSize.width + 24))
        let height = max(48, min(180, mark.textSize.height + 16))
        let desired = CGRect(x: mark.start.x, y: mark.start.y - height, width: width, height: height)
        let frame = OverlayGeometry.clampedRect(desired, within: container, padding: 4)
        presentTextEditor(frame: frame, text: mark.text, markID: mark.id)
    }

    private func presentTextEditor(frame: CGRect, text: String, markID: UUID?) {
        let editor = InlineTextEditor(frame: frame)
        editor.string = text
        editor.font = AnnotationFonts.font(session.fontName, size: max(12, session.fontSize))
        editor.textColor = NSColor(session.color)
        editor.backgroundColor = NSColor.black.withAlphaComponent(0.62)
        editor.drawsBackground = true
        editor.isRichText = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.textContainerInset = NSSize(width: 6, height: 5)
        editor.onCommit = { [weak self] value in self?.commitText(value, markID: markID) }
        editor.onCancel = { [weak self] in self?.cancelText() }
        addSubview(editor)
        textEditor = editor
        editingMarkID = markID
        session.phase = .editing
        window?.makeFirstResponder(editor)
    }

    private func commitText(_ value: String, markID: UUID?) {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        session.text = text
        if let markID, var mark = session.marks.first(where: { $0.id == markID }) {
            if text != mark.text {
                session.checkpoint()
                mark.text = text
                session.replace(mark, recordingHistory: false)
            }
        } else if !text.isEmpty {
            var mark = session.makeMark(tool: .text, start: editingStart, end: editingStart)
            mark.text = text
            session.commit(mark)
            session.select(mark)
        }
        finishText()
    }

    private func cancelText() { finishText() }

    private func finishText() {
        textEditor?.removeFromSuperview(); textEditor = nil
        editingMarkID = nil
        session.editingMarkID = nil
        session.phase = .idle
        needsDisplay = true
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        guard isActive else {
            // This view is layer-backed through the hosting view. Returning
            // without painting leaves the previous capture's mosaic in the layer.
            context.clear(bounds)
            return
        }
        // Only the dirty slice is cleared. Guides, the frame, the loupe, and the
        // size readout live on `chrome` and must not enlarge this rect.
        context.clear(dirtyRect)
        let selection = session.selection

        if selection.width > 0 {
            // Clip all marks to the active capture selection so the overlay is strictly
            // WYSIWYG and annotations can never bleed into the dimmed exterior.
            if let context = NSGraphicsContext.current?.cgContext {
                context.saveGState()
                context.clip(to: selection)
                for mark in session.marks where mark.id != editingMarkID { AnnotationDrawing.draw(mark, mosaic: screen.mosaic?.bank) }
                if let draft = session.draft { AnnotationDrawing.draw(draft, mosaic: screen.mosaic?.bank) }
                context.restoreGState()
            } else {
                for mark in session.marks where mark.id != editingMarkID { AnnotationDrawing.draw(mark, mosaic: screen.mosaic?.bank) }
                if let draft = session.draft { AnnotationDrawing.draw(draft, mosaic: screen.mosaic?.bank) }
            }
            if let id = session.selectedMarkID, let selected = session.marks.first(where: { $0.id == id }) {
                if let context = NSGraphicsContext.current?.cgContext {
                    context.saveGState()
                    context.clip(to: selection.insetBy(dx: -8, dy: -8))
                    AnnotationDrawing.drawSelection(selected)
                    context.restoreGState()
                } else {
                    AnnotationDrawing.drawSelection(selected)
                }
            }
        }
    }
}

final class InlineTextEditor: NSTextView {
    var onCommit: ((String) -> Void)?
    var onCancel: (() -> Void)?
    private var finished = false

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { finish(commit: false); return }
        if event.keyCode == 36, !event.modifierFlags.contains(.shift) { finish(commit: true); return }
        super.keyDown(with: event)
    }
    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if result { finish(commit: true) }
        return result
    }
    private func finish(commit: Bool) {
        guard !finished else { return }
        finished = true
        if commit { onCommit?(string) } else { onCancel?() }
    }
}

enum CaptureOverlayMetrics {
    static let toolbar = CGSize(width: 800, height: 52)
    /// Layout envelope only: the property page keeps its intrinsic width, but
    /// its left edge is locked to the main strip's left edge.
    static let property = CGSize(width: toolbar.width, height: 40)
}

struct CaptureOverlayView: View {
    let controller: CaptureOverlayController
    @ObservedObject var session: CaptureOverlaySession
    let index: Int
    private var toolbarSize: CGSize { CaptureOverlayMetrics.toolbar }
    private var propertySize: CGSize { CaptureOverlayMetrics.property }
    private var size: CGSize { session.screens[index].size }
    private var showsTools: Bool {
        session.activeIndex == index && session.selection.width > 0 && session.phase != .selecting
    }
    private var showsProperties: Bool {
        showsTools && session.propertyTool != nil
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            OverlayCanvasHost(session: session, index: index, controller: controller)
                .frame(width: size.width, height: size.height)
            toolLayer
        }
        .frame(width: size.width, height: size.height)
    }

    /// Update the active button and its inspector in the same transaction.
    /// Keeping `CaptureToolbar` mounted inside the pooled panel (parked off-screen
    /// and non-interactive while hidden) eliminates the ~55 ms cold SwiftUI + Liquid
    /// Glass construction stall right after the user finishes dragging a selection.
    private var toolLayer: some View {
        let layout = showsTools ? self.layout : CaptureGeometry.ToolLayout(toolbar: .zero, panel: .zero)
        return ZStack(alignment: .topLeading) {
            CaptureToolbar(controller: controller, session: session)
                .offset(x: showsTools ? layout.toolbar.minX : -4000,
                        y: showsTools ? size.height - layout.toolbar.maxY : -4000)
                .opacity(showsTools ? 1 : 0)
                .allowsHitTesting(showsTools)
                .accessibilityHidden(!showsTools)
            if showsProperties {
                CapturePropertyPanel(session: session)
                    .offset(x: layout.panel.minX, y: size.height - layout.panel.maxY)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .transaction { $0.animation = nil }
    }

    /// One geometry result drives both strips: the property page cannot drift
    /// from the toolbar, and an edge overflow moves the pair together.
    private var layout: CaptureGeometry.ToolLayout {
        CaptureGeometry.toolLayout(selection: session.selection, toolbarSize: toolbarSize,
                                   panelSize: propertySize, within: session.activeBounds)
    }
}

struct CaptureToolbar: View {
    @ObservedObject var session: CaptureOverlaySession
    var tools: [AnnotationTool] = AnnotationTool.overlayTools
    var showsLongCapture: Bool = true
    var fixedMetrics: Bool = true
    var saveTitle: String? = nil
    var onAction: (CaptureOverlayAction) -> Void
    var onCancel: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let detailGreen = Color(nsColor: AnnotationPalette.accent)

    init(controller: CaptureOverlayController, session: CaptureOverlaySession) {
        self.session = session
        self.tools = AnnotationTool.overlayTools
        self.showsLongCapture = true
        self.fixedMetrics = true
        self.saveTitle = nil
        self.onAction = { controller.deliver($0) }
        self.onCancel = { controller.cancel() }
    }

    init(session: CaptureOverlaySession,
         tools: [AnnotationTool] = AnnotationTool.editorTools,
         showsLongCapture: Bool = false,
         fixedMetrics: Bool = false,
         saveTitle: String? = nil,
         onAction: @escaping (CaptureOverlayAction) -> Void,
         onCancel: @escaping () -> Void) {
        self.session = session
        self.tools = tools
        self.showsLongCapture = showsLongCapture
        self.fixedMetrics = fixedMetrics
        self.saveTitle = saveTitle
        self.onAction = onAction
        self.onCancel = onCancel
    }

    var body: some View {
        HStack(spacing: 3) {
            ForEach(tools) { tool in
                CaptureToolButton(symbol: tool.symbol, text: tool == .text ? "A" : nil,
                                  active: session.displayedTool == tool, enabled: true,
                                  title: name(tool), identifier: "capture.tool.\(tool.rawValue)",
                                  activatesOnPress: true) { session.chooseTool(tool) }
            }
            divider
            CaptureToolButton(symbol: "arrow.uturn.backward", active: false, enabled: session.canUndo,
                              title: session.state.text("撤销", "Undo"), shortcut: "⌘Z",
                              identifier: "capture.action.undo") { session.undo() }
            CaptureToolButton(symbol: "arrow.uturn.forward", active: false, enabled: session.canRedo,
                              title: session.state.text("重做", "Redo"), shortcut: "⇧⌘Z",
                              identifier: "capture.action.redo") { session.redo() }
            divider
            CaptureToolButton(symbol: "text.viewfinder", active: false, enabled: true,
                              title: session.state.text("识字", "Recognize text"),
                              identifier: "capture.action.ocr") { onAction(.ocr) }
            CaptureToolButton(symbol: "character.bubble", active: false, enabled: true,
                              title: session.state.text("翻译", "Translate"),
                              identifier: "capture.action.translate") { onAction(.translate) }
            CaptureToolButton(symbol: "pin", active: false, enabled: true,
                              title: session.state.text("贴图", "Pin"),
                              identifier: "capture.action.pin") { onAction(.pin) }
            if showsLongCapture {
                CaptureToolButton(symbol: "arrow.down.to.line", active: false, enabled: session.marks.isEmpty,
                                  title: session.state.text("长截图", "Scrolling capture"),
                                  identifier: "capture.action.long") { onAction(.longCapture) }
            }
            divider
            CaptureToolButton(symbol: "doc.on.clipboard", active: false, enabled: true,
                              title: session.state.text("复制", "Copy"), shortcut: "⌘C",
                              identifier: "capture.action.copy") { onAction(.copy) }
            CaptureToolButton(symbol: "square.and.arrow.down", active: false, enabled: true,
                              title: saveTitle ?? session.state.text("保存", "Save"), shortcut: "⌘S",
                              identifier: "capture.action.save") { onAction(.save) }
            divider
            CaptureToolButton(symbol: "xmark", active: false, enabled: true, tint: Color(red: 0.92, green: 0.28, blue: 0.26),
                              title: session.state.text("取消", "Cancel"), shortcut: "Esc",
                              identifier: "capture.action.cancel") { onCancel() }
            Button { onAction(.confirm) } label: {
                let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
                ZStack {
                    shape.fill(
                        LinearGradient(
                            colors: [detailGreen.opacity(0.92), detailGreen],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    shape.strokeBorder(.white.opacity(0.32), lineWidth: 0.7)
                    Image(systemName: "checkmark")
                        .font(.system(size: 14.5, weight: .bold))
                        .foregroundStyle(.white)
                }
                .frame(width: 46, height: 34)
                .shadow(color: detailGreen.opacity(0.34), radius: 6, y: 2)
            }
            .buttonStyle(.plain)
            .hoverTip(session.state.text("完成", "Finish"), shortcut: session.state.text("回车 / 双击", "Return / double-click"))
            .accessibilityIdentifier("capture.action.confirm")
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .frame(width: fixedMetrics ? CaptureOverlayMetrics.toolbar.width : nil, height: CaptureOverlayMetrics.toolbar.height)
        .fixedSize(horizontal: !fixedMetrics, vertical: false)
        .hubGlassSurface(
            in: RoundedRectangle(cornerRadius: 16, style: .continuous),
            showsRim: true,
            shadowRadius: 20,
            shadowY: 8,
            shadowOpacityDark: 0.42,
            shadowOpacityLight: 0.20,
            legibilityVeil: true
        )
        .onAppear { PerfLog.mark("capture.toolbar.appear", "buttons=\(tools.count)") }
    }

    var divider: some View {
        Rectangle().fill(Color.primary.opacity(0.11)).frame(width: 0.75, height: 22).padding(.horizontal, 3)
    }
    private func name(_ tool: AnnotationTool) -> String {
        tool.localizedTitle(in: session.state)
    }
}

/// Second-level page: the main strip never reflows when a property changes.
struct CapturePropertyPanel: View {
    @ObservedObject var session: CaptureOverlaySession

    var body: some View {
        CapturePropertyContent(session: session, floating: true)
            .padding(.horizontal, 11).padding(.vertical, 6)
            .frame(height: 40)
            .fixedSize(horizontal: true, vertical: false)
            .hubGlassSurface(
                in: RoundedRectangle(cornerRadius: 13, style: .continuous),
                showsRim: true,
                shadowRadius: 16,
                shadowY: 6,
                shadowOpacityDark: 0.36,
                shadowOpacityLight: 0.16,
                legibilityVeil: true
            )
    }
}

/// Keep the floating inspector's native controls lightweight. The editor window
/// uses its existing SwiftUI controls and focus chain.
private struct OverlayTagNote: NSViewRepresentable {
    let session: CaptureOverlaySession

    final class Coordinator: NSObject, NSTextFieldDelegate {
        let session: CaptureOverlaySession
        init(_ session: CaptureOverlaySession) { self.session = session }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField,
                  (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
            if session.text != field.stringValue { session.text = field.stringValue }
        }
        func controlTextDidEndEditing(_ notification: Notification) {
            controlTextDidChange(notification)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(session) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: session.text)
        field.delegate = context.coordinator
        field.bezelStyle = .roundedBezel
        field.font = .systemFont(ofSize: 11)
        field.usesSingleLineMode = true
        field.setAccessibilityIdentifier("capture.property.note")
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        field.placeholderString = session.state.text("备注", "Note")
        if field.currentEditor() == nil, field.stringValue != session.text { field.stringValue = session.text }
    }
}

private struct OverlayFontPicker: NSViewRepresentable {
    let session: CaptureOverlaySession

    final class Coordinator: NSObject {
        let session: CaptureOverlaySession
        init(_ session: CaptureOverlaySession) { self.session = session }
        @MainActor @objc func choose(_ sender: NSPopUpButton) {
            let index = sender.indexOfSelectedItem
            guard AnnotationFonts.names.indices.contains(index) else { return }
            session.setFontName(AnnotationFonts.names[index])
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(session) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.isBordered = false
        button.font = .systemFont(ofSize: 11)
        button.target = context.coordinator
        button.action = #selector(Coordinator.choose(_:))
        button.setAccessibilityIdentifier("capture.property.font")
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        let titles = AnnotationFonts.names.map { AnnotationFonts.label($0, english: session.state.english) }
        if button.itemTitles != titles {
            button.removeAllItems()
            button.addItems(withTitles: titles)
        }
        let index = AnnotationFonts.names.firstIndex(of: session.selectedFontName) ?? 0
        if button.indexOfSelectedItem != index { button.selectItem(at: index) }
    }
}

/// Shared property controls used by both the floating capture overlay panel
/// and the standalone editor window's native inspector bar.
struct CapturePropertyContent: View {
    @ObservedObject var session: CaptureOverlaySession
    var floating = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var tool: AnnotationTool? { session.propertyTool }

    var body: some View {
        HStack(spacing: 9) {
            if let tool {
                Text(title(tool))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 28, alignment: .leading)
                if tool == .rectangle || tool == .ellipse {
                    shapeType
                    panelDivider
                    fillStyle
                }
                if tool == .mosaic {
                    mosaicStyle
                    panelDivider
                    mosaicEffect
                    panelDivider
                    mosaicStrength
                    if session.selectedMosaicStyle == .brush {
                        panelDivider
                        strokeWidth
                    }
                } else if tool == .text || tool == .tag {
                    if floating {
                        OverlayFontPicker(session: session)
                            .frame(width: 92, height: 26)
                            .hoverTip(session.state.text("字体", "Font"))
                    } else {
                        fontFamily
                    }
                    panelDivider
                    fontSizes
                } else if tool.hasStroke {
                    strokeWidth
                }
                if tool != .mosaic {
                    panelDivider
                    colors
                }
                if tool == .tag, session.selectedMark == nil {
                    Group {
                        if floating {
                            OverlayTagNote(session: session)
                        } else {
                            TextField(session.state.text("备注", "Note"), text: $session.text)
                                .textFieldStyle(.roundedBorder).font(.system(size: 11))
                        }
                    }
                        .frame(width: 116, height: 24)
                        .hoverTip(session.state.text("标签备注", "Label note"))
                        .accessibilityIdentifier("capture.property.note")
                }
            }
        }
    }

    private var shapeType: some View {
        HStack(spacing: 2) {
            PropertyButton(active: session.displayedTool == .rectangle,
                           help: session.state.text("矩形", "Rectangle"), identifier: "capture.property.rectangle") {
                session.setShapeType(.rectangle)
            } label: { Image(systemName: "rectangle").font(.system(size: 14, weight: .medium)) }
            PropertyButton(active: session.displayedTool == .ellipse,
                           help: session.state.text("椭圆", "Ellipse"), identifier: "capture.property.ellipse") {
                session.setShapeType(.ellipse)
            } label: { Image(systemName: "circle").font(.system(size: 14, weight: .medium)) }
        }
    }

    private var fillStyle: some View {
        HStack(spacing: 2) {
            PropertyChip(title: session.state.text("描边", "Outline"), help: session.state.text("描边", "Outline"),
                         identifier: "capture.property.outline", active: session.selectedFill == .outline) {
                session.setFill(.outline)
            }
            PropertyChip(title: session.state.text("填充", "Fill"), help: session.state.text("填充", "Fill"),
                         identifier: "capture.property.fill", active: session.selectedFill == .filled) {
                session.setFill(.filled)
            }
        }
    }

    private var strokeWidth: some View {
        HStack(spacing: 2) {
            ForEach(AnnotationPalette.widths, id: \.self) { width in
                PropertyButton(active: abs(session.selectedWidth - width) < 0.1,
                               help: session.state.text("线宽 \(Int(width)) px", "Line width \(Int(width)) px"),
                               identifier: "capture.property.width\(Int(width))") {
                    session.setLineWidth(width)
                } label: {
                    Capsule().fill(Color.primary.opacity(session.selectedWidth == width ? 0.9 : 0.5))
                        .frame(width: 18, height: max(1.5, width / 3))
                }
            }
        }
    }

    private var fontFamily: some View {
        Menu {
            ForEach(AnnotationFonts.names, id: \.self) { name in
                Button(AnnotationFonts.label(name, english: session.state.english)) {
                    session.setFontName(name)
                }
            }
        } label: {
            HStack(spacing: 3) {
                Text(AnnotationFonts.label(session.selectedFontName, english: session.state.english))
                    .font(.system(size: 11))
                Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold)).foregroundStyle(.secondary)
            }.frame(height: 26).padding(.horizontal, 5)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 92)
        .hoverTip(session.state.text("字体", "Font"))
        .accessibilityIdentifier("capture.property.font")
    }

    private var fontSizes: some View {
        HStack(spacing: 2) {
            ForEach(AnnotationPalette.fontSizes, id: \.self) { size in
                PropertyChip(title: "\(Int(size))", help: session.state.text("字号 \(Int(size))", "Font size \(Int(size))"),
                             identifier: "capture.property.fontSize\(Int(size))",
                             active: abs(session.selectedFontSize - size) < 0.1) {
                    session.setFontSize(size)
                }
            }
        }
    }

    private var mosaicStyle: some View {
        HStack(spacing: 2) {
            PropertyChip(title: session.state.text("框选", "Box"),
                         help: session.state.text("框选一块区域", "Mosaic a rectangle"),
                         identifier: "capture.property.mosaicRegion",
                         active: session.selectedMosaicStyle == .region) {
                session.setMosaicStyle(.region)
            }
            PropertyChip(title: session.state.text("画", "Draw"),
                         help: session.state.text("沿笔迹涂抹", "Paint along a stroke"),
                         identifier: "capture.property.mosaicBrush",
                         active: session.selectedMosaicStyle == .brush) {
                session.setMosaicStyle(.brush)
            }
        }
    }

    private var mosaicEffect: some View {
        HStack(spacing: 2) {
            PropertyChip(title: session.state.text("像素", "Pixel"), help: session.state.text("像素", "Pixel"),
                         identifier: "capture.property.pixelate", active: session.selectedMosaicEffect == .pixelate) {
                session.setMosaicEffect(.pixelate)
            }
            PropertyChip(title: session.state.text("模糊", "Blur"), help: session.state.text("模糊", "Blur"),
                         identifier: "capture.property.blur", active: session.selectedMosaicEffect == .blur) {
                session.setMosaicEffect(.blur)
            }
        }
    }

    private var mosaicStrength: some View {
        HStack(spacing: 2) {
            ForEach(MosaicStrength.allCases) { strength in
                PropertyChip(title: strengthTitle(strength),
                             help: session.state.text("强度：\(strengthTitle(strength))", "Strength: \(strengthTitle(strength))"),
                             identifier: "capture.property.strength\(strength.rawValue)",
                             active: session.selectedMosaicStrength == strength) {
                    session.setMosaicStrength(strength)
                }
            }
        }
    }

    private var colors: some View {
        HStack(spacing: 4) {
            ForEach(Array(AnnotationPalette.colors.enumerated()), id: \.offset) { index, color in
                let isSelected = session.selectedColor == Color(nsColor: color)
                Button { session.setColor(Color(nsColor: color)) } label: {
                    ZStack {
                        Circle()
                            .fill(Color(nsColor: color))
                            .frame(width: 16, height: 16)
                            .overlay(Circle().stroke(Color.primary.opacity(0.22), lineWidth: 0.6))
                        if isSelected {
                            Circle()
                                .stroke(Color.white.opacity(0.95), lineWidth: 1.5)
                                .frame(width: 19.5, height: 19.5)
                            Circle()
                                .stroke(AnnotationPalette.accentColor, lineWidth: 1.8)
                                .frame(width: 22.5, height: 22.5)
                        }
                    }
                    .frame(width: 24, height: 26)
                }
                .buttonStyle(.plain)
                .hoverTip(colorName(color))
                .accessibilityIdentifier("capture.property.color\(index)")
            }
            CustomColorPickerButton(color: session.selectedColor, onChange: { session.setColor($0) })
                .hoverTip(session.state.text("自定义颜色", "Custom colour"))
                .accessibilityIdentifier("capture.property.colorCustom")
        }
    }

    private var panelDivider: some View {
        Rectangle().fill(Color.primary.opacity(0.11)).frame(width: 0.75, height: 20)
    }

    private func title(_ tool: AnnotationTool) -> String {
        switch tool {
        case .rectangle: return session.state.text("形状", "Shape")
        case .ellipse: return session.state.text("形状", "Shape")
        case .arrow: return session.state.text("箭头", "Arrow")
        case .pen: return session.state.text("画笔", "Brush")
        case .text: return session.state.text("文字", "Text")
        case .tag: return session.state.text("标签", "Label")
        case .mosaic: return session.state.text("马赛克", "Mosaic")
        case .redact: return session.state.text("遮挡", "Redact")
        default: return ""
        }
    }
    private func strengthTitle(_ value: MosaicStrength) -> String {
        switch value {
        case .fine: return session.state.text("细", "Fine")
        case .medium: return session.state.text("中", "Medium")
        case .coarse: return session.state.text("粗", "Coarse")
        }
    }
    private func colorName(_ color: NSColor) -> String {
        guard let srgb = color.usingColorSpace(.sRGB) else { return "" }
        let r = Int(srgb.redComponent * 255), g = Int(srgb.greenComponent * 255), b = Int(srgb.blueComponent * 255)
        let names: [(String, String, Int, Int, Int)] = [
            ("红", "Red", 245, 59, 61), ("橙", "Orange", 255, 148, 31), ("黄", "Yellow", 250, 209, 46),
            ("绿", "Green", 61, 199, 97), ("蓝", "Blue", 51, 140, 245), ("紫", "Purple", 168, 82, 235),
            ("白", "White", 255, 255, 255), ("黑", "Black", 0, 0, 0)
        ]
        guard let nearest = names.min(by: {
            abs($0.2 - r) + abs($0.3 - g) + abs($0.4 - b) < abs($1.2 - r) + abs($1.3 - g) + abs($1.4 - b)
        }) else { return "" }
        return session.state.english ? nearest.1 : nearest.0
    }
}

/// Lazily opens `NSColorPanel.shared` only when the user actually clicks the custom
/// swatch. Replacing the eager `NSColorWell` `NSViewRepresentable` removes the synchronous
/// AppKit color-well creation stall on the first annotation tool click.
@MainActor
final class CaptureColorPanelBridge: NSObject {
    static let shared = CaptureColorPanelBridge()
    private var onChange: ((Color) -> Void)?
    private var ownsPanel = false

    func present(color: Color, onChange: @escaping (Color) -> Void) {
        self.onChange = onChange
        self.ownsPanel = true
        let panel = NSColorPanel.shared
        panel.level = .screenSaver
        panel.showsAlpha = false
        panel.isContinuous = true
        panel.color = NSColor(color)
        panel.setTarget(self)
        panel.setAction(#selector(colorDidChange(_:)))
        panel.orderFront(nil)
    }

    func closeIfOwned() {
        guard ownsPanel else { return }
        ownsPanel = false
        onChange = nil
        let panel = NSColorPanel.shared
        panel.setTarget(nil)
        panel.setAction(nil)
        panel.orderOut(nil)
    }

    @objc private func colorDidChange(_ sender: NSColorPanel) {
        onChange?(Color(nsColor: sender.color))
    }
}

private struct CustomColorPickerButton: View {
    let color: Color
    let onChange: (Color) -> Void

    private static let wheelGradient = AngularGradient(
        colors: [.red, .orange, .yellow, .green, .cyan, .blue, .purple, .pink, .red],
        center: .center
    )

    var body: some View {
        Button {
            CaptureColorPanelBridge.shared.present(color: color, onChange: onChange)
        } label: {
            ZStack {
                Circle()
                    .strokeBorder(Self.wheelGradient, lineWidth: 2.4)
                    .frame(width: 20, height: 20)
                Circle()
                    .fill(color)
                    .frame(width: 12, height: 12)
                    .overlay(Circle().stroke(Color.primary.opacity(0.20), lineWidth: 0.5))
            }
            .frame(width: 24, height: 26)
        }
        .buttonStyle(.plain)
    }
}

private struct PropertyChip: View {
    let title: String
    let help: String
    var identifier: String = ""
    let active: Bool
    let action: () -> Void
    @State private var hovered = false
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        Button(action: action) {
            Text(title).font(.system(size: 11.5, weight: active ? .semibold : .medium))
                .frame(minWidth: 28).frame(height: 26).padding(.horizontal, 5)
        }
        .buttonStyle(.plain)
        .foregroundStyle(active ? Color(nsColor: AnnotationPalette.accent) : Color.primary)
        .background(active ? Color(nsColor: AnnotationPalette.accent).opacity(0.16) : (hovered ? Color.primary.opacity(0.08) : .clear),
                    in: shape)
        .overlay(shape.strokeBorder(active ? Color(nsColor: AnnotationPalette.accent).opacity(0.32) : .clear, lineWidth: 0.65))
        .onHover { hovered = $0 }
        .hoverTip(help)
        .accessibilityIdentifier(identifier)
    }
}

private struct PropertyButton<Label: View>: View {
    let active: Bool
    let help: String
    var identifier: String = ""
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    @State private var hovered = false
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        Button(action: action) { label().frame(width: 28, height: 26) }
            .buttonStyle(.plain)
            .foregroundStyle(active ? Color(nsColor: AnnotationPalette.accent) : Color.primary)
            .background(active ? Color(nsColor: AnnotationPalette.accent).opacity(0.16) : (hovered ? Color.primary.opacity(0.08) : .clear),
                        in: shape)
            .overlay(shape.strokeBorder(active ? Color(nsColor: AnnotationPalette.accent).opacity(0.32) : .clear, lineWidth: 0.65))
            .onHover { hovered = $0 }
            .hoverTip(help)
            .accessibilityIdentifier(identifier)
    }
}

/// Select drawing modes on mouse-down. Ordinary commands (save, finish, undo)
/// retain release-to-confirm. AppKit still handles keyboard and AX activation.
private struct CaptureModeTarget: NSViewRepresentable {
    let title: String
    let identifier: String
    let active: Bool
    let activate: () -> Void

    final class PressButton: NSButton {
        var activate: (() -> Void)?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            guard isEnabled else { return }
            trigger()
        }
        @objc func trigger() { activate?() }
    }

    func makeNSView(context: Context) -> PressButton {
        let button = PressButton(frame: .zero)
        button.isBordered = false
        button.title = ""
        button.target = button
        button.action = #selector(PressButton.trigger)
        return button
    }

    func updateNSView(_ button: PressButton, context: Context) {
        button.activate = activate
        button.setAccessibilityLabel(title)
        button.setAccessibilityIdentifier(identifier)
        button.setAccessibilitySelected(active)
    }
}

struct CaptureToolButton: View {
    let symbol: String
    var text: String? = nil
    let active: Bool
    let enabled: Bool
    var tint: Color? = nil
    let title: String
    var shortcut: String? = nil
    let identifier: String
    var compact: Bool = false
    var activatesOnPress = false
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: compact ? 7 : 10, style: .continuous)
        let icon = Group {
            if let text {
                Text(text).font(.system(size: compact ? 14.5 : 17.5, weight: .semibold, design: .rounded))
            } else {
                Image(systemName: symbol).font(.system(size: compact ? 13.5 : 16.5, weight: .medium))
            }
        }.frame(width: compact ? 28 : 37, height: compact ? 26 : 36)
        Group {
            if activatesOnPress {
                icon.accessibilityHidden(true).overlay {
                    CaptureModeTarget(title: title, identifier: identifier, active: active, activate: action)
                        .frame(width: 37, height: 36)
                }
            } else {
                Button(action: action) { icon }.buttonStyle(.plain)
            }
        }
        .disabled(!enabled)
        .foregroundStyle(enabled ? (tint ?? (active ? Color(nsColor: AnnotationPalette.accent) : Color.primary)) : Color.secondary.opacity(0.32))
        .background(active ? Color(nsColor: AnnotationPalette.accent).opacity(0.16) : (hovered && enabled ? Color.primary.opacity(0.08) : .clear),
                    in: shape)
        .overlay(shape.strokeBorder(active ? Color(nsColor: AnnotationPalette.accent).opacity(0.34) : .clear, lineWidth: 0.7))
        .onHover { hovered = $0 }
        .hoverTip(title, shortcut: shortcut)
        .accessibilityIdentifier(identifier)
    }
}

private extension AnnotationPalette {
    static var accentColor: Color { Color(nsColor: accent) }
}

/// One presentation, broken down by the stage that produced it.
///
/// The numbers exist so "the first frame stutters" can be attributed to a
/// stage instead of a guess: capture, conversion, hosting-view creation, layer
/// contents, window ordering, or the CoreAnimation commit.
struct CapturePresentMetrics: Sendable {
    var generation = 0
    var screens = 0
    var warmPool = false
    /// Time spent making DesktopHub active. This is a synchronous handshake
    /// with the app that owned focus; it is part of the open latency but not
    /// part of the render path, so it is reported separately.
    var activate = 0.0
    /// Panel pool creation, measured before the freeze. Only cold opens pay it.
    var pool = 0.0
    var freeze = 0.0
    var convert = 0.0
    var hosts = 0.0
    var contents = 0.0
    var order = 0.0
    var flush = 0.0
    var total = 0.0
    /// Everything after activation: capture, conversion and first frame.
    var render: Double { max(0, total - activate) }
    /// The work that produces the first visible frame, excluding the screen
    /// capture itself (whose duration is ScreenCaptureKit's, not ours).
    var firstFrame: Double { hosts + contents + order + flush }
}

/// Owns the overlay windows and turns the finished selection into an image.
@MainActor
final class CaptureOverlayController {
    private let state: HubState
    private var panels: [NSPanel] = []
    private var hosts: [Int: WeakHost] = [:]
    private var session: CaptureOverlaySession?
    private var monitor: Any?
    private var screenObserver: NSObjectProtocol?
    private var pointerTimer: Timer?
    private var delivering = false
    private var completion: ((CaptureOverlayResult) -> Void)?
    private var previousApplication: NSRunningApplication?
    private var beginTime: CFAbsoluteTime = 0
    /// Incremented for every attempt; a freeze that finishes after a cancel
    /// carries the stale value and is discarded.
    private var attempt = 0
    private var activateMs: Double = 0
    /// Time spent building the panel pool before the freeze (cold opens only).
    private var poolMs: Double = 0
    /// Whether this attempt reused a pool that already existed. Captured before
    /// `preparePool`, because afterwards the pool always exists.
    private var poolWasWarm = false
    private(set) var mode: CaptureOverlayMode = .area

    init(state: HubState) { self.state = state }
    private var presented = false
    var isPresenting: Bool { presented }
    var interactionSession: CaptureOverlaySession? { session }
    private(set) var metrics = CapturePresentMetrics()
    /// Window numbers of the pooled panels, for tests that need to ask the
    /// window server when they are actually on screen.
    var overlayWindowNumbers: [Int] { panels.map { $0.windowNumber } }
    /// True once a panel pool exists; the acceptance step uses this to label a
    /// presentation as cold (hosting views created now) or warm (reused).
    var isPoolWarm: Bool { !panels.isEmpty }

    /// Drops the pooled panels and session so the next capture takes the cold
    /// path again. Acceptance only: normal captures always reuse the pool.
    func resetPool() {
        panels.forEach { $0.close() }
        panels = []
        hosts = [:]
        session = nil
        presented = false
    }

    /// The AppKit host that owns the frozen layer, dim layer and canvas. Kept
    /// weakly so a rebuilt SwiftUI tree cannot leave a stale host pinned.
    private struct WeakHost { weak var value: CaptureCanvasHostView? }
    func attach(host: CaptureCanvasHostView, index: Int) { hosts[index] = WeakHost(value: host) }

    func begin(mode: CaptureOverlayMode,
               completion: @escaping (CaptureOverlayResult) -> Void) {
        if isPresenting { cancel(); return }
        self.mode = mode
        self.completion = completion
        attempt += 1
        let attempt = self.attempt
        // Activate before the freeze so the first drag is not swallowed by
        // application activation when the hotkey fired from another app.
        let frontmost = NSWorkspace.shared.frontmostApplication
        if frontmost?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApplication = frontmost
        }
        let activateStart = CFAbsoluteTimeGetCurrent()
        HubSettingsWindow.activateForOverlay()
        activateMs = (CFAbsoluteTimeGetCurrent() - activateStart) * 1000
        PerfLog.mark("capture.begin", "mode=\(mode) attempt=\(attempt) activate=\(fmtMs(activateMs))")
        beginTime = CFAbsoluteTimeGetCurrent()
        // Screen geometry has to be read on the main thread; the capture and
        // every per-pixel conversion after it run off it.
        let targets = Self.screenTargets()
        // Put the (invisible) panels on screen before the freeze starts, so the
        // window server maps them while ScreenCaptureKit is working. By the
        // time the pixels arrive the windows are already there and the first
        // drag lands instead of hitting the window underneath.
        let poolStart = CFAbsoluteTimeGetCurrent()
        poolWasWarm = !panels.isEmpty
        preparePool(targets)
        let excludedWindowIDs = Set((session?.excludedWindowNumbers ?? []).compactMap { $0 > 0 ? CGWindowID($0) : nil })
        poolMs = (CFAbsoluteTimeGetCurrent() - poolStart) * 1000
        PerfLog.since(poolStart, "capture.pool", "panels=\(panels.count) hosts=\(hosts.count) excluded=\(excludedWindowIDs.count)")
        Task {
            do {
                let started = CFAbsoluteTimeGetCurrent()
                let frozen = try await Self.freeze(targets, excludingWindowIDs: excludedWindowIDs)
                PerfLog.since(started, "capture.freeze", "screens=\(frozen.count)")
                // A cancel that arrived while the freeze was in flight must not
                // resurrect the overlay when the pixels finally land.
                guard attempt == self.attempt, self.completion != nil else {
                    PerfLog.mark("capture.freeze.discarded", "attempt=\(attempt) current=\(self.attempt)")
                    return
                }
                guard !frozen.isEmpty else { throw HubFailure.message(state.text("无法读取屏幕内容。", "Could not read the screen.")) }
                present(frozen)
            } catch {
                guard attempt == self.attempt else { return }
                finish(.failed(Self.describe(error, state: state)))
            }
        }
    }

    func cancel() {
        if presented { finish(.cancelled); return }
        // Cancel during the freeze: drop the in-flight attempt and report the
        // cancellation now, so an immediate reopen is not blocked by `busy`.
        guard let completion else { return }
        attempt += 1
        self.completion = nil
        hidePool()
        PerfLog.mark("capture.cancel.pending", "attempt=\(attempt)")
        completion(.cancelled)
    }

    func deliver(_ action: CaptureOverlayAction) {
        guard presented, !delivering, let session, let screen = session.active,
              session.selection.width > 1, session.selection.height > 1 else { return }
        if action == .longCapture {
            guard session.marks.isEmpty else { return }
            finish(.longCapture(screen, session.selection))
            return
        }
        // Snapshot inputs and dismiss the overlay synchronously BEFORE compositing so
        // clicking Confirm / Copy / Save / Pin / OCR / Translate responds in < 2 ms with
        // zero visible hang on screen.
        let started = CFAbsoluteTimeGetCurrent()
        delivering = true
        let selection = session.selection
        let marks = session.marks
        let scale = screen.scale
        let image = screen.cgImage
        let completion = self.completion
        self.completion = nil
        let previous = self.previousApplication
        self.previousApplication = nil
        dismissPanelsImmediately()
        PerfLog.since(started, "capture.deliver.dismiss", "action=\(action) marks=\(marks.count) selection=\(Int(selection.width))x\(Int(selection.height))")

        // Unannotated captures only need an O(1) CoreGraphics sub-rect crop; finish
        // immediately without task-group scheduling overhead.
        if marks.isEmpty {
            let flattened = Self.flatten(image: image, selection: selection, marks: [], scale: scale)
            delivering = false
            if let flattened {
                PerfLog.since(started, "capture.deliver.complete", "action=\(action) marks=0")
                completion?(.captured(flattened, action))
                restoreFocusIfNeeded(for: .captured(flattened, action), previous: previous)
            } else {
                let failure = CaptureOverlayResult.failed(state.text("无法读取选区图像。", "Could not read the selected image."))
                completion?(failure)
                restoreFocusIfNeeded(for: failure, previous: previous)
            }
            return
        }

        PerfLog.mark("capture.flatten.begin", "marks=\(marks.count) selection=\(Int(selection.width))x\(Int(selection.height))")
        Task { [weak self] in
            guard let self else { return }
            let flattened: NSImage? = await withTaskGroup(of: NSImage?.self) { group in
                group.addTask {
                    await Task.detached(priority: .userInitiated) {
                        Self.flatten(image: image, selection: selection, marks: marks, scale: scale)
                    }.value
                }
                group.addTask {
                    try? await Task.sleep(for: .seconds(4))
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
            PerfLog.mark("capture.flatten.end", "ms=\(Int((CFAbsoluteTimeGetCurrent() - started) * 1000)) image=\(flattened != nil)")
            self.delivering = false
            guard let flattened else {
                PerfLog.mark("capture.flatten.timeout", "marks=\(marks.count)")
                let failure = CaptureOverlayResult.failed(self.state.text("图像处理超时，请重试。", "Image processing timed out; try again."))
                completion?(failure)
                self.restoreFocusIfNeeded(for: failure, previous: previous)
                return
            }
            PerfLog.since(started, "capture.deliver.complete", "action=\(action) marks=\(marks.count) size=\(Int(flattened.size.width))x\(Int(flattened.size.height))")
            let result = CaptureOverlayResult.captured(flattened, action)
            completion?(result)
            self.restoreFocusIfNeeded(for: result, previous: previous)
        }
    }

    /// Synchronously hides all overlay panels and drops GPU layer contents without triggering
    /// a synchronous SwiftUI view-tree rebuild on the click frame.
    private func dismissPanelsImmediately() {
        attempt += 1
        stopInputDiagnostics()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        pointerTimer?.invalidate(); pointerTimer = nil
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        panels.forEach { $0.orderOut(nil) }
        presented = false
        TooltipController.shared.hide()
        CaptureColorPanelBridge.shared.closeIfOwned()
        // Drop the 4K/5K frozen layers and SwiftUI session screens on the next main-loop
        // turn after the panels are already hidden, so texture teardown never stalls the
        // button-click frame. Guarded by `dismissedAttempt` so a rapid reopen is untouched.
        let dismissedAttempt = attempt
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.presented, self.attempt == dismissedAttempt else { return }
            self.hosts.values.forEach { $0.value?.clearImage() }
            self.session?.releaseFrozenImages()
        }
    }

    private func restoreFocusIfNeeded(for result: CaptureOverlayResult, previous: NSRunningApplication?) {
        let returnsFocus: Bool
        switch result {
        case .cancelled, .failed: returnsFocus = true
        case .captured(_, let action):
            returnsFocus = (action == .copy || action == .save || action == .confirm)
        case .longCapture: returnsFocus = false
        }
        if returnsFocus, let previous, previous.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previous.activate(options: [])
        }
    }

    /// Builds or reuses the panel pool and puts it on screen at 0.01 alpha.
    ///
    /// A screen-sized panel needs 30–140 ms between ordering it front and the
    /// window server compositing it. Clicks in that gap go to the window
    /// underneath, which is exactly how the first drag was being lost. Doing
    /// the ordering before the freeze hides the mapping behind the capture.
    private func preparePool(_ targets: [ScreenTarget]) {
        guard !targets.isEmpty else { return }
        let placeholders = targets.map {
            OverlayScreen.placeholder(id: $0.id, frame: $0.frame, scale: $0.scale, primaryHeight: $0.primaryHeight)
        }
        let session: CaptureOverlaySession
        if let existing = self.session {
            existing.reuse(screens: placeholders, mode: mode, activeIndex: 0)
            session = existing
        } else {
            session = CaptureOverlaySession(screens: placeholders, state: state, mode: mode)
            self.session = session
        }
        if !panels.isEmpty, panels.count != placeholders.count {
            panels.forEach { $0.close() }
            panels = []
            hosts = [:]
        }
        if panels.isEmpty {
            for index in placeholders.indices {
                let panel = KeyPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                panel.level = .screenSaver
                // A screen-sized frame change is otherwise animated, and the
                // window is only partially on screen while it grows: clicks
                // during that time fall through to the window underneath.
                panel.animationBehavior = .none
                panel.becomesKeyOnlyIfNeeded = false
                panel.hidesOnDeactivate = false
                panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
                // Clear while the freeze is in flight. An opaque black panel here
                // would tint the screenshot. It becomes opaque only after the
                // pixels exist, so dragging does not recomposite a transparent
                // screen-sized window.
                panel.isOpaque = false
                panel.backgroundColor = .clear
                panel.hasShadow = false
                panel.isReleasedWhenClosed = false
                let hosting = NSHostingView(rootView: AnyView(CaptureOverlayView(controller: self, session: session, index: index)))
                hosting.canDrawSubviewsIntoLayer = false
                hosting.frame = NSRect(origin: .zero, size: placeholders[index].frame.size)
                panel.contentView = hosting
                panels.append(panel)
            }
        }
        for (index, screen) in placeholders.enumerated() {
            guard let panel = panels[safe: index] else { continue }
            panel.setFrame(screen.frame, display: false)
            panel.contentView?.frame = NSRect(origin: .zero, size: screen.frame.size)
            panel.contentView?.autoresizingMask = [.width, .height]
            // Reused panels were opaque for the previous drag. Put them back to
            // clear before the next freeze, or the capture picks up a black veil.
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.alphaValue = 0.01
            panel.ignoresMouseEvents = true
            panel.orderFrontRegardless()
        }
        for panel in panels.dropFirst(placeholders.count) { panel.orderOut(nil) }
        for index in placeholders.indices { panels[safe: index]?.contentView?.layoutSubtreeIfNeeded() }
        let excludedNumbers = Set(panels.map(\.windowNumber)).union(
            NSApp.windows.filter { $0.sharingType == .none || $0.level == .screenSaver }.map(\.windowNumber)
        )
        var ownFrames: [Int: CGRect] = [:]
        for win in NSApp.windows where win.isVisible && win.alphaValue > 0.05 && !excludedNumbers.contains(win.windowNumber) {
            if let dockContent = win.contentView as? DockPanelContent {
                let bar = dockContent.barScreenRect
                if !bar.isEmpty { ownFrames[win.windowNumber] = bar }
            } else if win.frame.width > 40 && win.frame.height > 40 {
                ownFrames[win.windowNumber] = win.frame
            }
        }
        session.excludedWindowNumbers = excludedNumbers
        session.ownWindowFrames = ownFrames
    }

    /// Takes the prepared (invisible) panels off screen without touching the
    /// completion handler.
    private func hidePool() {
        panels.forEach { $0.orderOut(nil) }
        presented = false
    }

    private func present(_ frozen: [FrozenScreen]) {
        guard completion != nil else { return }
        let started = CFAbsoluteTimeGetCurrent()
        var m = CapturePresentMetrics()
        m.generation = metrics.generation + 1
        m.screens = frozen.count
        m.warmPool = poolWasWarm
        m.activate = activateMs
        m.pool = poolMs
        // `NSImage` here is a thin wrapper over the same `CGImage`; it exists for
        // the editor and long-capture paths, not for the overlay's background.
        let convertStart = CFAbsoluteTimeGetCurrent()
        var screens: [OverlayScreen] = []
        screens.reserveCapacity(frozen.count)
        for item in frozen {
            screens.append(OverlayScreen(id: item.target.id, frame: item.target.frame, scale: item.target.scale,
                                         cgImage: item.image,
                                         image: NSImage(cgImage: item.image, size: item.target.frame.size),
                                         mosaic: item.mosaic, primaryHeight: item.target.primaryHeight,
                                         token: Self.nextToken()))
        }
        PerfLog.since(convertStart, "capture.present.convert", "screens=\(screens.count)")
        m.convert = (CFAbsoluteTimeGetCurrent() - convertStart) * 1000

        let mouse = NSEvent.mouseLocation
        let activeIndex = screens.firstIndex { $0.frame.contains(mouse) } ?? 0
        // Build or reuse the pool first. The panels go on screen at zero alpha
        // here, so the window server finishes mapping them while the freeze is
        // still running; without that, a drag that starts as the overlay
        // appears is delivered to whatever window is underneath.
        let hostStart = CFAbsoluteTimeGetCurrent()
        preparePool(frozen.map(\.target))
        PerfLog.since(hostStart, "capture.present.hosts", "panels=\(panels.count) hosts=\(hosts.count)")
        m.hosts = (CFAbsoluteTimeGetCurrent() - hostStart) * 1000
        guard let session = self.session else { return }
        presented = true
        session.reuse(screens: screens, mode: mode, activeIndex: activeIndex)
        session.activeIndex = activeIndex

        // Assign the 4K contents before the window can be seen. On a warm pool
        // this is the only per-open texture work.
        let contentsStart = CFAbsoluteTimeGetCurrent()
        for (index, screen) in screens.enumerated() { hosts[index]?.value?.update(screen: screen) }
        PerfLog.since(contentsStart, "capture.present.contents", "screens=\(screens.count)")
        m.contents = (CFAbsoluteTimeGetCurrent() - contentsStart) * 1000

        let orderStart = CFAbsoluteTimeGetCurrent()
        for index in screens.indices {
            guard let panel = panels[safe: index] else { continue }
            // The window is already mapped; this only makes it visible and
            // clickable, which is the first frame a person can act on.
            panel.ignoresMouseEvents = false
            panel.isOpaque = true
            panel.backgroundColor = .black
            panel.alphaValue = 1
        }
        for panel in panels.dropFirst(screens.count) { panel.orderOut(nil) }
        // A global hotkey can fire while another application is frontmost. The
        // overlay needs key status for Esc/Return and for clicks on a secondary
        // display; non-activating panels alone are not enough in that state.
        HubSettingsWindow.activateForOverlay()
        if let active = screens[safe: activeIndex] {
            if mode == .screen {
                session.selection = CGRect(origin: .zero, size: active.size)
            } else if mode == .window {
                session.hover = CaptureCanvasView.window(under: nil, screen: active, session: session, ownPID: ProcessInfo.processInfo.processIdentifier)
            }
            panels[safe: activeIndex]?.makeKeyAndOrderFront(nil)
            panels[safe: activeIndex]?.makeKey()
        }
        PerfLog.since(orderStart, "capture.present.order", "panels=\(panels.count)")
        m.order = (CFAbsoluteTimeGetCurrent() - orderStart) * 1000

        // Commit the layer work explicitly and time it. Left implicit, this cost
        // lands on the next run-loop turn, which is the first visible frame.
        let flushStart = CFAbsoluteTimeGetCurrent()
        CATransaction.flush()
        PerfLog.since(flushStart, "capture.present.flush", "screens=\(screens.count)")
        m.flush = (CFAbsoluteTimeGetCurrent() - flushStart) * 1000
        m.total = (CFAbsoluteTimeGetCurrent() - beginTime) * 1000
        m.freeze = max(0, m.total - m.activate - m.pool - m.convert - m.hosts - m.contents - m.order - m.flush)
        metrics = m
        PerfLog.mark("capture.present.metrics",
                     "gen=\(m.generation) warm=\(m.warmPool ? 1 : 0) screens=\(m.screens) total=\(fmtMs(m.total)) activate=\(fmtMs(m.activate)) pool=\(fmtMs(m.pool)) render=\(fmtMs(m.render)) freeze=\(fmtMs(m.freeze)) convert=\(fmtMs(m.convert)) hosts=\(fmtMs(m.hosts)) contents=\(fmtMs(m.contents)) order=\(fmtMs(m.order)) flush=\(fmtMs(m.flush))")
        PerfLog.since(started, "capture.present", "active=\(activeIndex) panels=\(panels.map { Int($0.windowNumber) }) visible=\(panels.map { $0.isVisible }) hosts=\(hosts.count) frames=\(panels.map { NSStringFromRect($0.frame) })")
        PerfLog.mark("capture.present.windowserver",
                     panels.map { panel in
                         let size = Self.windowServerSize(panel.windowNumber)
                         return "\(Int(panel.windowNumber)):\(size.map { "\(Int($0.width))x\(Int($0.height))" } ?? "absent")/want\(Int(panel.frame.width))x\(Int(panel.frame.height))"
                     }.joined(separator: " | "))
        probeMapping(generation: m.generation)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let session = self.session else { return event }
            return self.handle(event, session: session) ? nil : event
        }
        // AppKit does not make a non-activating panel key merely because the
        // pointer entered it. Tracking the pointer here lets a click on any
        // display reach that display's overlay instead of being lost.
        let timer = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.followPointer() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pointerTimer = timer
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.finish(.failed(self?.state.text("屏幕布局已变化，截图已取消。", "The display layout changed; capture cancelled.") ?? "Display layout changed.")) }
        }
        PerfLog.mark("capture.present.state",
                     "active=\(NSApp.isActive) key=\(NSApp.keyWindow.map { Int($0.windowNumber) } ?? -1) "
                     + "panels=\(panels.map { "\(Int($0.windowNumber)):v=\($0.isVisible ? 1 : 0):k=\($0.isKeyWindow ? 1 : 0):canKey=\($0.canBecomeKey ? 1 : 0)" }) "
                     + "firstResponder=\(NSApp.keyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "none")")
        PerfLog.mark("capture.present.windows",
                     NSApp.windows.filter(\.isVisible).map { window in
                         "\(Int(window.windowNumber)):\(type(of: window)):L\(window.level.rawValue):"
                         + "\(Int(window.frame.minX)),\(Int(window.frame.minY)),\(Int(window.frame.width))x\(Int(window.frame.height))"
                     }.joined(separator: " | "))
        startInputDiagnostics()
    }

    // MARK: - Input diagnostics

    private var inputMonitor: Any?
    private var inputLogRemaining = 0
    private var stateObservers: [NSObjectProtocol] = []

    /// Records where the first mouse events of a presentation actually go.
    ///
    /// "The first drag is sometimes lost" cannot be fixed by guessing: the log
    /// has to say whether the event reached the app at all, which window owned
    /// it, which view was hit, and what the session state was at that moment.
    /// Only active while `PerfLog` is writing, so shipping has no cost.
    private func startInputDiagnostics() {
        guard PerfLog.enabled else { return }
        stopInputDiagnostics()
        inputLogRemaining = 30
        inputMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            self?.logInputEvent(event)
            return event
        }
        let center = NotificationCenter.default
        let names: [Notification.Name] = [NSApplication.didBecomeActiveNotification,
                                          NSApplication.didResignActiveNotification,
                                          NSWindow.didBecomeKeyNotification,
                                          NSWindow.didResignKeyNotification]
        for name in names {
            stateObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self else { return }
                let window = note.object as? NSWindow
                if let window, !self.panels.contains(where: { $0 === window }) { return }
                PerfLog.mark("capture.state",
                             "\(name.rawValue.split(separator: ".").last ?? "?") win=\(window.map { Int($0.windowNumber) } ?? -1) active=\(NSApp.isActive) key=\(NSApp.keyWindow.map { Int($0.windowNumber) } ?? -1)")
            })
        }
    }

    private func stopInputDiagnostics() {
        if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
        inputMonitor = nil
        stateObservers.forEach { NotificationCenter.default.removeObserver($0) }
        stateObservers = []
    }

    private func logInputEvent(_ event: NSEvent) {
        guard inputLogRemaining > 0 else { return }
        if inputLogRemaining == 30 || event.type == .leftMouseDown {
            logWindowServerOrder(tag: event.type == .leftMouseDown ? "down" : "present")
        }
        inputLogRemaining -= 1
        let window = event.window
        let hit = window?.contentView?.hitTest(event.locationInWindow)
        let selection = session?.selection ?? .zero
        PerfLog.mark("capture.input",
                     "type=\(event.type.rawValue) win=\(window.map { Int($0.windowNumber) } ?? -1) "
                     + "level=\(window?.level.rawValue ?? -1) wframe=\(window.map { "\(Int($0.frame.minX)),\(Int($0.frame.minY)),\(Int($0.frame.width))x\(Int($0.frame.height))" } ?? "-") "
                     + "key=\(window?.isKeyWindow ?? false) active=\(NSApp.isActive) "
                     + "hit=\(hit.map { String(describing: type(of: $0)) } ?? "nil") "
                     + "phase=\(session.map { String(describing: $0.phase) } ?? "none") "
                     + "sel=\(Int(selection.width))x\(Int(selection.height)) pt=\(Int(event.locationInWindow.x)),\(Int(event.locationInWindow.y))")
    }

    private nonisolated static func windowServerSize(_ number: Int) -> CGSize? {
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        for info in list where (info[kCGWindowNumber as String] as? Int) == number {
            let bounds = (info[kCGWindowBounds as String] as? NSDictionary)
                .flatMap { CGRect(dictionaryRepresentation: $0) } ?? .zero
            return bounds.size
        }
        return nil
    }

    /// How long after `present` the window server reports the panel at its full
    /// size. That is the first frame a person can see, and therefore the first
    /// frame they can act on.
    private func probeMapping(generation: Int) {
        guard PerfLog.enabled, let panel = panels.first else { return }
        let number = panel.windowNumber
        let wanted = panel.frame.size
        let started = CFAbsoluteTimeGetCurrent()
        Task { @MainActor in
            for _ in 0..<100 {
                if Self.windowServerSize(number) == wanted {
                    PerfLog.since(started, "capture.mapped", "gen=\(generation)")
                    return
                }
                try? await Task.sleep(for: .milliseconds(3))
            }
            PerfLog.mark("capture.mapped", "gen=\(generation) timeout")
        }
    }

    /// The window server's own stacking order, which is what decides who gets
    /// a click. AppKit's `isVisible` is a client-side flag and can disagree.
    private func logWindowServerOrder(tag: String) {
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        let own = list.filter { ($0[kCGWindowOwnerPID as String] as? pid_t) == getpid() }
        PerfLog.mark("capture.windowserver", "tag=\(tag) " + own.map { info in
            let number = (info[kCGWindowNumber as String] as? Int) ?? 0
            let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
            let alpha = (info[kCGWindowAlpha as String] as? Double) ?? 1
            let bounds = (info[kCGWindowBounds as String] as? NSDictionary)
                .flatMap { CGRect(dictionaryRepresentation: $0) } ?? .zero
            return "\(number):L\(layer):a\(String(format: "%.2f", alpha)):\(Int(bounds.width))x\(Int(bounds.height))"
        }.joined(separator: " | "))
    }

    private func followPointer() {
        guard presented, let session, phaseAllowsPointerFocus(session.phase) else { return }
        let mouse = NSEvent.mouseLocation
        if NSColorPanel.shared.isVisible, NSColorPanel.shared.frame.contains(mouse) { return }
        // Cooperative activation can be deferred when the hotkey came from
        // another app; without an active app the panel cannot become key and
        // the first drag is consumed by activation instead.
        if !NSApp.isActive { HubSettingsWindow.activateForOverlay() }
        guard let index = session.screens.firstIndex(where: { $0.frame.contains(mouse) }), let panel = panels[safe: index] else { return }
        if session.selection.width == 0, session.activeIndex != index {
            session.activeIndex = index
        }
        if NSApp.keyWindow !== panel, panel.isVisible {
            PerfLog.mark("capture.pointer.key", "screen=\(index) active=\(session.activeIndex.map(String.init) ?? "none") previous=\(NSApp.keyWindow.map { "\($0.windowNumber)" } ?? "none")")
            panel.makeKeyAndOrderFront(nil)
            panel.makeKey()
        }
    }

    private func phaseAllowsPointerFocus(_ phase: CaptureOverlaySession.Phase) -> Bool {
        // Only when nothing is being dragged: re-ordering the panel mid-gesture
        // makes AppKit drop the remaining drag events, which turned a full-area
        // selection into whatever the first few points covered.
        phase == .idle
    }

    private func handle(_ event: NSEvent, session: CaptureOverlaySession) -> Bool {
        PerfLog.mark("capture.key", "code=\(event.keyCode) presented=\(presented) keyWindow=\(NSApp.keyWindow.map { Int($0.windowNumber) } ?? -1)")
        guard presented else { return false }
        if NSApp.keyWindow?.firstResponder is NSTextView { return false }
        if event.keyCode == 53 {
            // Escape unwinds one editing layer at a time: the selected object,
            // then the drawing tool, and only then the whole capture.
            if session.selectedMarkID != nil { session.clearSelection() }
            else if session.tool != .select { session.tool = .select }
            else { cancel() }
            return true
        }
        if event.keyCode == 36 || event.keyCode == 76 { deliver(.confirm); return true }
        if event.modifierFlags.contains(.command) {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "z": event.modifierFlags.contains(.shift) ? session.redo() : session.undo(); return true
            case "c": deliver(.copy); return true
            case "s": deliver(.save); return true
            case "a": session.selectedMarkID = session.marks.last?.id; return true
            default: break
            }
        }
        if event.keyCode == 51 || event.keyCode == 117 { session.deleteSelected(); return true }
        if event.keyCode == 48 {
            let tools = AnnotationTool.overlayTools
            let current = tools.firstIndex(of: session.displayedTool)
            let next = event.modifierFlags.contains(.shift)
                ? ((current ?? 0) + tools.count - 1) % tools.count
                : ((current ?? -1) + 1) % tools.count
            session.chooseTool(tools[next])
            return true
        }
        if session.selection.width > 0, [123, 124, 125, 126].contains(event.keyCode) {
            let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
            let dx: CGFloat = event.keyCode == 123 ? -step : event.keyCode == 124 ? step : 0
            let dy: CGFloat = event.keyCode == 125 ? -step : event.keyCode == 126 ? step : 0
            if var selected = session.selectedMark {
                let clamped = OverlayGeometry.clampedTranslation(
                    for: selected.bounds,
                    delta: CGSize(width: dx, height: dy),
                    within: session.selection
                )
                guard clamped.width != 0 || clamped.height != 0 else { return true }
                session.checkpoint()
                selected.move(by: clamped)
                session.replace(selected, recordingHistory: false)
            } else if event.modifierFlags.contains(.option) {
                let handle: OverlayHandle
                if dx < 0 { handle = .left } else if dx > 0 { handle = .right } else if dy < 0 { handle = .bottom } else { handle = .top }
                session.selection = CaptureGeometry.resized(session.selection, handle: handle, by: CGSize(width: dx, height: dy), within: session.activeBounds)
            } else {
                session.selection = CaptureGeometry.nudged(session.selection, dx: dx, dy: dy, within: session.activeBounds)
            }
            return true
        }
        return false
    }

    private func finish(_ result: CaptureOverlayResult) {
        dismissPanelsImmediately()
        delivering = false
        let completion = self.completion; self.completion = nil
        PerfLog.mark("capture.finish", "result=\(String(describing: result).prefix(60)) appWindows=\(NSApp.windows.count)")
        completion?(result)
        let previous = previousApplication
        previousApplication = nil
        restoreFocusIfNeeded(for: result, previous: previous)
    }

    // MARK: - Pixels

    private final class CaptureGate: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if claimed { return false }
            claimed = true; return true
        }
    }

    private nonisolated static func captureImageWithTimeout(_ filter: SCContentFilter, _ configuration: SCStreamConfiguration) async -> CGImage? {
        let gate = CaptureGate()
        return await withCheckedContinuation { continuation in
            Task.detached(priority: .userInitiated) {
                let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
                if gate.claim() { continuation.resume(returning: image) }
            }
            Task.detached {
                try? await Task.sleep(for: .seconds(2.5))
                if gate.claim() { continuation.resume(returning: nil) }
            }
        }
    }

    private static func screenTargets() -> [ScreenTarget] {
        let screens = NSScreen.screens
        let primaryHeight = screens.first(where: { $0.frame.origin == .zero })?.frame.height ?? screens.first?.frame.height ?? 0
        return screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return ScreenTarget(id: number.uint32Value, frame: screen.frame,
                                scale: screen.backingScaleFactor, primaryHeight: primaryHeight)
        }
    }

    private static func nextToken() -> Int {
        nextTokenValue += 1
        return nextTokenValue
    }
    private nonisolated(unsafe) static var nextTokenValue = 0

    private nonisolated static func freeze(_ targets: [ScreenTarget], excludingWindowIDs: Set<CGWindowID>) async throws -> [FrozenScreen] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let excludedWindows = content.windows.filter { excludingWindowIDs.contains($0.windowID) }
        var plans: [(target: ScreenTarget, filter: SCContentFilter, configuration: SCStreamConfiguration)] = []
        for target in targets {
            guard let display = content.displays.first(where: { $0.displayID == target.id }) else { continue }
            let filter = SCContentFilter(display: display, excludingWindows: excludedWindows)
            let scale = CGFloat(filter.pointPixelScale)
            let configuration = SCStreamConfiguration()
            configuration.width = Int((filter.contentRect.width * scale).rounded())
            configuration.height = Int((filter.contentRect.height * scale).rounded())
            configuration.showsCursor = false
            configuration.captureResolution = .best
            // 8-bit BGRA. A wider pixel buffer would stay allocated for the whole capture.
            configuration.pixelFormat = kCVPixelFormatType_32BGRA
            plans.append((ScreenTarget(id: target.id, frame: target.frame, scale: scale,
                                       primaryHeight: target.primaryHeight), filter, configuration))
        }
        guard !plans.isEmpty else { throw HubFailure.message("没有可截取的显示器。") }
        var images: [Int: CGImage] = [:]
        await withTaskGroup(of: (Int, CGImage?).self) { group in
            for (index, plan) in plans.enumerated() {
                group.addTask {
                    let started = CFAbsoluteTimeGetCurrent()
                    let image = await captureImageWithTimeout(plan.filter, plan.configuration)
                    PerfLog.since(started, "capture.freeze.screen", "id=\(plan.target.id) ok=\(image != nil) size=\(image.map { "\($0.width)x\($0.height)" } ?? "none")")
                    return (index, image)
                }
            }
            for await (index, image) in group {
                if let image { images[index] = image }
            }
        }
        var result: [FrozenScreen] = []
        for (index, plan) in plans.enumerated() {
            guard let image = images[index] else { continue }
            // The shrunken mosaic copies are built alongside the presentation.
            // Nothing draws them until the user picks the mosaic tool, so
            // blocking the first frame on them was pure latency.
            let slot = MosaicSlot()
            let displaySize = plan.target.frame.size
            let id = plan.target.id
            Task.detached(priority: .utility) {
                let started = CFAbsoluteTimeGetCurrent()
                slot.store(MosaicBank.make(from: image, displaySize: displaySize))
                PerfLog.since(started, "capture.mosaic", "id=\(id)")
            }
            result.append(FrozenScreen(target: plan.target, image: image, mosaic: slot))
        }
        if result.isEmpty { throw HubFailure.message("无法读取显示器内容。") }
        return result
    }

    private static func describe(_ error: Error, state: HubState) -> String {
        if let sc = error as? SCStreamError, sc.code == .userDeclined {
            return state.text("屏幕录制权限不可用。请在权限中心确认授权后重试。", "Screen Recording access is unavailable. Check the permission centre and retry.")
        }
        return state.text("屏幕冻结失败：", "Screen freeze failed: ") + error.localizedDescription
    }

    private nonisolated static func flatten(image: CGImage, selection: CGRect, marks: [Mark], scale: CGFloat) -> NSImage? {
        let viewHeight = CGFloat(image.height) / scale
        let crop = OverlayGeometry.cropRect(selection: selection, viewHeight: viewHeight, scale: scale,
                                            imageSize: CGSize(width: image.width, height: image.height))
        guard crop.width > 1, crop.height > 1, let cropped = image.cropping(to: crop) else { return nil }
        let output = NSImage(cgImage: cropped, size: CGSize(width: crop.width / scale, height: crop.height / scale))
        guard !marks.isEmpty else { return output }
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: cropped.width, pixelsHigh: cropped.height,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return output }
        let pixelRect = CGRect(x: 0, y: 0, width: cropped.width, height: cropped.height)
        let mosaic = marks.contains(where: { $0.tool == .mosaic }) ? MosaicBank.make(from: cropped) : nil
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
        context.cgContext.draw(cropped, in: pixelRect)
        for mark in marks {
            var copy = mark
            copy.start = OverlayGeometry.markPoint(mark.start, selection: selection, scale: scale)
            copy.end = OverlayGeometry.markPoint(mark.end, selection: selection, scale: scale)
            copy.points = mark.points.map { OverlayGeometry.markPoint($0, selection: selection, scale: scale) }
            copy.width = mark.width * scale
            copy.fontSize = mark.fontSize * scale
            AnnotationDrawing.draw(copy, mosaic: mosaic)
        }
        NSGraphicsContext.restoreGraphicsState()
        let rendered = NSImage(size: output.size); rendered.addRepresentation(rep)
        return rendered
    }
}

/// Screen geometry as read on the main thread, before any capture work starts.
private struct ScreenTarget: Sendable {
    let id: UInt32
    let frame: CGRect
    let scale: CGFloat
    let primaryHeight: CGFloat
}

/// One frozen display: the untouched screenshot plus the mosaic copies that are
/// still being prepared.
private struct FrozenScreen: Sendable {
    let target: ScreenTarget
    let image: CGImage
    let mosaic: MosaicSlot
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

private func fmtMs(_ value: Double) -> String { String(format: "%.1f", value) }
