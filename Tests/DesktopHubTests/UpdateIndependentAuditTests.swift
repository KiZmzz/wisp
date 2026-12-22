import XCTest
import AppKit
import SwiftUI
@testable import DesktopHub
import HubCore

/// Deterministic mock backend preserved verbatim from Codex independent audit
/// (`build/update-audit.o9KERp/audit.swift`).
@MainActor
final class AuditMockBackend: UpdateBackend {
    weak var delegate: UpdateBackendDelegate?
    var sessionInProgress: Bool = false

    var startError: Error?
    private(set) var startCallCount = 0
    private(set) var manualCheckCount = 0
    private(set) var backgroundCheckCount = 0
    private(set) var cancelCount = 0
    private(set) var installChoices: [UpdateUserDecision] = []
    private(set) var readyChoices: [UpdateReadyDecision] = []
    private(set) var retryTerminateCount = 0

    var hasAvailableInstallAction: Bool = true
    var hasAvailableReadyAction: Bool = true
    var hasAvailableRetryTermination: Bool = true
    var onCheckForUpdates: ((Bool) -> Void)?

    func start(channel: UpdateChannelConfiguration) throws {
        startCallCount += 1
        if let startError {
            throw startError
        }
    }

    func checkForUpdates(userInitiated: Bool) {
        if userInitiated {
            manualCheckCount += 1
        } else {
            backgroundCheckCount += 1
        }
        sessionInProgress = true
        onCheckForUpdates?(userInitiated)
        delegate?.backendDidStartCheck(userInitiated: userInitiated)
    }

    func cancelActiveOperation() {
        cancelCount += 1
        sessionInProgress = false
    }

    func chooseInstallAction(_ choice: UpdateUserDecision) {
        installChoices.append(choice)
        if choice != .install {
            sessionInProgress = false
        }
    }

    func chooseReadyToInstallAction(_ choice: UpdateReadyDecision) {
        readyChoices.append(choice)
        if choice == .cancelStaged {
            sessionInProgress = false
        }
    }

    func retryTerminationForInstall() {
        retryTerminateCount += 1
    }

    func invalidate() {
        sessionInProgress = false
    }
}

@MainActor
final class UpdateIndependentAuditTests: XCTestCase {
    private var dataDir: URL!

    override func setUpWithError() throws {
        dataDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisp-update-audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dataDir {
            try? FileManager.default.removeItem(at: dataDir)
        }
    }

    private func makeState(
        onboardingCompleted: Bool = true,
        autoCheckUpdates: Bool = true,
        language: String = "zh-Hans",
        lastUpdateCheckAt: Date? = nil,
        skippedUpdateVersion: String? = nil
    ) -> HubState {
        var prefs = HubPreferences()
        prefs.enabled = []
        prefs.onboardingCompleted = onboardingCompleted
        prefs.autoCheckUpdates = autoCheckUpdates
        prefs.language = language
        prefs.lastUpdateCheckAt = lastUpdateCheckAt
        prefs.skippedUpdateVersion = skippedUpdateVersion
        if let encoded = try? JSONEncoder().encode(prefs) {
            try? encoded.write(to: OnboardingStorage.preferencesURL(in: dataDir), options: .atomic)
        }
        return HubState(directory: dataDir)
    }

    private func openChannel() -> UpdateChannelConfiguration {
        UpdateChannelConfiguration(
            channelPublished: true,
            feedURL: URL(string: UpdateURLPolicy.defaultFeedURLString)!,
            manualDownloadURL: URL(string: UpdateURLPolicy.defaultManualDownloadURLString)!,
            publicEDKey: "dGVzdC1wdWJsaWMtZWQtMjU1MTkta2V5"
        )
    }

    private func sampleRelease(short: String = "0.2.0", build: String = "2") -> UpdateReleaseInfo {
        UpdateReleaseInfo(
            shortVersion: short,
            buildVersion: build,
            contentLength: 19_503_513,
            releaseNotes: "新增\n• 支持更多窗口布局方式\n• 新增截图编辑功能\n\n优化\n• 降低后台内存占用\n• 提升窗口切换流畅度\n\n修复\n• 修复部分场景下的窗口位置异常"
        )
    }

    private func sampleVersion() -> UpdateBundleVersion {
        UpdateBundleVersion(shortVersion: "0.1.0", buildVersion: "1", bundleIdentifier: "dev.local.DesktopHub", isRunningFromAppBundle: true)
    }

    // MARK: - Codex Original Reproduction Tests (Preserved Verbatim)

    func testBackgroundFailureMustNotCheckTwiceWithinDay() async {
        let backend = AuditMockBackend()
        let s = UpdateService(state: makeState(), bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        defer { s.stop() }
        s.initialAutoCheckGrace = 0.02
        s.performAutomaticCheckIfDue()
        backend.delegate?.backendDidFail(.checkTimedOut, detail: nil, userInitiated: false)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(backend.backgroundCheckCount, 1)
    }

    func testOldDismissMustNotStopRetry() {
        let backend = AuditMockBackend()
        let s = UpdateService(state: makeState(), bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        defer { s.stop() }
        s.checkForUpdatesManually(presentWindow: false)
        let first = backend.delegate
        s.cancelActiveOperation()
        s.checkForUpdatesManually(presentWindow: false)
        first?.backendDidDismiss()
        XCTAssertEqual(s.phase, .checking(userInitiated: true))
    }

    func testResumedDownloadUsesCorrectReply() {
        let backend = AuditMockBackend()
        let s = UpdateService(state: makeState(), bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        defer { s.stop() }
        s.checkForUpdatesManually(presentWindow: false)
        backend.delegate?.backendDidFindUpdate(sampleRelease(), alreadyDownloaded: true, alreadyInstalling: false, userInitiated: true)
        if case .available = s.phase { s.startDownloadAndInstall() } else { _ = s.installAndRelaunchNow() }
        XCTAssertEqual(backend.installChoices, [.install])
        XCTAssertTrue(backend.readyChoices.isEmpty)
    }

    // MARK: - P0-1 Boundary Tests: Daily Frequency Cap & Persistence Across Failures/Restarts

    func testBackgroundFailuresAcrossAllErrorTypesNeverRetryWithin24Hours() async {
        let errorCategories: [UpdateErrorCategory] = [
            .networkOffline,
            .githubUnavailable(statusCode: 403),
            .githubUnavailable(statusCode: 404),
            .githubUnavailable(statusCode: 429),
            .githubUnavailable(statusCode: 503),
            .checkTimedOut
        ]

        for category in errorCategories {
            let subDir = dataDir.appendingPathComponent("p01-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
            var prefs = HubPreferences()
            prefs.enabled = []
            prefs.onboardingCompleted = true
            prefs.autoCheckUpdates = true
            try? JSONEncoder().encode(prefs).write(to: OnboardingStorage.preferencesURL(in: subDir))

            let state = HubState(directory: subDir)
            let backend = AuditMockBackend()
            var fakeNow = Date(timeIntervalSince1970: 1_800_000_000)
            let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
            service.nowProvider = { fakeNow }
            service.initialAutoCheckGrace = 0.02
            defer { service.stop() }

            await service.performAutomaticCheckIfDueAsync()
            XCTAssertEqual(backend.backgroundCheckCount, 1)
            backend.delegate?.backendDidFail(category, detail: "err", userInitiated: false)
            XCTAssertEqual(state.preferences.lastAutoUpdateAttemptAt, fakeNow)

            // Wait well past initialAutoCheckGrace (0.02s): MUST NOT retry
            try? await Task.sleep(nanoseconds: 120_000_000)
            XCTAssertEqual(backend.backgroundCheckCount, 1, "Failure \(category) must NOT trigger rapid retry loop")

            // Relaunching Wisp 2 hours later on the same day MUST still honor the 24h cap!
            // (Timestamp was already durably persisted BEFORE backend started; no flush needed!)
            fakeNow = fakeNow.addingTimeInterval(2 * 3600)
            let relaunchedState = HubState(directory: subDir)
            let relaunchedBackend = AuditMockBackend()
            let relaunched = UpdateService(state: relaunchedState, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: relaunchedBackend)
            relaunched.nowProvider = { fakeNow }
            relaunched.initialAutoCheckGrace = 0.02
            defer { relaunched.stop() }
            relaunched.startIfEligible()
            await relaunched.performAutomaticCheckIfDueAsync()
            try? await Task.sleep(nanoseconds: 80_000_000)
            XCTAssertEqual(relaunchedBackend.backgroundCheckCount, 0, "Relaunch same day must NOT re-check after \(category)")

            // Advancing clock past 24 hours allows exactly one new automatic check
            fakeNow = fakeNow.addingTimeInterval(23 * 3600)
            await relaunched.performAutomaticCheckIfDueAsync()
            XCTAssertEqual(relaunchedBackend.backgroundCheckCount, 1)
        }
    }

    func testManualCheckAllowedAfterAutoFailureAndManualFailureDoesNotSpawnBackgroundRetry() async {
        let state = makeState()
        let backend = AuditMockBackend()
        let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        service.nowProvider = { fixedNow }
        service.initialAutoCheckGrace = 0.02
        defer { service.stop() }

        // 1. Auto check fails -> recorded for 24h
        await service.performAutomaticCheckIfDueAsync()
        backend.delegate?.backendDidFail(.networkOffline, detail: nil, userInitiated: false)
        XCTAssertEqual(backend.backgroundCheckCount, 1)

        // 2. Manual check is still immediately allowed
        service.checkForUpdatesManually(presentWindow: false)
        XCTAssertEqual(backend.manualCheckCount, 1)
        backend.delegate?.backendDidFail(.githubUnavailable(statusCode: 503), detail: nil, userInitiated: true)

        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(backend.backgroundCheckCount, 1, "Manual failure must NOT cause background retry loop")

        // 3. Even if no auto attempt has occurred yet, manual failure must NOT trigger an immediate background retry
        let freshState = makeState()
        let freshBackend = AuditMockBackend()
        let freshService = UpdateService(state: freshState, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: freshBackend)
        freshService.nowProvider = { fixedNow }
        freshService.initialAutoCheckGrace = 0.02
        defer { freshService.stop() }

        freshService.checkForUpdatesManually(presentWindow: false)
        freshBackend.delegate?.backendDidFail(.networkOffline, detail: nil, userInitiated: true)
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(freshBackend.backgroundCheckCount, 0)
    }

    func testRapidAutoCheckTogglingNeverLeavesDuplicateTimersAndBackgroundNoUpdateCompletesCleanly() async {
        let state = makeState()
        let backend = AuditMockBackend()
        let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        service.nowProvider = { fixedNow }
        service.initialAutoCheckGrace = 0.03
        defer { service.stop() }

        for _ in 0..<10 {
            service.autoCheckEnabled = true
            service.autoCheckEnabled = false
        }
        XCTAssertFalse(service.scheduledAutoCheckActive)
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(backend.backgroundCheckCount, 0)

        // Enable once -> fires once and completes cleanly on background no-update
        service.autoCheckEnabled = true
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(backend.backgroundCheckCount, 1)
        backend.delegate?.backendDidFindNoUpdate(incompatibleCategory: nil, userInitiated: false)
        XCTAssertEqual(service.phase, .upToDate(checkedAt: fixedNow))
        XCTAssertEqual(service.lastCheckedAt, fixedNow)
        XCTAssertEqual(service.lastAutoAttemptAt, fixedNow)
    }

    // MARK: - P0-2 Boundary Tests: Complete Per-Session Isolation Across All Callbacks

    func testLateCallbacksFromCancelledSessionACannotPolluteActiveSessionB() {
        let backend = AuditMockBackend()
        let s = UpdateService(state: makeState(), bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        defer { s.stop() }

        var failureWindows = 0
        s.presentUpdateWindow = { _ in failureWindows += 1 }

        // Start session A and capture its delegate proxy
        s.checkForUpdatesManually(presentWindow: false)
        let sessionA = backend.delegate
        XCTAssertNotNil(sessionA)

        // Cancel A and immediately start session B
        s.cancelActiveOperation()
        s.checkForUpdatesManually(presentWindow: false)
        let sessionB = backend.delegate
        XCTAssertTrue(sessionA !== sessionB, "Each update session must receive an isolated delegate proxy")

        // Deliver EVERY stale callback from session A while B is checking
        sessionA?.backendDidFindUpdate(sampleRelease(short: "0.2.0", build: "2"), alreadyDownloaded: false, alreadyInstalling: false, userInitiated: true)
        XCTAssertEqual(s.phase, .checking(userInitiated: true))

        sessionA?.backendDidFindNoUpdate(incompatibleCategory: nil, userInitiated: true)
        XCTAssertEqual(s.phase, .checking(userInitiated: true))

        sessionA?.backendDidFail(.networkOffline, detail: "stale error", userInitiated: true)
        XCTAssertEqual(s.phase, .checking(userInitiated: true))
        XCTAssertEqual(failureWindows, 0, "Stale error from A must never present failure UI during B")

        sessionA?.backendDidDismiss()
        XCTAssertEqual(s.phase, .checking(userInitiated: true))

        // Now B finds release 0.3.0 and starts downloading
        let releaseB = sampleRelease(short: "0.3.0", build: "3")
        sessionB?.backendDidFindUpdate(releaseB, alreadyDownloaded: false, alreadyInstalling: false, userInitiated: true)
        XCTAssertEqual(s.phase, .available(releaseB))
        s.startDownloadAndInstall()
        sessionB?.backendDidStartDownload(expectedBytes: 1000)
        sessionB?.backendDidReceiveDownloadBytes(200)
        XCTAssertEqual(s.phase, .downloading(release: releaseB, receivedBytes: 200, expectedBytes: 1000))

        // Late download bytes, extraction, ready, and dismiss from A MUST NOT touch B's download!
        sessionA?.backendDidReceiveDownloadBytes(9999)
        sessionA?.backendDidStartExtracting()
        sessionA?.backendDidBecomeReadyToInstall()
        sessionA?.backendDidBeginInstalling(applicationTerminated: false)
        sessionA?.backendDidDismiss()
        XCTAssertEqual(s.phase, .downloading(release: releaseB, receivedBytes: 200, expectedBytes: 1000))
    }

    func testLateCallbacksFromTimedOutSessionACannotPolluteActiveSessionB() async {
        let backend = AuditMockBackend()
        let s = UpdateService(state: makeState(), bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        s.checkTimeoutInterval = 0.04
        defer { s.stop() }

        s.checkForUpdatesManually(presentWindow: false)
        let sessionA = backend.delegate
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(s.phase, .failed(category: .checkTimedOut, detail: nil))

        // Start session B with generous timeout
        s.checkTimeoutInterval = 15.0
        s.checkForUpdatesManually(presentWindow: false)
        let sessionB = backend.delegate
        XCTAssertEqual(s.phase, .checking(userInitiated: true))

        // Stale callbacks from timed-out A arrive during B
        sessionA?.backendDidFindUpdate(sampleRelease(short: "0.2.0", build: "2"), alreadyDownloaded: false, alreadyInstalling: false, userInitiated: true)
        sessionA?.backendDidFail(.githubUnavailable(statusCode: 500), detail: "old", userInitiated: true)
        sessionA?.backendDidDismiss()
        XCTAssertEqual(s.phase, .checking(userInitiated: true))

        // B completes normally
        sessionB?.backendDidFindNoUpdate(incompatibleCategory: nil, userInitiated: true)
        if case .upToDate = s.phase {
            // expected
        } else {
            XCTFail("Expected .upToDate for B, got \(s.phase)")
        }
    }

    func testTwentyRapidCancelRetryCyclesAndPostStopCallbacksStayClean() {
        let backend = AuditMockBackend()
        let s = UpdateService(state: makeState(), bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        var oldProxies: [UpdateBackendDelegate] = []

        for _ in 0..<20 {
            s.checkForUpdatesManually(presentWindow: false)
            if let proxy = backend.delegate { oldProxies.append(proxy) }
            s.cancelActiveOperation()
        }
        // Final active check
        s.checkForUpdatesManually(presentWindow: false)
        XCTAssertEqual(s.phase, .checking(userInitiated: true))
        XCTAssertEqual(backend.manualCheckCount, 21)

        // Fire dismiss & fail on all 20 old proxies
        for old in oldProxies {
            old.backendDidFail(.networkOffline, detail: "old", userInitiated: true)
            old.backendDidDismiss()
        }
        XCTAssertEqual(s.phase, .checking(userInitiated: true))

        // Stop service: late callbacks on final proxy MUST be completely ignored
        let lastProxy = backend.delegate
        s.stop()
        lastProxy?.backendDidFindUpdate(sampleRelease(), alreadyDownloaded: false, alreadyInstalling: false, userInitiated: true)
        lastProxy?.backendDidBecomeReadyToInstall()
        lastProxy?.backendDidFail(.installFailed, detail: "late", userInitiated: true)
        XCTAssertEqual(s.phase, .checking(userInitiated: true))
    }

    // MARK: - P1-1 Boundary Tests: Reply Lifecycle, Resumed Stages, Missing Reply & Deduplication

    func testResumedDownloadExtractsThenTransitionsToReadyReply() {
        let backend = AuditMockBackend()
        let s = UpdateService(state: makeState(), bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        defer { s.stop() }

        let release = sampleRelease()
        s.checkForUpdatesManually(presentWindow: false)
        backend.delegate?.backendDidFindUpdate(release, alreadyDownloaded: true, alreadyInstalling: false, userInitiated: true)

        XCTAssertEqual(s.phase, .available(release))
        XCTAssertTrue(s.availableReleaseAlreadyDownloaded)

        // Confirming uses `updateChoiceReply(.install)` and enters `.extracting`
        s.startDownloadAndInstall()
        XCTAssertEqual(backend.installChoices, [.install])
        XCTAssertTrue(backend.readyChoices.isEmpty)
        XCTAssertEqual(s.phase, .extracting(release: release, progress: 0))

        // Sparkle extracts then hands over `readyReply`
        backend.delegate?.backendDidStartExtracting()
        backend.delegate?.backendDidReceiveExtractionProgress(0.75)
        XCTAssertEqual(s.phase, .extracting(release: release, progress: 0.75))
        backend.delegate?.backendDidBecomeReadyToInstall()
        XCTAssertEqual(s.phase, .readyToInstall(release: release))

        // Now installing uses `readyReply(.installNow)` ONCE; rapid second click is deduplicated
        XCTAssertTrue(s.installAndRelaunchNow())
        XCTAssertFalse(s.installAndRelaunchNow(), "Duplicate click while installing must be ignored")
        XCTAssertEqual(backend.readyChoices, [.installNow])
    }

    func testResumedAlreadyInstallingStageUsesUpdateChoiceReplyAndHonorsBlockers() {
        let backend = AuditMockBackend()
        let s = UpdateService(state: makeState(), bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        var blockers: [UpdateInstallBlocker] = [.recording]
        s.activeInstallBlockers = { blockers }
        defer { s.stop() }

        let release = sampleRelease()
        s.checkForUpdatesManually(presentWindow: false)
        backend.delegate?.backendDidFindUpdate(release, alreadyDownloaded: false, alreadyInstalling: true, userInitiated: true)
        XCTAssertEqual(s.phase, .readyToInstall(release: release))

        // Blocker prevents immediate restart (without consuming reply!)
        XCTAssertFalse(s.installAndRelaunchNow())
        XCTAssertTrue(backend.installChoices.isEmpty)
        XCTAssertNotNil(s.activeBlockersNotice)

        // Once recording stops, `installAndRelaunchNow()` invokes `updateChoiceReply(.install)` (NOT readyReply!)
        blockers = []
        XCTAssertTrue(s.installAndRelaunchNow())
        XCTAssertEqual(backend.installChoices, [.install])
        XCTAssertTrue(backend.readyChoices.isEmpty)
        XCTAssertEqual(s.phase, .installing(release: release))
    }

    func testMissingReplyNeverPretendsInstallingAndRecoversToRetryableFailure() {
        let backend = AuditMockBackend()
        let s = UpdateService(state: makeState(), bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        defer { s.stop() }

        let release = sampleRelease()
        s.checkForUpdatesManually(presentWindow: false)
        backend.delegate?.backendDidFindUpdate(release, alreadyDownloaded: false, alreadyInstalling: false, userInitiated: true)
        s.startDownloadAndInstall()
        backend.delegate?.backendDidStartDownload(expectedBytes: 1000)
        backend.delegate?.backendDidBecomeReadyToInstall()

        // Simulate missing readyReply in backend
        backend.hasAvailableReadyAction = false
        XCTAssertFalse(s.installAndRelaunchNow())
        XCTAssertTrue(backend.readyChoices.isEmpty)
        if case .failed(let category, _) = s.phase {
            XCTAssertEqual(category, .installFailed)
            XCTAssertTrue(category.canRetry)
        } else {
            XCTFail("Expected retryable .failed(.installFailed) when reply is missing, got \(s.phase)")
        }
    }

    func testScheduleInstallOnQuitThenInstallNowWorksCleanly() {
        let backend = AuditMockBackend()
        let s = UpdateService(state: makeState(), bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        defer { s.stop() }

        let release = sampleRelease()
        s.checkForUpdatesManually(presentWindow: false)
        backend.delegate?.backendDidFindUpdate(release, alreadyDownloaded: false, alreadyInstalling: false, userInitiated: true)
        s.startDownloadAndInstall()
        backend.delegate?.backendDidStartDownload(expectedBytes: 1000)
        backend.delegate?.backendDidBecomeReadyToInstall()

        s.scheduleInstallOnQuit()
        XCTAssertEqual(s.phase, .scheduledOnQuit(release: release))
        XCTAssertEqual(backend.readyChoices, [.installOnQuit])

        // Changing mind to install immediately works cleanly
        XCTAssertTrue(s.installAndRelaunchNow())
        XCTAssertEqual(backend.retryTerminateCount, 1)
    }

    // MARK: - P1-2 Boundary Tests: Non-Blocking Production Error, Blocker & Browser Fallback

    func testProductionFailuresBlockersAndBrowserFallbackNeverUseModalAlert() {
        let state = makeState()
        let backend = AuditMockBackend()
        let s = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        defer { s.stop() }

        // Keep ALL optional test alert seams `nil` to exercise the real production path!
        var presentedCount = 0
        s.presentUpdateWindow = { activate in
            XCTAssertTrue(activate)
            presentedCount += 1
        }
        var copiedText: String?
        s.openURLHandler = { _ in false }
        s.copyToPasteboard = { copiedText = $0 }

        // 1. Failure completes synchronously without modal loop and surfaces single update window
        s.checkForUpdatesManually(presentWindow: false)
        backend.delegate?.backendDidFail(.githubUnavailable(statusCode: 503), detail: "outage", userInitiated: true)
        XCTAssertEqual(s.phase, .failed(category: .githubUnavailable(statusCode: 503), detail: "outage"))
        XCTAssertEqual(presentedCount, 1)

        // 2. Browser open failure exposes non-blocking inline fallback URL & copy action
        XCTAssertFalse(s.openManualDownloadPage())
        XCTAssertEqual(s.browserOpenFallbackURL?.absoluteString, UpdateURLPolicy.defaultManualDownloadURLString)
        XCTAssertFalse(s.browserFallbackLinkCopied)
        s.copyManualDownloadURLToPasteboard()
        XCTAssertTrue(s.browserFallbackLinkCopied)
        XCTAssertEqual(copiedText, UpdateURLPolicy.defaultManualDownloadURLString)

        // 3. Active blocker exposes non-blocking inline notice without modal loop
        s.activeInstallBlockers = { [.recording] }
        s.checkForUpdatesManually(presentWindow: false)
        let release = sampleRelease()
        backend.delegate?.backendDidFindUpdate(release, alreadyDownloaded: false, alreadyInstalling: false, userInitiated: true)
        s.startDownloadAndInstall()
        backend.delegate?.backendDidStartDownload(expectedBytes: 1000)
        backend.delegate?.backendDidBecomeReadyToInstall()
        XCTAssertFalse(s.installAndRelaunchNow())
        XCTAssertNotNil(s.activeBlockersNotice)
        XCTAssertEqual(s.phase, .readyToInstall(release: release))
    }

    // MARK: - Round 3 Codex Independent Reproduction Tests (P0-1 & P1-1)

    func testLateDismissThroughDriverWithoutRetainingFirstProxy() {
        let backend = AuditMockBackend()
        let s = UpdateService(state: makeState(), bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        defer { s.stop() }
        let driver = SparkleUpdateBackend()
        s.checkForUpdatesManually(presentWindow: false)
        driver.delegate = backend.delegate
        driver.auditBindFirstDriver()
        weak var first = backend.delegate
        s.cancelActiveOperation()
        s.checkForUpdatesManually(presentWindow: false)
        driver.delegate = backend.delegate
        driver.auditQueueRetry()
        XCTAssertEqual(s.phase, .checking(userInitiated: true))
        print("First proxy released:", first == nil)
        driver.dismissUpdateInstallation()
        XCTAssertEqual(s.phase, .checking(userInitiated: true))
        // Verify zero retain cycle: once Sparkle finishes the driver cycle, old proxy releases.
        driver.finishUpdateCycleForTesting()
        XCTAssertNil(first, "Old session proxy must release once Sparkle driver cycle completes")
    }

    func testAttemptOnDiskWhenBackgroundCheckBegins() async throws {
        let state = makeState()
        let backend = AuditMockBackend()
        let s = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        defer { s.stop(); _ = state.flushPreferences() }

        // Deterministic wait: inspect disk IMMEDIATELY when backend.checkForUpdates begins
        // (zero fixed 180ms sleep; verifies durable disk persistence precedes network start).
        let prefsURL = OnboardingStorage.preferencesURL(in: dataDir)
        let backendStarted = expectation(description: "background check began")
        var attemptOnDiskAtBackendCall: Date?
        backend.onCheckForUpdates = { userInitiated in
            if !userInitiated {
                attemptOnDiskAtBackendCall = (try? JSONDecoder().decode(HubPreferences.self, from: Data(contentsOf: prefsURL)))?.lastAutoUpdateAttemptAt
                backendStarted.fulfill()
            }
        }

        s.performAutomaticCheckIfDue()
        await fulfillment(of: [backendStarted], timeout: 2.0)

        XCTAssertEqual(backend.backgroundCheckCount, 1)
        let saved = try JSONDecoder().decode(HubPreferences.self, from: Data(contentsOf: prefsURL))
        XCTAssertNotNil(state.preferences.lastAutoUpdateAttemptAt)
        XCTAssertNotNil(attemptOnDiskAtBackendCall, "attempt must ALREADY be on disk at the instant backend starts")
        XCTAssertNotNil(saved.lastAutoUpdateAttemptAt, "attempt still missing on disk after backend started")
    }
}

private extension SparkleUpdateBackend {
    func auditBindFirstDriver() { bindActiveDriverSessionForTesting(userInitiated: true) }
    func auditQueueRetry() { queuePendingCheckForTesting(userInitiated: true) }
}
