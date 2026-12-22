import XCTest
import AppKit
import SwiftUI
@testable import DesktopHub
import HubCore

/// Deterministic mock backend implementing `UpdateBackend` so every single update state,
/// error condition, timeout, stall, late callback, cancellation, and install choice can be
/// tested without real network calls or Sparkle popups.
@MainActor
private final class MockUpdateBackend: UpdateBackend {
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
final class UpdateServiceTests: XCTestCase {
    private var dataDir: URL!

    override func setUpWithError() throws {
        dataDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisp-update-tests-\(UUID().uuidString)", isDirectory: true)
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

    private func closedChannel() -> UpdateChannelConfiguration {
        UpdateChannelConfiguration(
            channelPublished: false,
            feedURL: URL(string: UpdateURLPolicy.defaultFeedURLString)!,
            manualDownloadURL: URL(string: UpdateURLPolicy.defaultManualDownloadURLString)!,
            publicEDKey: nil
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

    // MARK: - 1. Channel Unavailable (Private / Unreleased Preview)

    func testClosedChannelStaysInPreviewWithZeroNetworkRequests() {
        let state = makeState()
        let backend = MockUpdateBackend()
        let service = UpdateService(
            state: state,
            bundleVersion: sampleVersion(),
            channelConfig: closedChannel(),
            backend: backend
        )
        defer { service.stop() }

        XCTAssertEqual(service.phase, .developmentPreview)
        XCTAssertFalse(service.scheduledAutoCheckActive)

        service.startIfEligible()
        XCTAssertFalse(service.scheduledAutoCheckActive)
        XCTAssertEqual(backend.startCallCount, 0)
        XCTAssertEqual(backend.backgroundCheckCount, 0)

        var presentedCount = 0
        service.presentUpdateWindow = { _ in presentedCount += 1 }
        service.checkForUpdatesManually(presentWindow: true)
        XCTAssertEqual(service.phase, .developmentPreview)
        XCTAssertEqual(backend.startCallCount, 0)
        XCTAssertEqual(backend.manualCheckCount, 0)
        XCTAssertEqual(presentedCount, 1)
    }

    // MARK: - 2. Already Up To Date (Manual vs Silent Background)

    func testUpToDateManualAndSilentBackgroundCheck() async {
        let state = makeState()
        let backend = MockUpdateBackend()
        let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
        let service = UpdateService(
            state: state,
            bundleVersion: sampleVersion(),
            channelConfig: openChannel(),
            backend: backend
        )
        service.nowProvider = { fixedNow }
        defer { service.stop() }

        var windowPopups = 0
        var alertPopups = 0
        service.presentUpdateWindow = { _ in windowPopups += 1 }
        service.presentFailureAlert = { _, _, _ in alertPopups += 1; return .cancel }

        // Background check -> up to date MUST NOT pop up any window or alert
        await service.performAutomaticCheckIfDueAsync()
        XCTAssertEqual(backend.backgroundCheckCount, 1)
        backend.delegate?.backendDidFindNoUpdate(incompatibleCategory: nil, userInitiated: false)
        XCTAssertEqual(service.phase, .upToDate(checkedAt: fixedNow))
        XCTAssertEqual(windowPopups, 0)
        XCTAssertEqual(alertPopups, 0)
        XCTAssertEqual(state.preferences.lastUpdateCheckAt, fixedNow)

        // Manual check -> allowed immediately even right after daily check
        service.checkForUpdatesManually(presentWindow: false)
        XCTAssertEqual(backend.manualCheckCount, 1)
        backend.delegate?.backendDidFindNoUpdate(incompatibleCategory: nil, userInitiated: true)
        XCTAssertEqual(service.phase, .upToDate(checkedAt: fixedNow))
        XCTAssertEqual(alertPopups, 0)
    }

    // MARK: - 3. Update Available (Manual Focus vs Background Non-Stealing)

    func testUpdateAvailableDoesNotStealFocusDuringBackgroundCheck() async {
        let state = makeState()
        let backend = MockUpdateBackend()
        let service = UpdateService(
            state: state,
            bundleVersion: sampleVersion(),
            channelConfig: openChannel(),
            backend: backend
        )
        defer { service.stop() }

        var activations: [Bool] = []
        service.presentUpdateWindow = { activate in activations.append(activate) }

        // Background discovery -> activate MUST be false (never steal keyboard focus)
        await service.performAutomaticCheckIfDueAsync()
        let release = sampleRelease()
        backend.delegate?.backendDidFindUpdate(release, alreadyDownloaded: false, alreadyInstalling: false, userInitiated: false)
        XCTAssertEqual(service.phase, .available(release))
        XCTAssertEqual(activations, [false])

        // Remind later returns cleanly without skipping
        service.remindLater()
        XCTAssertEqual(service.phase, .idle)
        XCTAssertNil(state.preferences.skippedUpdateVersion)
        XCTAssertEqual(backend.installChoices.last, .dismiss)
    }

    // MARK: - 4. Skip Version

    func testSkipVersionSuppressesBackgroundPromptButAllowsManualCheck() async {
        let state = makeState()
        let backend = MockUpdateBackend()
        let service = UpdateService(
            state: state,
            bundleVersion: sampleVersion(),
            channelConfig: openChannel(),
            backend: backend
        )
        defer { service.stop() }

        var presentations = 0
        service.presentUpdateWindow = { _ in presentations += 1 }

        service.checkForUpdatesManually(presentWindow: false)
        let release = sampleRelease(short: "0.2.0", build: "2")
        backend.delegate?.backendDidFindUpdate(release, alreadyDownloaded: false, alreadyInstalling: false, userInitiated: true)
        XCTAssertEqual(presentations, 1)

        service.skipAvailableVersion()
        XCTAssertEqual(state.preferences.skippedUpdateVersion, "2")
        XCTAssertEqual(service.phase, .idle)
        XCTAssertEqual(backend.installChoices.last, .skip)

        // Subsequent background check for same skipped version -> stays silent!
        state.update { $0.lastUpdateCheckAt = nil }
        await service.performAutomaticCheckIfDueAsync()
        backend.delegate?.backendDidFindUpdate(release, alreadyDownloaded: false, alreadyInstalling: false, userInitiated: false)
        XCTAssertEqual(presentations, 1)
        XCTAssertEqual(service.phase, .idle)

        // Manual check for same skipped version -> still shows it when user explicitly asks
        service.checkForUpdatesManually(presentWindow: false)
        backend.delegate?.backendDidFindUpdate(release, alreadyDownloaded: false, alreadyInstalling: false, userInitiated: true)
        XCTAssertEqual(presentations, 2)
        XCTAssertEqual(service.phase, .available(release))
    }

    // MARK: - 5. Auto-Check Off & Incomplete Onboarding Gate

    func testDisableAutoCheckCancelsScheduleAndOnboardingBlocksAutoCheck() {
        // Incomplete onboarding -> zero background check, zero timer
        let onboardingState = makeState(onboardingCompleted: false, autoCheckUpdates: true)
        let onboardingBackend = MockUpdateBackend()
        let onboardingService = UpdateService(
            state: onboardingState,
            bundleVersion: sampleVersion(),
            channelConfig: openChannel(),
            backend: onboardingBackend
        )
        defer { onboardingService.stop() }

        onboardingService.startIfEligible()
        XCTAssertFalse(onboardingService.scheduledAutoCheckActive)
        onboardingService.performAutomaticCheckIfDue()
        XCTAssertEqual(onboardingBackend.backgroundCheckCount, 0)

        // Completed onboarding -> schedule active; toggling off cancels timer immediately
        let state = makeState(onboardingCompleted: true, autoCheckUpdates: true)
        let backend = MockUpdateBackend()
        let service = UpdateService(
            state: state,
            bundleVersion: sampleVersion(),
            channelConfig: openChannel(),
            backend: backend
        )
        defer { service.stop() }

        service.startIfEligible()
        XCTAssertTrue(service.scheduledAutoCheckActive)

        service.autoCheckEnabled = false
        XCTAssertFalse(state.preferences.autoCheckUpdates)
        XCTAssertFalse(service.scheduledAutoCheckActive)
        service.performAutomaticCheckIfDue()
        XCTAssertEqual(backend.backgroundCheckCount, 0)
    }

    // MARK: - 6. Coalesce Repeated Check Clicks

    func testRepeatedManualChecksAreCoalesced() {
        let state = makeState()
        let backend = MockUpdateBackend()
        let service = UpdateService(
            state: state,
            bundleVersion: sampleVersion(),
            channelConfig: openChannel(),
            backend: backend
        )
        defer { service.stop() }

        var windowShows = 0
        service.presentUpdateWindow = { _ in windowShows += 1 }

        service.checkForUpdatesManually(presentWindow: true)
        service.checkForUpdatesManually(presentWindow: true)
        service.checkForUpdatesManually(presentWindow: true)

        XCTAssertEqual(backend.manualCheckCount, 1)
        XCTAssertEqual(windowShows, 3)
        XCTAssertEqual(service.phase, .checking(userInitiated: true))
    }

    // MARK: - 7. Offline, GitHub 403/404/429, Corrupt Feed, Incompatible, Signature Error

    func testAllFailureCategoriesNeverMislabeledAsUpToDateAndTriggerAlerts() {
        let categories: [(UpdateErrorCategory, Bool, Bool)] = [
            // (category, expectedCanRetry, expectedSecurityWarning)
            (.networkOffline, true, false),
            (.githubUnavailable(statusCode: 403), true, false),
            (.githubUnavailable(statusCode: 404), true, false),
            (.githubUnavailable(statusCode: 429), true, false),
            (.feedParseFailed, true, false),
            (.incompatibleSystem(detail: "macOS 16 required"), false, false),
            (.signatureInvalid, true, true),
            (.insufficientDiskSpace, true, false),
            (.installFailed, true, false)
        ]

        for (expectedCategory, expectedRetry, expectedSecurity) in categories {
            let state = makeState()
            let backend = MockUpdateBackend()
            let service = UpdateService(
                state: state,
                bundleVersion: sampleVersion(),
                channelConfig: openChannel(),
                backend: backend
            )
            defer { service.stop() }

            var capturedAlert: (UpdateErrorCategory, Bool)?
            service.presentFailureAlert = { category, _, offerGitHub in
                capturedAlert = (category, offerGitHub)
                return .cancel
            }

            service.checkForUpdatesManually(presentWindow: false)
            if case .incompatibleSystem = expectedCategory {
                backend.delegate?.backendDidFindNoUpdate(incompatibleCategory: expectedCategory, userInitiated: true)
            } else {
                backend.delegate?.backendDidFail(expectedCategory, detail: "detail", userInitiated: true)
            }

            guard case .failed(let actual, _) = service.phase else {
                XCTFail("Expected .failed for \(expectedCategory), got \(service.phase)")
                continue
            }
            XCTAssertEqual(actual, expectedCategory)
            XCTAssertEqual(actual.canRetry, expectedRetry)
            XCTAssertEqual(actual.isSecurityWarning, expectedSecurity)
            XCTAssertEqual(capturedAlert?.0, expectedCategory)
            XCTAssertEqual(capturedAlert?.1, true)
        }
    }

    func testBackgroundNetworkErrorIsSilentAndDoesNotPopUpAlert() async {
        let state = makeState()
        let backend = MockUpdateBackend()
        let service = UpdateService(
            state: state,
            bundleVersion: sampleVersion(),
            channelConfig: openChannel(),
            backend: backend
        )
        defer { service.stop() }

        var alerts = 0
        service.presentFailureAlert = { _, _, _ in alerts += 1; return .cancel }

        await service.performAutomaticCheckIfDueAsync()
        backend.delegate?.backendDidFail(.networkOffline, detail: nil, userInitiated: false)
        XCTAssertEqual(alerts, 0)
        XCTAssertEqual(service.phase, .failed(category: .networkOffline, detail: nil))
    }

    // MARK: - 8. Check Timeout (15s) & Late Callback Discarded

    func testCheckTimeoutCancelsBackendAndIgnoresLateDiscoveryCallback() async {
        let state = makeState()
        let backend = MockUpdateBackend()
        let service = UpdateService(
            state: state,
            bundleVersion: sampleVersion(),
            channelConfig: openChannel(),
            backend: backend
        )
        service.checkTimeoutInterval = 0.05
        defer { service.stop() }

        var alertedCategory: UpdateErrorCategory?
        service.presentFailureAlert = { category, _, _ in
            alertedCategory = category
            return .cancel
        }

        service.checkForUpdatesManually(presentWindow: false)
        try? await Task.sleep(nanoseconds: 140_000_000)

        XCTAssertEqual(service.phase, .failed(category: .checkTimedOut, detail: nil))
        XCTAssertEqual(alertedCategory, .checkTimedOut)
        XCTAssertEqual(backend.cancelCount, 1)

        // Late callback from timed-out check MUST be discarded and NEVER trigger download/install
        backend.delegate?.backendDidFindUpdate(sampleRelease(), alreadyDownloaded: false, alreadyInstalling: false, userInitiated: true)
        XCTAssertEqual(service.phase, .failed(category: .checkTimedOut, detail: nil))
        XCTAssertEqual(backend.installChoices.last, .dismiss)
    }

    // MARK: - 9. Download Stall (30s) & Late Ready Callback Discarded

    func testDownloadStallFiresAndDiscardsLateReadyCallback() async {
        let state = makeState()
        let backend = MockUpdateBackend()
        let service = UpdateService(
            state: state,
            bundleVersion: sampleVersion(),
            channelConfig: openChannel(),
            backend: backend
        )
        service.downloadStallInterval = 0.06
        defer { service.stop() }

        var alertedCategory: UpdateErrorCategory?
        service.presentFailureAlert = { category, _, _ in
            alertedCategory = category
            return .cancel
        }

        service.checkForUpdatesManually(presentWindow: false)
        let release = sampleRelease()
        backend.delegate?.backendDidFindUpdate(release, alreadyDownloaded: false, alreadyInstalling: false, userInitiated: true)
        service.startDownloadAndInstall()
        backend.delegate?.backendDidStartDownload(expectedBytes: 1000)
        // Progress heartbeat resets watchdog once
        try? await Task.sleep(nanoseconds: 30_000_000)
        backend.delegate?.backendDidReceiveDownloadBytes(250)
        XCTAssertEqual(service.phase, .downloading(release: release, receivedBytes: 250, expectedBytes: 1000))

        // Now stall past 0.06s
        try? await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertEqual(service.phase, .failed(category: .downloadStalled, detail: nil))
        XCTAssertEqual(alertedCategory, .downloadStalled)
        XCTAssertEqual(backend.cancelCount, 1)

        // Late ready-to-install callback after stall MUST be rejected
        backend.delegate?.backendDidBecomeReadyToInstall()
        XCTAssertEqual(service.phase, .failed(category: .downloadStalled, detail: nil))
        XCTAssertEqual(backend.readyChoices.last, .cancelStaged)
    }

    // MARK: - 10. Cancel Download Without Error Alert & Retry After Failure

    func testCancelDownloadRestoresIdleWithZeroErrorAlert() {
        let state = makeState()
        let backend = MockUpdateBackend()
        let service = UpdateService(
            state: state,
            bundleVersion: sampleVersion(),
            channelConfig: openChannel(),
            backend: backend
        )
        defer { service.stop() }

        var alerts = 0
        service.presentFailureAlert = { _, _, _ in alerts += 1; return .cancel }

        service.checkForUpdatesManually(presentWindow: false)
        backend.delegate?.backendDidFindUpdate(sampleRelease(), alreadyDownloaded: false, alreadyInstalling: false, userInitiated: true)
        service.startDownloadAndInstall()
        backend.delegate?.backendDidStartDownload(expectedBytes: 1000)
        service.cancelActiveOperation()

        XCTAssertEqual(service.phase, .idle)
        XCTAssertEqual(alerts, 0)
        XCTAssertEqual(backend.cancelCount, 1)
    }

    func testDownloadFailureRetryRecoversCleanly() {
        let state = makeState()
        let backend = MockUpdateBackend()
        let service = UpdateService(
            state: state,
            bundleVersion: sampleVersion(),
            channelConfig: openChannel(),
            backend: backend
        )
        defer { service.stop() }

        var attempt = 0
        service.presentFailureAlert = { category, _, _ in
            XCTAssertEqual(category, .downloadFailed)
            attempt += 1
            return attempt == 1 ? .retry : .cancel
        }

        service.checkForUpdatesManually(presentWindow: false)
        let release = sampleRelease()
        backend.delegate?.backendDidFindUpdate(release, alreadyDownloaded: false, alreadyInstalling: false, userInitiated: true)
        service.startDownloadAndInstall()
        backend.delegate?.backendDidStartDownload(expectedBytes: 1000)
        backend.delegate?.backendDidFail(.downloadFailed, detail: "connection reset", userInitiated: true)

        // Retry action automatically started a second manual check!
        XCTAssertEqual(backend.manualCheckCount, 2)
        XCTAssertEqual(service.phase, .checking(userInitiated: true))
    }

    // MARK: - 11. Signature Error Blocks Install Permanently

    func testSignatureFailureBlocksInstallAndCannotProceed() {
        let state = makeState()
        let backend = MockUpdateBackend()
        let service = UpdateService(
            state: state,
            bundleVersion: sampleVersion(),
            channelConfig: openChannel(),
            backend: backend
        )
        defer { service.stop() }

        var sawSecurityWarning = false
        service.presentFailureAlert = { category, _, offerGitHub in
            sawSecurityWarning = category.isSecurityWarning && offerGitHub
            return .cancel
        }

        service.checkForUpdatesManually(presentWindow: false)
        backend.delegate?.backendDidFindUpdate(sampleRelease(), alreadyDownloaded: false, alreadyInstalling: false, userInitiated: true)
        service.startDownloadAndInstall()
        backend.delegate?.backendDidStartDownload(expectedBytes: 1000)
        backend.delegate?.backendDidFail(.signatureInvalid, detail: "EdDSA mismatch", userInitiated: true)

        XCTAssertTrue(sawSecurityWarning)
        XCTAssertEqual(service.phase, .failed(category: .signatureInvalid, detail: "EdDSA mismatch"))
        // Attempting to trigger install after signature failure must be a complete no-op
        service.installAndRelaunchNow()
        XCTAssertTrue(backend.readyChoices.isEmpty)
    }

    // MARK: - 12. GitHub Redirect Trust, Debounce & Browser Failure Copy-Link Fallback

    func testGitHubRedirectOpensTrustedURLOnlyOnClickAndDebouncesRapidClicks() {
        let state = makeState()
        let backend = MockUpdateBackend()
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let service = UpdateService(
            state: state,
            bundleVersion: sampleVersion(),
            channelConfig: openChannel(),
            backend: backend
        )
        service.nowProvider = { now }
        defer { service.stop() }

        var openedURLs: [URL] = []
        service.openURLHandler = { url in
            openedURLs.append(url)
            return true
        }
        service.presentFailureAlert = { _, _, _ in .cancel }

        // Failure alone MUST NEVER auto-open browser
        service.checkForUpdatesManually(presentWindow: false)
        backend.delegate?.backendDidFail(.githubUnavailable(statusCode: 404), detail: "https://evil.example.com/fake.dmg", userInitiated: true)
        XCTAssertTrue(openedURLs.isEmpty)

        // Explicit click opens trusted GitHub releases page
        XCTAssertTrue(service.openManualDownloadPage())
        XCTAssertEqual(openedURLs.map(\.absoluteString), ["https://github.com/KiZmzz/wisp/releases/latest"])

        // Immediate second click within debounce window is ignored (prevents multiple tabs)
        now = now.addingTimeInterval(0.3)
        XCTAssertFalse(service.openManualDownloadPage())
        XCTAssertEqual(openedURLs.count, 1)

        // Click after debounce window succeeds
        now = now.addingTimeInterval(2.0)
        XCTAssertTrue(service.openManualDownloadPage())
        XCTAssertEqual(openedURLs.count, 2)
    }

    func testBrowserOpenFailureOffersCopyLinkFallback() {
        let state = makeState()
        let backend = MockUpdateBackend()
        let service = UpdateService(
            state: state,
            bundleVersion: sampleVersion(),
            channelConfig: openChannel(),
            backend: backend
        )
        defer { service.stop() }

        var copied: [String] = []
        var fallbackURL: URL?
        service.openURLHandler = { _ in false }
        service.presentBrowserOpenFailureAlert = { url in
            fallbackURL = url
            return true
        }
        service.copyToPasteboard = { text in copied.append(text) }

        XCTAssertFalse(service.openManualDownloadPage())
        XCTAssertEqual(fallbackURL?.absoluteString, UpdateURLPolicy.defaultManualDownloadURLString)
        XCTAssertEqual(copied, [UpdateURLPolicy.defaultManualDownloadURLString])
    }

    // MARK: - 13. Ready To Install: User Choice & Active Task Blockers (Section 13.3)

    func testReadyToInstallRespectsUserChoicesAndAllNineActiveBlockers() {
        let state = makeState()
        let backend = MockUpdateBackend()
        var currentBlockers: [UpdateInstallBlocker] = []
        let service = UpdateService(
            state: state,
            bundleVersion: sampleVersion(),
            channelConfig: openChannel(),
            backend: backend
        )
        service.activeInstallBlockers = { currentBlockers }
        defer { service.stop() }

        service.checkForUpdatesManually(presentWindow: false)
        let release = sampleRelease()
        backend.delegate?.backendDidFindUpdate(release, alreadyDownloaded: false, alreadyInstalling: false, userInitiated: true)
        service.startDownloadAndInstall()
        backend.delegate?.backendDidStartDownload(expectedBytes: 1000)
        backend.delegate?.backendDidStartExtracting()
        backend.delegate?.backendDidReceiveExtractionProgress(0.8)
        backend.delegate?.backendDidBecomeReadyToInstall()
        XCTAssertEqual(service.phase, .readyToInstall(release: release))

        // Every single one of the 9 blockers MUST prevent immediate restart!
        for blocker in UpdateInstallBlocker.allCases {
            currentBlockers = [blocker]
            var alertedBlockers: [UpdateInstallBlocker] = []
            service.presentBlockedInstallAlert = { list in
                alertedBlockers = list
                return .later
            }
            service.installAndRelaunchNow()
            XCTAssertTrue(alertedBlockers.contains(blocker), "Blocker \(blocker) must halt immediate restart")
            XCTAssertEqual(service.phase, .readyToInstall(release: release))
            XCTAssertFalse(backend.readyChoices.contains(.installNow), "Must NOT pass .installNow to Sparkle while \(blocker) is active")
        }

        // User chooses Install on Quit
        currentBlockers = []
        service.scheduleInstallOnQuit()
        XCTAssertEqual(service.phase, .scheduledOnQuit(release: release))
        XCTAssertEqual(backend.readyChoices.last, .installOnQuit)
    }

    // MARK: - 14. Exit Compatibility: Cancel Quit During Install & App Menu

    func testCancelQuitDuringInstallRestoresReadyStateForRetry() {
        let state = makeState()
        let backend = MockUpdateBackend()
        let service = UpdateService(
            state: state,
            bundleVersion: sampleVersion(),
            channelConfig: openChannel(),
            backend: backend
        )
        service.activeInstallBlockers = { [] }
        defer { service.stop() }

        service.checkForUpdatesManually(presentWindow: false)
        let release = sampleRelease()
        backend.delegate?.backendDidFindUpdate(release, alreadyDownloaded: false, alreadyInstalling: false, userInitiated: true)
        service.startDownloadAndInstall()
        backend.delegate?.backendDidStartDownload(expectedBytes: 1000)
        backend.delegate?.backendDidBecomeReadyToInstall()

        // User clicks Install & Relaunch -> transitions to .installing
        service.installAndRelaunchNow()
        XCTAssertEqual(service.phase, .installing(release: release))
        XCTAssertEqual(backend.readyChoices.last, .installNow)

        // App exit is cancelled (e.g. user clicked "Continue Waiting" on unsaved preferences)
        service.handleTerminationCancelledDuringInstall()
        XCTAssertEqual(service.phase, .readyToInstall(release: release))

        // User can retry installing again cleanly!
        service.installAndRelaunchNow()
        XCTAssertEqual(service.phase, .installing(release: release))
        XCTAssertEqual(backend.retryTerminateCount, 1)
    }

    func testCancelQuitViaAppDelegateDuringInstallPreservesUpdateForRetry() {
        _ = makeState(onboardingCompleted: true)
        let coordinator = HubCoordinator(directory: dataDir)
        defer { coordinator.stop() }
        let backend = MockUpdateBackend()
        let service = UpdateService(
            state: coordinator.state,
            bundleVersion: sampleVersion(),
            channelConfig: openChannel(),
            backend: backend
        )
        service.activeInstallBlockers = { [] }
        defer { service.stop() }
        coordinator.installUpdaterForTesting(service)

        service.checkForUpdatesManually(presentWindow: false)
        let release = sampleRelease()
        backend.delegate?.backendDidFindUpdate(release, alreadyDownloaded: false, alreadyInstalling: false, userInitiated: true)
        service.startDownloadAndInstall()
        backend.delegate?.backendDidStartDownload(expectedBytes: 1000)
        backend.delegate?.backendDidBecomeReadyToInstall()
        _ = service.installAndRelaunchNow()
        XCTAssertEqual(service.phase, .installing(release: release))

        // Force preferences write failure during applicationShouldTerminate and answer "Cancel Quit"
        coordinator.state.update { $0.dockIconSize = 54 }
        coordinator.state.preferencesWriter = { _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS), userInfo: [NSLocalizedDescriptionKey: "Read-only volume"])
        }
        let delegate = HubAppDelegate(coordinator: coordinator)
        delegate.runQuitAlert = { _ in .alertSecondButtonReturn } // Cancel Quit (button 1 is Retry Save)

        let reply = delegate.applicationShouldTerminate(NSApplication.shared)
        XCTAssertEqual(reply, .terminateCancel)
        XCTAssertEqual(service.phase, .readyToInstall(release: release))

        // Restore writer, flush preferences, and verify user can retry install cleanly
        coordinator.state.preferencesWriter = nil
        XCTAssertEqual(coordinator.state.flushPreferences(), .saved)
        XCTAssertTrue(service.installAndRelaunchNow())
        XCTAssertEqual(service.phase, .installing(release: release))
        XCTAssertEqual(backend.retryTerminateCount, 1)
    }

    func testAppMenuIncludesAboutAndCheckForUpdatesAlongsideQuit() {
        let coordinator = HubCoordinator(directory: dataDir)
        defer { coordinator.stop() }

        let delegate = HubAppDelegate(coordinator: coordinator)
        _ = delegate.buildAppMenu()

        XCTAssertNotNil(delegate.aboutMenuItem)
        XCTAssertNotNil(delegate.checkForUpdatesMenuItem)
        XCTAssertNotNil(delegate.quitMenuItem)
        XCTAssertEqual(delegate.checkForUpdatesMenuItem?.action, #selector(HubAppDelegate.checkForUpdatesFromMenu))
        XCTAssertEqual(delegate.quitMenuItem?.action, #selector(HubAppDelegate.quitFromMenu))

        // With default unreleased preview channel, coordinator does NOT instantiate Sparkle at launch
        XCTAssertFalse(coordinator.hasCreatedUpdater)
    }

    // MARK: - 15. Fault Isolation When Sparkle Initialization Fails

    func testSparkleInitFailureIsIsolatedAndAppRemainsOperational() {
        let state = makeState()
        let backend = MockUpdateBackend()
        backend.startError = NSError(
            domain: UpdateErrorClassifier.sparkleErrorDomain,
            code: 4000,
            userInfo: [NSLocalizedDescriptionKey: "Simulated Sparkle framework init error"]
        )
        let service = UpdateService(
            state: state,
            bundleVersion: sampleVersion(),
            channelConfig: openChannel(),
            backend: backend
        )
        defer { service.stop() }

        var offeredGitHub = false
        service.presentFailureAlert = { _, _, offerGitHub in
            offeredGitHub = offerGitHub
            return .cancel
        }

        // Must NOT throw or crash; gracefully degrades to failure + manual download
        service.checkForUpdatesManually(presentWindow: false)
        XCTAssertNotNil(service.initializationError)
        XCTAssertTrue(offeredGitHub)
        if case .failed = service.phase {
            // expected
        } else {
            XCTFail("Expected .failed phase when backend.start throws")
        }
        // Core state remains completely functional
        state.update { $0.dockIconSize = 52 }
        XCTAssertEqual(state.preferences.dockIconSize, 52)
    }

    // MARK: - 16. Offscreen Visual Verification (Gated by DESKTOPHUB_VERIFY_DIR)

    func testRendersUpdateViewsForInspection() throws {
        guard let output = ProcessInfo.processInfo.environment["DESKTOPHUB_VERIFY_DIR"], !output.isEmpty else {
            throw XCTSkip("DESKTOPHUB_VERIFY_DIR is not set")
        }
        let folder = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let app = NSApplication.shared
        if let iconPath = ProcessInfo.processInfo.environment["WISP_VERIFY_ICON"],
           let icon = NSImage(contentsOfFile: iconPath) {
            app.applicationIconImage = icon
        }

        let releaseZH = UpdateReleaseInfo(
            shortVersion: "0.2.0",
            buildVersion: "2",
            contentLength: 19_503_513,
            releaseNotes: """
            新增
            • 支持更多窗口布局方式
            • 新增截图编辑与高清导出

            优化
            • 降低后台内存占用
            • 提升窗口切换流畅度

            修复
            • 修复部分场景下的窗口位置异常
            """
        )
        let releaseEN = UpdateReleaseInfo(
            shortVersion: "0.2.0",
            buildVersion: "2",
            contentLength: 19_503_513,
            releaseNotes: """
            New
            • Additional window layout presets
            • Enhanced screenshot editing and crisp export

            Improvements
            • Lower background memory footprint
            • Smoother window switcher animations

            Fixes
            • Fixed window restoration edge cases across displays
            """
        )

        func render(_ name: String, view: AnyView, dark: Bool, width: CGFloat, height: CGFloat) throws {
            let host = NSHostingView(rootView: view)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                styleMask: [.titled, .closable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.contentView = host
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.setFrame(NSRect(x: -4000, y: -4000, width: width, height: height), display: false)
            window.orderFrontRegardless()
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))

            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: folder.appendingPathComponent("\(name).png"))
            window.orderOut(nil)
        }

        func makeService(language: String, open: Bool, setup: (UpdateService, MockUpdateBackend) -> Void) -> (HubState, UpdateService) {
            let subDir = dataDir.appendingPathComponent("render-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
            var prefs = HubPreferences()
            prefs.enabled = []
            prefs.onboardingCompleted = true
            prefs.language = language
            prefs.autoCheckUpdates = true
            prefs.lastUpdateCheckAt = Date()
            if let encoded = try? JSONEncoder().encode(prefs) {
                try? encoded.write(to: OnboardingStorage.preferencesURL(in: subDir), options: .atomic)
            }
            let st = HubState(directory: subDir)
            let backend = MockUpdateBackend()
            let svc = UpdateService(
                state: st,
                bundleVersion: sampleVersion(),
                channelConfig: open ? openChannel() : closedChannel(),
                backend: backend
            )
            svc.presentFailureAlert = { _, _, _ in .cancel }
            setup(svc, backend)
            return (st, svc)
        }

        for (lang, tag, release) in [("zh-Hans", "zh", releaseZH), ("en", "en", releaseEN)] {
            for (dark, mode) in [(false, "light"), (true, "dark")] {
                // 1. Settings Card (Up-to-date)
                do {
                    let (st, svc) = makeService(language: lang, open: true) { svc, backend in
                        svc.checkForUpdatesManually(presentWindow: false)
                        backend.delegate?.backendDidFindNoUpdate(incompatibleCategory: nil, userInitiated: true)
                    }
                    defer { svc.stop() }
                    let card = SoftwareUpdateSettingsCard(service: svc, state: st, openUpdateWindow: {})
                        .padding(24)
                        .frame(width: 680)
                        .background(Color(nsColor: .windowBackgroundColor))
                    try render("settings-card-\(tag)-\(mode)", view: AnyView(card), dark: dark, width: 680, height: 290)
                }

                // 2. Checking
                do {
                    let (st, svc) = makeService(language: lang, open: true) { svc, _ in
                        svc.checkForUpdatesManually(presentWindow: false)
                    }
                    defer { svc.stop() }
                    try render("update-checking-\(tag)-\(mode)", view: AnyView(UpdateWindowView(service: svc, state: st, closeWindow: {})), dark: dark, width: 520, height: 320)
                }

                // 3. Up to date
                do {
                    let (st, svc) = makeService(language: lang, open: true) { svc, backend in
                        svc.checkForUpdatesManually(presentWindow: false)
                        backend.delegate?.backendDidFindNoUpdate(incompatibleCategory: nil, userInitiated: true)
                    }
                    defer { svc.stop() }
                    try render("update-uptodate-\(tag)-\(mode)", view: AnyView(UpdateWindowView(service: svc, state: st, closeWindow: {})), dark: dark, width: 520, height: 320)
                }

                // 4. Update available
                do {
                    let (st, svc) = makeService(language: lang, open: true) { svc, backend in
                        svc.checkForUpdatesManually(presentWindow: false)
                        backend.delegate?.backendDidFindUpdate(release, alreadyDownloaded: false, alreadyInstalling: false, userInitiated: true)
                    }
                    defer { svc.stop() }
                    try render("update-available-\(tag)-\(mode)", view: AnyView(UpdateWindowView(service: svc, state: st, closeWindow: {})), dark: dark, width: 520, height: 470)
                }

                // 5. Downloading (62%, 11.5 MB / 18.6 MB)
                do {
                    let (st, svc) = makeService(language: lang, open: true) { svc, backend in
                        svc.checkForUpdatesManually(presentWindow: false)
                        backend.delegate?.backendDidFindUpdate(release, alreadyDownloaded: false, alreadyInstalling: false, userInitiated: true)
                        svc.startDownloadAndInstall()
                        backend.delegate?.backendDidStartDownload(expectedBytes: 18_600_000)
                        backend.delegate?.backendDidReceiveDownloadBytes(11_532_000)
                    }
                    defer { svc.stop() }
                    try render("update-downloading-\(tag)-\(mode)", view: AnyView(UpdateWindowView(service: svc, state: st, closeWindow: {})), dark: dark, width: 520, height: 320)
                }

                // 6. Ready to install
                do {
                    let (st, svc) = makeService(language: lang, open: true) { svc, backend in
                        svc.checkForUpdatesManually(presentWindow: false)
                        backend.delegate?.backendDidFindUpdate(release, alreadyDownloaded: false, alreadyInstalling: false, userInitiated: true)
                        svc.startDownloadAndInstall()
                        backend.delegate?.backendDidStartDownload(expectedBytes: 18_600_000)
                        backend.delegate?.backendDidBecomeReadyToInstall()
                    }
                    defer { svc.stop() }
                    try render("update-ready-\(tag)-\(mode)", view: AnyView(UpdateWindowView(service: svc, state: st, closeWindow: {})), dark: dark, width: 520, height: 340)
                }

                // 7. Failure + Manual GitHub Download
                do {
                    let (st, svc) = makeService(language: lang, open: true) { svc, backend in
                        svc.checkForUpdatesManually(presentWindow: false)
                        backend.delegate?.backendDidFail(.githubUnavailable(statusCode: 503), detail: "Service Unavailable", userInitiated: true)
                    }
                    defer { svc.stop() }
                    try render("update-failed-\(tag)-\(mode)", view: AnyView(UpdateWindowView(service: svc, state: st, closeWindow: {})), dark: dark, width: 520, height: 340)
                }

                // 8. Development Preview (Channel Not Yet Open)
                do {
                    let (st, svc) = makeService(language: lang, open: false) { _, _ in }
                    defer { svc.stop() }
                    try render("update-preview-\(tag)-\(mode)", view: AnyView(UpdateWindowView(service: svc, state: st, closeWindow: {})), dark: dark, width: 520, height: 320)
                }

                // 9. Failure + Non-Blocking Browser Fallback Copy Link (P1-2)
                do {
                    let (st, svc) = makeService(language: lang, open: true) { svc, backend in
                        svc.presentFailureAlert = nil
                        svc.openURLHandler = { _ in false }
                        svc.checkForUpdatesManually(presentWindow: false)
                        backend.delegate?.backendDidFail(.githubUnavailable(statusCode: 503), detail: "Service Unavailable", userInitiated: true)
                        _ = svc.openManualDownloadPage()
                    }
                    defer { svc.stop() }
                    try render("update-failed-fallback-\(tag)-\(mode)", view: AnyView(UpdateWindowView(service: svc, state: st, closeWindow: {})), dark: dark, width: 520, height: 420)
                }

                // 10. Resumed Downloaded Update Banner (P1-1)
                do {
                    let (st, svc) = makeService(language: lang, open: true) { svc, backend in
                        svc.checkForUpdatesManually(presentWindow: false)
                        backend.delegate?.backendDidFindUpdate(release, alreadyDownloaded: true, alreadyInstalling: false, userInitiated: true)
                    }
                    defer { svc.stop() }
                    try render("update-resumed-download-\(tag)-\(mode)", view: AnyView(UpdateWindowView(service: svc, state: st, closeWindow: {})), dark: dark, width: 520, height: 520)
                }
            }
        }
    }
}
