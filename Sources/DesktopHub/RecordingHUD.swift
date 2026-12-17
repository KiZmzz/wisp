import AppKit
import Combine

/// A floating control strip for an active recording. It is excluded from the
/// capture by the stream's application filter and is draggable by its
/// background.
///
/// The strip is AppKit rather than SwiftUI on purpose: it is the one surface
/// that must accept clicks while ScreenCaptureKit is delivering frames. A
/// SwiftUI hosting view performs hit testing through its global update lock on
/// every mouse-down, and on this macOS build a second pause/resume click could
/// wait on that lock forever. AppKit buttons have no such path.
@MainActor
final class RecordingHUD {
    /// Acceptance only: makes the strip visible to the review recorder.
    static var acceptanceSharingEnabled = false
    private var panel: NSPanel?
    private var content: RecordingHUDView?
    private let state: HubState
    private let recorder: ScreenRecorder

    init(state: HubState, recorder: ScreenRecorder) {
        self.state = state; self.recorder = recorder
    }

    func show() {
        if panel == nil {
            let size = NSSize(width: 390, height: 46)
            let host = KeyPanel(contentRect: NSRect(origin: .zero, size: size),
                                styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            host.level = .screenSaver
            host.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
            host.isOpaque = false
            host.backgroundColor = .clear
            host.hasShadow = true
            host.isReleasedWhenClosed = false
            host.isMovableByWindowBackground = true
            host.sharingType = Self.acceptanceSharingEnabled ? .readWrite : .none
            let view = RecordingHUDView(state: state, recorder: recorder)
            view.frame = NSRect(origin: .zero, size: size)
            view.autoresizingMask = [.width, .height]
            host.contentView = view
            panel = host
            content = view
        }
        guard let panel, let content else { return }
        panel.sharingType = Self.acceptanceSharingEnabled ? .readWrite : .none
        content.start()
        let target = screen(for: recorder.hudScreenFrame)
        let visible = target?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let size = panel.frame.size
        panel.setFrame(NSRect(x: visible.midX - size.width / 2, y: visible.maxY - size.height - 14,
                              width: size.width, height: size.height), display: false)
        panel.orderFrontRegardless()
        PerfLog.mark("record.hud.show", "frame=\(NSStringFromRect(panel.frame)) sharing=\(panel.sharingType.rawValue) demo=\(Self.acceptanceSharingEnabled)")
    }

    var isVisible: Bool { panel?.isVisible == true }

    func hide() {
        content?.stopUpdates()
        panel?.orderOut(nil)
    }

    private func screen(for frame: CGRect) -> NSScreen? {
        NSScreen.screens.first { $0.frame.intersects(frame) } ?? NSScreen.main
    }
}

@MainActor
private final class RecordingHUDView: NSView {
    private let state: HubState
    private let recorder: ScreenRecorder
    private let glass = NSGlassEffectView()
    private let dot = NSView()
    private let timerLabel = NSTextField(labelWithString: "00:00")
    private let microphone = NSImageView()
    private let speaker = NSImageView()
    private let statusLabel = NSTextField(labelWithString: "")
    private lazy var pauseButton = NSButton(image: NSImage(systemSymbolName: "pause.fill", accessibilityDescription: nil) ?? NSImage(),
                                            target: self, action: #selector(togglePause))
    private lazy var stopButton = NSButton(title: state.text("停止", "Stop"), target: self, action: #selector(stopRecording))
    private lazy var moreButton = NSButton(image: NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: nil) ?? NSImage(),
                                           target: self, action: #selector(more))
    private var timer: Timer?
    private var subscriptions: Set<AnyCancellable> = []
    private var isStarted = false

    init(state: HubState, recorder: ScreenRecorder) {
        self.state = state
        self.recorder = recorder
        super.init(frame: .zero)
        wantsLayer = true

        glass.cornerRadius = 23
        glass.style = .regular
        addSubview(glass)

        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4.5
        addSubview(dot)

        timerLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        timerLabel.textColor = .labelColor
        timerLabel.alignment = .left
        addSubview(timerLabel)

        for imageView in [microphone, speaker] {
            imageView.imageScaling = .scaleProportionallyDown
            imageView.contentTintColor = .secondaryLabelColor
            addSubview(imageView)
        }
        microphone.image = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: state.text("麦克风", "Microphone"))
        speaker.image = NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: state.text("系统声音", "System audio"))

        statusLabel.font = .systemFont(ofSize: 10)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        addSubview(statusLabel)

        pauseButton.isBordered = false
        pauseButton.imageScaling = .scaleProportionallyDown
        pauseButton.contentTintColor = .labelColor
        pauseButton.target = self
        pauseButton.action = #selector(togglePause)
        pauseButton.setAccessibilityIdentifier("record.pause")
        addSubview(pauseButton)

        stopButton.bezelStyle = .rounded
        stopButton.controlSize = .small
        stopButton.font = .systemFont(ofSize: 11, weight: .medium)
        stopButton.bezelColor = .systemRed
        stopButton.contentTintColor = .white
        stopButton.target = self
        stopButton.action = #selector(stopRecording)
        stopButton.setAccessibilityIdentifier("record.stop")
        addSubview(stopButton)

        moreButton.isBordered = false
        moreButton.imageScaling = .scaleProportionallyDown
        moreButton.contentTintColor = .secondaryLabelColor
        moreButton.target = self
        moreButton.action = #selector(more)
        moreButton.setAccessibilityIdentifier("record.more")
        addSubview(moreButton)

        wantsLayer = true
        layer?.cornerRadius = 23
        layer?.borderWidth = 0.8
        layer?.borderColor = NSColor.systemRed.withAlphaComponent(0.38).cgColor
        layer?.masksToBounds = false
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        glass.frame = bounds
        glass.cornerRadius = bounds.height / 2
        layer?.cornerRadius = bounds.height / 2
        let h = bounds.height
        dot.frame = NSRect(x: 12, y: (h - 9) / 2, width: 9, height: 9)
        timerLabel.frame = NSRect(x: 27, y: (h - 16) / 2, width: 48, height: 16)
        microphone.frame = NSRect(x: 81, y: (h - 12) / 2, width: 11, height: 12)
        speaker.frame = NSRect(x: 96, y: (h - 12) / 2, width: 12, height: 12)
        statusLabel.frame = NSRect(x: 114, y: (h - 14) / 2, width: 150, height: 14)
        pauseButton.frame = NSRect(x: 276, y: (h - 24) / 2, width: 24, height: 24)
        stopButton.frame = NSRect(x: 306, y: (h - 24) / 2, width: 42, height: 24)
        moreButton.frame = NSRect(x: 354, y: (h - 24) / 2, width: 24, height: 24)
    }

    func start() {
        guard !isStarted else { refresh(); return }
        isStarted = true
        recorder.$phase.removeDuplicates().sink { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }.store(in: &subscriptions)
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        refresh()
    }

    func stopUpdates() {
        timer?.invalidate(); timer = nil
        subscriptions.removeAll()
        isStarted = false
    }

    private func refresh() {
        let phase = recorder.phase
        switch phase {
        case .paused:
            dot.layer?.backgroundColor = NSColor.systemOrange.cgColor
        case .finishing, .preparing:
            dot.layer?.backgroundColor = NSColor.secondaryLabelColor.cgColor
        default:
            dot.layer?.backgroundColor = NSColor.systemRed.cgColor
        }
        timerLabel.stringValue = time(recorder.elapsed(at: Date()))
        microphone.isHidden = !state.preferences.recordMicrophone
        speaker.isHidden = !state.preferences.recordSystemAudio
        statusLabel.stringValue = status(phase)
        let paused = phase == .paused
        pauseButton.image = NSImage(systemSymbolName: paused ? "play.fill" : "pause.fill", accessibilityDescription: nil)
        pauseButton.toolTip = paused ? state.text("继续", "Resume") : state.text("暂停", "Pause")
        pauseButton.setAccessibilityLabel(paused ? state.text("继续", "Resume") : state.text("暂停", "Pause"))
        pauseButton.isHidden = !(phase == .recording || phase == .paused)
        pauseButton.isEnabled = phase == .recording || phase == .paused
        stopButton.isEnabled = phase != .finishing
        stopButton.toolTip = state.text("停止并保存", "Stop and save")
        moreButton.isEnabled = phase != .finishing
        moreButton.toolTip = state.text("更多录制操作", "More recording actions")
    }

    private func status(_ phase: ScreenRecorder.Phase) -> String {
        switch phase {
        case .preparing: return state.text("正在开始…", "Starting…")
        case .paused: return state.text("已暂停", "Paused")
        case .finishing: return recorder.statusMessage ?? state.text("正在保存…", "Saving…")
        case .recording: return state.text("正在录制", "Recording")
        default: return ""
        }
    }

    private func time(_ value: TimeInterval) -> String {
        let seconds = max(0, Int(value))
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    @objc private func togglePause() { recorder.togglePause() }
    @objc private func stopRecording() { recorder.stop() }

    @objc private func more() {
        let menu = NSMenu()
        let discard = NSMenuItem(title: state.text("放弃录制", "Discard recording"), action: #selector(discard), keyEquivalent: "")
        discard.target = self
        discard.isEnabled = recorder.phase != .finishing
        menu.addItem(discard)
        menu.popUp(positioning: discard, at: NSPoint(x: moreButton.frame.minX, y: moreButton.frame.minY - 4), in: self)
    }

    @objc private func discard() { recorder.discard() }
}
