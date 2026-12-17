import AppKit
import AVFoundation
import ScreenCaptureKit

/// Acceptance-only screen recording that deliberately includes DesktopHub's
/// own windows. Normal captures exclude the acting application; this exists to
/// produce a reviewable recording of the overlay interaction itself.
@MainActor
final class AcceptanceDemoRecorder {
    private var stream: SCStream?
    private var writer: RecordingWriter?
    private(set) var outputURL: URL?
    private var started = false

    func start(to folder: URL, includedPID: pid_t? = nil) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first
        guard let display else { throw HubFailure.message("No display for the interaction recording.") }
        // Keep the demo reviewable without exposing unrelated desktop windows:
        // only DesktopHub and the deterministic fixture are composited.
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let excluded = content.applications.filter {
            $0.processID != ownPID && $0.processID != includedPID
        }
        let filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])
        let scale = CGFloat(filter.pointPixelScale)
        let size = CGSize(width: max(2, (filter.contentRect.width * min(1, 1920 / max(1, filter.contentRect.width))).rounded()),
                          height: max(2, (filter.contentRect.height * min(1, 1920 / max(1, filter.contentRect.width))).rounded()))
        let url = folder.appendingPathComponent("accept-capture-interaction-\(Int(Date().timeIntervalSince1970)).mp4")
        let writer = try RecordingWriter(url: url, size: size, fps: 30,
                                         bitrate: 8_000_000, systemAudio: false, microphone: false)
        let configuration = SCStreamConfiguration()
        configuration.width = Int(size.width)
        configuration.height = Int(size.height)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        configuration.queueDepth = 6
        configuration.showsCursor = true
        configuration.captureResolution = .best
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        let stream = SCStream(filter: filter, configuration: configuration, delegate: nil)
        try stream.addStreamOutput(writer, type: .screen, sampleHandlerQueue: writer.queue)
        self.stream = stream
        self.writer = writer
        self.outputURL = url
        try await stream.startCapture()
        for _ in 0..<80 where !writer.hasStarted {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard writer.hasStarted else {
            self.stream = nil
            writer.cancel()
            throw HubFailure.message("The interaction recording produced no video frames.")
        }
        started = true
    }

    func stop() async -> URL? {
        guard started, let stream, let writer, let outputURL else { return nil }
        started = false
        try? await stream.stopCapture()
        let error: Error? = await withCheckedContinuation { continuation in
            writer.finish { continuation.resume(returning: $0) }
        }
        self.stream = nil
        self.writer = nil
        guard error == nil, RecordingExporter.fileSize(of: outputURL) > 0 else { return nil }
        return outputURL
    }
}
