import AppKit
import SwiftUI
import Vision
import ScreenCaptureKit
import AVFoundation

@MainActor
final class CaptureService: ObservableObject {
    let state: HubState
    @Published var busy = false
    private var editors: [NSWindow] = []
    private(set) var latestEditorModel: AnnotationModel?
    var visibleEditorWindows: [NSWindow] { editors.filter(\.isVisible) }
    private var pins: [NSWindow] = []
    private let exporter: CaptureExporter
    private let ocrPanels: OCRResultPanelController
    private lazy var overlay = CaptureOverlayController(state: state)
    lazy var longCapture = LongCaptureController(state: state)
    var interactionOverlay: CaptureOverlaySession? { overlay.interactionSession }
    var presentMetrics: CapturePresentMetrics { overlay.metrics }
    var overlayPoolWarm: Bool { overlay.isPoolWarm }
    var overlayWindowNumbers: [Int] { overlay.overlayWindowNumbers }
    var ocrResultTitles: [String] { ocrPanels.visibleTitles }
    var latestOCRModel: OCRResultModel? { ocrPanels.latestModel }
    /// Acceptance only: forces the next capture to rebuild its panel pool.
    func resetOverlayPool() { overlay.resetPool() }
    init(state: HubState) {
        self.state = state
        self.exporter = CaptureExporter(state: state)
        self.ocrPanels = OCRResultPanelController(state: state)
    }
    enum Mode { case area, window, screen }

    func capture(_ mode: Mode) {
        guard state.enabled(.capture) else { return }
        if overlay.isPresenting { overlay.cancel(); return }
        guard !busy, !longCapture.isRunning else { return }
        busy = true
        PerfLog.mark("capture.request", "mode=\(mode)")
        let overlayMode: CaptureOverlayMode = mode == .area ? .area : mode == .window ? .window : .screen
        overlay.begin(mode: overlayMode) { [weak self] result in
            guard let self else { return }
            self.busy = false
            switch result {
            case .cancelled:
                break
            case .failed(let message):
                self.state.notice = message
            case .captured(let image, let action):
                self.deliver(image, action: action)
            case .longCapture(let screen, let selection):
                self.startLongCapture(screen: screen, selection: selection)
            }
        }
    }

    func cancelPendingCapture() {
        overlay.cancel()
        longCapture.cancel()
        ocrPanels.closeAll()
    }

    private func deliver(_ image: NSImage, action: CaptureOverlayAction) {
        switch action {
        case .copy:
            exporter.copy(image) { [weak self] ok in
                guard ok, let self else { return }
                TransientToast.show(self.state.text("已复制到剪贴板", "Copied to the clipboard"))
            }
        case .save:
            exporter.save(image)
        case .pin:
            pin(image)
        case .ocr:
            recognize(image)
        case .translate:
            recognize(image, mode: .translate)
        case .confirm:
            exporter.copyAndStore(image) { [weak self] url in
                guard let self else { return }
                if let url {
                    TransientToast.show(self.state.text("已复制，并存入截图历史：\(url.lastPathComponent)", "Copied and saved to capture history: \(url.lastPathComponent)"))
                } else {
                    TransientToast.show(self.state.text("已复制到剪贴板", "Copied to the clipboard"))
                }
            }
        case .longCapture:
            break
        }
    }

    private func startLongCapture(screen: OverlayScreen, selection: CGRect) {
        longCapture.start(screen: screen, selection: selection) { [weak self] image in
            guard let self else { return }
            self.exporter.store(image) { url in
                if let url { TransientToast.show(self.state.text("长截图已存入历史：\(url.lastPathComponent)", "Scrolling capture saved: \(url.lastPathComponent)")) }
            }
            self.edit(image)
        } onNotice: { [weak self] message in
            self?.state.notice = message
        }
    }

    func edit(_ url: URL) {
        guard let image = NSImage(contentsOf: url) else { return }
        edit(image, sourceURL: url)
    }

    func edit(_ image: NSImage, sourceURL: URL? = nil) {
        TooltipController.shared.hide()
        let model = AnnotationModel(image: image, state: state, sourceURL: sourceURL)
        latestEditorModel = model
        let pixel = model.pixelSize
        let aspect = pixel.width > 0 ? pixel.height / pixel.width : 0.66
        let width = min(1180, max(920, pixel.width / 2))
        let height = min(900, max(540, width * min(1.35, aspect) + 120))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        if let sourceURL {
            window.title = state.text("截图编辑 — \(sourceURL.lastPathComponent)", "Capture editor — \(sourceURL.lastPathComponent)")
        } else {
            window.title = state.text("截图编辑", "Capture editor")
        }
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 900, height: 480)
        window.contentView = NSHostingView(rootView: AnnotationEditor(
            model: model,
            onPin: { [weak self] rendered in self?.pin(rendered) },
            onOCR: { [weak self] rendered in self?.recognize(rendered) },
            onTranslate: { [weak self] rendered in self?.recognize(rendered, mode: .translate) },
            onClose: { [weak window] in
                TooltipController.shared.hide()
                CaptureColorPanelBridge.shared.closeIfOwned()
                window?.close()
            }
        ))
        window.center(); window.makeKeyAndOrderFront(nil); HubSettingsWindow.activateForOverlay()
        editors.removeAll { !$0.isVisible }; editors.append(window)
    }

    func pin(_ image: NSImage) {
        let aspect = image.size.height / max(1, image.size.width)
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 160, y: 160, width: 1200, height: 800)
        let width = min(560, max(240, visible.width * 0.32))
        let height = min(760, width * aspect + 34)
        let panel = NSPanel(contentRect: NSRect(x: visible.midX - width / 2, y: visible.midY - height / 2, width: width, height: height),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow],
                            backing: .buffered, defer: false)
        panel.title = state.text("贴图", "Pinned capture"); panel.level = .floating; panel.isReleasedWhenClosed = false
        panel.sharingType = .readOnly
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: PinnedImage(image: image, window: panel))
        panel.orderFront(nil)
        pins.removeAll { !$0.isVisible }; pins.append(panel)
    }

    func recognize(_ image: NSImage, qr: Bool = false, mode: OCRResultMode = .recognize) {
        guard state.enabled(.capture) else { return }
        // The panel opens before Vision starts, so "recognizing" is a real
        // visible state and the main thread never waits for the request.
        ocrPanels.present(image: image, mode: mode, qr: qr)
    }

    func pickColor() {
        NSColorSampler().show { [weak self] color in
            guard let color = color?.usingColorSpace(.sRGB) else { return }
            let hex = String(format: "#%02X%02X%02X", Int(color.redComponent * 255), Int(color.greenComponent * 255), Int(color.blueComponent * 255))
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(hex, forType: .string)
            Task { @MainActor in self?.state.notice = hex }
        }
    }

    func importImage() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.png, .jpeg, .heic, .tiff]; panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url { edit(url) }
    }

    static func stamp() -> String { let formatter = DateFormatter(); formatter.dateFormat = "yyyyMMdd-HHmmss"; return formatter.string(from: Date()) }
}

struct PinnedImage: View {
    let image: NSImage
    weak var window: NSWindow?
    @State private var opacity = 1.0
    var body: some View {
        VStack(spacing: 0) {
            Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity)
            Slider(value: $opacity, in: 0.2...1).padding(8).onChange(of: opacity) { _, value in window?.alphaValue = value }
        }.background(.ultraThinMaterial)
    }
}
