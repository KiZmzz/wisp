import AppKit
import SwiftUI
import UniformTypeIdentifiers
import OSLog

/// A native event surface over the SwiftUI artwork. NSPanel/ScrollView gesture
/// arbitration must not decide whether an application icon can begin a drag.
struct DockDragHandle: NSViewRepresentable {
    let app: InstalledApp
    let iconSize: CGFloat
    let vertical: Bool
    var router: DockController? = nil
    var statusText: String? = nil
    /// A locked bar still opens apps on click, but a drag never starts, so a stray
    /// swipe cannot rearrange the icons.
    var locked: Bool = false
    var activate: () -> Void
    var hover: (Bool) -> Void
    var dragging: (Bool) -> Void
    var targeted: (Bool, Bool) -> Void
    var accept: ([NSItemProvider], Bool) -> Bool
    var move: (String, Bool) -> Bool
    func makeNSView(context: Context) -> DockDragHandleView { DockDragHandleView() }
    func updateNSView(_ view: DockDragHandleView, context: Context) {
        view.applicationID = app.id; view.iconURL = app.url; view.iconSize = iconSize; view.vertical = vertical
        view.locked = locked; view.router = router
        view.activate = activate; view.hover = hover; view.dragging = dragging
        view.targeted = targeted; view.accept = accept
        view.move = move
        view.setAccessibilityLabel(app.name)
        view.toolTip = statusText.map { app.name + " — " + $0 } ?? app.name
        view.setAccessibilityValue(statusText)
    }
}

/// The same native event surface for a bar item that is not an application: the payload is
/// the dock item's own id rather than a bundle identifier. Spacers and folder stacks use
/// it, so everything on the bar can be dragged into a new position.
struct DockItemHandle: NSViewRepresentable {
    let itemID: String
    let iconSize: CGFloat
    let vertical: Bool
    var router: DockController? = nil
    let locked: Bool
    var dragSymbol: String = "rectangle.dashed"
    var label: String = "Item"
    var activate: () -> Void = {}
    var dragging: (Bool) -> Void = { _ in }
    var targeted: (Bool, Bool) -> Void = { _, _ in }
    var accept: ([NSItemProvider], Bool) -> Bool = { _, _ in false }
    var move: (String, Bool) -> Bool = { _, _ in false }
    func makeNSView(context: Context) -> DockDragHandleView { DockDragHandleView() }
    func updateNSView(_ view: DockDragHandleView, context: Context) {
        view.applicationID = itemID; view.iconURL = nil; view.iconSize = iconSize; view.vertical = vertical
        view.locked = locked; view.router = router; view.dragSymbol = dragSymbol
        view.activate = activate; view.hover = { _ in }; view.dragging = dragging
        view.targeted = targeted; view.accept = accept; view.move = move
        view.setAccessibilityLabel(label)
    }
}

/// Set while a drag session this app started is running.
///
/// `NSApp.currentEvent` is not reliable inside `hitTest` during a drag, so the trace uses
/// this flag instead of guessing from the event type.
enum DockDragTrace {
    nonisolated(unsafe) static var active = false
    nonisolated(unsafe) static var startedAt = CFAbsoluteTimeGetCurrent()
    /// Recording is off unless a bench file was requested. The routing flag above is
    /// product behaviour and stays independent of it.
    static var logging: Bool { PerfLog.enabled }
    /// High-frequency callbacks are sampled, not logged one by one.
    nonisolated(unsafe) static var updateTicks = 0
    nonisolated(unsafe) static var hitLogs = 0
    nonisolated(unsafe) static var hitWindow: CFAbsoluteTime = 0
    /// Bounded per time window: a drag hit-tests hundreds of times, and a handful of lines
    /// is what makes the chain readable. Also covers drags that did not start in this app.
    static func shouldLogHit() -> Bool {
        guard logging else { return false }
        let now = CFAbsoluteTimeGetCurrent()
        if now - hitWindow > 2 { hitWindow = now; hitLogs = 0 }
        hitLogs += 1
        return hitLogs <= 6
    }
    static func shouldLogUpdate() -> Bool {
        guard logging else { return false }
        updateTicks += 1
        return updateTicks % 12 == 1
    }
    /// A session that never reported its end must not keep the bar in drag mode: after this
    /// long the flag is ignored, so ordinary clicks cannot be routed to the panel.
    static var live: Bool { active && CFAbsoluteTimeGetCurrent() - startedAt < 30 }
}

class DockDragHandleView: NSView, NSDraggingSource {
    private static let log = Logger(subsystem: "dev.local.DesktopHub", category: "DockDrag")
    static let idType = NSPasteboard.PasteboardType(LauncherDrag.applicationID.identifier)
    var applicationID = ""
    var iconURL: URL?
    var iconSize: CGFloat = 44
    var vertical = false
    var locked = false
    weak var router: DockController?
    /// Symbol used for the drag image when there is no icon file (spacers).
    var dragSymbol = "app"
    var activate: () -> Void = {}
    var hover: (Bool) -> Void = { _ in }
    var dragging: (Bool) -> Void = { _ in }
    var targeted: (Bool, Bool) -> Void = { _, _ in }
    var accept: ([NSItemProvider], Bool) -> Bool = { _, _ in false }
    var move: (String, Bool) -> Bool = { _, _ in false }
    private var down: NSPoint?
    private var didDrag = false
    private var tracking: NSTrackingArea?
    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([Self.idType, .fileURL, .string])
        setAccessibilityElement(true); setAccessibilityRole(.button)
    }
    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // A press in flight when the view leaves the hierarchy loses every later drag event,
        // so this is worth recording — but only when recording was asked for.
        guard DockDragTrace.logging else { return }
        PerfLog.mark("drag.lifecycle", "app=\(applicationID) attached=\(window != nil) armed=\(down != nil)")
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        // Let SwiftUI's existing context menu handle right/control clicks.
        if let event = NSApp.currentEvent,
           event.type == .rightMouseDown || event.type == .rightMouseUp || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) { return nil }
        return super.hitTest(point)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect], owner: self)
        tracking = area; addTrackingArea(area)
    }
    override func resetCursorRects() { addCursorRect(visibleRect, cursor: .arrow) }
    override func cursorUpdate(with event: NSEvent) { if !didDrag { NSCursor.arrow.set() } }
    override func mouseEntered(with event: NSEvent) { if !didDrag { NSCursor.arrow.set() }; hover(true) }
    override func mouseExited(with event: NSEvent) { hover(false) }
    override func mouseDown(with event: NSEvent) {
        down = event.locationInWindow; didDrag = false
        if DockDragTrace.logging { PerfLog.mark("drag.down", "app=\(applicationID) window=\(window?.windowNumber ?? -1)") }
        Self.log.info("down app=\(self.applicationID, privacy: .public)")
    }
    override func mouseDragged(with event: NSEvent) {
        guard !locked else { return }
        guard let down, !didDrag, hypot(event.locationInWindow.x - down.x, event.locationInWindow.y - down.y) >= 4 else { return }
        didDrag = true; dragging(true); hover(false)
        if DockDragTrace.logging { PerfLog.mark("drag.start", "app=\(applicationID)") }
        Self.log.info("start app=\(self.applicationID, privacy: .public)")
        startSession(with: event)
    }
    func startSession(with event: NSEvent) {
        let item = NSPasteboardItem()
        item.setString(applicationID, forType: Self.idType)
        item.setString(applicationID, forType: .string)
        let dragged = NSDraggingItem(pasteboardWriter: item)
        let image = ImageLoader.shared.cached(iconURL, thumbnail: false) ?? NSImage(systemSymbolName: dragSymbol, accessibilityDescription: nil)!
        dragged.setDraggingFrame(NSRect(x: (bounds.width - iconSize) / 2, y: (bounds.height - iconSize) / 2, width: iconSize, height: iconSize), contents: image)
        // The session needs an event that carries a window: without one AppKit cannot resolve
        // the drag's origin window, and every destination lookup then fails silently.
        if DockDragTrace.logging {
            let eventWindow = event.window
            PerfLog.mark("drag.begin", "app=\(applicationID) eventWindow=\(eventWindow?.windowNumber ?? -1) ourWindow=\(window?.windowNumber ?? -1) same=\(eventWindow === window) location=\(Int(event.locationInWindow.x)),\(Int(event.locationInWindow.y)) bounds=\(Int(bounds.width))x\(Int(bounds.height)) registered=\(registeredDraggedTypes.map(\.rawValue).joined(separator: "|"))")
        }
        DockDragTrace.active = true
        DockDragTrace.startedAt = CFAbsoluteTimeGetCurrent()
        router?.noteDragSessionStart()
        let session = beginDraggingSession(with: [dragged], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
        DockDragTrace.updateTicks = 0
        DockDragTrace.hitLogs = 0
        if DockDragTrace.logging {
            PerfLog.mark("drag.session", "types=\(session.draggingPasteboard.types?.map(\.rawValue).joined(separator: "|") ?? "nil") window=\(window?.windowNumber ?? -1) level=\(window?.level.rawValue ?? -1)")
        }
    }
    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        router?.noteDragSessionWillBegin()
        guard DockDragTrace.logging else { return }
        PerfLog.mark("drag.willBegin", "point=\(Int(screenPoint.x)),\(Int(screenPoint.y))")
    }
    override func mouseUp(with event: NSEvent) {
        if DockDragTrace.logging { PerfLog.mark("drag.up", "app=\(applicationID) armed=\(down != nil) dragged=\(didDrag)") }
        if down != nil && !didDrag { activate() }
        down = nil
    }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        let mask: NSDragOperation = context == .withinApplication ? .move : []
        if DockDragTrace.logging {
            PerfLog.mark("drag.sourceMask", "context=\(context == .withinApplication ? "within" : "outside") mask=\(mask.rawValue)")
        }
        return mask
    }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        router?.noteDragSessionEnd()
        down = nil; didDrag = false; dragging(false); targeted(false, false)
        DockDragTrace.active = false
        DockDragTrace.startedAt = CFAbsoluteTimeGetCurrent()
        // An empty operation means the session ended without any destination accepting the
        // drop, which is why the order can be unchanged even though a drag started.
        if DockDragTrace.logging {
            PerfLog.mark("drag.end", "app=\(applicationID) operation=\(operation.rawValue) point=\(Int(screenPoint.x)),\(Int(screenPoint.y))")
        }
        Self.log.info("end operation=\(operation.rawValue)")
    }
    override func accessibilityPerformPress() -> Bool { activate(); return true }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let result = operation(sender)
        if DockDragTrace.logging { PerfLog.mark("drag.handle.entered", "app=\(applicationID) result=\(result.rawValue)") }
        return result
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let result = operation(sender)
        // Called continuously while the pointer moves; sample instead of logging each one.
        if DockDragTrace.shouldLogUpdate() {
            PerfLog.mark("drag.handle.updated", "app=\(applicationID) result=\(result.rawValue)")
        }
        return result
    }
    private func operation(_ sender: NSDraggingInfo) -> NSDragOperation {
        let pasteboard = sender.draggingPasteboard
        let files = pasteboard.availableType(from: [.fileURL]) != nil
        let internalID = pasteboard.availableType(from: [Self.idType]) != nil || (!files && pasteboard.availableType(from: [.string]) != nil)
        let mask = sender.draggingSourceOperationMask
        let operation: NSDragOperation
        if internalID && mask.contains(.move) { operation = .move }
        else if (internalID || files) && mask.contains(.copy) { operation = .copy }
        else if files && mask.contains(.move) { operation = .move }
        else { operation = [] }
        if locked && internalID { return [] }
        targeted(!operation.isEmpty, dropAfter(sender))
        if !operation.isEmpty, pasteboard.string(forType: Self.idType) != nil,
           let point = window?.convertPoint(toScreen: sender.draggingLocation) { router?.previewDrop(at: point) }
        return operation
    }
    private func dropAfter(_ sender: NSDraggingInfo) -> Bool {
        let point = convert(sender.draggingLocation, from: nil)
        return vertical ? point.y < bounds.midY : point.x >= bounds.midX
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { targeted(false, false) }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let result = !operation(sender).isEmpty
        if DockDragTrace.logging { PerfLog.mark("drag.handle.prepare", "app=\(applicationID) result=\(result)") }
        return result
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let after = dropAfter(sender)
        if DockDragTrace.logging {
            PerfLog.mark("drag.handle.perform", "app=\(applicationID) after=\(after) id=\(sender.draggingPasteboard.string(forType: Self.idType) ?? "nil")")
        }
        targeted(false, after)
        Self.log.info("drop target=\(self.applicationID, privacy: .public) after=\(after)")
        if let id = sender.draggingPasteboard.string(forType: Self.idType), let router,
           let point = window?.convertPoint(toScreen: sender.draggingLocation) {
            // Same geometry-based path the panel uses. If the point falls just outside the
            // glass, the icon-relative move is still a valid answer — previously that case
            // returned false and the drop was silently lost.
            guard !locked else { return false }
            return router.commitDrop(id, at: point) || acceptPasteboard(sender.draggingPasteboard, after: after)
        }
        return acceptPasteboard(sender.draggingPasteboard, after: after)
    }
    func acceptPasteboard(_ pasteboard: NSPasteboard, after: Bool) -> Bool {
        // Internal ids are tiny local strings. Do not round-trip them through
        // NSItemProvider while AppKit is still completing its tracking loop.
        if let id = pasteboard.string(forType: Self.idType), !id.isEmpty, id.utf8.count <= 4096 {
            return move(id, after)
        }
        return accept(Self.providers(from: pasteboard), after)
    }
    static func providers(from pasteboard: NSPasteboard) -> [NSItemProvider] {
        if let id = pasteboard.string(forType: idType), !id.isEmpty { return [LauncherDrag.provider(for: id)] }
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        if !urls.isEmpty { return urls.map { NSItemProvider(object: $0 as NSURL) } }
        if let text = pasteboard.string(forType: .string), !text.isEmpty { return [NSItemProvider(object: text as NSString)] }
        return []
    }
}
