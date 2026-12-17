import AppKit
import SwiftUI
import AVKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import HubCore

enum RecordingExporter {
    static func makeGIF(from videoURL: URL, to outputURL: URL, maxWidth: Int, fps: Int,
                        timeRange: CMTimeRange? = nil) async throws {
        try await Task.detached(priority: .userInitiated) { () async throws -> Void in
            let asset = AVURLAsset(url: videoURL)
            let assetDuration = try await asset.load(.duration)
            let total = max(0.01, assetDuration.seconds)
            let start = max(0, timeRange?.start.seconds ?? 0)
            let end = min(total, timeRange.map { $0.start.seconds + $0.duration.seconds } ?? total)
            guard end > start + 0.02 else { throw HubFailure.message("裁剪范围无效。") }
            let span = end - start
            var framesPerSecond = max(5, min(30, fps))
            if span * Double(framesPerSecond) > 600 { framesPerSecond = max(2, Int(600 / span)) }
            let frameCount = max(1, Int((span * Double(framesPerSecond)).rounded()))
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: max(120, maxWidth), height: max(120, maxWidth))
            generator.requestedTimeToleranceBefore = CMTime(seconds: 0.04, preferredTimescale: 600)
            generator.requestedTimeToleranceAfter = CMTime(seconds: 0.04, preferredTimescale: 600)
            try? FileManager.default.removeItem(at: outputURL)
            guard let destination = CGImageDestinationCreateWithURL(outputURL as CFURL, UTType.gif.identifier as CFString, frameCount, nil) else {
                throw HubFailure.message("无法创建 GIF 文件。")
            }
            let delay = 1.0 / Double(framesPerSecond)
            let properties: [CFString: Any] = [
                kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFLoopCount: 0,
                    kCGImagePropertyGIFDelayTime: delay,
                    kCGImagePropertyGIFUnclampedDelayTime: delay
                ]
            ]
            for index in 0..<frameCount {
                if Task.isCancelled { throw CancellationError() }
                let seconds = start + Double(index) / Double(framesPerSecond)
                guard let image = try? generator.copyCGImage(at: CMTime(seconds: seconds, preferredTimescale: 600), actualTime: nil) else { continue }
                CGImageDestinationAddImage(destination, image, properties as CFDictionary)
            }
            guard CGImageDestinationFinalize(destination) else {
                try? FileManager.default.removeItem(at: outputURL)
                throw HubFailure.message("GIF 编码失败。")
            }
            let written = (try? outputURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            guard written > 0 else {
                try? FileManager.default.removeItem(at: outputURL)
                throw HubFailure.message("GIF 编码失败。")
            }
        }.value
    }

    static func trimMP4(from url: URL, to outputURL: URL, range: CMTimeRange) async throws {
        let asset = AVURLAsset(url: url)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            throw HubFailure.message("无法创建视频导出会话。")
        }
        try? FileManager.default.removeItem(at: outputURL)
        session.outputURL = outputURL
        session.outputFileType = .mp4
        session.timeRange = range
        session.shouldOptimizeForNetworkUse = true
        await withCheckedContinuation { continuation in
            session.exportAsynchronously { continuation.resume() }
        }
        switch session.status {
        case .completed: return
        case .cancelled: throw CancellationError()
        default: throw session.error ?? HubFailure.message("视频裁剪失败。")
        }
    }

    static func duration(of url: URL) async -> TimeInterval {
        (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
    }

    static func fileSize(of url: URL) -> Int64 {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { Int64($0) } ?? 0
    }
}

@MainActor
final class RecordingPreviewModel: ObservableObject {
    let state: HubState
    let url: URL
    let format: RecordingContainer
    let sourceMP4: URL?
    @Published var duration: TimeInterval
    @Published var trimStart: Double = 0
    @Published var trimEnd: Double
    @Published var busy = false
    @Published var message: String?
    private var sharingPicker: NSSharingServicePicker?
    let size: CGSize

    init(state: HubState, url: URL, format: RecordingContainer, sourceMP4: URL?, duration: TimeInterval, size: CGSize) {
        self.state = state; self.url = url; self.format = format; self.sourceMP4 = sourceMP4
        self.duration = max(0, duration); self.trimEnd = max(0.1, duration); self.size = size
    }
    var hasTrim: Bool { duration > 0.2 && (trimStart > 0.05 || trimEnd < duration - 0.05) }
    var canTrim: Bool { format == .mp4 || sourceMP4 != nil }
    var resolutionText: String { size.width > 0 ? "\(Int(size.width)) × \(Int(size.height))" : "" }
    var fileSizeText: String {
        let bytes = RecordingExporter.fileSize(of: url)
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    func loadDuration() async {
        let value = await RecordingExporter.duration(of: sourceMP4 ?? url)
        guard value > 0 else { return }
        duration = value
        trimEnd = value
    }

    func enforceTrimBounds(changedStart: Bool) {
        trimStart = max(0, min(trimStart, max(0, duration - 0.1)))
        trimEnd = max(trimStart + 0.1, min(trimEnd, duration))
        if changedStart, trimEnd <= trimStart { trimEnd = min(duration, trimStart + 0.1) }
    }

    func saveAs() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = format == .mp4 ? [.mpeg4Movie] : [.gif]
        panel.nameFieldStringValue = url.lastPathComponent
        // Exports go to Downloads by default. The recordings folder is inside
        // Application Support, which is not where anyone looks for a file they
        // just saved.
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        perform(state.text("正在导出…", "Exporting…")) {
            try await self.export(to: destination)
            self.message = self.state.text("已保存：", "Saved: ") + destination.lastPathComponent
        }
    }

    func copy() {
        if !hasTrim {
            copyFile(url)
            return
        }
        perform(state.text("正在准备复制…", "Preparing copy…")) {
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("DesktopHub-\(UUID().uuidString).\(self.format == .mp4 ? "mp4" : "gif")")
            try await self.export(to: temporary)
            self.copyFile(temporary)
            self.message = self.state.text("已复制裁剪后的录制", "Trimmed recording copied")
        }
    }

    func share(from view: NSView?) {
        PerfLog.mark("record.preview.share", "view=\(view != nil) services=\(NSSharingService.sharingServices(forItems: [url]).count)")
        Task {
            let item: URL
            if hasTrim, canTrim {
                let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("DesktopHub-\(UUID().uuidString).\(format == .mp4 ? "mp4" : "gif")")
                do { try await export(to: temporary); item = temporary }
                catch { message = error.localizedDescription; return }
            } else { item = url }
            guard let view else { return }
            // The picker has to be retained: created inline it deallocates
            // before the popover is on screen and Share silently does nothing.
            let picker = NSSharingServicePicker(items: [item])
            self.sharingPicker = picker
            picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        }
    }

    /// Acceptance entry points: the same export/delete code paths the buttons
    /// use, minus the modal panels an automated run cannot dismiss.
    func exportForAcceptance(to url: URL) async throws { try await export(to: url) }

    func setTrimForAcceptance(start: Double, end: Double) {
        trimStart = start; trimEnd = end
        enforceTrimBounds(changedStart: true)
    }

    func deleteFile() {
        let alert = NSAlert()
        alert.messageText = state.text("删除这段录制？", "Delete this recording?")
        alert.informativeText = url.lastPathComponent
        alert.addButton(withTitle: state.text("删除", "Delete"))
        alert.addButton(withTitle: state.text("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        try? FileManager.default.removeItem(at: url)
        if let sourceMP4, sourceMP4 != url { try? FileManager.default.removeItem(at: sourceMP4) }
        message = state.text("录制已删除。", "Recording deleted.")
    }

    func cleanupTemporarySource() {
        guard let sourceMP4, sourceMP4.path.hasPrefix(FileManager.default.temporaryDirectory.path) else { return }
        try? FileManager.default.removeItem(at: sourceMP4)
    }

    private func export(to destination: URL) async throws {
        if !hasTrim {
            if destination.standardizedFileURL != url.standardizedFileURL {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.copyItem(at: url, to: destination)
            }
            return
        }
        let range = CMTimeRange(start: CMTime(seconds: trimStart, preferredTimescale: 600),
                                duration: CMTime(seconds: max(0.05, trimEnd - trimStart), preferredTimescale: 600))
        if format == .mp4 {
            try await RecordingExporter.trimMP4(from: url, to: destination, range: range)
        } else if let sourceMP4 {
            try await RecordingExporter.makeGIF(from: sourceMP4, to: destination,
                                                maxWidth: state.preferences.recordQuality.gifMaxWidth,
                                                fps: max(5, min(20, state.preferences.recordFPS)), timeRange: range)
        } else {
            throw HubFailure.message(state.text("缺少可裁剪的源视频。", "The source video for trimming is missing."))
        }
    }

    private func perform(_ busyMessage: String, _ work: @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true; message = busyMessage
        Task {
            do {
                try await work()
            } catch {
                message = error.localizedDescription
            }
            busy = false
        }
    }

    private func copyFile(_ source: URL) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([source as NSURL])
        message = state.text("已复制录制文件", "Recording file copied")
        TransientToast.show(message ?? "")
    }
}

@MainActor
final class RecordingPreviewController: NSObject, NSWindowDelegate {
    private let state: HubState
    private var window: NSWindow?
    private var model: RecordingPreviewModel?

    init(state: HubState) { self.state = state; super.init() }

    func show(url: URL, format: RecordingContainer, sourceMP4: URL?, duration: TimeInterval, size: CGSize) {
        model?.cleanupTemporarySource()
        window?.close()
        let model = RecordingPreviewModel(state: state, url: url, format: format, sourceMP4: sourceMP4, duration: duration, size: size)
        self.model = model
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 600),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = state.text("录制预览", "Recording preview")
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 640, height: 460)
        window.delegate = self
        window.contentView = NSHostingView(rootView: RecordingPreviewView(model: model, close: { [weak window] in window?.close() }))
        window.center(); window.makeKeyAndOrderFront(nil); HubSettingsWindow.activateForOverlay()
        self.window = window
        Task { await model.loadDuration() }
    }

    func windowWillClose(_ notification: Notification) {
        model?.cleanupTemporarySource()
        model = nil
        window = nil
    }
}

private struct RecordingPreviewView: View {
    @ObservedObject var model: RecordingPreviewModel
    var close: () -> Void
    /// The picker needs a view that is actually on screen. `NSApp.keyWindow`
    /// is nil or stale right after a save panel closes, which made Share do
    /// nothing at all.
    @State private var hostWindow: NSWindow?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.url.lastPathComponent).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    Text([model.format.title, model.resolutionText, formatDuration(model.duration), model.fileSizeText].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                }
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                Text(model.message ?? "").font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            Divider()
            Group {
                if model.format == .mp4 {
                    PlayerSurface(url: model.url)
                } else {
                    AnimatedGIFView(url: model.url)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            if model.canTrim {
                VStack(spacing: 4) {
                    HStack {
                        Text(model.state.text("裁剪", "Trim")).font(.system(size: 11, weight: .medium))
                        Spacer()
                        Text("\(time(model.trimStart)) – \(time(model.trimEnd))").font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 8) {
                        Text(model.state.text("起点", "Start")).font(.system(size: 10)).foregroundStyle(.secondary)
                        Slider(value: Binding(get: { model.trimStart }, set: { model.trimStart = $0; model.enforceTrimBounds(changedStart: true) }), in: 0...max(0.1, model.duration - 0.1))
                    }
                    HStack(spacing: 8) {
                        Text(model.state.text("终点", "End")).font(.system(size: 10)).foregroundStyle(.secondary)
                        Slider(value: Binding(get: { model.trimEnd }, set: { model.trimEnd = $0; model.enforceTrimBounds(changedStart: false) }), in: 0...max(0.1, model.duration))
                    }
                }.padding(.horizontal, 14).padding(.vertical, 8)
            }
            Divider()
            HStack(spacing: 8) {
                Button(model.state.text("保存为…", "Save as…")) { model.saveAs() }.buttonStyle(.borderedProminent)
                Button(model.state.text("复制", "Copy")) { model.copy() }
                Button(model.state.text("分享", "Share")) { model.share(from: hostWindow?.contentView) }
                Button(model.state.text("在访达中显示", "Reveal")) { NSWorkspace.shared.activateFileViewerSelecting([model.url]) }
                Spacer()
                Menu {
                    Button(model.state.text("删除录制", "Delete recording"), role: .destructive) { model.deleteFile() }
                } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton)
                Button(model.state.text("关闭", "Close"), action: close)
            }
            .disabled(model.busy)
            .padding(12)
        }
        .background(WindowReader { hostWindow = $0 })
    }

    private func formatDuration(_ value: TimeInterval) -> String { value > 0 ? time(value) : "" }
    private func time(_ value: Double) -> String {
        let seconds = max(0, Int(value.rounded()))
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}

private struct WindowReader: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void
    func makeNSView(context: Context) -> WindowProbeView {
        let view = WindowProbeView()
        view.onWindow = onWindow
        return view
    }
    func updateNSView(_ view: WindowProbeView, context: Context) {
        view.onWindow = onWindow
    }
}

final class WindowProbeView: NSView {
    var onWindow: ((NSWindow?) -> Void)?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindow?(window)
    }
}

private struct PlayerSurface: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = AVPlayer(url: url)
        view.controlsStyle = .inline
        view.videoGravity = .resizeAspect
        return view
    }
    func updateNSView(_ nsView: AVPlayerView, context: Context) {}
}

private struct AnimatedGIFView: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        view.image = NSImage(contentsOf: url)
        view.animates = true
        return view
    }
    func updateNSView(_ nsView: NSImageView, context: Context) {
        nsView.image = NSImage(contentsOf: url); nsView.animates = true
    }
}
