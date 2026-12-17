import SwiftUI
import AppKit
import ScreenCaptureKit
import AVFoundation
import HubCore

enum RecordingSourceMode: String, CaseIterable, Identifiable {
    case area, window, screen
    var id: String { rawValue }
    func title(english: Bool) -> String {
        switch self {
        case .area: return english ? "Area" : "区域"
        case .window: return english ? "Window" : "窗口"
        case .screen: return english ? "Display" : "整屏"
        }
    }
    var symbol: String { switch self { case .area: return "rectangle.dashed"; case .window: return "macwindow"; case .screen: return "display" } }
}

struct RecordingScreen {
    let id: UInt32
    let frame: CGRect
    let image: NSImage
    let scale: CGFloat
    var size: CGSize { frame.size }
}

struct RecordingPlan {
    let filter: SCContentFilter
    let displayID: CGDirectDisplayID?
    let sourceRect: CGRect?
    let scale: CGFloat
    let screenFrame: CGRect
    let mode: RecordingSourceMode
    let title: String
    /// The target window for `.window` recordings, used by the on-screen
    /// recording range. Area and display plans derive their range from the
    /// display frame and source rectangle instead.
    let windowID: CGWindowID?
    let windowQuartzFrame: CGRect?

    init(filter: SCContentFilter, displayID: CGDirectDisplayID?, sourceRect: CGRect?,
         scale: CGFloat, screenFrame: CGRect, mode: RecordingSourceMode, title: String,
         windowID: CGWindowID? = nil, windowQuartzFrame: CGRect? = nil) {
        self.filter = filter
        self.displayID = displayID
        self.sourceRect = sourceRect
        self.scale = scale
        self.screenFrame = screenFrame
        self.mode = mode
        self.title = title
        self.windowID = windowID
        self.windowQuartzFrame = windowQuartzFrame
    }
}

@MainActor
final class RecordingSetupSession: ObservableObject {
    let screens: [RecordingScreen]
    let state: HubState
    let windows: [SCWindow]
    @Published var activeIndex = 0
    @Published var mode: RecordingSourceMode = .area
    @Published var selection = CGRect.zero
    @Published var hover: CGRect?
    @Published var selectedWindow: SCWindow?
    @Published var cursor = CGPoint.zero
    init(screens: [RecordingScreen], windows: [SCWindow], state: HubState) {
        self.screens = screens; self.windows = windows; self.state = state
    }
    var active: RecordingScreen? { screens.indices.contains(activeIndex) ? screens[activeIndex] : nil }
    var activeBounds: CGRect { active.map { CGRect(origin: .zero, size: $0.size) } ?? .zero }
    func setMode(_ next: RecordingSourceMode) {
        mode = next
        selectedWindow = nil
        switch next {
        case .screen:
            selection = activeBounds
            hover = nil
        case .area, .window:
            selection = .zero
        }
    }
}

final class RecordingSetupCanvasView: NSView {
    let session: RecordingSetupSession
    let index: Int
    private var anchor = CGPoint.zero
    private var handle: OverlayHandle?
    private var initialSelection = CGRect.zero
    private var dragOrigin = CGPoint.zero
    private var pendingWindow: SCWindow?

    init(session: RecordingSetupSession, index: Int) {
        self.session = session; self.index = index
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private var screen: RecordingScreen { session.screens[index] }
    private var viewBounds: CGRect { CGRect(origin: .zero, size: screen.size) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    private func point(_ event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: min(max(p.x, 0), viewBounds.width), y: min(max(p.y, 0), viewBounds.height))
    }

    override func mouseMoved(with event: NSEvent) {
        let p = point(event)
        session.cursor = p
        if session.activeIndex != index, session.selection.width == 0 { session.activeIndex = index }
        guard session.activeIndex == index else { return }
        if session.mode == .window || session.selection.width == 0 {
            session.hover = window(under: event)?.1
        } else {
            session.hover = nil
        }
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        session.activeIndex = index
        let p = point(event)
        session.cursor = p
        if session.mode == .window {
            if let (window, frame) = window(under: event) {
                session.selectedWindow = window
                session.selection = frame
                session.hover = frame
            }
            needsDisplay = true
            return
        }
        if session.mode == .screen { session.selection = viewBounds; needsDisplay = true; return }
        session.mode = .area
        if session.selection.width > OverlayGeometry.minimumSelection {
            if let hit = OverlayGeometry.handle(at: p, in: session.selection) {
                handle = hit; initialSelection = session.selection; return
            }
            if session.selection.contains(p) {
                dragOrigin = p; initialSelection = session.selection; return
            }
        }
        session.selectedWindow = nil
        session.hover = nil
        initialSelection = .zero
        handle = nil
        anchor = p
        session.selection = CGRect(origin: p, size: .zero)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let p = point(event)
        if let handle {
            session.selection = OverlayGeometry.resize(initialSelection, handle: handle, to: p, within: viewBounds)
        } else if initialSelection.width > 0, session.mode == .area, session.selection.contains(dragOrigin) {
            session.selection = CaptureGeometry.nudged(initialSelection, dx: p.x - dragOrigin.x, dy: p.y - dragOrigin.y, within: viewBounds)
        } else {
            session.selection = OverlayGeometry.rect(from: anchor, to: p, within: viewBounds)
        }
        session.hover = nil
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        handle = nil
        initialSelection = .zero
        if session.mode == .window, session.selection.width < 8 {
            session.selection = session.hover ?? .zero
        }
        if session.mode == .area, session.selection.width < OverlayGeometry.minimumSelection {
            session.selection = .zero
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        screen.image.draw(in: viewBounds)
        let active = session.activeIndex == index
        NSColor.black.withAlphaComponent(0.46).setFill()
        let selection = session.selection
        if active, selection.width > 0 {
            let mask = NSBezierPath(rect: viewBounds); mask.appendRect(selection); mask.windingRule = .evenOdd; mask.fill()
        } else {
            NSBezierPath(rect: viewBounds).fill()
        }
        guard active else { return }
        if let hover = session.hover, selection.width == 0 || session.mode == .window {
            NSColor.controlAccentColor.withAlphaComponent(0.15).setFill(); NSBezierPath(rect: hover).fill()
            NSColor.controlAccentColor.setStroke()
            let outline = NSBezierPath(rect: hover); outline.lineWidth = 1.5; outline.stroke()
        }
        if selection.width > 0 {
            NSColor.controlAccentColor.setStroke()
            let border = NSBezierPath(rect: selection); border.lineWidth = 1.5; border.stroke()
            if session.mode == .area {
                NSColor.controlAccentColor.setFill()
                for handle in OverlayHandle.allCases { NSBezierPath(ovalIn: AnnotationDrawing.handleRect(handle, in: selection)).fill() }
            }
            drawReadout(selection: selection)
        }
    }

    private func drawReadout(selection: CGRect) {
        let drag = session.mode == .window && session.selectedWindow != nil
        let text = drag ? session.state.text("窗口 · 开始录制", "Window · ready") : OverlayGeometry.readout(selection, scale: screen.scale)
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.white]
        let size = (text as NSString).size(withAttributes: attributes)
        let box = CGSize(width: size.width + 16, height: size.height + 8)
        let rect = CGRect(origin: OverlayGeometry.readoutOrigin(for: selection, size: box, within: viewBounds), size: box)
        NSColor.black.withAlphaComponent(0.78).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
        (text as NSString).draw(at: CGPoint(x: rect.minX + 8, y: rect.minY + 4), withAttributes: attributes)
    }

    private func window(under event: NSEvent) -> (SCWindow, CGRect)? {
        let mouse = NSEvent.mouseLocation
        guard let nsScreen = NSScreen.screens.first(where: {
            (($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value) == screen.id
        }), nsScreen.frame.contains(mouse) else { return nil }
        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height ?? nsScreen.frame.height
        let local = CaptureGeometry.localPoint(fromQuartz: CGPoint(x: mouse.x, y: primaryHeight - mouse.y), screenFrame: nsScreen.frame, primaryHeight: primaryHeight)
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        for info in list {
            guard (info[kCGWindowLayer as String] as? Int ?? 0) == 0,
                  (info[kCGWindowOwnerPID as String] as? pid_t) != ownPID,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
                  let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let window = session.windows.first(where: { $0.windowID == id }),
                  window.frame.width > 40, window.frame.height > 40 else { continue }
            let frame = CaptureGeometry.localRect(fromQuartz: window.frame, screenFrame: nsScreen.frame, primaryHeight: primaryHeight)
            if frame.contains(local) { return (window, frame) }
        }
        return nil
    }

    private static func localFrame(of window: SCWindow, screen: RecordingScreen) -> CGRect {
        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height ?? screen.frame.height
        return CaptureGeometry.localRect(fromQuartz: window.frame, screenFrame: screen.frame, primaryHeight: primaryHeight)
    }
}

struct RecordingSetupCanvas: NSViewRepresentable {
    @ObservedObject var session: RecordingSetupSession
    let index: Int
    func makeNSView(context: Context) -> RecordingSetupCanvasView { RecordingSetupCanvasView(session: session, index: index) }
    func updateNSView(_ nsView: RecordingSetupCanvasView, context: Context) { nsView.needsDisplay = true }
}

struct RecordingSetupView: View {
    let controller: RecordingSetupController
    @ObservedObject var session: RecordingSetupSession
    let index: Int
    private var size: CGSize { session.screens[index].size }
    private var active: Bool { session.activeIndex == index }
    private var toolbarWidth: CGFloat { min(920, max(700, size.width - 40)) }

    var body: some View {
        ZStack(alignment: .topLeading) {
            RecordingSetupCanvas(session: session, index: index)
            if active {
                RecordingSetupToolbar(controller: controller, session: session)
                    .frame(width: toolbarWidth)
                    .offset(x: max(12, (size.width - toolbarWidth) / 2), y: 22)
            }
        }.frame(width: size.width, height: size.height)
    }
}

struct RecordingSetupToolbar: View {
    let controller: RecordingSetupController
    @ObservedObject var session: RecordingSetupSession
    init(controller: RecordingSetupController, session: RecordingSetupSession) {
        self.controller = controller; self.session = session
    }
    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Picker("", selection: Binding(get: { session.mode }, set: { session.setMode($0) })) {
                    ForEach(RecordingSourceMode.allCases) { mode in
                        Label(mode.title(english: session.state.english), systemImage: mode.symbol).tag(mode)
                    }
                }.pickerStyle(.segmented).labelsHidden().frame(width: 250)
                Spacer()
                Text(statusText).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                Spacer()
                Button(session.state.text("取消 Esc", "Cancel Esc")) { controller.cancel() }
                Button(session.state.text("开始录制", "Start")) { controller.start() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!controller.canStart)
            }
            HStack(spacing: 14) {
                option("mic.fill", session.state.text("麦克风", "Microphone"), session.state.binding(\.recordMicrophone))
                option("speaker.wave.2.fill", session.state.text("系统声音", "System audio"), session.state.binding(\.recordSystemAudio))
                option("cursorarrow", session.state.text("鼠标指针", "Pointer"), session.state.binding(\.recordCursor))
                option("cursorarrow.click.2", session.state.text("点击效果", "Clicks"), session.state.binding(\.recordMouseClicks))
                Divider().frame(height: 16)
                Picker(session.state.text("格式", "Format"), selection: session.state.binding(\.recordFormat)) {
                    ForEach(RecordingContainer.allCases) { format in Text(format.title).tag(format) }
                }.frame(width: 150)
                Picker(session.state.text("倒计时", "Countdown"), selection: session.state.binding(\.recordCountdown)) {
                    Text(session.state.text("无", "Off")).tag(0); Text("3 s").tag(3); Text("5 s").tag(5)
                }.frame(width: 160)
                Spacer()
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .hubGlassSurface(in: RoundedRectangle(cornerRadius: 14, style: .continuous), showsRim: true, shadowRadius: 14, shadowY: 4)
    }

    private var statusText: String {
        switch session.mode {
        case .area: return session.state.text("拖拽选择录制区域", "Drag to choose an area")
        case .window: return session.state.text("点击要录制的窗口", "Click a window")
        case .screen: return session.state.text("录制当前屏幕", "Recording the display")
        }
    }
    private func option(_ symbol: String, _ title: String, _ binding: Binding<Bool>) -> some View {
        Toggle(isOn: binding) { Label(title, systemImage: symbol).font(.system(size: 11)) }
            .toggleStyle(.button).buttonStyle(.borderless)
            .padding(.horizontal, 7).padding(.vertical, 4)
            .background(binding.wrappedValue ? Color.accentColor.opacity(0.16) : .clear, in: .rect(cornerRadius: 6))
    }
}

@MainActor
final class RecordingSetupController {
    let state: HubState
    let recorder: ScreenRecorder
    private var panels: [NSPanel] = []
    private var session: RecordingSetupSession?
    private var content: SCShareableContent?
    private var monitor: Any?
    private var observer: NSObjectProtocol?
    private var preparing = false
    private var onCancel: (() -> Void)?
    private var onStart: ((RecordingPlan) -> Void)?
    private(set) var isPresenting = false
    var canStart: Bool {
        guard let session else { return false }
        if session.mode == .screen { return true }
        if session.mode == .window { return session.selectedWindow != nil }
        return session.selection.width > 8 && session.selection.height > 8
    }

    init(state: HubState, recorder: ScreenRecorder) { self.state = state; self.recorder = recorder }

    func begin(onStart: @escaping (RecordingPlan) -> Void, onCancel: @escaping () -> Void) {
        guard !isPresenting, !preparing else { cancel(); return }
        self.onStart = onStart; self.onCancel = onCancel
        preparing = true
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                let ownPID = ProcessInfo.processInfo.processIdentifier
                let ownApps = content.applications.filter { $0.processID == ownPID }
                let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height ?? NSScreen.screens.first?.frame.height ?? 0
                var screens: [RecordingScreen] = []
                for screen in NSScreen.screens {
                    guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                          let display = content.displays.first(where: { $0.displayID == number.uint32Value }) else { continue }
                    let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
                    let scale = CGFloat(filter.pointPixelScale)
                    let config = SCStreamConfiguration()
                    config.width = max(2, Int((filter.contentRect.width * scale).rounded()))
                    config.height = max(2, Int((filter.contentRect.height * scale).rounded()))
                    config.showsCursor = false; config.captureResolution = .best
                    if let cg = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) {
                        screens.append(RecordingScreen(id: display.displayID, frame: screen.frame,
                                                      image: NSImage(cgImage: cg, size: screen.frame.size), scale: scale))
                    }
                }
                guard !screens.isEmpty else { throw HubFailure.message(state.text("无法读取屏幕内容。", "Could not read the screen.")) }
                guard self.preparing, !self.isPresenting else { return }
                let windows = content.windows.filter { window in
                    window.windowLayer == 0 && window.frame.width > 40 && window.frame.height > 40 &&
                    window.owningApplication?.processID != ownPID && !(window.owningApplication?.applicationName.isEmpty ?? true)
                }
                self.content = content
                self.preparing = false
                self.present(screens: screens, windows: windows, primaryHeight: primaryHeight)
            } catch {
                guard self.preparing else { return }
                self.preparing = false
                let cancel = self.onCancel
                self.onStart = nil; self.onCancel = nil
                self.state.notice = self.describe(error)
                cancel?()
            }
        }
    }

    func cancel() {
        preparing = false
        finish()
        onCancel?(); onCancel = nil; onStart = nil
    }

    func start() {
        guard let session, let screen = session.active, let content else { return }
        guard canStart else { return }
        let ownApps = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter: SCContentFilter
        let sourceRect: CGRect?
        let title: String
        let displayID: CGDirectDisplayID?
        switch session.mode {
        case .window:
            guard let window = session.selectedWindow else { return }
            filter = SCContentFilter(desktopIndependentWindow: window)
            sourceRect = nil
            title = window.owningApplication?.applicationName ?? window.title ?? state.text("窗口", "Window")
            displayID = nil
        case .area, .screen:
            guard let number = screen.deviceDescriptionNumber, let display = content.displays.first(where: { $0.displayID == number }) else { return }
            filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
            sourceRect = session.mode == .area ? CaptureGeometry.displaySourceRect(selection: session.selection, screenHeight: screen.size.height) : nil
            title = NSScreen.screens.first(where: { $0.frame == screen.frame })?.localizedName ?? state.text("显示器", "Display")
            displayID = display.displayID
        }
        let plan = RecordingPlan(filter: filter, displayID: displayID, sourceRect: sourceRect,
                                 scale: max(1, CGFloat(filter.pointPixelScale)), screenFrame: screen.frame,
                                 mode: session.mode, title: title,
                                 windowID: session.selectedWindow?.windowID,
                                 windowQuartzFrame: session.selectedWindow?.frame)
        let start = onStart
        finish()
        onStart = nil; onCancel = nil
        start?(plan)
    }

    private func present(screens: [RecordingScreen], windows: [SCWindow], primaryHeight: CGFloat) {
        let session = RecordingSetupSession(screens: screens, windows: windows, state: state)
        self.session = session
        let mouse = NSEvent.mouseLocation
        session.activeIndex = screens.firstIndex { $0.frame.contains(mouse) } ?? 0
        if let active = session.active { session.selection = .zero; _ = active }
        isPresenting = true
        for (index, screen) in screens.enumerated() {
            let panel = KeyPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.level = .screenSaver
            panel.becomesKeyOnlyIfNeeded = false
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false; panel.isReleasedWhenClosed = false
            panel.contentView = NSHostingView(rootView: RecordingSetupView(controller: self, session: session, index: index))
            panel.setFrame(screen.frame, display: false)
            panel.alphaValue = 1
            panel.orderFrontRegardless()
            panels.append(panel)
        }
        panels[safe: session.activeIndex]?.makeKeyAndOrderFront(nil)
        panels[safe: session.activeIndex]?.makeKey()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == 53 { self.cancel(); return nil }
            if event.keyCode == 36 || event.keyCode == 76 { self.start(); return nil }
            if [123, 124, 125, 126].contains(event.keyCode), let session = self.session, session.mode == .area, session.selection.width > 0 {
                let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
                let dx: CGFloat = event.keyCode == 123 ? -step : event.keyCode == 124 ? step : 0
                let dy: CGFloat = event.keyCode == 125 ? -step : event.keyCode == 126 ? step : 0
                session.selection = CaptureGeometry.nudged(session.selection, dx: dx, dy: dy, within: session.activeBounds)
                return nil
            }
            return event
        }
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.state.notice = self?.state.text("屏幕布局已变化，请重新选择录制范围。", "The display layout changed; choose the recording range again.") ?? ""; self?.cancel() }
        }
    }

    private func finish() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        panels.forEach { $0.contentView = nil; $0.close() }; panels = []
        session = nil; content = nil; isPresenting = false; preparing = false
    }

    private func describe(_ error: Error) -> String {
        if let sc = error as? SCStreamError, sc.code == .userDeclined {
            return state.text("屏幕录制权限不可用。请在权限中心确认授权。", "Screen Recording access is unavailable. Check the permission centre.")
        }
        return state.text("无法准备录制：", "Could not prepare recording: ") + error.localizedDescription
    }
}

private extension RecordingScreen {
    var deviceDescriptionNumber: CGDirectDisplayID? {
        (NSScreen.screens.first(where: { $0.frame == frame })?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
