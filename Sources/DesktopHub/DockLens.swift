import AppKit
import Combine
import HubCore
import OSLog

/// Drives `DockLens` from the real pointer and publishes the result at display rate.
///
/// PrimoDock does the same thing with a `FrameTicker` plus `DockLens.step(dt)`, and stops
/// the ticker as soon as both springs report `isSettled`. We keep that property: there is
/// no timer at all while the pointer is away from the bar, so a resting bar costs nothing.
///
/// The pointer is sampled **on the frame**, not on the mouse event. Reading it from the
/// event and handing it to the springs through a separate delayed task put the sampling
/// and the rendering out of phase, which reads as judder even when the frame rate is fine.
/// Here an event only says "there is movement"; the ticker decides when to look.
@MainActor
final class DockLensController: ObservableObject {
    /// The smoothed lens. Only assigned while it is still moving.
    @Published private(set) var lens = DockLens()
    /// Set when the pointer is over the bar, so the bar can reveal itself.
    @Published private(set) var pointerInside = false

    /// Asked once per frame for the pointer position along the bar's main axis, in the
    /// bar's own coordinates. `nil` means the pointer is not on the bar.
    var samplePointer: (() -> Double?)?
    /// Asked once per frame for the bar's current geometry.
    var sampleMetrics: (() -> DockMetrics)?
    /// Takes precedence over `samplePointer` while the benchmark runs. It lives in its own
    /// slot because `refresh()` rewrites `samplePointer` on every bar layout change, which
    /// would otherwise wipe the synthetic sweep out from under the measurement.
    private var syntheticPointer: (() -> Double?)?

    private var ticker: DispatchSourceTimer?
    /// Held only while the lens is animating. The bar lives in a non-activating panel, so
    /// the app is never frontmost while the user hovers it; without this the system is free
    /// to coalesce our frames as if we were idle in the background.
    private var activity: NSObjectProtocol?
    private var lastStep: Double = 0
    private static let log = Logger(subsystem: "dev.local.DesktopHub", category: "DockLens")

    // Frame-time accounting. The ticker runs on the main queue, so the gap between two
    // ticks is a direct measure of how long the main thread was busy rendering the bar.
    private var windowStart: Double = 0
    private var windowTicks = 0
    private var windowGapTotal: Double = 0
    private var windowGapWorst: Double = 0

    // MARK: - Public interface

    /// Called from the mouse monitor. It does not read the pointer; it only makes sure the
    /// frame loop is running so the next frame can.
    func wake() { start() }

    /// Used by the benchmark, which has no real pointer.
    func setSyntheticPointer(_ provider: (() -> Double?)?) { syntheticPointer = provider }

    /// Stop following and let the bar rest immediately. Used when the module turns off,
    /// the panel is torn down, or the pointer leaves for good.
    func reset() {
        stopTicker()
        if pointerInside { pointerInside = false }
        var value = lens
        value.rest()
        if value != lens { lens = value }
        lastStep = 0
    }

    // MARK: - Frame loop

    private func start() {
        guard ticker == nil else { return }
        lastStep = ProcessInfo.processInfo.systemUptime
        windowStart = lastStep
        windowTicks = 0; windowGapTotal = 0; windowGapWorst = 0
        // Ask the display how fast it wants frames rather than assuming ProMotion. A 60 Hz
        // panel gets 16 ms of work per frame instead of 8, which matters because the bar
        // shares the main thread with every other app's UI work.
        let fps = min(120.0, max(30.0, Double(NSScreen.main?.maximumFramesPerSecond ?? 60)))
        let interval = 1.0 / fps
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.tick(interval: interval) }
        }
        ticker = timer
        timer.resume()
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .latencyCritical], reason: "Dock lens animation"
            )
        }
    }

    private func tick(interval: Double) {
        let now = ProcessInfo.processInfo.systemUptime
        let gap = lastStep == 0 ? interval : now - lastStep
        let dt = lastStep == 0 ? interval : min(0.05, max(0, gap))
        lastStep = now
        windowTicks += 1
        windowGapTotal += gap
        windowGapWorst = max(windowGapWorst, gap)
        accountBenchmark(gap: gap)
        report(now: now, interval: interval)

        let pointer = syntheticPointer?() ?? samplePointer?()
        let inside = pointer != nil
        if pointerInside != inside {
            pointerInside = inside
            let metrics = sampleMetrics?() ?? DockMetrics(iconSize: 44)
            Self.log.debug("lens \(inside ? "enter" : "leave", privacy: .public) pointer=\(pointer ?? -1, format: .fixed(precision: 1)) reach=\(DockMagnification.reachPoints(metrics), format: .fixed(precision: 1))")
        }
        var value = lens
        value.follow(pointerX: pointer)
        value.step(dt)
        // Publish only while something is actually moving: assigning every frame would
        // re-render the whole bar for a lens that is already at rest.
        if value != lens { lens = value }
        if value.isSettled && syntheticPointer == nil { stopTicker() }
    }

    /// One line every two seconds while the lens is awake: delivered frames per second and
    /// the worst main-thread gap. Anything well above the frame interval means the bar is
    /// not keeping up.
    private func report(now: Double, interval: Double) {
        let elapsed = now - windowStart
        guard elapsed >= 2, windowTicks > 0 else { return }
        let fps = Double(windowTicks) / elapsed
        let worstMs = windowGapWorst * 1000
        let avgMs = (windowGapTotal / Double(windowTicks)) * 1000
        let targetFPS = 1 / interval
        let targetHz = 1 / interval
        Self.log.debug("lens ticks tickHz=\(fps, format: .fixed(precision: 1)) targetHz=\(targetHz, format: .fixed(precision: 0)) worstGapMs=\(worstMs, format: .fixed(precision: 2)) avgGapMs=\(avgMs, format: .fixed(precision: 2))")
        if PerfLog.enabled {
            // Deliberately not called a frame rate: this is how often the main-queue timer
            // fired, and how late it was. It is a main-thread pacing signal, not a count of
            // frames the display actually presented.
            PerfLog.mark("lens.window", String(format: "tickHz=%.1f targetHz=%.0f worstGapMs=%.2f avgGapMs=%.2f ticks=%d", fps, targetHz, worstMs, avgMs, windowTicks))
        }
        windowStart = now; windowTicks = 0; windowGapTotal = 0; windowGapWorst = 0
    }

    private func stopTicker() {
        ticker?.cancel()
        ticker = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
        lastStep = 0
        windowStart = 0; windowTicks = 0; windowGapTotal = 0; windowGapWorst = 0
    }

    // MARK: - Benchmark

    private var benchmarkStart: Double = 0
    private var benchmarkTicks = 0
    private var benchmarkGapTotal: Double = 0
    private var benchmarkGapWorst: Double = 0

    /// Records one frame against the whole-run benchmark, alongside the rolling window.
    private func accountBenchmark(gap: Double) {
        guard benchmarkStart > 0 else { return }
        benchmarkTicks += 1
        benchmarkGapTotal += gap
        benchmarkGapWorst = max(benchmarkGapWorst, gap)
    }

    func beginBenchmark() {
        benchmarkStart = ProcessInfo.processInfo.systemUptime
        benchmarkTicks = 0; benchmarkGapTotal = 0; benchmarkGapWorst = 0
    }

    /// Called by the synthetic sweep once it has finished.
    func summariseBenchmark() {
        guard benchmarkStart > 0, benchmarkTicks > 0 else { return }
        let elapsed = ProcessInfo.processInfo.systemUptime - benchmarkStart
        let fps = Double(benchmarkTicks) / elapsed
        let avg = (benchmarkGapTotal / Double(benchmarkTicks)) * 1000
        let worst = benchmarkGapWorst * 1000
        let verdict = benchmarkGapWorst > 1.5 / 60 ? "OVER" : "within"
        Self.log.notice("benchmark ticks=\(self.benchmarkTicks) seconds=\(elapsed, format: .fixed(precision: 2)) tickHz=\(fps, format: .fixed(precision: 1)) avgGapMs=\(avg, format: .fixed(precision: 2)) worstGapMs=\(worst, format: .fixed(precision: 2)) worstIs\(verdict, privacy: .public)")
        if PerfLog.enabled {
            PerfLog.mark("lens.benchmark", String(format: "tickHz=%.1f avgGapMs=%.2f worstGapMs=%.2f ticks=%d", fps, avg, worst, benchmarkTicks))
        }
        benchmarkStart = 0; benchmarkTicks = 0; benchmarkGapTotal = 0; benchmarkGapWorst = 0
    }

    deinit { ticker?.cancel() }
}
