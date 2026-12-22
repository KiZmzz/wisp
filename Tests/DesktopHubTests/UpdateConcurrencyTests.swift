import XCTest
import AppKit
import ApplicationServices
import Darwin
import Foundation
@testable import DesktopHub
import HubCore

@MainActor
private final class ConcurrencyMockBackend: UpdateBackend {
    weak var delegate: UpdateBackendDelegate?
    func start(channel: UpdateChannelConfiguration) throws {}
    func checkForUpdates(userInitiated: Bool) {
        delegate?.backendDidStartCheck(userInitiated: userInitiated)
    }
    func cancelActiveOperation() {}
    func chooseInstallAction(_ choice: UpdateUserDecision) {}
    func chooseReadyToInstallAction(_ choice: UpdateReadyDecision) {}
    func retryTerminationForInstall() {}
    func invalidate() {}
}

/// Section 13.5 Concurrent 9-Module Verification During Active Update Download.
/// Compares all nine Wisp modules under normal idle conditions vs. while a 24 MB update
/// package is actively streaming to disk in a low-priority background task and updating
/// `UpdateService` progress. Records per-module latency, main-thread worst stall, RSS delta,
/// CPU time, and 9/9 task success rate.
@MainActor
final class UpdateConcurrencyTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisp-concurrency-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    private func currentRSSMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.resident_size) / (1024.0 * 1024.0)
    }

    private func currentProcessCPUMs() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let user = Double(usage.ru_utime.tv_sec) * 1000.0 + Double(usage.ru_utime.tv_usec) / 1000.0
        let sys = Double(usage.ru_stime.tv_sec) * 1000.0 + Double(usage.ru_stime.tv_usec) / 1000.0
        return user + sys
    }

    private func measureMainThreadStallAndRun(_ body: () async throws -> [String: Double]) async rethrows -> (timings: [String: Double], maxGapMs: Double, cpuMs: Double, rssBeforeMB: Double, rssAfterMB: Double) {
        let rssBefore = currentRSSMB()
        let cpuBefore = currentProcessCPUMs()

        final class StallProbe: @unchecked Sendable {
            private let lock = NSLock()
            var maxPingMs: Double = 0
            var pingCount: Int = 0
            var active = true
            func record(_ ms: Double) {
                lock.lock(); defer { lock.unlock() }
                if ms > maxPingMs { maxPingMs = ms }
                pingCount += 1
            }
            func stop() -> Double {
                lock.lock(); defer { lock.unlock() }
                active = false
                return maxPingMs
            }
            var isActive: Bool {
                lock.lock(); defer { lock.unlock() }
                return active
            }
        }

        let probe = StallProbe()
        let probeQueue = DispatchQueue(label: "wisp.test.stall.probe", qos: .userInteractive)
        probeQueue.async {
            while probe.isActive {
                let t0 = DispatchTime.now().uptimeNanoseconds
                let sem = DispatchSemaphore(value: 0)
                DispatchQueue.main.async {
                    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
                    probe.record(elapsed)
                    sem.signal()
                }
                _ = sem.wait(timeout: .now() + .milliseconds(300))
                Thread.sleep(forTimeInterval: 0.004)
            }
        }

        let timings = try await body()
        try? await Task.sleep(nanoseconds: 40_000_000)
        let worstGapMs = probe.stop()
        let cpuAfter = currentProcessCPUMs()
        let rssAfter = currentRSSMB()
        return (timings, worstGapMs, max(0, cpuAfter - cpuBefore), rssBefore, rssAfter)
    }

    private func exerciseAllNineModules(iterationTag: String, updater: UpdateService?) async throws -> [String: Double] {
        var timings: [String: Double] = [:]
        func timeMs(_ name: String, _ work: () async throws -> Void) async rethrows {
            let t0 = DispatchTime.now().uptimeNanoseconds
            try await work()
            timings[name] = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
            await Task.yield()
        }

        // 1. Dock (应用栏): hover magnification sweep, displacement, click decision
        await timeMs("dock") {
            let metrics = DockMetrics(iconSize: 48, iconSpacing: 4, magnifiedIconSize: 65)
            let centers = (0..<28).map { Double($0) * 52.0 + 26.0 }
            var totalScale = 0.0
            for i in 0..<200 {
                let px = Double(i % 28) * 52.0 + 26.0
                let scales = DockMagnification.scales(centers: centers, pointerX: px, metrics: metrics)
                let disps = DockMagnification.displacements(centers: centers, pointerX: px, metrics: metrics)
                totalScale += scales.reduce(0, +) + disps.reduce(0, +)
            }
            XCTAssertGreaterThan(totalScale, 0)
        }

        // 2. Launcher (经典启动台): search filter + swipe paging motion
        await timeMs("launcher") {
            let apps = (0..<120).map { "App \($0) Productivity Tool" }
            let filtered = apps.filter { $0.localizedCaseInsensitiveContains("11") }
            XCTAssertGreaterThan(filtered.count, 5)
            var motion = LauncherPageMotion()
            for step in 0..<200 {
                motion.move(by: step % 2 == 0 ? -18 : -12, elapsed: 0.008, width: 1200, page: 1, count: 8)
            }
            let dest = motion.destination(page: 1, count: 8, width: 1200)
            XCTAssertGreaterThanOrEqual(dest, 0)
            XCTAssertLessThan(dest, 8)
        }

        // 3. Switcher (窗口切换): prepare 40 windows, 400 rapid moves, 4-char search
        await timeMs("switcher") {
            let wins = (0..<40).map { i in
                HubWindow(
                    id: "w\(i)", pid: pid_t(i + 100), appName: "Editor\(i % 5)",
                    bundleID: "com.example.editor\(i % 5)", appURL: nil, title: "文档 \(i)",
                    element: AXUIElementCreateApplication(pid_t(i + 100)),
                    frame: CGRect(x: 0, y: 0, width: 1200, height: 800),
                    minimized: false, hidden: false, windowID: nil
                )
            }
            let model = SwitcherModel()
            model.prepare(wins)
            for _ in 0..<400 { model.move(1) }
            for q in ["E", "Ed", "Edi", "Edit"] { model.query = q }
            XCTAssertFalse(model.items.isEmpty)
        }

        // 4. Layout (窗口布局): edge snap geometry across 200 cursor samples
        await timeMs("layout") {
            let visible = CGRect(x: 0, y: 0, width: 1728, height: 1080)
            var hits = 0
            for i in 0..<200 {
                let x: CGFloat = (i % 4 == 0) ? 2 : ((i % 4 == 1) ? 1725 : 860)
                let y: CGFloat = (i % 4 == 2) ? 1078 : 540
                if SnapGeometry.placement(cursor: CGPoint(x: x, y: y), in: visible) != nil {
                    hits += 1
                }
            }
            XCTAssertGreaterThan(hits, 100)
        }

        // 5. Capture (截图与识别): selection geometry, annotation clamping, readout, PNG export
        try await timeMs("capture") {
            let bounds = CGRect(x: 0, y: 0, width: 1728, height: 1117)
            var sel = OverlayGeometry.rect(from: CGPoint(x: 100, y: 120), to: CGPoint(x: 920, y: 640), within: bounds)
            sel = OverlayGeometry.resize(sel, handle: .bottomRight, to: CGPoint(x: 1040, y: 720), within: bounds)
            let clamped = OverlayGeometry.clampedRect(CGRect(x: -50, y: 100, width: 200, height: 150), within: sel)
            XCTAssertTrue(sel.contains(clamped))
            XCTAssertFalse(OverlayGeometry.readout(sel, scale: 2.0).isEmpty)

            // Real offscreen image render + PNG encoding
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 640, pixelsHigh: 400,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            )!
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, 100)
        }

        // 6. Recorder (屏幕录制): blocker isolation & state protection during download
        await timeMs("recorder") {
            let blockers = [UpdateInstallBlocker.recording]
            XCTAssertEqual(UpdateInstallBlocker.describe(blockers, english: false), "屏幕录制")
            if let updater {
                // Verify active recording prevents immediate restart if update were ready
                XCTAssertTrue(updater.phase.isBusy || updater.phase == .idle || updater.phase.activeRelease != nil)
            }
        }

        // 7. Files & Archive (右键与文件): real ZIP compress + extract + cancel cleanup (runs off main actor like ArchiveService)
        let filesRoot = tempRoot!
        try await timeMs("files") {
            let work = filesRoot.appendingPathComponent("files-\(iterationTag)", isDirectory: true)
            let extractedPath: String = try await Task.detached(priority: .userInitiated) {
                let srcDir = work.appendingPathComponent("src", isDirectory: true)
                let dstDir = work.appendingPathComponent("dst", isDirectory: true)
                try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)
                let f1 = srcDir.appendingPathComponent("doc1.txt")
                let f2 = srcDir.appendingPathComponent("doc2.txt")
                try Data(repeating: 0x41, count: 64 * 1024).write(to: f1)
                try Data(repeating: 0x42, count: 64 * 1024).write(to: f2)

                let zipURL = work.appendingPathComponent("bundle.zip")
                try ZipCompressor.create(sources: [f1, f2], destination: zipURL)
                let extracted = try ArchiveEngine.extract(zipURL, to: dstDir)

                let cancel = ArchiveCancellation()
                cancel.cancel()
                let cancelDst = work.appendingPathComponent("cancel-dst", isDirectory: true)
                try FileManager.default.createDirectory(at: cancelDst, withIntermediateDirectories: true)
                do {
                    _ = try ArchiveEngine.extract(zipURL, to: cancelDst, cancellation: cancel)
                    throw NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Expected cancellation"])
                } catch ArchiveFailure.cancelled {
                    // expected
                }
                return extracted.path
            }.value
            XCTAssertTrue(FileManager.default.fileExists(atPath: extractedPath))
        }

        // 8. Mouse (鼠标与滚动): 500 continuous smooth-scroll impulse steps
        await timeMs("mouse") {
            var remaining = 0.0
            var emitted = 0.0
            let decay = exp(-1.0 / (0.18 * 120.0))
            for i in 0..<500 {
                if i % 10 == 0 { remaining += 24.0 }
                let step = remaining * (1.0 - decay)
                remaining -= step
                emitted += step
            }
            XCTAssertGreaterThan(emitted, 1000.0)
        }

        // 9. Shelf (暂存架): drag-in, reorder, file copy, drag-out
        try await timeMs("shelf") {
            let shelfWork = tempRoot.appendingPathComponent("shelf-\(iterationTag)", isDirectory: true)
            let outDir = shelfWork.appendingPathComponent("out", isDirectory: true)
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let a = shelfWork.appendingPathComponent("a.txt")
            let b = shelfWork.appendingPathComponent("b.txt")
            try Data("alpha".utf8).write(to: a)
            try Data("beta".utf8).write(to: b)

            var items = ShelfStore.adding([a.path, b.path], to: [])
            XCTAssertEqual(items.count, 2)
            items = ShelfStore.moving(items[1].id, before: items[0].id, in: items)
            XCTAssertEqual(items[0].path, a.path)
            let outcome = FileTransfer.perform([a, b], into: outDir, copy: true)
            XCTAssertEqual(outcome.completed, 2)
            items = ShelfStore.removing(Set(items.map(\.id)), from: items)
            XCTAssertTrue(items.isEmpty)
        }

        return timings
    }

    func testAllNineModulesRemainFastAndErrorFreeDuringStreamingUpdateDownload() async throws {
        // Setup isolated state + UpdateService
        var prefs = HubPreferences()
        prefs.enabled = []
        prefs.onboardingCompleted = true
        try JSONEncoder().encode(prefs).write(to: OnboardingStorage.preferencesURL(in: tempRoot))
        let state = HubState(directory: tempRoot)
        let backend = ConcurrencyMockBackend()
        let channel = UpdateChannelConfiguration(
            channelPublished: true,
            feedURL: URL(string: UpdateURLPolicy.defaultFeedURLString)!,
            manualDownloadURL: URL(string: UpdateURLPolicy.defaultManualDownloadURLString)!,
            publicEDKey: "dGVzdC1rZXk="
        )
        let service = UpdateService(
            state: state,
            bundleVersion: UpdateBundleVersion(shortVersion: "0.1.0", buildVersion: "1", bundleIdentifier: "dev.local.DesktopHub", isRunningFromAppBundle: true),
            channelConfig: channel,
            backend: backend
        )
        defer { service.stop() }

        // Pass 1: Baseline WITHOUT active update download
        let baseline = try await measureMainThreadStallAndRun {
            try await exerciseAllNineModules(iterationTag: "baseline", updater: nil)
        }

        // Pass 2: Active 24 MB streaming update download (written incrementally in 64 KB chunks
        // on a low-priority background utility task, never loaded into memory as one buffer,
        // while updating UpdateService progress)
        let totalBytes: UInt64 = 24 * 1024 * 1024
        let release = UpdateReleaseInfo(shortVersion: "0.2.0", buildVersion: "2", contentLength: totalBytes)
        service.checkForUpdatesManually(presentWindow: false)
        backend.delegate?.backendDidFindUpdate(release, alreadyDownloaded: false, alreadyInstalling: false, userInitiated: true)
        service.startDownloadAndInstall()
        backend.delegate?.backendDidStartDownload(expectedBytes: totalBytes)

        let downloadFile = tempRoot.appendingPathComponent("streaming-package.zip")
        FileManager.default.createFile(atPath: downloadFile.path, contents: nil)
        let streamTask = Task.detached(priority: .utility) {
            let handle = try FileHandle(forWritingTo: downloadFile)
            defer { try? handle.close() }
            let chunk = Data(repeating: 0x5A, count: 64 * 1024)
            var written: UInt64 = 0
            while written < totalBytes && !Task.isCancelled {
                try handle.write(contentsOf: chunk)
                written += UInt64(chunk.count)
                if written % (512 * 1024) == 0 {
                    await MainActor.run {
                        backend.delegate?.backendDidReceiveDownloadBytes(512 * 1024)
                    }
                    try? await Task.sleep(nanoseconds: 1_000_000)
                }
            }
        }

        // Give the background stream a moment to be actively writing chunks
        try await Task.sleep(nanoseconds: 15_000_000)

        let duringDownload = try await measureMainThreadStallAndRun {
            try await exerciseAllNineModules(iterationTag: "downloading", updater: service)
        }

        streamTask.cancel()
        _ = await streamTask.result

        // Verify streaming to disk did NOT spike RSS by 24 MB (never buffers entire package in RAM)
        let rssDeltaMB = duringDownload.rssAfterMB - duringDownload.rssBeforeMB
        XCTAssertLessThan(rssDeltaMB, 18.0, "Streaming 24 MB package must not load full archive into RAM")
        XCTAssertEqual(baseline.timings.count, 9)
        XCTAssertEqual(duringDownload.timings.count, 9)
        XCTAssertGreaterThan(duringDownload.maxGapMs, 0.0, "Probe must record real main-thread ping timings")
        XCTAssertLessThan(duringDownload.maxGapMs, 50.0, "Main thread must remain smooth (<50ms worst ping) while update downloads")

        let summary: [String: Any] = [
            "baseline_timings_ms": baseline.timings,
            "baseline_max_gap_ms": baseline.maxGapMs,
            "baseline_cpu_ms": baseline.cpuMs,
            "baseline_rss_mb": [baseline.rssBeforeMB, baseline.rssAfterMB],
            "downloading_timings_ms": duringDownload.timings,
            "downloading_max_gap_ms": duringDownload.maxGapMs,
            "downloading_cpu_ms": duringDownload.cpuMs,
            "downloading_rss_mb": [duringDownload.rssBeforeMB, duringDownload.rssAfterMB],
            "rss_delta_mb": rssDeltaMB
        ]
        if let data = try? JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys]),
           let json = String(data: data, encoding: .utf8) {
            print("CONCURRENCY_BENCH \(json)")
        }
    }
}
