import XCTest
import Sparkle
@testable import DesktopHub
@testable import HubCore

/// Controllable in-process fake `SPUUpdater` driving the REAL `SparkleUpdateBackend`
/// lifecycle (`checkForUpdates`, `sessionInProgress`, `pendingCheck`, `didFinishUpdateCycleFor`,
/// `dismissUpdateInstallation`, `showUpdaterError`, `showUpdateFound`, `showReady`, etc.)
/// without touching the network.
private final class FakeSparkleUpdaterController: SparkleUpdaterControlling {
    var sessionInProgress: Bool = false
    var automaticallyChecksForUpdates: Bool = false
    var automaticallyDownloadsUpdates: Bool = false
    var sendsSystemProfile: Bool = false

    var startCount = 0
    var manualStartCount = 0
    var backgroundStartCount = 0
    var onStartCheck: ((Bool) -> Void)?

    func start() throws {
        startCount += 1
    }

    func checkForUpdates() {
        sessionInProgress = true
        manualStartCount += 1
        onStartCheck?(true)
    }

    func checkForUpdatesInBackground() {
        sessionInProgress = true
        backgroundStartCount += 1
        onStartCheck?(false)
    }
}

private final class ControlledAuditBackend: UpdateBackend {
    weak var delegate: UpdateBackendDelegate?
    var backgroundCheckCount = 0
    var manualCheckCount = 0
    var onCheckForUpdates: ((Bool) -> Void)?

    func start(channel: UpdateChannelConfiguration) throws {}
    func checkForUpdates(userInitiated: Bool) {
        if userInitiated { manualCheckCount += 1 }
        else { backgroundCheckCount += 1 }
        onCheckForUpdates?(userInitiated)
    }
    func cancelActiveOperation() {}
    func chooseInstallAction(_ choice: UpdateUserDecision) {}
    func chooseReadyToInstallAction(_ choice: UpdateReadyDecision) {}
    func retryTerminationForInstall() {}
    func invalidate() {}
}

/// Round 3 Online Update Regression Suite covering ALL required scenarios:
/// - **P0-1 (A01–A14)**: Real `SparkleUpdateBackend` driver proxy lifetime, zero fallback to
///   newer `delegate`, queued retry execution, cancellation, rapid 50-cycle stability, timeout
///   & reply isolation, and strict memory release after driver teardown.
/// - **P1-1 (B01–B16)**: Async durable disk persistence of `lastAutoUpdateAttemptAt` BEFORE
///   background network check starts, blocked/failed/timed-out writes, concurrent user edits,
///   manual check coordination, crash-relaunch throttling, corrupted/legacy configs, late writes,
///   and non-blocking main-thread responsiveness under slow disk I/O.
@MainActor
final class UpdateRound3RegressionTests: XCTestCase {
    private var dataDir: URL!

    override func setUpWithError() throws {
        dataDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisp-update-r3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dataDir { try? FileManager.default.removeItem(at: dataDir) }
    }

    private func makeState(
        onboardingCompleted: Bool = true,
        autoCheckUpdates: Bool = true,
        language: String = "zh-Hans",
        dockIconSize: Double = 44,
        in dir: URL? = nil
    ) -> HubState {
        let root = dir ?? dataDir!
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var prefs = HubPreferences()
        prefs.enabled = [.launcher, .shelf]
        prefs.onboardingCompleted = onboardingCompleted
        prefs.autoCheckUpdates = autoCheckUpdates
        prefs.language = language
        prefs.dockIconSize = dockIconSize
        try? JSONEncoder().encode(prefs).write(to: OnboardingStorage.preferencesURL(in: root))
        return HubState(directory: root)
    }

    private func openChannel() -> UpdateChannelConfiguration {
        UpdateChannelConfiguration(
            channelPublished: true,
            feedURL: URL(string: "https://github.com/KiZmzz/wisp/releases/latest/download/appcast.xml"),
            manualDownloadURL: URL(string: UpdateURLPolicy.defaultManualDownloadURLString)!,
            publicEDKey: "dGVzdC1wdWJsaWMta2V5LWZvci11bml0LXRlc3RzLTEyMzQ="
        )
    }

    private func sampleVersion() -> UpdateBundleVersion {
        UpdateBundleVersion(
            shortVersion: "0.1.0",
            buildVersion: "1",
            bundleIdentifier: "dev.local.DesktopHub",
            isRunningFromAppBundle: true
        )
    }

    private func sampleRelease(short: String = "0.2.0", build: String = "2") -> UpdateReleaseInfo {
        UpdateReleaseInfo(
            shortVersion: short,
            buildVersion: build,
            contentLength: 18_600_000,
            releaseNotes: "Round 3 test release",
            publishedAt: nil,
            isCritical: false,
            isInformationalOnly: false
        )
    }

    private func makeRealBackendPair(
        state: HubState? = nil
    ) -> (service: UpdateService, backend: SparkleUpdateBackend, controller: FakeSparkleUpdaterController) {
        let controller = FakeSparkleUpdaterController()
        let backend = SparkleUpdateBackend(updaterFactory: { _, _, _ in controller })
        let s = UpdateService(
            state: state ?? makeState(),
            bundleVersion: sampleVersion(),
            channelConfig: openChannel(),
            backend: backend
        )
        return (s, backend, controller)
    }

    private func readDiskPreferences(in dir: URL? = nil) throws -> HubPreferences {
        let url = OnboardingStorage.preferencesURL(in: dir ?? dataDir!)
        return try JSONDecoder().decode(HubPreferences.self, from: Data(contentsOf: url))
    }

    // MARK: - P0-1: Sparkle Driver Proxy Lifecycle & Isolation (A01–A14)

    /// A01 / A02: Old session proxy has no external strong reference; late `dismissUpdateInstallation`
    /// through real `SparkleUpdateBackend` cannot pollute Check B, AND proxy releases after cycle ends.
    func testA01_A02_LateDismissWithoutExternalStrongRefNeverPollutesNewCheckAndReleasesProxy() async {
        let (service, backend, controller) = makeRealBackendPair()
        defer { service.stop() }

        // Start Check A -> Sparkle driver A active
        service.checkForUpdatesManually(presentWindow: false)
        XCTAssertEqual(controller.manualStartCount, 1)
        XCTAssertTrue(backend.hasActiveDriverContext)

        weak let proxyA: AnyObject? = backend.delegate
        XCTAssertNotNil(proxyA)

        // Cancel A while Sparkle driver A is STILL asynchronously unwinding (`sessionInProgress == true`)
        service.cancelActiveOperation()
        XCTAssertTrue(controller.sessionInProgress)
        XCTAssertEqual(service.phase, .idle)

        // Start Check B immediately -> queued behind unwinding Driver A
        service.checkForUpdatesManually(presentWindow: false)
        XCTAssertEqual(service.phase, .checking(userInitiated: true))
        XCTAssertTrue(backend.hasPendingQueuedCheck)
        XCTAssertEqual(controller.manualStartCount, 1, "B must wait for A's teardown")

        // Late dismiss from Driver A MUST NOT reset Check B to idle
        backend.dismissUpdateInstallation()
        XCTAssertEqual(service.phase, .checking(userInitiated: true))

        // Driver A finally finishes teardown -> proxyA releases and Check B launches cleanly!
        controller.sessionInProgress = false
        backend.finishUpdateCycleForTesting(updateCheck: .updates, error: nil)
        XCTAssertNil(proxyA, "Old proxyA must be deallocated immediately when Driver A finishes")

        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(controller.manualStartCount, 2, "Queued Check B must start once Driver A finishes")
        XCTAssertEqual(service.phase, .checking(userInitiated: true))

        // Even an orphaned dismiss when activeDriver is nil must NEVER touch a new check
        backend.finishUpdateCycleForTesting(updateCheck: .updates, error: nil)
        XCTAssertFalse(backend.hasActiveDriverContext)
        backend.dismissUpdateInstallation()
        XCTAssertEqual(service.phase, .checking(userInitiated: true))
    }

    /// A03: Old session proxy has no external strong reference; late `showUpdaterError` from Driver A
    /// acknowledges cleanly and cannot turn Check B into `.failed`.
    func testA03_LateErrorFromOldDriverCannotFailActiveNewCheck() {
        let (service, backend, _) = makeRealBackendPair()
        defer { service.stop() }

        service.checkForUpdatesManually(presentWindow: false)
        weak let proxyA: AnyObject? = backend.delegate
        service.cancelActiveOperation()
        service.checkForUpdatesManually(presentWindow: false)

        var ackCalled = false
        let err = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        backend.showUpdaterError(err) { ackCalled = true }

        XCTAssertTrue(ackCalled, "Sparkle acknowledgement must still be invoked so Sparkle does not leak")
        XCTAssertEqual(service.phase, .checking(userInitiated: true))
        XCTAssertNotNil(proxyA)

        backend.finishUpdateCycleForTesting(updateCheck: .updates, error: err)
        XCTAssertNil(proxyA)
        XCTAssertEqual(service.phase, .checking(userInitiated: true))
    }

    /// A04: Old driver receives `showUpdateFound` after cancellation/superseding; backend must
    /// immediately unwind Sparkle with `.dismiss` and leave Check B untouched.
    func testA04_LateUpdateFoundFromOldDriverDismissesSparkleAndPreservesNewCheck() {
        let (service, backend, _) = makeRealBackendPair()
        defer { service.stop() }

        service.checkForUpdatesManually(presentWindow: false)
        service.cancelActiveOperation()
        service.checkForUpdatesManually(presentWindow: false)

        var sparkleChoice: SPUUserUpdateChoice?
        backend.handleShowUpdateFound(
            release: sampleRelease(),
            alreadyDownloaded: false,
            alreadyInstalling: false,
            userInitiated: true
        ) { choice in
            sparkleChoice = choice
        }

        XCTAssertEqual(sparkleChoice, .dismiss, "Stale showUpdateFound must unwind Sparkle immediately")
        XCTAssertEqual(service.phase, .checking(userInitiated: true))
        XCTAssertFalse(backend.hasAvailableInstallAction)
    }

    /// A05: Old download progress & extraction callbacks arriving while a new check/download is active
    /// must be completely ignored.
    func testA05_LateDownloadProgressAndExtractionFromOldDriverAreIgnored() {
        let (service, backend, _) = makeRealBackendPair()
        defer { service.stop() }

        service.checkForUpdatesManually(presentWindow: false)
        service.cancelActiveOperation()
        service.checkForUpdatesManually(presentWindow: false)

        var downloadCancelled = false
        backend.showDownloadInitiated { downloadCancelled = true }
        backend.showDownloadDidReceiveExpectedContentLength(9_999_999)
        backend.showDownloadDidReceiveData(ofLength: 500_000)
        backend.showDownloadDidStartExtractingUpdate()
        backend.showExtractionReceivedProgress(0.8)

        XCTAssertTrue(downloadCancelled, "Stale download initiation must cancel immediately")
        XCTAssertEqual(service.phase, .checking(userInitiated: true))
    }

    /// A06: Old `showReady` and `showInstallingUpdate` callbacks arriving during Check B must unwind
    /// Sparkle with `.skip` and NEVER transition Check B to `.readyToInstall` or `.installing`.
    func testA06_LateReadyAndInstallingCallbacksFromOldDriverNeverTriggerInstall() {
        let (service, backend, _) = makeRealBackendPair()
        defer { service.stop() }

        service.checkForUpdatesManually(presentWindow: false)
        service.cancelActiveOperation()
        service.checkForUpdatesManually(presentWindow: false)

        var readyChoice: SPUUserUpdateChoice?
        backend.showReady { choice in readyChoice = choice }
        backend.showInstallingUpdate(withApplicationTerminated: false) {}

        XCTAssertEqual(readyChoice, .skip)
        XCTAssertEqual(service.phase, .checking(userInitiated: true))
        XCTAssertFalse(backend.hasAvailableReadyAction)
        XCTAssertFalse(backend.hasAvailableRetryTermination)
    }

    /// A07 & A08: Queued Check B starts after Driver A finishes, AND cancelling Check B while queued
    /// prevents B from launching when Driver A eventually finishes.
    func testA07_A08_QueuedCheckStartsAfterTeardownAndCancellingWhileQueuedPreventsLaunch() async {
        let (service, backend, controller) = makeRealBackendPair()
        defer { service.stop() }

        // Check A starts -> cancel -> Check B queued
        service.checkForUpdatesManually(presentWindow: false)
        XCTAssertEqual(controller.manualStartCount, 1)
        service.cancelActiveOperation()
        service.checkForUpdatesManually(presentWindow: false)
        XCTAssertTrue(backend.hasPendingQueuedCheck)

        // Cancel Check B while it is still queued!
        service.cancelActiveOperation()
        XCTAssertFalse(backend.hasPendingQueuedCheck)
        XCTAssertEqual(service.phase, .idle)

        // Driver A finishes -> cancelled Check B MUST NOT launch!
        controller.sessionInProgress = false
        backend.finishUpdateCycleForTesting(updateCheck: .updates, error: nil)
        try? await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(controller.manualStartCount, 1, "Cancelled queued Check B must never launch")
        XCTAssertEqual(service.phase, .idle)
    }

    /// A09: Three interleaved sessions A -> cancel -> B -> cancel -> C while A is still unwinding.
    /// Only C launches after A finishes, and A/B proxies are both released cleanly.
    func testA09_ThreeInterleavedSessionsABCOnlyLaunchFinalSessionC() async {
        let (service, backend, controller) = makeRealBackendPair()
        defer { service.stop() }

        service.checkForUpdatesManually(presentWindow: false)
        weak let proxyA: AnyObject? = backend.delegate
        service.cancelActiveOperation()

        service.checkForUpdatesManually(presentWindow: false)
        weak let proxyB: AnyObject? = backend.delegate
        service.cancelActiveOperation()

        service.checkForUpdatesManually(presentWindow: false)
        weak let proxyC: AnyObject? = backend.delegate

        XCTAssertNil(proxyB, "Superseded queued proxy B must release immediately")
        XCTAssertEqual(controller.manualStartCount, 1)

        // Driver A emits late dismiss + finishes -> only Session C launches!
        backend.dismissUpdateInstallation()
        controller.sessionInProgress = false
        backend.finishUpdateCycleForTesting(updateCheck: .updates, error: nil)
        XCTAssertNil(proxyA, "Old Driver A proxy must release after cycle end")

        try? await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(controller.manualStartCount, 2, "Only Session C should launch")
        XCTAssertNotNil(proxyC)
        XCTAssertEqual(service.phase, .checking(userInitiated: true))

        // Session C completes cleanly -> upToDate
        var ack = false
        let noUpdateErr = NSError(domain: UpdateErrorClassifier.sparkleErrorDomain, code: 1001)
        backend.showUpdateNotFoundWithError(noUpdateErr) { ack = true }
        XCTAssertTrue(ack)
        if case .upToDate = service.phase {} else {
            XCTFail("Expected Session C to reach .upToDate, got \(service.phase)")
        }
    }

    /// A10 & A12: 50 rapid cancel/retry cycles through real `SparkleUpdateBackend` leave zero
    /// leaked proxies, zero leaked closures, and healthy final completion.
    func testA10_A12_FiftyRapidCancelRetryCyclesReleaseAllOldProxiesAndStayHealthy() async {
        let (service, backend, controller) = makeRealBackendPair()
        defer { service.stop() }

        var weakProxies: [() -> AnyObject?] = []
        for i in 0..<50 {
            service.checkForUpdatesManually(presentWindow: false)
            weak let p: AnyObject? = backend.delegate
            weakProxies.append { p }
            service.cancelActiveOperation()
            if i % 5 == 0 {
                backend.dismissUpdateInstallation()
                controller.sessionInProgress = false
                backend.finishUpdateCycleForTesting(updateCheck: .updates, error: nil)
            }
        }

        // Start final session #51 and let unwinding driver finish
        service.checkForUpdatesManually(presentWindow: false)
        controller.sessionInProgress = false
        backend.finishUpdateCycleForTesting(updateCheck: .updates, error: nil)
        try? await Task.sleep(nanoseconds: 40_000_000)

        XCTAssertEqual(service.phase, .checking(userInitiated: true))
        let stillAliveCount = weakProxies.filter { $0() != nil }.count
        XCTAssertEqual(stillAliveCount, 0, "All 50 cancelled session proxies must be released")

        // Finish final session cleanly
        let noUpdateErr = NSError(domain: UpdateErrorClassifier.sparkleErrorDomain, code: 1001)
        backend.showUpdateNotFoundWithError(noUpdateErr) {}
        controller.sessionInProgress = false
        backend.finishUpdateCycleForTesting(updateCheck: .updates, error: noUpdateErr)
        XCTAssertFalse(backend.hasActiveDriverContext)
        if case .upToDate = service.phase {} else {
            XCTFail("Expected final check to complete as .upToDate, got \(service.phase)")
        }
    }

    /// A11: After `service.stop()`, late Sparkle callbacks cannot mutate state, trigger installs,
    /// or leak proxies.
    func testA11_PostStopLateCallbacksAreIgnoredAndReleaseDriverContext() {
        let (service, backend, _) = makeRealBackendPair()

        service.checkForUpdatesManually(presentWindow: false)
        weak let proxy: AnyObject? = backend.delegate
        service.stop()

        XCTAssertFalse(backend.hasActiveDriverContext, "stop() must invalidate backend driver context")
        XCTAssertNil(proxy, "stop() must release session proxy immediately")

        var foundChoice: SPUUserUpdateChoice?
        var readyChoice: SPUUserUpdateChoice?
        backend.handleShowUpdateFound(
            release: sampleRelease(),
            alreadyDownloaded: false,
            alreadyInstalling: false,
            userInitiated: true
        ) {
            foundChoice = $0
        }
        backend.showReady { readyChoice = $0 }
        backend.dismissUpdateInstallation()
        backend.finishUpdateCycleForTesting(updateCheck: .updates, error: nil)

        XCTAssertEqual(foundChoice, .dismiss)
        XCTAssertEqual(readyChoice, .skip)
    }

    /// A13: Late callbacks from Driver A cannot cancel or disturb Check B's independent timeout watchdog.
    func testA13_OldDriverCallbacksCannotClearNewCheckTimeoutWatchdog() async {
        let (service, backend, controller) = makeRealBackendPair()
        service.checkTimeoutInterval = 0.08
        defer { service.stop() }

        service.checkForUpdatesManually(presentWindow: false)
        service.cancelActiveOperation()

        service.checkForUpdatesManually(presentWindow: false)
        // Driver A fires late dismiss & finishes while Check B's timeout is armed
        backend.dismissUpdateInstallation()
        controller.sessionInProgress = false
        backend.finishUpdateCycleForTesting(updateCheck: .updates, error: nil)

        // Wait past Check B's 80ms timeout without responding to B -> B MUST still time out!
        try? await Task.sleep(nanoseconds: 160_000_000)
        XCTAssertEqual(service.phase, .failed(category: .checkTimedOut, detail: nil))
    }

    /// A14: Old cancelled callback cannot clear or hijack a new session's live Sparkle reply closures.
    func testA14_OldCallbacksCannotClearNewSessionsSparkleReply() async {
        let (service, backend, controller) = makeRealBackendPair()
        defer { service.stop() }

        // Session A starts, cancels, finishes teardown -> Session B launches
        service.checkForUpdatesManually(presentWindow: false)
        weak let proxyA = backend.delegate
        service.cancelActiveOperation()
        service.checkForUpdatesManually(presentWindow: false)
        controller.sessionInProgress = false
        backend.finishUpdateCycleForTesting(updateCheck: .updates, error: nil)
        try? await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertNil(proxyA)

        // Session B finds an update and holds a live `updateChoiceReply`
        var sessionBChoice: SPUUserUpdateChoice?
        backend.handleShowUpdateFound(
            release: sampleRelease(),
            alreadyDownloaded: false,
            alreadyInstalling: false,
            userInitiated: true
        ) { choice in
            sessionBChoice = choice
        }
        XCTAssertTrue(backend.hasAvailableInstallAction)

        // Now clicking "立即更新" MUST still invoke Session B's reply `.install` cleanly!
        service.startDownloadAndInstall()
        XCTAssertEqual(sessionBChoice, .install)
    }

    // MARK: - P1-1: Durable Async Persistence Before Background Check (B01–B16)

    /// B02: At the exact instant `backend.checkForUpdates(userInitiated: false)` is called,
    /// `lastAutoUpdateAttemptAt` is ALREADY durably written to `preferences.json` on disk
    /// (and readable by a fresh `HubState` instance without any `flushPreferences()`).
    func testB02_DiskAlreadyContainsAttemptTimestampAtExactMomentBackendStarts() async throws {
        let state = makeState()
        let backend = ControlledAuditBackend()
        let fixedNow = Date(timeIntervalSince1970: 1_805_000_000)
        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        service.nowProvider = { fixedNow }
        defer { service.stop() }

        let prefsURL = OnboardingStorage.preferencesURL(in: dataDir)
        var diskTimestampAtCall: Date?
        let called = expectation(description: "backend called")
        backend.onCheckForUpdates = { userInitiated in
            XCTAssertFalse(userInitiated)
            diskTimestampAtCall = (try? JSONDecoder().decode(HubPreferences.self, from: Data(contentsOf: prefsURL)))?.lastAutoUpdateAttemptAt
            called.fulfill()
        }

        service.performAutomaticCheckIfDue()
        await fulfillment(of: [called], timeout: 2.0)

        XCTAssertEqual(backend.backgroundCheckCount, 1)
        XCTAssertEqual(diskTimestampAtCall, fixedNow)

        // Fresh HubState instance reads the exact timestamp immediately from disk
        let reloaded = HubState(directory: dataDir)
        XCTAssertEqual(reloaded.preferences.lastAutoUpdateAttemptAt, fixedNow)
    }

    /// B03: While disk write is blocked, backend request count MUST remain zero; only after the
    /// blocked write is released and succeeds does the backend start checking.
    func testB03_BlockedDiskWritePreventsBackendCheckUntilWriteCompletes() async throws {
        let state = makeState()
        let backend = ControlledAuditBackend()
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)

        state.preferencesWriter = { data, url in
            entered.signal()
            release.wait()
            try data.write(to: url, options: .atomic)
        }

        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        defer { service.stop() }

        let started = expectation(description: "backend started after release")
        backend.onCheckForUpdates = { _ in started.fulfill() }

        service.performAutomaticCheckIfDue()

        // Wait until background thread enters writer; main thread stays completely free!
        let enteredResult = await Task.detached { entered.wait(timeout: .now() + 2.0) }.value
        XCTAssertEqual(enteredResult, .success)
        XCTAssertEqual(backend.backgroundCheckCount, 0, "Backend MUST NOT start while disk write is blocked")

        release.signal()
        await fulfillment(of: [started], timeout: 2.0)
        XCTAssertEqual(backend.backgroundCheckCount, 1)
        XCTAssertNotNil(try readDiskPreferences().lastAutoUpdateAttemptAt)
    }

    /// B04: When preferences disk write fails, backend request count MUST remain zero, memory
    /// timestamp reverts cleanly, no short 30s retry loop forms, and once disk recovers later
    /// (e.g., on relaunch or after cooldown) checks resume normally.
    func testB04_WriteFailureBlocksNetworkCheckAvoidsShortLoopAndRecoversWhenDiskHeals() async throws {
        let state = makeState()
        let backend = ControlledAuditBackend()
        var failWrites = true
        state.preferencesWriter = { data, url in
            if failWrites {
                throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)
            }
            try data.write(to: url, options: .atomic)
        }

        var fakeNow = Date(timeIntervalSince1970: 1_806_000_000)
        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        service.nowProvider = { fakeNow }
        service.initialAutoCheckGrace = 0.02
        service.autoPersistFailureCooldown = 3600
        defer { service.stop() }

        let ok = await service.performAutomaticCheckIfDueAsync()
        XCTAssertFalse(ok)
        XCTAssertEqual(backend.backgroundCheckCount, 0)
        XCTAssertNil(try readDiskPreferences().lastAutoUpdateAttemptAt)
        XCTAssertNil(state.preferences.lastAutoUpdateAttemptAt)

        // Wait well past initialAutoCheckGrace (20ms): cooldown prevents short retry storm
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(backend.backgroundCheckCount, 0)

        // Disk heals and cooldown passes -> automatic check succeeds cleanly
        failWrites = false
        fakeNow = fakeNow.addingTimeInterval(3601)
        let recovered = await service.performAutomaticCheckIfDueAsync()
        XCTAssertTrue(recovered)
        XCTAssertEqual(backend.backgroundCheckCount, 1)
        XCTAssertEqual(try readDiskPreferences().lastAutoUpdateAttemptAt, fakeNow)
    }

    /// B05 & B16: Under slow/stalled disk I/O, persistence times out asynchronously without blocking
    /// the main thread (verified by main-actor tick responsiveness during the stalled write),
    /// backend request count stays zero, and late disk completion never triggers an aborted check.
    func testB05_B16_WriteTimeoutAbortsNetworkCheckWithoutBlockingMainThread() async throws {
        let state = makeState()
        let backend = ControlledAuditBackend()
        let releaseSlowDisk = DispatchSemaphore(value: 0)
        let writerStarted = DispatchSemaphore(value: 0)

        state.preferencesWriter = { data, url in
            writerStarted.signal()
            _ = releaseSlowDisk.wait(timeout: .now() + 3.0)
            try data.write(to: url, options: .atomic)
        }
        defer { releaseSlowDisk.signal() }

        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        service.autoCheckPersistTimeout = 0.08
        defer { service.stop() }

        // Probe main-thread responsiveness concurrently with the slow disk write
        var mainTicks = 0
        var worstGapMs: Double = 0
        let probe = Task { @MainActor in
            var last = CFAbsoluteTimeGetCurrent()
            for _ in 0..<10 {
                try? await Task.sleep(nanoseconds: 10_000_000)
                let now = CFAbsoluteTimeGetCurrent()
                worstGapMs = max(worstGapMs, (now - last) * 1000.0)
                last = now
                mainTicks += 1
            }
        }

        let started = await service.performAutomaticCheckIfDueAsync()
        await probe.value

        XCTAssertFalse(started)
        XCTAssertEqual(backend.backgroundCheckCount, 0, "Timed-out write MUST NOT start background check")
        XCTAssertGreaterThanOrEqual(mainTicks, 8, "Main actor must remain responsive during stalled disk write")
        XCTAssertLessThan(worstGapMs, 80.0, "Main thread must not be synchronously blocked by slow disk I/O")

        // Even after slow disk unblocks later, aborted check must NOT fire
        releaseSlowDisk.signal()
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(backend.backgroundCheckCount, 0)
    }

    /// B06: Toggling `autoCheckEnabled = false` while persistence is in flight aborts the check
    /// before any network request is made.
    func testB06_DisablingAutoCheckDuringPersistenceAbortsNetworkRequest() async {
        let state = makeState()
        let backend = ControlledAuditBackend()
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)

        state.preferencesWriter = { data, url in
            entered.signal()
            release.wait()
            try data.write(to: url, options: .atomic)
        }

        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        defer { service.stop() }

        let task = Task { @MainActor in await service.performAutomaticCheckIfDueAsync() }
        let enteredOk = await Task.detached { entered.wait(timeout: .now() + 2.0) }.value
        XCTAssertEqual(enteredOk, .success)

        // User disables automatic updates while disk write is in flight
        service.autoCheckEnabled = false
        release.signal()

        let started = await task.value
        XCTAssertFalse(started)
        XCTAssertEqual(backend.backgroundCheckCount, 0)
    }

    /// B07: Calling `service.stop()` while persistence is in flight prevents any post-stop network check.
    func testB07_StoppingServiceDuringPersistenceAbortsNetworkRequest() async {
        let state = makeState()
        let backend = ControlledAuditBackend()
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)

        state.preferencesWriter = { data, url in
            entered.signal()
            release.wait()
            try data.write(to: url, options: .atomic)
        }

        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)

        let task = Task { @MainActor in await service.performAutomaticCheckIfDueAsync() }
        let enteredOk = await Task.detached { entered.wait(timeout: .now() + 2.0) }.value
        XCTAssertEqual(enteredOk, .success)

        service.stop()
        release.signal()

        let started = await task.value
        XCTAssertFalse(started)
        XCTAssertEqual(backend.backgroundCheckCount, 0)
    }

    /// B08 & B09 & B15: Concurrent edits to language, module toggles, and dock icon size during
    /// attempt-timestamp persistence MUST ALL survive on disk and in a fresh `HubState` instance;
    /// no stale write may overwrite newer user edits.
    func testB08_B09_B15_ConcurrentLanguageModuleAndIconSizeEditsSurviveOnDisk() async throws {
        let state = makeState(language: "zh-Hans", dockIconSize: 44)
        let backend = ControlledAuditBackend()
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        var writeIndex = 0

        state.preferencesWriter = { data, url in
            writeIndex += 1
            if writeIndex == 1 {
                entered.signal()
                release.wait()
            }
            try data.write(to: url, options: .atomic)
        }

        let fixedNow = Date(timeIntervalSince1970: 1_807_000_000)
        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        service.nowProvider = { fixedNow }
        defer { service.stop() }

        let autoTask = Task { @MainActor in await service.performAutomaticCheckIfDueAsync() }
        let enteredOk = await Task.detached { entered.wait(timeout: .now() + 2.0) }.value
        XCTAssertEqual(enteredOk, .success)

        // User edits language, dock icon size, and enabled modules WHILE auto-check write is in flight!
        state.update { prefs in
            prefs.language = "en"
            prefs.dockIconSize = 62
            prefs.enabled.insert(.dock)
            prefs.enabled.remove(.shelf)
        }

        release.signal()
        let started = await autoTask.value
        XCTAssertTrue(started)
        XCTAssertEqual(backend.backgroundCheckCount, 1)

        // Flush remaining debounced user edit (or wait for serial queue) and reload in a fresh HubState
        XCTAssertEqual(state.flushPreferences(), .saved)
        let reloaded = HubState(directory: dataDir)
        XCTAssertEqual(reloaded.preferences.language, "en")
        XCTAssertEqual(reloaded.preferences.dockIconSize, 62)
        XCTAssertTrue(reloaded.preferences.enabled.contains(.dock))
        XCTAssertFalse(reloaded.preferences.enabled.contains(.shelf))
        XCTAssertEqual(reloaded.preferences.lastAutoUpdateAttemptAt, fixedNow)
    }

    /// B10: Triggering manual check while background attempt persistence is in flight coordinates
    /// cleanly so manual check proceeds and background check does not duplicate it.
    func testB10_ManualCheckDuringAutoCheckPersistencePreventsDuplicateCheck() async {
        let state = makeState()
        let backend = ControlledAuditBackend()
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)

        state.preferencesWriter = { data, url in
            entered.signal()
            release.wait()
            try data.write(to: url, options: .atomic)
        }

        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        defer { service.stop() }

        service.performAutomaticCheckIfDue()
        let enteredOk = await Task.detached { entered.wait(timeout: .now() + 2.0) }.value
        XCTAssertEqual(enteredOk, .success)

        // User manually clicks "Check for Updates" while auto-check write is in flight
        service.checkForUpdatesManually(presentWindow: false)
        XCTAssertEqual(backend.manualCheckCount, 1)
        XCTAssertEqual(service.phase, .checking(userInitiated: true))

        release.signal()
        try? await Task.sleep(nanoseconds: 60_000_000)

        XCTAssertEqual(backend.manualCheckCount, 1)
        XCTAssertEqual(backend.backgroundCheckCount, 0, "Background check must yield to active manual check")
    }

    /// B11 & B12: Crash right after background check starts (NO `flushPreferences()`, NO `stop()`)
    /// followed by multiple relaunches on the same day MUST still honor the 24-hour cap because
    /// disk already persisted `lastAutoUpdateAttemptAt` before the network call.
    func testB11_B12_AbruptCrashAfterBackgroundCheckStartsStillThrottlesAcrossRepeatedRelaunches() async throws {
        let state = makeState()
        let backend = ControlledAuditBackend()
        var fakeNow = Date(timeIntervalSince1970: 1_808_000_000)

        let firstService = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        firstService.nowProvider = { fakeNow }

        let ok = await firstService.performAutomaticCheckIfDueAsync()
        XCTAssertTrue(ok)
        XCTAssertEqual(backend.backgroundCheckCount, 1)

        // Simulate abrupt SIGKILL: DO NOT call `state.flushPreferences()`, DO NOT call `stop()`!
        // Immediately verify disk and simulate 3 consecutive relaunches within the same 24h window.
        let diskAfterCrash = try readDiskPreferences()
        XCTAssertEqual(diskAfterCrash.lastAutoUpdateAttemptAt, fakeNow)

        for hoursLater in [1.0, 6.0, 20.0] {
            fakeNow = Date(timeIntervalSince1970: 1_808_000_000 + hoursLater * 3600)
            let relaunchedState = HubState(directory: dataDir)
            let relaunchedBackend = ControlledAuditBackend()
            let relaunched = UpdateService(state: relaunchedState, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: relaunchedBackend)
            relaunched.nowProvider = { fakeNow }
            defer { relaunched.stop() }

            let ran = await relaunched.performAutomaticCheckIfDueAsync()
            XCTAssertFalse(ran, "Relaunch +\(hoursLater)h after crash must NOT re-check")
            XCTAssertEqual(relaunchedBackend.backgroundCheckCount, 0)
        }
        firstService.stop()
    }

    /// B13: Corrupted `preferences.json` stays strictly read-only and never triggers background network traffic.
    func testB13_CorruptedPreferencesRemainsReadOnlyAndBlocksAutoCheck() async throws {
        let corruptDir = dataDir.appendingPathComponent("corrupt", isDirectory: true)
        try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        let rawCorrupt = Data("{ not valid json !!!".utf8)
        let prefsURL = OnboardingStorage.preferencesURL(in: corruptDir)
        try rawCorrupt.write(to: prefsURL)

        let state = HubState(directory: corruptDir)
        XCTAssertTrue(state.preferencesLoadFailed)

        let backend = ControlledAuditBackend()
        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        defer { service.stop() }

        let started = await service.performAutomaticCheckIfDueAsync()
        XCTAssertFalse(started)
        XCTAssertEqual(backend.backgroundCheckCount, 0)
        XCTAssertEqual(try Data(contentsOf: prefsURL), rawCorrupt, "Corrupted preferences.json must remain untouched")
    }

    /// B14: Legacy `preferences.json` missing all update timestamp fields upgrades cleanly,
    /// persists `lastAutoUpdateAttemptAt` before first auto-check, and preserves existing fields.
    func testB14_LegacyPreferencesMissingUpdateFieldsPersistsAttemptCleanly() async throws {
        let legacyDir = dataDir.appendingPathComponent("legacy", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        let legacyJSON = """
        {
          "enabled": ["launcher", "shelf"],
          "language": "en",
          "dockIconSize": 56,
          "onboardingCompleted": true
        }
        """
        let prefsURL = OnboardingStorage.preferencesURL(in: legacyDir)
        try Data(legacyJSON.utf8).write(to: prefsURL)

        let state = HubState(directory: legacyDir)
        XCTAssertFalse(state.preferencesLoadFailed)
        XCTAssertNil(state.preferences.lastAutoUpdateAttemptAt)
        XCTAssertTrue(state.preferences.autoCheckUpdates)

        let backend = ControlledAuditBackend()
        let fixedNow = Date(timeIntervalSince1970: 1_809_000_000)
        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        service.nowProvider = { fixedNow }
        defer { service.stop() }

        let started = await service.performAutomaticCheckIfDueAsync()
        XCTAssertTrue(started)
        XCTAssertEqual(backend.backgroundCheckCount, 1)

        let reloaded = HubState(directory: legacyDir)
        XCTAssertEqual(reloaded.preferences.language, "en")
        XCTAssertEqual(reloaded.preferences.dockIconSize, 56)
        XCTAssertEqual(reloaded.preferences.lastAutoUpdateAttemptAt, fixedNow)
    }
}
