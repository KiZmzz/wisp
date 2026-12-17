import AVFoundation
import CoreMedia
import Foundation

/// Turns a recording with separate system-audio and microphone tracks into a
/// single mixed audio track. The audio is mixed into a temporary AAC file and
/// the original video is remuxed untouched through a passthrough export; the
/// original file is only replaced after the new file is validated.
enum RecordingAudioMixer {
    static func mix(videoURL: URL, timeout: TimeInterval = 25) async throws -> URL {
        let asset = AVURLAsset(url: videoURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard let videoTrack = videoTracks.first, audioTracks.count > 1 else {
            throw HubFailure.message("没有需要混合的音轨。")
        }
        let deadline = Date().addingTimeInterval(timeout)
        let folder = videoURL.deletingLastPathComponent()
        let mixedAudio = folder.appendingPathComponent(".\(UUID().uuidString)-mixed.m4a")
        let output = folder.appendingPathComponent(".\(UUID().uuidString)-mixed.mp4")
        try? FileManager.default.removeItem(at: mixedAudio)
        try? FileManager.default.removeItem(at: output)
        PerfLog.mark("record.mix.begin", "tracks=\(audioTracks.count) file=\(videoURL.lastPathComponent)")
        do {
            try await writeMixedAudio(asset: asset, audioTracks: audioTracks, output: mixedAudio, deadline: deadline)
            PerfLog.mark("record.mix.audio.done", "bytes=\((try? mixedAudio.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)")
            try await combine(asset: asset, videoTrack: videoTrack, mixedAudio: mixedAudio, output: output, deadline: deadline)
            PerfLog.mark("record.mix.combine.done", "bytes=\((try? output.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)")
        } catch {
            PerfLog.mark("record.mix.stage.failed", "error=\(error.localizedDescription)")
            try? FileManager.default.removeItem(at: mixedAudio)
            try? FileManager.default.removeItem(at: output)
            throw error
        }
        try? FileManager.default.removeItem(at: mixedAudio)
        let size = (try? output.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size > 0 else {
            try? FileManager.default.removeItem(at: output)
            throw HubFailure.message("混音文件为空。")
        }
        return output
    }

    /// Audio-only writer: PCM tracks are summed into fixed chunks and encoded to
    /// AAC. Avoiding a passthrough video input here keeps the writer happy.
    private static func writeMixedAudio(asset: AVURLAsset, audioTracks: [AVAssetTrack], output: URL, deadline: Date) async throws {
        try await Task.detached(priority: .userInitiated) { () throws -> Void in
            let reader = try AVAssetReader(asset: asset)
            let pcmSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: false
            ]
            var streams: [PCMStream] = []
            for track in audioTracks {
                let trackOutput = AVAssetReaderTrackOutput(track: track, outputSettings: pcmSettings)
                trackOutput.alwaysCopiesSampleData = false
                guard reader.canAdd(trackOutput) else { throw HubFailure.message("无法读取音轨。") }
                reader.add(trackOutput)
                streams.append(PCMStream(output: trackOutput))
            }
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 160_000
            ]
            let writer = try AVAssetWriter(outputURL: output, fileType: .m4a)
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else { throw HubFailure.message("无法建立混音轨道。") }
            writer.add(input)
            guard writer.startWriting(), reader.startReading() else {
                throw writer.error ?? reader.error ?? HubFailure.message("无法写入混音轨道。")
            }
            writer.startSession(atSourceTime: .zero)
            try mix(streams: streams, into: input, writer: writer, deadline: deadline)
            input.markAsFinished()
            guard reader.status != .failed else { throw reader.error ?? HubFailure.message("读取音轨失败。") }
            guard writer.status == .writing else { throw writer.error ?? HubFailure.message("混音写入已停止。") }
            let semaphore = DispatchSemaphore(value: 0)
            writer.finishWriting { semaphore.signal() }
            semaphore.wait()
            guard writer.status == .completed else { throw writer.error ?? HubFailure.message("混音文件没有完成。") }
        }.value
    }

    /// Remuxes the untouched video track together with the mixed audio track.
    private static func combine(asset: AVURLAsset, videoTrack: AVAssetTrack, mixedAudio: URL, output: URL, deadline: Date) async throws {
        let duration = try await asset.load(.duration)
        let composition = AVMutableComposition()
        let range = CMTimeRange(start: .zero, duration: duration)
        guard let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw HubFailure.message("无法建立视频轨道。")
        }
        try video.insertTimeRange(range, of: videoTrack, at: .zero)
        let audioAsset = AVURLAsset(url: mixedAudio)
        guard let sourceAudio = try await audioAsset.loadTracks(withMediaType: .audio).first,
              let audio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw HubFailure.message("无法建立混音轨道。")
        }
        let audioDuration = try await audioAsset.load(.duration)
        try audio.insertTimeRange(CMTimeRange(start: .zero, duration: audioDuration), of: sourceAudio, at: .zero)
        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw HubFailure.message("无法创建导出会话。")
        }
        try? FileManager.default.removeItem(at: output)
        session.outputURL = output
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        let watchdog = Task {
            let remaining = deadline.timeIntervalSinceNow
            if remaining > 0 { try? await Task.sleep(for: .seconds(remaining)) }
            if !Task.isCancelled { session.cancelExport() }
        }
        await withCheckedContinuation { continuation in
            session.exportAsynchronously { continuation.resume() }
        }
        watchdog.cancel()
        switch session.status {
        case .completed:
            break
        case .cancelled:
            throw CancellationError()
        default:
            throw session.error ?? HubFailure.message("混音导出失败。")
        }
    }

    private static func mix(streams: [PCMStream], into input: AVAssetWriterInput, writer: AVAssetWriter, deadline: Date) throws {
        guard !streams.isEmpty else { return }
        let sampleRate = 48_000.0
        let channels = 2
        let chunkFrames = 4_800
        var format: CMAudioFormatDescription?
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(4 * channels),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(4 * channels),
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                                             magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                             formatDescriptionOut: &format) == noErr, let format else {
            throw HubFailure.message("无法建立混音格式。")
        }
        var mixed = [Float](repeating: 0, count: chunkFrames * channels)
        var time = 0.0
        let chunkDuration = Double(chunkFrames) / sampleRate
        while true {
            if Date() > deadline {
                writer.cancelWriting()
                throw HubFailure.message("混音超时。")
            }
            let horizon = time + chunkDuration
            var hasFuture = false
            for stream in streams {
                stream.advance(to: time)
                if let current = stream.current {
                    let start = current.start
                    let end = start + Double(current.frames) / sampleRate
                    if end > time {
                        if start < horizon {
                            let from = max(0, Int(((time - start) * sampleRate).rounded()))
                            let to = min(current.frames, Int(((horizon - start) * sampleRate).rounded()))
                            if to > from, let base = current.pointer {
                                let sourceChannels = current.channels
                                for frame in from..<to {
                                    let destination = (frame - from) * channels
                                    if sourceChannels == 1 {
                                        let value = base[frame]
                                        mixed[destination] += value
                                        mixed[destination + 1] += value
                                    } else {
                                        let source = frame * sourceChannels
                                        mixed[destination] += base[source]
                                        mixed[destination + 1] += base[source + 1]
                                    }
                                }
                            }
                        } else {
                            hasFuture = true
                        }
                    }
                } else if !stream.ended {
                    hasFuture = true
                }
            }
            if !hasFuture, streams.allSatisfy({ $0.ended && $0.current == nil }) { break }
            for index in mixed.indices { mixed[index] = max(-1, min(1, mixed[index])) }
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                                            presentationTimeStamp: CMTime(seconds: time, preferredTimescale: 48_000),
                                            decodeTimeStamp: .invalid)
            let bytes = mixed.count * MemoryLayout<Float>.size
            var block: CMBlockBuffer?
            guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes,
                                                     blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                     offsetToData: 0, dataLength: bytes, flags: 0, blockBufferOut: &block) == noErr,
                  let block else { throw HubFailure.message("无法分配混音缓冲。") }
            let copied: OSStatus = mixed.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return -1 }
                return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes)
            }
            guard copied == noErr else { throw HubFailure.message("无法填充混音缓冲。") }
            var sample: CMSampleBuffer?
            guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                            sampleCount: chunkFrames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample) == noErr,
                  let sample else { throw HubFailure.message("无法创建混音样本。") }
            while !input.isReadyForMoreMediaData {
                if writer.status != .writing { throw writer.error ?? HubFailure.message("混音写入已停止。") }
                Thread.sleep(forTimeInterval: 0.002)
            }
            guard input.append(sample) else { throw writer.error ?? HubFailure.message("混音样本写入失败。") }
            for index in mixed.indices { mixed[index] = 0 }
            time = horizon
        }
    }

    private struct PCMWindow {
        let start: Double
        let frames: Int
        let channels: Int
        let pointer: UnsafePointer<Float>?
    }

    private final class PCMStream {
        private let output: AVAssetReaderTrackOutput
        private var sample: CMSampleBuffer?
        private var pointer: UnsafePointer<Float>?
        private var offsetFrames = 0
        private var startSeconds = 0.0
        private var frameCount = 0
        private var channelCount = 2
        private(set) var ended = false

        init(output: AVAssetReaderTrackOutput) { self.output = output }

        var current: PCMWindow? {
            guard sample != nil, offsetFrames < frameCount, let pointer else { return nil }
            return PCMWindow(start: startSeconds + Double(offsetFrames) / 48_000,
                             frames: frameCount - offsetFrames,
                             channels: channelCount,
                             pointer: pointer.advanced(by: offsetFrames * channelCount))
        }

        func advance(to time: Double) {
            while true {
                if let window = current, window.start + Double(window.frames) / 48_000 > time { return }
                guard loadNext() else { return }
            }
        }

        private func loadNext() -> Bool {
            if sample != nil, offsetFrames < frameCount {
                offsetFrames = frameCount
            }
            sample = nil; pointer = nil
            guard let next = output.copyNextSampleBuffer(), CMSampleBufferGetNumSamples(next) > 0 else {
                ended = true
                return false
            }
            sample = next
            offsetFrames = 0
            frameCount = CMSampleBufferGetNumSamples(next)
            startSeconds = CMSampleBufferGetPresentationTimeStamp(next).seconds
            if let format = CMSampleBufferGetFormatDescription(next),
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format) {
                channelCount = max(1, Int(asbd.pointee.mChannelsPerFrame))
            } else { channelCount = 2 }
            guard let block = CMSampleBufferGetDataBuffer(next) else {
                ended = true
                return false
            }
            var length = 0
            var dataPointer: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length,
                                              dataPointerOut: &dataPointer) == noErr, let dataPointer else {
                ended = true
                return false
            }
            pointer = UnsafeRawPointer(dataPointer).assumingMemoryBound(to: Float.self)
            return true
        }
    }
}