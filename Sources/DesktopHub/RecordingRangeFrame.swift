import AppKit
import Combine

/// A passive outline that shows what is being recorded. It is one clear
/// non-activating panel per display, ignores every mouse event, is excluded
/// from screen capture by both the stream's application filter and
/// `sharingType = .none`, and is removed as soon as recording leaves the live
/// phases.
@MainActor
final class RecordingRangeFrame {
    /// Acceptance only: makes the outline visible to the review recorder.
    static var acceptanceSharingEnabled = false
    private let state: HubState
    private let recorder: ScreenRecorder
    private var panels: [NSPanel] = []
    private var views: [RangeFrameView] = []
    private var timer: Timer?
    private var phaseSubscription: AnyCancellable?
    private var hasShown = false

    private(set) var range: CGRect?
    private(set) var windowID: CGWindowID?
    private(set) var isVisible = false
    var panelCount: Int { panels.count }
    var currentPhase: ScreenRecorder.Phase { recorder.phase }
    var ignoresMouseEvents: Bool { !panels.isEmpty && panels.allSatisfy(\.ignoresMouseEvents) }

    init(state: HubState, recorder: ScreenRecorder) {
        self.state = state
        self.recorder = recorder
    }

    func show() {
        if panels.isEmpty { buildPanels() }
        guard !panels.isEmpty else { return }
        hasShown = true
        isVisible = true
        update()
        for (index, panel) in panels.enumerated() {
            panel.orderFrontRegardless()
            PerfLog.mark("record.range.show", "screen=\(index) frame=\(NSStringFromRect(panel.frame)) level=\(panel.level.rawValue) ignoresMouse=\(panel.ignoresMouseEvents) sharing=\(panel.sharingType.rawValue) demo=\(Self.acceptanceSharingEnabled)")
        }
        // Static areas/screens need no polling at all: the phase subscription
        // redraws once for record/pause, and the window server keeps the static
        // outline. Only a window can move, so only then is a low-rate timer
        // needed (and it is still skipped when the frame is unchanged).
        phaseSubscription = recorder.$phase.removeDuplicates().sink { [weak self] phase in
            Task { @MainActor in self?.phaseChanged(phase) }
        }
        if recorder.rangeSpec?.mode == .window, timer == nil {
            let timer = Timer(timeInterval: 0.20, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.update() }
            }
            timer.tolerance = 0.06
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }

    func hide() {
        timer?.invalidate(); timer = nil
        phaseSubscription?.cancel(); phaseSubscription = nil
        panels.forEach { $0.orderOut(nil); $0.contentView = nil; $0.close() }
        panels = []; views = []
        hasShown = false
        isVisible = false
        range = nil
        windowID = nil
        PerfLog.mark("record.range.hide", "phase=\(String(describing: recorder.phase))")
    }

    private func phaseChanged(_ phase: ScreenRecorder.Phase) {
        guard hasShown else { return }
        guard phase == .preparing || phase == .recording || phase == .paused else {
            hide(); return
        }
        update()
    }

    private func update() {
        guard hasShown else { return }
        let phase = recorder.phase
        guard phase == .preparing || phase == .recording || phase == .paused else {
            hide(); return
        }
        guard let spec = recorder.rangeSpec else { hide(); return }
        windowID = spec.windowID
        var rect = spec.rect
        if spec.mode == .window {
            guard let id = spec.windowID, let frame = Self.appKitFrame(ofWindow: id) else {
                // The target is closed or minimized. Remove the visible outline
                // immediately; the recorder itself will stop and save/clean up.
                range = nil
                views.forEach { $0.apply(range: nil, phase: phase, state: state) }
                return
            }
            rect = frame
        }
        range = rect
        views.forEach { $0.apply(range: rect, phase: phase, state: state) }
    }

    private func buildPanels() {
        for screen in NSScreen.screens {
            let panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.level = .screenSaver
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.hidesOnDeactivate = false
            panel.ignoresMouseEvents = true
            panel.sharingType = Self.acceptanceSharingEnabled ? .readWrite : .none
            panel.animationBehavior = .none
            panel.isReleasedWhenClosed = false
            panel.becomesKeyOnlyIfNeeded = true
            let view = RangeFrameView(screenFrame: screen.frame)
            panel.contentView = view
            panel.setFrame(screen.frame, display: false)
            panels.append(panel)
            views.append(view)
        }
    }

    private static func appKitFrame(ofWindow id: CGWindowID) -> CGRect? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        guard let info = list.first(where: { ($0[kCGWindowNumber as String] as? Int).map(CGWindowID.init) == id }),
              let dictionary = info[kCGWindowBounds as String] as? NSDictionary,
              let quartz = CGRect(dictionaryRepresentation: dictionary) else { return nil }
        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: quartz.minX, y: primaryHeight - quartz.maxY, width: quartz.width, height: quartz.height)
    }
}

private final class RangeFrameView: NSView {
    private let screenFrame: CGRect
    private var range: CGRect?
    private var phase: ScreenRecorder.Phase = .preparing
    private weak var state: HubState?

    init(screenFrame: CGRect) {
        self.screenFrame = screenFrame
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override var isOpaque: Bool { false }

    func apply(range: CGRect?, phase: ScreenRecorder.Phase, state: HubState) {
        guard range != self.range || phase != self.phase else { return }
        self.range = range
        self.phase = phase
        self.state = state
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let range else { return }
        let local = range.offsetBy(dx: -screenFrame.minX, dy: -screenFrame.minY)
        guard local.intersects(bounds) else { return }
        let paused = phase == .paused
        let colour = paused ? NSColor.systemOrange : NSColor.systemRed
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: bounds).addClip()
        let path = NSBezierPath(rect: local.insetBy(dx: 1, dy: 1))
        path.lineWidth = 2
        if paused {
            let pattern: [CGFloat] = [6, 4]
            path.setLineDash(pattern, count: pattern.count, phase: 0)
        }
        colour.withAlphaComponent(0.92).setStroke()
        path.stroke()
        NSGraphicsContext.restoreGraphicsState()

        let title: String
        switch phase {
        case .paused: title = state?.text("已暂停", "Paused") ?? "Paused"
        case .recording: title = state?.text("录制中", "Recording") ?? "Recording"
        default: title = state?.text("准备中", "Preparing") ?? "Preparing"
        }
        drawBadge(title: title, colour: colour, localRange: local)
    }

    private func drawBadge(title: String, colour: NSColor, localRange: CGRect) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let textSize = (title as NSString).size(withAttributes: attributes)
        let box = CGSize(width: textSize.width + 26, height: textSize.height + 8)
        let intersection = localRange.intersection(bounds)
        var origin = CGPoint(x: intersection.minX + 8, y: intersection.maxY - box.height - 8)
        if origin.y < bounds.minY + 6 { origin.y = intersection.minY + 8 }
        origin.x = min(max(origin.x, bounds.minX + 6), bounds.maxX - box.width - 6)
        origin.y = min(max(origin.y, bounds.minY + 6), bounds.maxY - box.height - 6)
        let rect = CGRect(origin: origin, size: box)
        NSColor.black.withAlphaComponent(0.72).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
        colour.setFill()
        NSBezierPath(ovalIn: CGRect(x: rect.minX + 8, y: rect.midY - 3, width: 6, height: 6)).fill()
        (title as NSString).draw(at: CGPoint(x: rect.minX + 18, y: rect.minY + 4), withAttributes: attributes)
    }
}
