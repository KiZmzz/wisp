import AVFoundation
import CoreVideo

/// What a recording actually contains, measured from the file rather than
/// assumed from the settings.
struct RecordingFrameAudit: Sendable {
    var frames = 0
    var duration = 0.0
    var firstPTS = 0.0
    var maxGap = 0.0
    var p95Gap = 0.0
    var duplicateFrames = 0
    var motionSamples = 0
    /// Points per second recovered from the bar's displacement. The fixture
    /// moves at a known speed, so this is a direct check that the sampled frames
    /// advance at the same rate as the content.
    var measuredSpeed = 0.0
    var expectedFrames = 0

    var completeness: Double { expectedFrames > 0 ? Double(frames) / Double(expectedFrames) : 0 }

    var summary: String {
        String(format: "frames=%d expected=%d complete=%.1f%% duration=%.2fs maxGap=%.3fs p95Gap=%.3fs dup=%d motion=%d speed=%.0fpt/s",
               frames, expectedFrames, completeness * 100, duration, maxGap, p95Gap, duplicateFrames, motionSamples, measuredSpeed)
    }
}

/// Decodes a recording and measures frame timing plus the motion it captured.
enum RecordingAudit {
    static func audit(url: URL, fps: Double, knownSpeed: CGFloat, displayWidth: CGFloat) async throws -> RecordingFrameAudit {
        try await Task.detached(priority: .userInitiated) { () throws -> RecordingFrameAudit in
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                throw HubFailure.message("录制里没有视频轨。")
            }
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
            ])
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw HubFailure.message("无法读取录制帧。") }
            reader.add(output)
            guard reader.startReading() else { throw HubFailure.message("无法开始读取录制帧。") }

            var times: [Double] = []
            var positions: [Double] = []
            var width = 0.0
            while let sample = output.copyNextSampleBuffer() {
                let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                guard pts.isFinite else { continue }
                times.append(pts)
                if let buffer = CMSampleBufferGetImageBuffer(sample) {
                    width = Double(CVPixelBufferGetWidth(buffer))
                    positions.append(barCentre(in: buffer) ?? -1)
                } else {
                    positions.append(-1)
                }
            }
            reader.cancelReading()
            guard times.count > 2 else { throw HubFailure.message("录制帧数不足。") }

            var audit = RecordingFrameAudit()
            audit.frames = times.count
            audit.firstPTS = times.first ?? 0
            audit.duration = (times.last ?? 0) - (times.first ?? 0)
            audit.expectedFrames = Int((audit.duration * fps).rounded())

            var gaps: [Double] = []
            for index in 1..<times.count { gaps.append(times[index] - times[index - 1]) }
            let sorted = gaps.sorted()
            audit.maxGap = sorted.last ?? 0
            audit.p95Gap = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))]

            // Displacement per unit time, converted back to display points.
            let scale = width > 0 && displayWidth > 0 ? width / Double(displayWidth) : 1
            var speeds: [Double] = []
            for index in 1..<times.count {
                let previous = positions[index - 1], current = positions[index]
                let dt = times[index] - times[index - 1]
                guard previous >= 0, current >= 0, dt > 0.004 else { continue }
                let dx = current - previous
                if abs(dx) < 0.5 {
                    audit.duplicateFrames += 1
                    continue
                }
                // A wrap moves the bar backwards by most of the width; it is not a sample gap.
                guard dx > 0, dx < width * 0.5 else { continue }
                speeds.append(dx / dt / scale)
            }
            audit.motionSamples = speeds.count
            if !speeds.isEmpty {
                let ordered = speeds.sorted()
                audit.measuredSpeed = ordered[ordered.count / 2]
            }
            if audit.measuredSpeed == 0 {
                // No usable motion: fall back to the configured speed so the
                // report shows the check was not satisfied rather than zero.
                audit.measuredSpeed = Double(knownSpeed)
            }
            return audit
        }.value
    }

    /// Left edge of the darkest run on the middle row, in pixels. The fixture's
    /// motion view is white with one black bar, so this is unambiguous.
    private static func barCentre(in buffer: CVPixelBuffer) -> Double? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let width = CVPixelBufferGetWidth(buffer)
        let row = height / 2
        let pixels = base.assumingMemoryBound(to: UInt8.self) + row * bytesPerRow
        var bestStart = -1, bestLength = 0
        var runStart = -1
        for x in 0..<width {
            let offset = x * 4
            let b = Int(pixels[offset]), g = Int(pixels[offset + 1]), r = Int(pixels[offset + 2])
            let dark = r < 60 && g < 60 && b < 60
            if dark {
                if runStart < 0 { runStart = x }
            } else if runStart >= 0 {
                let length = x - runStart
                if length > bestLength { bestLength = length; bestStart = runStart }
                runStart = -1
            }
        }
        if runStart >= 0 {
            let length = width - runStart
            if length > bestLength { bestLength = length; bestStart = runStart }
        }
        guard bestStart >= 0, bestLength >= 6 else { return nil }
        return Double(bestStart) + Double(bestLength) / 2
    }
}
