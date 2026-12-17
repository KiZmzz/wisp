import AVFoundation
import CoreAudio
import Foundation

/// Acceptance-only helpers for the audio path. A virtual loopback device
/// (AVFoundation "OrayVirtualAudioDevice" on this machine) lets a generated
/// tone enter the default microphone input without touching the user's default
/// output or making sound on the speakers.
enum AcceptanceAudioFixture {
    static let ffmpegPath = "/opt/homebrew/bin/ffmpeg"

    static var isAvailable: Bool {
        FileManager.default.isExecutableFile(atPath: ffmpegPath) && loopbackDeviceIndex() != nil
    }

    static func loopbackDeviceUniqueID(nameContaining needle: String = "Oray") -> String? {
        let session = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified)
        return session.devices.first { $0.localizedName.localizedCaseInsensitiveContains(needle) }?.uniqueID
    }

    static func loopbackDeviceUID(nameContaining needle: String = "Oray") -> String? {
        AudioRoute.deviceUID(nameContaining: needle)
    }

    private static func deviceList() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var devices = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devices) == noErr else { return [] }
        return devices
    }

    static func loopbackDeviceIndex(nameContaining needle: String = "Oray") -> Int? {
        var size = UInt32(0)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return nil }
        var devices = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devices) == noErr else { return nil }
        for (index, device) in devices.enumerated() {
            guard let name = name(of: device), name.localizedCaseInsensitiveContains(needle),
                  channels(device, scope: kAudioObjectPropertyScopeInput) > 0,
                  channels(device, scope: kAudioObjectPropertyScopeOutput) > 0 else { continue }
            return index
        }
        return nil
    }

    private static func name(of device: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr else { return nil }
        var value: CFString = "" as CFString
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, pointer)
        }
        return status == noErr ? value as String : nil
    }

    private static func channels(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                                 mScope: scope,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 8)
        defer { buffer.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, buffer) == noErr else { return 0 }
        let list = buffer.assumingMemoryBound(to: AudioBufferList.self)
        return UnsafeMutableAudioBufferListPointer(list).reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    /// Plays a tone into the loopback device's output. The device mirrors it on
    /// its input, which is also the system's current default input.
    final class ToneProcess {
        private var process: Process?
        private var logPath: String?
        private(set) var lastStatus: Int32?
        func start(frequency: Double, seconds: Double) -> Bool {
            guard let index = loopbackDeviceIndex() else { return false }
            let log = "/tmp/desktophub-tone-\(UUID().uuidString.prefix(6)).log"
            FileManager.default.createFile(atPath: log, contents: nil)
            guard let handle = FileHandle(forWritingAtPath: log) else { return false }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ffmpegPath)
            process.arguments = ["-hide_banner", "-loglevel", "error",
                                 "-f", "lavfi", "-i", "sine=frequency=\(Int(frequency)):duration=\(String(format: "%.1f", seconds))",
                                 "-f", "audiotoolbox", "-audio_device_index", String(index), "/dev/null"]
            process.standardError = handle
            process.terminationHandler = { [weak self] finished in self?.lastStatus = finished.terminationStatus }
            do { try process.run() } catch {
                try? handle.close()
                return false
            }
            self.process = process
            self.logPath = log
            return true
        }
        var diagnostics: String {
            let running = process?.isRunning ?? false
            let log = logPath.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return "running=\(running) status=\(lastStatus.map(String.init) ?? "none") stderr=\(log.suffix(160))"
        }
        func stop() {
            guard let process, process.isRunning else { return }
            process.terminate()
            process.waitUntilExit()
            self.process = nil
        }
    }

    /// Narrow-band magnitude of one frequency, averaged over 0.1 s windows.
    static func toneLevel(url: URL, frequency: Double, seconds: Double = 3.0) async throws -> Double {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else { return 0 }
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        guard reader.canAdd(output) else { return 0 }
        reader.add(output)
        guard reader.startReading() else { return 0 }
        let windowSize = 4_800
        let maxFrames = Int(seconds * 48_000)
        var frames = 0
        var window: [Float] = []
        window.reserveCapacity(windowSize)
        var magnitudes: [Double] = []
        while frames < maxFrames, let sample = output.copyNextSampleBuffer() {
            let count = CMSampleBufferGetNumSamples(sample)
            guard count > 0, let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            var channels = 2
            if let format = CMSampleBufferGetFormatDescription(sample),
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format) {
                channels = max(1, Int(asbd.pointee.mChannelsPerFrame))
                // AVAssetReader hands back interleaved LPCM even when a mono
                // request is made; a planar result is not expected here.
                guard asbd.pointee.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0 else { continue }
            }
            var length = 0
            var pointer: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length,
                                              dataPointerOut: &pointer) == noErr, let pointer else { continue }
            let floats = UnsafeRawPointer(pointer).assumingMemoryBound(to: Float.self)
            for index in 0..<count {
                guard frames < maxFrames else { break }
                var sum: Float = 0
                for channel in 0..<channels { sum += floats[index * channels + channel] }
                window.append(sum / Float(channels)); frames += 1
                if window.count == windowSize {
                    magnitudes.append(magnitude(window, frequency: frequency))
                    window.removeAll(keepingCapacity: true)
                }
            }
        }
        if !window.isEmpty { magnitudes.append(magnitude(window, frequency: frequency)) }
        guard !magnitudes.isEmpty else { return 0 }
        return magnitudes.reduce(0, +) / Double(magnitudes.count)
    }

    private static func magnitude(_ samples: [Float], frequency: Double) -> Double {
        let omega = 2 * Double.pi * frequency / 48_000
        var real = 0.0, imaginary = 0.0
        for (index, value) in samples.enumerated() {
            let angle = omega * Double(index)
            real += Double(value) * cos(angle)
            imaginary += Double(value) * sin(angle)
        }
        return 2 * hypot(real, imaginary) / Double(samples.count)
    }
}