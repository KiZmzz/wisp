import AppKit
import AVFoundation
import ScreenCaptureKit
import SwiftUI
import HubCore

/// Encodes ScreenCaptureKit samples without the system sharing picker, so the
/// recording controls and source selection stay inside DesktopHub.
final class RecordingWriter: NSObject, SCStreamOutput, @unchecked Sendable {
    let queue = DispatchQueue(label: "dev.local.DesktopHub.recording.samples", qos: .userInitiated)
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let systemInput: AVAssetWriterInput?
    private let micInput: AVAssetWriterInput?
    private let fps: Int
    private let outputURL: URL
    private var firstPTS: CMTime?
    private var pausedOffset = CMTime.zero
    private var paused = false
    private var pauseStartedHost: CMTime?
    private var finished = false
    private var failure: Error?
    private var lastPresentation: [SCStreamOutputType: CMTime] = [:]
    private var lastVideoFrame: CMSampleBuffer?
    private var loggedSamples = 0
    private let expectedSize: CGSize
    private(set) var hasStarted = false
    private(set) var droppedVideo = 0
    private(set) var writtenVideo = 0
    var audioTrackCount: Int { (systemInput == nil ? 0 : 1) + (micInput == nil ? 0 : 1) }
    var onStarted: (() -> Void)?
    var onError: ((Error) -> Void)?

    init(url: URL, size: CGSize, fps: Int, bitrate: Int, systemAudio: Bool, microphone: Bool) throws {
        outputURL = url
        expectedSize = size
        let frameRate = max(1, fps)
        self.fps = frameRate
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            AVVideoExpectedSourceFrameRateKey: frameRate,
            AVVideoMaxKeyFrameIntervalKey: frameRate * 2,
            AVVideoAllowFrameReorderingKey: true
        ]
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: compression
        ]
        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(videoInput) else { throw HubFailure.message("无法创建视频轨道。") }
        writer.add(videoInput)

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000
        ]
        if systemAudio {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw HubFailure.message("无法创建系统声音轨道。") }
            writer.add(input); systemInput = input
        } else { systemInput = nil }
        if microphone {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw HubFailure.message("无法创建麦克风轨道。") }
            writer.add(input); micInput = input
        } else { micInput = nil }
        guard writer.startWriting() else {
            throw writer.error ?? HubFailure.message("无法开始写入录制文件。")
        }
        PerfLog.mark("record.writer.init", "size=\(Int(size.width))x\(Int(size.height)) fps=\(frameRate) bitrate=\(bitrate) system=\(systemAudio) mic=\(microphone) url=\(url.path)")
        super.init()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        append(sampleBuffer, type: type)
    }

    func append(_ sample: CMSampleBuffer, type: SCStreamOutputType) {
        guard !finished, writer.status == .writing else { return }
        if paused { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let input: AVAssetWriterInput?
        let source: CMSampleBuffer
        let status: SCFrameStatus
        if type == .screen {
            status = Self.frameStatus(sample)
            if status == .stopped { return }
            if status == .complete, CMSampleBufferGetImageBuffer(sample) != nil {
                lastVideoFrame = sample
                source = sample
            } else if CMSampleBufferGetImageBuffer(sample) != nil {
                source = sample
            } else if let lastVideoFrame {
                source = lastVideoFrame
            } else {
                return
            }
            input = videoInput
        } else {
            status = .complete
            source = sample
            input = type == .audio ? systemInput : micInput
        }
        if firstPTS == nil {
            guard type == .screen, status == .complete, CMSampleBufferGetImageBuffer(sample) != nil else { return }
            firstPTS = pts
            writer.startSession(atSourceTime: .zero)
            hasStarted = true
            if let onStarted { DispatchQueue.main.async { onStarted() } }
        }
        guard let firstPTS else { return }
        let presentation = CMTimeSubtract(CMTimeSubtract(pts, firstPTS), pausedOffset)
        guard CMTimeCompare(presentation, .zero) >= 0 else { return }
        if let last = lastPresentation[type], CMTimeCompare(presentation, last) <= 0 { return }
        lastPresentation[type] = presentation
        var duration = CMSampleBufferGetDuration(source)
        if duration.isNumeric, duration.isValid, duration.seconds > 0, duration.seconds < 1 {
            // keep source duration
        } else {
            duration = CMTime(value: 1, timescale: CMTimeScale(fps))
        }
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: presentation, decodeTimeStamp: .invalid)
        var retimed: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: source,
                                                    sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                                    sampleBufferOut: &retimed) == noErr, let retimed else { return }
        if type == .screen, loggedSamples < 3, let buffer = CMSampleBufferGetImageBuffer(retimed) {
            loggedSamples += 1
            PerfLog.mark("record.sample", "index=\(loggedSamples) status=\(status.rawValue) buffer=\(CVPixelBufferGetWidth(buffer))x\(CVPixelBufferGetHeight(buffer)) expected=\(Int(expectedSize.width))x\(Int(expectedSize.height)) fmt=\(String(format: "%08x", CVPixelBufferGetPixelFormatType(buffer))) duration=\(duration.seconds) pts=\(presentation.seconds)")
        }
        guard let input, input.isReadyForMoreMediaData else {
            if type == .screen { droppedVideo += 1 }
            return
        }
        if !input.append(retimed) {
            let raw = writer.error as NSError?
            var extra = ""
            if let buffer = CMSampleBufferGetImageBuffer(sample) {
                extra = " buffer=\(CVPixelBufferGetWidth(buffer))x\(CVPixelBufferGetHeight(buffer)) fmt=\(String(format: "%08x", CVPixelBufferGetPixelFormatType(buffer)))"
            }
            PerfLog.mark("record.writer.append.failed", "type=\(type) status=\(writer.status.rawValue) domain=\(raw?.domain ?? "nil") code=\(raw?.code ?? 0) duration=\(duration.seconds) pts=\(presentation.seconds)\(extra) underlying=\(String(describing: raw?.userInfo[NSUnderlyingErrorKey]))")
            let error = writer.error ?? HubFailure.message("写入\(type)样本失败（writer 状态 \(writer.status.rawValue)）。")
            self.failure = error
            finished = true
            if let onError { DispatchQueue.main.async { onError(error) } }
            return
        }
        if type == .screen { writtenVideo += 1 }
    }

    private static func frameStatus(_ sample: CMSampleBuffer) -> SCFrameStatus {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: raw) else { return .complete }
        return status
    }

    func pause() {
        queue.async { [weak self] in
            guard let self, !self.paused, !self.finished else { return }
            self.paused = true
            self.pauseStartedHost = CMClockGetTime(CMClockGetHostTimeClock())
        }
    }

    func resume() {
        queue.async { [weak self] in
            guard let self, self.paused, !self.finished else { return }
            if let start = self.pauseStartedHost {
                let now = CMClockGetTime(CMClockGetHostTimeClock())
                self.pausedOffset = CMTimeAdd(self.pausedOffset, CMTimeSubtract(now, start))
            }
            self.paused = false; self.pauseStartedHost = nil
        }
    }

    func finish(completion: @escaping (Error?) -> Void) {
        queue.async { [weak self] in
            guard let self else { completion(HubFailure.message("录制写入器已释放。")); return }
            guard !self.finished else {
                // An append-time failure already stopped the writer. Finish what
                // can be finished and keep the bytes so the caller can salvage a
                // partial recording instead of deleting it silently.
                let error = self.failure ?? HubFailure.message("录制写入已结束。")
                if self.writer.status == .writing {
                    self.videoInput.markAsFinished()
                    self.systemInput?.markAsFinished()
                    self.micInput?.markAsFinished()
                    self.writer.finishWriting { DispatchQueue.main.async { completion(error) } }
                } else {
                    DispatchQueue.main.async { completion(error) }
                }
                return
            }
            self.finished = true
            self.videoInput.markAsFinished()
            self.systemInput?.markAsFinished()
            self.micInput?.markAsFinished()
            guard self.hasStarted else {
                self.writer.cancelWriting()
                let error = self.failure ?? HubFailure.message("录制没有收到画面。")
                DispatchQueue.main.async { completion(error) }
                return
            }
            self.writer.finishWriting {
                let error = self.writer.status == .failed ? (self.writer.error ?? HubFailure.message("录制写入失败。")) : nil
                DispatchQueue.main.async { completion(error) }
            }
        }
    }

    func cancel() {
        queue.async { [weak self] in
            guard let self, !self.finished else { return }
            self.finished = true
            self.writer.cancelWriting()
            try? FileManager.default.removeItem(at: self.outputURL)
        }
    }
}

@MainActor
final class ScreenRecorder: NSObject, ObservableObject, SCStreamDelegate {
    enum Phase: Equatable { case idle, selecting, countdown, preparing, recording, paused, finishing }
    /// Acceptance-only storage override so disk-failure cases stay inside an
    /// isolated image; normal recordings never set this.
    static var acceptanceRecordingsFolder: URL?
    private var recordingsFolder: URL {
        Self.acceptanceRecordingsFolder ?? state.directory.appendingPathComponent("Recordings")
    }
    struct Microphone: Identifiable, Hashable { let id: String; let name: String }
    static func microphones() -> [Microphone] {
        AudioRoute.inputDevices().map { Microphone(id: $0.id, name: $0.name) }
    }

    let state: HubState
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var startedAt: Date?
    @Published private(set) var pausedStartedAt: Date?
    @Published private(set) var pausedTotal: TimeInterval = 0
    @Published private(set) var statusMessage: String?
    @Published private(set) var writtenFrames = 0
    @Published private(set) var outputFrameSize = CGSize.zero
    var didFinish: (() -> Void)?
    private lazy var setup = RecordingSetupController(state: state, recorder: self)
    private lazy var preview = RecordingPreviewController(state: state)
    private lazy var countdown = CountdownPanel(state: state)
    private var plan: RecordingPlan?
    private var stream: SCStream?
    private var writer: RecordingWriter?
    private var outputURL: URL?
    private var format: RecordingContainer = .mp4
    private var generation = 0
    private var recordingID = UUID()
    private var monitorTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var screenObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var isDiscarding = false

    init(state: HubState) { self.state = state; super.init() }

    struct RangeSpec {
        let mode: RecordingSourceMode
        /// Global AppKit coordinates for area/display recordings.
        let rect: CGRect?
        let windowID: CGWindowID?
    }

    var isActive: Bool { phase == .preparing || phase == .recording || phase == .paused || phase == .finishing }
    var hudScreenFrame: CGRect { plan?.screenFrame ?? NSScreen.main?.frame ?? .zero }

    /// The exact rectangle the recording should outline. Window plans return
    /// their window id and are resolved continuously by the range controller.
    var rangeSpec: RangeSpec? {
        guard let plan else { return nil }
        switch plan.mode {
        case .window:
            return RangeSpec(mode: .window, rect: nil, windowID: plan.windowID)
        case .screen:
            return RangeSpec(mode: .screen, rect: plan.screenFrame, windowID: nil)
        case .area:
            guard let source = plan.sourceRect else { return nil }
            let frame = plan.screenFrame
            return RangeSpec(mode: .area,
                             rect: CGRect(x: frame.minX + source.minX,
                                          y: frame.minY + frame.height - source.maxY,
                                          width: source.width, height: source.height),
                             windowID: nil)
        }
    }

    func start() {
        guard state.enabled(.recorder) else { return }
        switch phase {
        case .selecting:
            setup.cancel(); resetToIdle(); return
        case .countdown:
            cancelCountdown(); resetToIdle(); return
        case .recording, .paused, .preparing:
            stop(); return
        case .finishing:
            return
        case .idle:
            break
        }
        phase = .selecting
        setup.begin(onStart: { [weak self] plan in
            guard let self else { return }
            Task { await self.begin(plan) }
        }, onCancel: { [weak self] in
            self?.resetToIdle()
        })
    }

    func stop() { stop(save: true) }
    /// Acceptance entry that uses a prepared source instead of the setup overlay.
    func startAcceptance(plan: RecordingPlan) {
        guard state.enabled(.recorder), phase == .idle else { return }
        phase = .selecting
        Task { await self.begin(plan) }
    }
    func discard() {
        switch phase {
        case .idle: return
        case .selecting: setup.cancel(); resetToIdle()
        case .countdown: cancelCountdown(); resetToIdle()
        default: stop(save: false)
        }
    }

    private func begin(_ plan: RecordingPlan) async {
        guard state.enabled(.recorder), phase == .selecting else { resetToIdle(); return }
        guard CGPreflightScreenCaptureAccess() else {
            state.notice = state.text("屏幕录制权限不可用。请在权限中心确认授权后重试。", "Screen Recording access is unavailable. Check the permission centre and retry.")
            resetToIdle(); return
        }
        if state.preferences.recordMicrophone {
            let status = AVCaptureDevice.authorizationStatus(for: .audio)
            if status == .notDetermined {
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                guard phase == .selecting else { return }
                guard granted else {
                    state.notice = state.text("麦克风未授权。关闭麦克风后可继续录制。", "Microphone access was denied. Turn off the microphone and try again.")
                    resetToIdle(); return
                }
            } else if status != .authorized {
                state.notice = state.text("麦克风未授权。关闭麦克风后可继续录制。", "Microphone access was denied. Turn off the microphone and try again.")
                resetToIdle(); return
            }
        }
        guard phase == .selecting else { return }
        guard hasDiskSpace() else {
            state.notice = state.text("磁盘可用空间不足 300 MB，未开始录制。", "Less than 300 MB is free; recording was not started.")
            resetToIdle(); return
        }
        self.plan = plan
        format = state.preferences.recordFormat
        let seconds = max(0, min(10, state.preferences.recordCountdown))
        if seconds > 0 {
            phase = .countdown
            let cancel = await countdown.run(seconds: seconds, screenFrame: plan.screenFrame)
            guard !cancel, state.enabled(.recorder), phase == .countdown else { resetToIdle(); return }
        } else {
            guard phase == .selecting else { return }
        }
        await startCapture(plan)
    }

    private func startCapture(_ plan: RecordingPlan) async {
        generation += 1
        let id = UUID()
        recordingID = id
        PerfLog.mark("record.capture.begin", "id=\(id.uuidString.prefix(8))")
        statusMessage = state.text("正在开始…", "Starting…")
        do {
            let folder = recordingsFolder
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let base = "\(CaptureService.stamp())-\(UUID().uuidString.prefix(6))"
            let mp4URL: URL
            if format == .gif {
                mp4URL = FileManager.default.temporaryDirectory.appendingPathComponent("\(base).mp4")
            } else {
                mp4URL = folder.appendingPathComponent("\(base).mp4")
            }
            let size = try Self.targetSize(for: plan, preset: state.preferences.recordResolution)
            let fps = max(5, min(60, state.preferences.recordFPS))
            let bitrate = Self.bitrate(size: size, fps: fps, quality: state.preferences.recordQuality)
            let recordingWriter = try RecordingWriter(url: mp4URL, size: size, fps: fps, bitrate: bitrate,
                                                      systemAudio: state.preferences.recordSystemAudio,
                                                      microphone: state.preferences.recordMicrophone)
            let configuration = SCStreamConfiguration()
            configuration.width = Int(size.width)
            configuration.height = Int(size.height)
            if let sourceRect = plan.sourceRect { configuration.sourceRect = sourceRect }
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
            configuration.queueDepth = 6
            configuration.showsCursor = state.preferences.recordCursor
            configuration.showMouseClicks = state.preferences.recordMouseClicks
            configuration.capturesAudio = state.preferences.recordSystemAudio
            configuration.captureMicrophone = state.preferences.recordMicrophone
            if state.preferences.recordMicrophone {
                let preferred = state.preferences.recordMicrophoneDeviceID
                let exists = AudioRoute.inputDevices().contains { $0.id == preferred }
                configuration.microphoneCaptureDeviceID = exists ? preferred : (AudioRoute.defaultInputUID() ?? "")
            }
            configuration.pixelFormat = kCVPixelFormatType_32BGRA
            configuration.sampleRate = 48_000
            configuration.channelCount = 2
            configuration.captureResolution = .best
            let stream = SCStream(filter: plan.filter, configuration: configuration, delegate: self)
            try stream.addStreamOutput(recordingWriter, type: .screen, sampleHandlerQueue: recordingWriter.queue)
            if state.preferences.recordSystemAudio {
                try stream.addStreamOutput(recordingWriter, type: .audio, sampleHandlerQueue: recordingWriter.queue)
            }
            if state.preferences.recordMicrophone {
                try stream.addStreamOutput(recordingWriter, type: .microphone, sampleHandlerQueue: recordingWriter.queue)
            }
            recordingWriter.onStarted = { [weak self] in
                Task { @MainActor in self?.writerStarted(id: id) }
            }
            recordingWriter.onError = { [weak self] error in
                Task { @MainActor in self?.writerFailed(error, id: id) }
            }
            self.writer = recordingWriter
            self.stream = stream
            self.outputURL = mp4URL
            self.outputFrameSize = size
            phase = .preparing
            state.recording = true
            state.recordingBusy = true
            state.recordingStartedAt = nil
            installObservers()
            try await stream.startCapture()
            guard recordingID == id, state.enabled(.recorder) else {
                try? await stream.stopCapture(); cleanup(id: id, discard: true); return
            }
            timeoutTask?.cancel()
            timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(12))
                guard let self, !Task.isCancelled, self.phase == .preparing else { return }
                self.finishWithNotice(self.state.text("录制在 12 秒内没有开始，已取消。", "Recording did not start within 12 seconds; cancelled."), discard: true)
            }
        } catch {
            state.notice = state.text("无法开始录制：", "Could not start recording: ") + error.localizedDescription
            writer?.cancel(); writer = nil; stream = nil
            cleanup(id: id, discard: true)
        }
    }

    private func writerStarted(id: UUID) {
        guard recordingID == id, phase == .preparing else { return }
        timeoutTask?.cancel(); timeoutTask = nil
        phase = .recording
        startedAt = Date()
        state.recordingStartedAt = startedAt
        state.recordingBusy = false
        statusMessage = nil
        installMonitor(id: id)
        PerfLog.mark("record.start", "id=\(id.uuidString.prefix(8)) size=\(Int(outputFrameSize.width))x\(Int(outputFrameSize.height)) fps=\(state.preferences.recordFPS) format=\(format.rawValue) system=\(state.preferences.recordSystemAudio) mic=\(state.preferences.recordMicrophone) cursor=\(state.preferences.recordCursor) clicks=\(state.preferences.recordMouseClicks)")
    }

    private func writerFailed(_ error: Error, id: UUID) {
        guard recordingID == id else { return }
        let ns = error as NSError
        PerfLog.mark("record.writer.failed", "id=\(id.uuidString.prefix(8)) domain=\(ns.domain) code=\(ns.code) underlying=\(String(describing: ns.userInfo[NSUnderlyingErrorKey])) error=\(error.localizedDescription)")
        finishWithNotice(state.text("录制编码失败：", "Recording encoder failed: ") + error.localizedDescription, discard: false)
    }

    func togglePause() {
        switch phase {
        case .recording:
            writer?.pause()
            pausedStartedAt = Date()
            phase = .paused
        case .paused:
            writer?.resume()
            if let pausedStartedAt { pausedTotal += Date().timeIntervalSince(pausedStartedAt) }
            self.pausedStartedAt = nil
            phase = .recording
        default: break
        }
    }

    func elapsed(at date: Date) -> TimeInterval {
        guard let startedAt else { return 0 }
        let end = phase == .paused ? (pausedStartedAt ?? date) : date
        return max(0, end.timeIntervalSince(startedAt) - pausedTotal)
    }

    private func installMonitor(id: UUID) {
        monitorTask?.cancel()
        monitorTask = Task { [weak self] in
            var ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled, self.recordingID == id, self.isActive else { return }
                ticks += 1
                self.writtenFrames = self.writer?.writtenVideo ?? 0
                let limit = TimeInterval(max(1, min(240, self.state.preferences.recordMaxMinutes)) * 60)
                if self.elapsed(at: Date()) >= limit {
                    self.finishWithNotice(self.state.text("已达到最长录制时间，正在保存。", "Maximum recording time reached; saving."), discard: false)
                    return
                }
                if ticks % 5 == 0, !self.hasDiskSpace(minimum: 200 * 1024 * 1024) {
                    self.finishWithNotice(self.state.text("磁盘空间不足，已停止录制并保存可用部分。", "Low disk space; recording stopped and the available part saved."), discard: false)
                    return
                }
            }
        }
    }

    private func installObservers() {
        removeObservers()
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.finishWithNotice(self?.state.text("屏幕布局已变化，录制已停止并保存。", "The display layout changed; recording stopped and saved.") ?? "", discard: false) }
        }
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.finishWithNotice(self?.state.text("系统即将休眠，录制已停止并保存。", "The system is going to sleep; recording stopped and saved.") ?? "", discard: false) }
        }
    }
    private func removeObservers() {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver) }
        screenObserver = nil; sleepObserver = nil
    }

    private func stop(save: Bool) {
        switch phase {
        case .idle: return
        case .selecting: setup.cancel(); resetToIdle(); return
        case .countdown: cancelCountdown(); resetToIdle(); return
        default: break
        }
        guard phase != .finishing else { return }
        if phase == .paused { writer?.resume(); if let pausedStartedAt { pausedTotal += Date().timeIntervalSince(pausedStartedAt) }; self.pausedStartedAt = nil }
        isDiscarding = !save
        phase = .finishing
        state.recordingBusy = true
        statusMessage = save ? state.text("正在保存…", "Saving…") : state.text("正在放弃…", "Discarding…")
        monitorTask?.cancel(); monitorTask = nil
        timeoutTask?.cancel(); timeoutTask = nil
        removeObservers()
        countdown.hide()
        let stream = self.stream
        let writer = self.writer
        let mp4URL = self.outputURL
        let id = recordingID
        generation += 1
        PerfLog.mark("record.stop", "save=\(save) id=\(id.uuidString.prefix(8)) phase=\(String(describing: phase))")
        Task { [weak self] in
            if let stream { try? await stream.stopCapture() }
            guard let self, self.recordingID == id, self.phase == .finishing else { return }
            if save, let writer {
                let audioTracks = writer.audioTrackCount
                writer.finish { [weak self] error in
                    Task { @MainActor in self?.finishWriting(error: error, id: id, url: mp4URL, audioTracks: audioTracks) }
                }
            } else {
                writer?.cancel()
                self.cleanup(id: id, discard: true)
            }
        }
    }

    private func finishWithNotice(_ message: String, discard: Bool) {
        guard phase != .idle, phase != .finishing else { return }
        state.notice = message
        stop(save: !discard)
    }

    private func finishWriting(error: Error?, id: UUID, url: URL?, audioTracks: Int = 1) {
        guard recordingID == id else { PerfLog.mark("record.finish.stale", "id=\(id.uuidString.prefix(8))"); return }
        let mp4URL = url ?? outputURL
        stream = nil; writer = nil
        guard let mp4URL else { PerfLog.mark("record.finish.no-url", "id=\(id.uuidString.prefix(8))"); cleanup(id: id, discard: true); return }
        let fileSize = (try? mp4URL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        PerfLog.mark("record.finish.file", "id=\(id.uuidString.prefix(8)) path=\(mp4URL.lastPathComponent) bytes=\(fileSize) error=\(error?.localizedDescription ?? "none")")
        if let error {
            guard fileSize > 0, FileManager.default.fileExists(atPath: mp4URL.path) else {
                state.notice = error.localizedDescription
                cleanup(id: id, discard: true)
                return
            }
            let partial = mp4URL.deletingPathExtension().appendingPathExtension("partial.mp4")
            try? FileManager.default.removeItem(at: partial)
            try? FileManager.default.moveItem(at: mp4URL, to: partial)
            PerfLog.mark("record.finish.partial", "id=\(id.uuidString.prefix(8)) path=\(partial.lastPathComponent) bytes=\(fileSize) error=\(error.localizedDescription)")
            state.notice = state.text("录制编码提前结束，已保留可用片段：", "The encoder stopped early; the available fragment was kept: ") + partial.lastPathComponent
            Task { [weak self] in
                guard let self, self.recordingID == id else { return }
                let duration = await RecordingExporter.duration(of: partial)
                guard self.recordingID == id else { return }
                if duration > 0.15 {
                    self.complete(url: partial, format: .mp4, sourceMP4: nil, id: id)
                } else {
                    self.cleanup(id: id, discard: false)
                }
            }
            return
        }
        guard FileManager.default.fileExists(atPath: mp4URL.path), fileSize > 0 else {
            state.notice = state.text("录制文件为空，未生成预览。", "The recording file is empty; no preview was produced.")
            cleanup(id: id, discard: true); return
        }
        if audioTracks > 1, format == .mp4 {
            statusMessage = state.text("正在混合音轨…", "Mixing audio…")
            Task { [weak self] in
                guard let self, self.recordingID == id else { return }
                var finalURL = mp4URL
                do {
                    let mixed = try await RecordingAudioMixer.mix(videoURL: mp4URL)
                    guard self.recordingID == id else { try? FileManager.default.removeItem(at: mixed); return }
                    do {
                        _ = try FileManager.default.replaceItemAt(mp4URL, withItemAt: mixed, backupItemName: nil, options: [])
                    } catch {
                        try? FileManager.default.removeItem(at: mp4URL)
                        try FileManager.default.moveItem(at: mixed, to: mp4URL)
                    }
                    PerfLog.mark("record.mix.ok", "id=\(id.uuidString.prefix(8)) path=\(mp4URL.lastPathComponent) bytes=\(RecordingExporter.fileSize(of: mp4URL))")
                } catch {
                    let ns = error as NSError
                    PerfLog.mark("record.mix.failed", "id=\(id.uuidString.prefix(8)) domain=\(ns.domain) code=\(ns.code) error=\(error.localizedDescription)")
                    self.state.notice = self.state.text("音轨混合失败，已保留系统声音与麦克风两条音轨。",
                                                        "Audio mixing failed; the system-audio and microphone tracks were kept separately.")
                }
                self.finishAfterMix(url: finalURL, id: id)
            }
            return
        }
        finishAfterMix(url: mp4URL, id: id)
    }

    private func finishAfterMix(url: URL, id: UUID) {
        guard recordingID == id else { return }
        let mp4URL = url
        if format == .gif {
            statusMessage = state.text("正在生成 GIF…", "Generating GIF…")
            Task { [weak self] in
                guard let self else { return }
                do {
                    let folder = self.recordingsFolder
                    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let gifURL = folder.appendingPathComponent(mp4URL.deletingPathExtension().lastPathComponent).appendingPathExtension("gif")
                    try await RecordingExporter.makeGIF(from: mp4URL, to: gifURL,
                                                        maxWidth: self.state.preferences.recordQuality.gifMaxWidth,
                                                        fps: max(5, min(20, self.state.preferences.recordFPS)))
                    guard self.recordingID == id else { return }
                    self.complete(url: gifURL, format: .gif, sourceMP4: mp4URL, id: id)
                } catch {
                    self.state.notice = self.state.text("GIF 生成失败，已保留 MP4：", "GIF conversion failed; the MP4 was kept: ") + error.localizedDescription
                    self.complete(url: mp4URL, format: .mp4, sourceMP4: nil, id: id)
                }
            }
        } else {
            complete(url: mp4URL, format: .mp4, sourceMP4: nil, id: id)
        }
    }

    private func complete(url: URL, format: RecordingContainer, sourceMP4: URL?, id: UUID) {
        guard recordingID == id else { return }
        let duration = elapsed(at: Date())
        let preview = self.preview
        let size = outputFrameSize
        cleanup(id: id, discard: false)
        preview.show(url: url, format: format, sourceMP4: sourceMP4, duration: duration, size: size)
        PerfLog.mark("record.finish", "format=\(format.rawValue) size=\(Int(size.width))x\(Int(size.height)) duration=\(String(format: "%.2f", duration)) path=\(url.lastPathComponent)")
    }

    private func cleanup(id: UUID? = nil, discard: Bool) {
        if let id, id != recordingID { PerfLog.mark("record.cleanup.stale", "id=\(id.uuidString.prefix(8))"); return }
        PerfLog.mark("record.cleanup", "discard=\(discard) id=\(recordingID.uuidString.prefix(8)) phase=\(String(describing: phase))")
        monitorTask?.cancel(); monitorTask = nil
        timeoutTask?.cancel(); timeoutTask = nil
        removeObservers()
        countdown.hide()
        stream = nil; writer = nil
        if discard, let url = outputURL { try? FileManager.default.removeItem(at: url) }
        outputURL = nil
        plan = nil
        startedAt = nil; pausedStartedAt = nil; pausedTotal = 0
        writtenFrames = 0; outputFrameSize = .zero
        phase = .idle
        state.recording = false; state.recordingBusy = false; state.recordingStartedAt = nil
        statusMessage = nil
        generation += 1
        recordingID = UUID()
        let finish = didFinish; didFinish = nil; finish?()
    }

    private func resetToIdle() {
        if phase != .finishing { phase = .idle }
        recordingID = UUID()
        state.recording = false; state.recordingBusy = false; state.recordingStartedAt = nil
        statusMessage = nil
    }

    func cancelForModuleDisable() {
        switch phase {
        case .idle: return
        case .selecting, .countdown: discard()
        default: stop(save: true)
        }
    }

    private func cancelCountdown() { countdown.hide() }

    private func hasDiskSpace(minimum: Int64 = 300 * 1024 * 1024) -> Bool {
        let folder = recordingsFolder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                          .volumeAvailableCapacityKey])
        // Disk images and some external volumes report zero for the
        // "important usage" figure while having plenty of free space.
        let important = values?.volumeAvailableCapacityForImportantUsage ?? 0
        let plain = Int64(values?.volumeAvailableCapacity ?? 0)
        return max(important, plain) > minimum
    }

    private static func targetSize(for plan: RecordingPlan, preset: RecordingResolution) -> CGSize {
        let source = plan.sourceRect ?? plan.filter.contentRect
        var width = max(2, Int((source.width * plan.scale).rounded()))
        var height = max(2, Int((source.height * plan.scale).rounded()))
        let target: CGSize?
        switch preset {
        case .native: target = nil
        case .fullHD: target = CGSize(width: 1920, height: 1080)
        case .hd: target = CGSize(width: 1280, height: 720)
        }
        if let target {
            let factor = min(1, min(target.width / CGFloat(width), target.height / CGFloat(height)))
            width = Int((CGFloat(width) * factor).rounded())
            height = Int((CGFloat(height) * factor).rounded())
        } else {
            let cap = min(1, min(4096 / CGFloat(width), 2304 / CGFloat(height)))
            width = Int((CGFloat(width) * cap).rounded()); height = Int((CGFloat(height) * cap).rounded())
        }
        width = max(2, width - width % 2); height = max(2, height - height % 2)
        return CGSize(width: width, height: height)
    }

    private static func bitrate(size: CGSize, fps: Int, quality: RecordingQuality) -> Int {
        let raw = Double(size.width * size.height) * Double(fps) * 0.09 * quality.bitrateFactor
        return Int(max(2_000_000, min(50_000_000, raw)))
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            guard self.stream === stream, self.phase != .finishing, self.phase != .idle else { return }
            self.finishWithNotice(self.state.text("录制流已停止：", "The recording stream stopped: ") + error.localizedDescription, discard: false)
        }
    }
}

@MainActor
final class CountdownPanel {
    private let state: HubState
    private var panel: NSPanel?
    private var monitor: Any?
    private var wasCancelled = false
    private var cancelAction: (() -> Void)?
    private var label: NSTextField?

    init(state: HubState) { self.state = state }

    /// Returns true when the user cancelled.
    func run(seconds: Int, screenFrame: CGRect) async -> Bool {
        show(seconds: seconds, screenFrame: screenFrame)
        for value in stride(from: seconds, through: 1, by: -1) {
            guard !Task.isCancelled, !wasCancelled else { break }
            label?.stringValue = "\(value)"
            try? await Task.sleep(for: .seconds(1))
        }
        let cancelled = wasCancelled
        hide()
        return cancelled
    }

    private func show(seconds: Int, screenFrame: CGRect) {
        hide()
        let size = NSSize(width: 260, height: 136)
        let panel = KeyPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
        panel.sharingType = .none; panel.isReleasedWhenClosed = false
        let label = NSTextField(labelWithString: "\(seconds)")
        label.font = .systemFont(ofSize: 56, weight: .semibold)
        label.alignment = .center; label.textColor = .white
        label.frame = NSRect(x: 0, y: 48, width: size.width, height: 66)
        let caption = NSTextField(labelWithString: state.text("即将开始录制", "Recording starts in"))
        caption.font = .systemFont(ofSize: 12); caption.alignment = .center; caption.textColor = .white.withAlphaComponent(0.75)
        caption.frame = NSRect(x: 0, y: 112, width: size.width, height: 18)
        let cancel = NSButton(title: state.text("取消", "Cancel"), target: self, action: #selector(cancelTapped))
        cancel.bezelStyle = .rounded; cancel.controlSize = .small
        cancel.frame = NSRect(x: size.width / 2 - 40, y: 14, width: 80, height: 24)
        let container = NSView(frame: NSRect(origin: .zero, size: size))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.78).cgColor
        container.layer?.cornerRadius = 16
        container.addSubview(label); container.addSubview(caption); container.addSubview(cancel)
        panel.contentView = container
        let origin = NSPoint(x: screenFrame.midX - size.width / 2, y: screenFrame.midY - size.height / 2)
        panel.setFrameOrigin(origin)
        self.panel = panel; self.label = label; wasCancelled = false; cancelAction = {}
        panel.orderFrontRegardless(); panel.makeKey()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { self?.cancelPressed(); return nil }
            return event
        }
    }

    @objc private func cancelTapped() { cancelPressed() }
    private func cancelPressed() {
        wasCancelled = true
        cancelAction = nil
        hide()
    }

    func hide() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        panel?.close(); panel = nil; label = nil
    }
}
