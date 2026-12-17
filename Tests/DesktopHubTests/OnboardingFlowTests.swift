import XCTest
import AppKit
import Combine
import SwiftUI
@testable import DesktopHub
import HubCore

/// Thread-safe spy prober allowing deterministic verification of exact underlying prober
/// call counts, concurrency coalescing, cancellation, revocation, and error states.
private final class SpyPermissionProber: PermissionProbing, @unchecked Sendable {
    private let lock = NSLock()
    var outcomes: [OnboardingPermissionKind: PermissionProbeOutcome] = [
        .accessibility: .notGranted,
        .screenRecording: .notGranted,
        .microphone: .notGranted,
        .fullDiskAccess: .notGranted,
        .finderExtension: .notGranted
    ]
    var probeDelayMs: Int = 0
    private var counts: [OnboardingPermissionKind: Int] = [:]

    func count(for kind: OnboardingPermissionKind) -> Int {
        lock.lock(); defer { lock.unlock() }
        return counts[kind] ?? 0
    }

    var totalCalls: Int {
        lock.lock(); defer { lock.unlock() }
        return counts.values.reduce(0, +)
    }

    func resetCounts() {
        lock.lock(); defer { lock.unlock() }
        counts.removeAll()
    }

    func setOutcome(_ outcome: PermissionProbeOutcome, for kind: OnboardingPermissionKind) {
        lock.lock(); defer { lock.unlock() }
        outcomes[kind] = outcome
    }

    private func recordAndReturn(_ kind: OnboardingPermissionKind) -> PermissionProbeOutcome {
        lock.lock()
        counts[kind, default: 0] += 1
        let delay = probeDelayMs
        let result = outcomes[kind] ?? .notGranted
        lock.unlock()
        if delay > 0 {
            Thread.sleep(forTimeInterval: Double(delay) / 1000.0)
        }
        return result
    }

    func probeAccessibility() -> PermissionProbeOutcome { recordAndReturn(.accessibility) }
    func probeScreenRecording() -> PermissionProbeOutcome { recordAndReturn(.screenRecording) }
    func probeMicrophone() -> PermissionProbeOutcome { recordAndReturn(.microphone) }
    func probeFullDiskAccess() -> PermissionProbeOutcome { recordAndReturn(.fullDiskAccess) }
    @MainActor func probeFinderExtension() -> PermissionProbeOutcome { recordAndReturn(.finderExtension) }
}

@MainActor
private final class MockOnboardingPermissions: OnboardingPermissionProviding {
    private let subject = PassthroughSubject<Void, Never>()
    var statusPublisher: AnyPublisher<Void, Never> { subject.eraseToAnyPublisher() }

    var statuses: [OnboardingPermissionKind: OnboardingPermissionStatus] = [:]
    var restartHints: Set<OnboardingPermissionKind> = []
    var checking: Bool = false
    var checkedAt: Date? = Date()
    private(set) var refreshedKindBatches: [Set<OnboardingPermissionKind>] = []
    private(set) var requestedKinds: [OnboardingPermissionKind] = []
    private(set) var openedSettingsKinds: [OnboardingPermissionKind] = []
    private(set) var restartCount = 0

    var refreshCount: Int { refreshedKindBatches.count }

    func status(for kind: OnboardingPermissionKind) -> OnboardingPermissionStatus {
        statuses[kind] ?? .notGranted
    }

    func isChecking(_ kind: OnboardingPermissionKind) -> Bool {
        checking || status(for: kind) == .checking
    }

    func canOfferRestartHint(for kind: OnboardingPermissionKind) -> Bool {
        status(for: kind) == .needsRestart || restartHints.contains(kind)
    }

    func refresh(kinds: Set<OnboardingPermissionKind>) {
        guard !kinds.isEmpty else { return }
        refreshedKindBatches.append(kinds)
        checkedAt = Date()
        subject.send(())
    }

    func request(_ kind: OnboardingPermissionKind) {
        requestedKinds.append(kind)
    }

    func openSystemSettings(for kind: OnboardingPermissionKind) {
        openedSettingsKinds.append(kind)
    }

    func restartApp() {
        restartCount += 1
    }

    func setStatus(_ status: OnboardingPermissionStatus, for kind: OnboardingPermissionKind) {
        statuses[kind] = status
        subject.send(())
    }
}

@MainActor
final class OnboardingFlowTests: XCTestCase {
    private var dataDirectory: URL!
    private var displacedBenchFile: URL?

    override func setUp() {
        super.setUp()
        dataDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisp-onboarding-flow-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        let bench = BenchConfig.file
        if FileManager.default.fileExists(atPath: bench.path) {
            let aside = bench.appendingPathExtension("displaced-by-onboarding-tests")
            try? FileManager.default.moveItem(at: bench, to: aside)
            displacedBenchFile = aside
        }
        _ = NSApplication.shared
    }

    override func tearDown() {
        if let displacedBenchFile {
            try? FileManager.default.moveItem(at: displacedBenchFile, to: BenchConfig.file)
        }
        displacedBenchFile = nil
        if let dataDirectory {
            try? FileManager.default.removeItem(at: dataDirectory)
        }
        super.tearDown()
    }

    // MARK: - First-Run Lifecycle & Gating

    func testFreshInstallGatesModulesUntilConfirmationAndCommitsAtomically() async throws {
        let mockPermissions = MockOnboardingPermissions()
        mockPermissions.statuses = [
            .accessibility: .notGranted,
            .screenRecording: .notGranted,
            .finderExtension: .notGranted,
            .microphone: .notGranted
        ]
        let coordinator = HubCoordinator(directory: dataDirectory, permissions: mockPermissions)
        coordinator.start(presentWindow: false)
        defer { coordinator.stop() }

        XCTAssertTrue(coordinator.isFirstRunOnboardingActive)
        XCTAssertEqual(coordinator.configureCallCount, 0, "No modules may be configured before user confirms onboarding")
        XCTAssertTrue(coordinator.activatedServices.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: OnboardingStorage.preferencesURL(in: dataDirectory).path))

        let session = try XCTUnwrap(coordinator.onboardingSession)
        XCTAssertEqual(session.step, .chooseModules)
        XCTAssertEqual(session.enabledModules, OnboardingPermissionPlanner.recommendedModules)
        XCTAssertEqual(session.selectedCount, 7)

        // Step 1 controls
        session.disableAll()
        XCTAssertEqual(session.selectedCount, 0)
        session.restoreRecommended()
        XCTAssertEqual(session.selectedCount, 7)
        session.setEnabled(.dock, true)
        session.setEnabled(.files, false)
        session.setLanguage("en")

        // Step 2 probes ONLY relevant kinds (not Finder Extension since .files is off!)
        session.goNext()
        XCTAssertEqual(session.step, .permissions)
        XCTAssertEqual(mockPermissions.refreshCount, 1)
        XCTAssertEqual(mockPermissions.refreshedKindBatches.last, [.accessibility, .screenRecording, .microphone, .fullDiskAccess])
        XCTAssertTrue(mockPermissions.requestedKinds.isEmpty)

        // Requesting one permission awaits draft flush first and requests only that permission
        let requested = await session.requestPermission(.accessibility)
        XCTAssertTrue(requested)
        XCTAssertEqual(mockPermissions.requestedKinds, [.accessibility])
        XCTAssertNotNil(OnboardingStorage.loadDraft(in: dataDirectory))

        // Foreground return automatically re-checks ONLY relevant permissions
        mockPermissions.setStatus(.granted, for: .accessibility)
        mockPermissions.setStatus(.needsRestart, for: .screenRecording)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertGreaterThanOrEqual(mockPermissions.refreshCount, 2)
        XCTAssertEqual(session.permissionStatus(.accessibility), .granted)
        XCTAssertEqual(session.permissionStatus(.screenRecording), .needsRestart)
        XCTAssertTrue(session.hasAnyNeedsRestart)

        // Back to Step 1 preserves choices and stops foreground recheck observer
        let refreshBeforeBack = mockPermissions.refreshCount
        session.goBack()
        XCTAssertEqual(session.step, .chooseModules)
        XCTAssertTrue(session.isEnabled(.dock))
        XCTAssertFalse(session.isEnabled(.files))
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(mockPermissions.refreshCount, refreshBeforeBack)

        // Write failure -> preserves draft, selections, pending state, and allows retry
        session.goNext()
        struct SimulatedDiskError: LocalizedError {
            var errorDescription: String? { "Simulated write failure" }
        }
        coordinator.state.preferencesWriter = { _, _ in throw SimulatedDiskError() }
        let failedFinish = await session.finish()
        XCTAssertFalse(failedFinish)
        XCTAssertEqual(session.saveError, "Simulated write failure")
        XCTAssertFalse(session.saveErrorIsCorruptedPreferences)
        XCTAssertTrue(coordinator.isFirstRunOnboardingActive)
        XCTAssertEqual(coordinator.configureCallCount, 0)
        XCTAssertNotNil(OnboardingStorage.loadDraft(in: dataDirectory))

        // Retry with normal disk writer succeeds once; duplicate finish is ignored
        coordinator.state.preferencesWriter = { data, url in try data.write(to: url, options: .atomic) }
        let okFinish = await session.finish()
        XCTAssertTrue(okFinish)
        let afterFirstFinish = coordinator.configureCallCount
        XCTAssertGreaterThanOrEqual(afterFirstFinish, 1)
        let duplicateFinish = await session.finish()
        XCTAssertFalse(duplicateFinish, "Duplicate finish must be a no-op")
        XCTAssertEqual(coordinator.configureCallCount, afterFirstFinish)
        XCTAssertFalse(coordinator.isFirstRunOnboardingActive)
        XCTAssertNil(coordinator.onboardingSession)
        XCTAssertTrue(coordinator.state.preferences.onboardingCompleted)
        XCTAssertEqual(coordinator.state.preferences.language, "en")
        XCTAssertTrue(coordinator.state.enabled(.dock))
        XCTAssertFalse(coordinator.state.enabled(.files))
        XCTAssertFalse(coordinator.state.preferences.hidesSystemDock)
        XCTAssertNil(OnboardingStorage.loadDraft(in: dataDirectory))
        XCTAssertTrue(FileManager.default.fileExists(atPath: OnboardingStorage.preferencesURL(in: dataDirectory).path))

        // Subsequent launch skips onboarding
        let nextLaunch = HubCoordinator(directory: dataDirectory, permissions: mockPermissions)
        nextLaunch.start(presentWindow: false)
        defer { nextLaunch.stop() }
        XCTAssertFalse(nextLaunch.isFirstRunOnboardingActive)
        XCTAssertNil(nextLaunch.onboardingSession)
        XCTAssertGreaterThanOrEqual(nextLaunch.configureCallCount, 1)
    }

    // MARK: - P0-1: Corrupted Preferences Protection on Rerun & Safe Backup Recovery

    func testCorruptedPreferencesBlocksRerunCommitAndRecoversOnlyAfterVerifiedBackup() async throws {
        let corruptedBytes = Data("{corrupted-user-preferences-must-stay-intact".utf8)
        let prefsURL = OnboardingStorage.preferencesURL(in: dataDirectory)
        try corruptedBytes.write(to: prefsURL)

        let spyProber = SpyPermissionProber()
        let center = PermissionCenter(prober: spyProber)
        let coordinator = HubCoordinator(directory: dataDirectory, permissions: center)
        coordinator.start(presentWindow: false)
        defer { coordinator.stop() }

        // Corrupted preferences: zero business modules auto-enabled, zero permission probes!
        XCTAssertTrue(coordinator.state.preferencesLoadFailed)
        XCTAssertFalse(coordinator.isFirstRunOnboardingActive)
        XCTAssertEqual(coordinator.configureCallCount, 0)
        XCTAssertTrue(coordinator.state.preferences.enabled.isEmpty)
        XCTAssertTrue(coordinator.activatedServices.isEmpty)
        XCTAssertEqual(spyProber.totalCalls, 0)

        // Direct update & flushPreferences must NOT overwrite corrupted file
        coordinator.state.update { $0.enabled = [.dock, .capture] }
        coordinator.state.flushPreferences()
        XCTAssertEqual(try Data(contentsOf: prefsURL), corruptedBytes)

        // Re-run setup assistant and attempt to finish -> MUST refuse overwrite and preserve user choices!
        coordinator.startRerunOnboarding(presentWindow: false)
        let session = try XCTUnwrap(coordinator.onboardingSession)
        session.setEnabled(.shelf, true)
        session.setEnabled(.launcher, true)
        session.goNext()

        let blocked = await session.finish()
        XCTAssertFalse(blocked, "commitOnboarding must refuse to overwrite unreadable preferences.json")
        XCTAssertTrue(session.saveErrorIsCorruptedPreferences)
        XCTAssertNotNil(session.saveError)
        XCTAssertEqual(session.enabledModules, [.shelf, .launcher], "User selections stay intact on protection error")
        XCTAssertEqual(try Data(contentsOf: prefsURL), corruptedBytes, "Corrupted preferences.json must remain byte-for-byte untouched")
        XCTAssertEqual(coordinator.configureCallCount, 0)

        // Explicit user-confirmed safe recovery: creates verified backup first, then writes new config
        let recovered = await session.backupCorruptedAndFinish()
        XCTAssertTrue(recovered)
        XCTAssertFalse(coordinator.state.preferencesLoadFailed)
        XCTAssertNil(coordinator.onboardingSession)
        XCTAssertEqual(coordinator.state.preferences.enabled, [.shelf, .launcher])
        XCTAssertGreaterThanOrEqual(coordinator.configureCallCount, 1)

        // Verify timestamped backup contains exact original corrupted bytes
        let files = try FileManager.default.contentsOfDirectory(at: dataDirectory, includingPropertiesForKeys: nil)
        let backup = try XCTUnwrap(files.first { $0.lastPathComponent.hasPrefix("preferences.corrupted-") })
        XCTAssertEqual(try Data(contentsOf: backup), corruptedBytes)

        // Verify newly written preferences.json decodes cleanly
        let decoded = try JSONDecoder().decode(HubPreferences.self, from: Data(contentsOf: prefsURL))
        XCTAssertTrue(decoded.onboardingCompleted)
        XCTAssertEqual(decoded.enabled, [.shelf, .launcher])
    }

    // MARK: - P0-2: Draft Persistence Failure, Concurrency, Stale Writes & Post-Commit Race

    func testDraftWriteFailureKeepsDirtyBlocksRestartAndRecoversOnRetry() async throws {
        let mockPermissions = MockOnboardingPermissions()
        let coordinator = HubCoordinator(directory: dataDirectory, permissions: mockPermissions)
        coordinator.start(presentWindow: false)
        defer { coordinator.stop() }

        struct DiskFullError: LocalizedError {
            var errorDescription: String? { "No space left on device" }
        }
        coordinator.state.draftWriter = { _, _ in throw DiskFullError() }

        let session = try XCTUnwrap(coordinator.onboardingSession)
        session.setEnabled(.dock, true)
        try await Task.sleep(for: .milliseconds(160))

        // Failed draft write MUST keep dirty flag true and surface error
        XCTAssertTrue(coordinator.state.onboardingDraftDirty)
        XCTAssertEqual(coordinator.state.draftSaveError, "No space left on device")
        XCTAssertEqual(session.draftSaveError, "No space left on device")

        // Attempting restart while draft cannot be persisted MUST refuse to restart
        session.goNext()
        let restartedWhileBroken = await session.restartForPermissions()
        XCTAssertFalse(restartedWhileBroken)
        XCTAssertEqual(mockPermissions.restartCount, 0)
        XCTAssertTrue(coordinator.state.onboardingDraftDirty)

        // Restore writable disk and retry -> clears dirty & error, allows restart
        coordinator.state.draftWriter = nil
        let retried = await session.retrySaveDraft()
        XCTAssertTrue(retried)
        XCTAssertFalse(coordinator.state.onboardingDraftDirty)
        XCTAssertNil(coordinator.state.draftSaveError)
        XCTAssertNil(session.draftSaveError)
        XCTAssertEqual(OnboardingStorage.loadDraft(in: dataDirectory)?.enabled.contains(.dock), true)

        let restartedAfterFix = await session.restartForPermissions()
        XCTAssertTrue(restartedAfterFix)
        XCTAssertEqual(mockPermissions.restartCount, 1)
    }

    func testRapidTogglesAndCommitPreventStaleDraftOverwriteOrPostCommitRecreation() async throws {
        let mockPermissions = MockOnboardingPermissions()
        let coordinator = HubCoordinator(directory: dataDirectory, permissions: mockPermissions)
        coordinator.start(presentWindow: false)
        defer { coordinator.stop() }

        // Introduce slight background write latency to stress concurrency ordering
        coordinator.state.draftWriter = { data, url in
            Thread.sleep(forTimeInterval: 0.015)
            try data.write(to: url, options: .atomic)
        }

        let session = try XCTUnwrap(coordinator.onboardingSession)
        // Rapidly mutate modules 15 times
        for idx in 0..<15 {
            session.setEnabled(.dock, idx.isMultiple(of: 2))
            session.setEnabled(.mouse, !idx.isMultiple(of: 2))
        }
        // Final state after idx=14: dock=true, mouse=false
        try await Task.sleep(for: .milliseconds(250))
        let latestDisk = try XCTUnwrap(OnboardingStorage.loadDraft(in: dataDirectory))
        XCTAssertTrue(latestDisk.enabled.contains(.dock))
        XCTAssertFalse(latestDisk.enabled.contains(.mouse))

        // Race: toggle right before commit (queues 80ms debounced draft save), then commit immediately
        session.goNext()
        session.setLanguage("en")
        let committed = await session.finish()
        XCTAssertTrue(committed)

        // Wait past the 80ms debounce window + writer latency: stale draft MUST NOT be recreated!
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertNil(OnboardingStorage.loadDraft(in: dataDirectory),
                     "Delayed draft task must never recreate onboarding-draft.json after completion")
        XCTAssertFalse(FileManager.default.fileExists(atPath: OnboardingStorage.draftURL(in: dataDirectory).path))
    }

    func testUnwritableDirectoryDraftFailureSurfacesProtectionError() async throws {
        // Point directory to a regular file so createDirectory fails deterministically
        let blockingFile = dataDirectory.appendingPathComponent("not-a-directory")
        try Data("file".utf8).write(to: blockingFile)
        let state = HubState(directory: blockingFile)
        XCTAssertTrue(state.onboardingPending)
        do {
            try await state.flushOnboardingDraftNow(OnboardingDraft(step: .permissions, enabled: [.shelf], language: "zh-Hans"))
            XCTFail("Expected draftPersistenceFailed error for unwritable directory")
        } catch let err as PreferencesProtectionError {
            if case .draftPersistenceFailed = err {
                XCTAssertTrue(state.onboardingDraftDirty)
                XCTAssertNotNil(state.draftSaveError)
            } else {
                XCTFail("Unexpected error variant: \(err)")
            }
        }
    }

    // MARK: - P0-3: Honest Permission States (Refusal != NeedsRestart, Revocation, Re-grant, Errors)

    func testPermissionCenterHonestStatesNeverMislabelsRefusalAsNeedsRestart() async {
        let spy = SpyPermissionProber()
        spy.outcomes = [
            .accessibility: .notGranted,
            .screenRecording: .notGranted,
            .microphone: .denied,
            .fullDiskAccess: .probeError("Trash probe failed"),
            .finderExtension: .notGranted
        ]
        let center = PermissionCenter(prober: spy)
        center.refresh(kinds: Set(OnboardingPermissionKind.allCases))
        await center.awaitCheck(kinds: Set(OnboardingPermissionKind.allCases))

        XCTAssertEqual(center.status(for: .accessibility), .notGranted)
        XCTAssertEqual(center.status(for: .screenRecording), .notGranted)
        XCTAssertEqual(center.status(for: .microphone), .denied)
        XCTAssertEqual(center.status(for: .fullDiskAccess), .probeError("Trash probe failed"))
        XCTAssertEqual(center.status(for: .finderExtension), .notGranted)

        // Simulate user having previously clicked authorize and refusing -> still .notGranted, NEVER .needsRestart!
        // Use direct probe checks without invoking macOS Workspace URLs in test.
        spy.setOutcome(.notGranted, for: .accessibility)
        center.refresh(kinds: [.accessibility])
        await center.awaitCheck(kinds: [.accessibility])
        XCTAssertEqual(center.status(for: .accessibility), .notGranted)
        XCTAssertFalse(center.needsRestart)

        // Grant -> .granted and clears any hints
        spy.setOutcome(.granted, for: .accessibility)
        center.refresh(kinds: [.accessibility])
        await center.awaitCheck(kinds: [.accessibility])
        XCTAssertEqual(center.status(for: .accessibility), .granted)
        XCTAssertTrue(center.accessibility)
        XCTAssertFalse(center.canOfferRestartHint(for: .accessibility))

        // Revoke -> promptly drops back to .notGranted
        spy.setOutcome(.notGranted, for: .accessibility)
        center.refresh(kinds: [.accessibility])
        await center.awaitCheck(kinds: [.accessibility])
        XCTAssertEqual(center.status(for: .accessibility), .notGranted)
        XCTAssertFalse(center.accessibility)

        // Restricted & genuine needsRestart
        spy.setOutcome(.restricted, for: .microphone)
        spy.setOutcome(.needsRestart, for: .screenRecording)
        center.refresh(kinds: [.microphone, .screenRecording])
        await center.awaitCheck(kinds: [.microphone, .screenRecording])
        XCTAssertEqual(center.status(for: .microphone), .restricted)
        XCTAssertEqual(center.status(for: .screenRecording), .needsRestart)
    }

    // MARK: - P0-4: True On-Demand Probing & Concurrency Coalescing

    func testOnDemandProbingCallsOnlyExactRelevantProbers() async throws {
        func verifyProbeCounts(enabled: Set<HubModule>, expectedCalled: Set<OnboardingPermissionKind>) async throws {
            let dir = dataDirectory.appendingPathComponent("probe-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var prefs = HubPreferences()
            prefs.onboardingCompleted = true
            prefs.enabled = enabled
            try JSONEncoder().encode(prefs).write(to: OnboardingStorage.preferencesURL(in: dir))

            let spy = SpyPermissionProber()
            let center = PermissionCenter(prober: spy)
            let coordinator = HubCoordinator(directory: dir, permissions: center)
            coordinator.start(presentWindow: false)
            defer { coordinator.stop() }

            if !expectedCalled.isEmpty {
                await center.awaitCheck(kinds: expectedCalled)
            } else {
                try await Task.sleep(for: .milliseconds(60))
            }

            for kind in OnboardingPermissionKind.allCases {
                let actual = spy.count(for: kind)
                if expectedCalled.contains(kind) {
                    XCTAssertEqual(actual, 1, "Expected exactly 1 probe for \(kind) with enabled=\(enabled), got \(actual)")
                } else {
                    XCTAssertEqual(actual, 0, "Irrelevant prober \(kind) was called \(actual) times for enabled=\(enabled)")
                }
            }
        }

        try await verifyProbeCounts(enabled: [], expectedCalled: [])
        try await verifyProbeCounts(enabled: [.shelf], expectedCalled: [])
        try await verifyProbeCounts(enabled: [.launcher], expectedCalled: [])
        try await verifyProbeCounts(enabled: [.layout], expectedCalled: [.accessibility])
        try await verifyProbeCounts(enabled: [.recorder], expectedCalled: [.screenRecording, .microphone])
        try await verifyProbeCounts(enabled: [.files], expectedCalled: [.finderExtension])
        try await verifyProbeCounts(enabled: [.switcher, .capture], expectedCalled: [.accessibility, .screenRecording])
    }

    func testPermissionRefreshCoalescesBurstAndCancellationDiscardsStaleResults() async throws {
        let spy = SpyPermissionProber()
        spy.probeDelayMs = 40
        spy.setOutcome(.notGranted, for: .accessibility)
        let center = PermissionCenter(prober: spy)

        // Fire 5 burst refreshes for the same kind -> coalesced to at most 2 (1 in-flight + 1 trailing)
        for _ in 0..<5 {
            center.refresh(kinds: [.accessibility])
        }
        await center.awaitCheck(kinds: [.accessibility])
        XCTAssertLessThanOrEqual(spy.count(for: .accessibility), 2)
        XCTAssertEqual(spy.count(for: .screenRecording), 0)

        // Cancellation / generation guard: stop cancels in-flight probe so stale granted result is ignored
        spy.resetCounts()
        spy.probeDelayMs = 60
        spy.setOutcome(.granted, for: .accessibility)
        center.refresh(kinds: [.accessibility])
        center.stop()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(center.accessibility, "Cancelled probe must not apply stale state")
    }

    // MARK: - P1-5: Mid-Exit & Re-Run Restart Recovery

    func testMidExitPreservesDraftWithoutCreatingPreferencesAndResumesOnNextLaunch() async throws {
        let mockPermissions = MockOnboardingPermissions()
        do {
            let first = HubCoordinator(directory: dataDirectory, permissions: mockPermissions)
            first.start(presentWindow: false)
            let session = try XCTUnwrap(first.onboardingSession)
            session.disableAll()
            session.setEnabled(.capture, true)
            session.setEnabled(.shelf, true)
            session.setLanguage("en")
            session.goNext()

            first.state.flushPreferences()
            first.stop()
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: OnboardingStorage.preferencesURL(in: dataDirectory).path),
                       "Quitting mid-onboarding must never write preferences.json")
        let savedDraft = try XCTUnwrap(OnboardingStorage.loadDraft(in: dataDirectory))
        XCTAssertEqual(savedDraft.step, .permissions)
        XCTAssertEqual(savedDraft.enabled, [.capture, .shelf])
        XCTAssertEqual(savedDraft.language, "en")

        let resumed = HubCoordinator(directory: dataDirectory, permissions: mockPermissions)
        resumed.start(presentWindow: false)
        defer { resumed.stop() }
        XCTAssertTrue(resumed.isFirstRunOnboardingActive)
        XCTAssertEqual(resumed.configureCallCount, 0)
        let resumedSession = try XCTUnwrap(resumed.onboardingSession)
        XCTAssertEqual(resumedSession.step, .permissions)
        XCTAssertEqual(resumedSession.enabledModules, [.capture, .shelf])
        XCTAssertEqual(resumedSession.language, "en")
    }

    func testRerunOnboardingRestartRecoveryAndConcurrentMerge() async throws {
        var existing = HubPreferences()
        existing.onboardingCompleted = true
        existing.enabled = [.launcher, .capture]
        existing.language = "zh-Hans"
        existing.dockGlassFrost = 0.55
        try JSONEncoder().encode(existing).write(to: OnboardingStorage.preferencesURL(in: dataDirectory))

        let mockPermissions = MockOnboardingPermissions()
        do {
            let coordinator = HubCoordinator(directory: dataDirectory, permissions: mockPermissions)
            coordinator.start(presentWindow: false)

            // 1. Cancel re-run -> cleans rerun draft, zero side effects
            coordinator.startRerunOnboarding(presentWindow: false)
            let cancelSession = try XCTUnwrap(coordinator.onboardingSession)
            cancelSession.setEnabled(.mouse, true)
            cancelSession.cancelRerun()
            XCTAssertNil(coordinator.onboardingSession)
            XCTAssertFalse(coordinator.state.enabled(.mouse))
            XCTAssertEqual(coordinator.configureCallCount, 1)

            // 2. Start re-run, toggle .mouse, move to Step 2, trigger restart for permissions
            coordinator.startRerunOnboarding(presentWindow: false)
            let rerunSession = try XCTUnwrap(coordinator.onboardingSession)
            rerunSession.setEnabled(.mouse, true)
            rerunSession.goNext()
            let restarted = await rerunSession.restartForPermissions()
            XCTAssertTrue(restarted)
            XCTAssertEqual(mockPermissions.restartCount, 1)
            coordinator.stop()
        }

        // Formal preferences.json must NOT be modified before user confirms
        let diskBeforeConfirm = try JSONDecoder().decode(
            HubPreferences.self,
            from: Data(contentsOf: OnboardingStorage.preferencesURL(in: dataDirectory))
        )
        XCTAssertEqual(diskBeforeConfirm.enabled, [.launcher, .capture])
        XCTAssertNotNil(OnboardingStorage.loadRerunDraft(in: dataDirectory))

        // Relaunch resumes directly into Step 2 of re-run with exact original snapshot!
        let relaunched = HubCoordinator(directory: dataDirectory, permissions: mockPermissions)
        relaunched.start(presentWindow: false)
        defer { relaunched.stop() }

        XCTAssertFalse(relaunched.isFirstRunOnboardingActive)
        let resumedRerun = try XCTUnwrap(relaunched.onboardingSession)
        XCTAssertFalse(resumedRerun.isFirstRun)
        XCTAssertEqual(resumedRerun.step, .permissions)
        XCTAssertEqual(resumedRerun.enabledModules, [.launcher, .capture, .mouse])
        XCTAssertEqual(resumedRerun.initialEnabled, [.launcher, .capture])

        // Concurrent live edit before committing re-run is preserved!
        relaunched.state.update {
            $0.enabled.insert(.dock)
            $0.dockGlassFrost = 0.25
        }
        let committed = await resumedRerun.finish()
        XCTAssertTrue(committed)
        XCTAssertEqual(relaunched.state.preferences.enabled, [.launcher, .capture, .dock, .mouse])
        XCTAssertEqual(relaunched.state.preferences.dockGlassFrost, 0.25, accuracy: 0.001)
        XCTAssertNil(OnboardingStorage.loadRerunDraft(in: dataDirectory))
    }

    // MARK: - P1-6 & P1-8: Zero Modules Resource Control & 30x Repeated Open/Close

    func testZeroModulesActivatesZeroBackgroundServicesAndDisablingReleasesResources() async throws {
        var zero = HubPreferences()
        zero.onboardingCompleted = true
        zero.enabled = []
        try JSONEncoder().encode(zero).write(to: OnboardingStorage.preferencesURL(in: dataDirectory))

        let spy = SpyPermissionProber()
        let center = PermissionCenter(prober: spy)
        let coordinator = HubCoordinator(directory: dataDirectory, permissions: center)
        coordinator.start(presentWindow: false)
        defer { coordinator.stop() }

        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(coordinator.activatedServices.isEmpty, "Zero modules must activate zero background services")
        XCTAssertTrue(coordinator.monitoredPermissionKinds.isEmpty)
        XCTAssertEqual(spy.totalCalls, 0)

        // Enable modules -> services & exact relevant permissions activate
        coordinator.state.update { $0.enabled = [.layout, .mouse, .files] }
        await center.awaitCheck(kinds: [.accessibility, .finderExtension])
        XCTAssertTrue(coordinator.activatedServices.contains(.snap))
        XCTAssertTrue(coordinator.activatedServices.contains(.titlebarZoom))
        XCTAssertTrue(coordinator.activatedServices.contains(.mouse))
        XCTAssertTrue(coordinator.activatedServices.contains(.files))
        XCTAssertEqual(coordinator.monitoredPermissionKinds, [.accessibility, .finderExtension])

        // Disable all modules -> all exclusive services and permission monitoring are released
        coordinator.state.update { $0.enabled = [] }
        XCTAssertTrue(coordinator.activatedServices.isEmpty, "Disabling all modules must release every activated service")
        XCTAssertTrue(coordinator.monitoredPermissionKinds.isEmpty)
    }

    func testRepeatedOpenCloseOnboarding30TimesIsStableAndLeakFree() async throws {
        var prefs = HubPreferences()
        prefs.onboardingCompleted = true
        prefs.enabled = OnboardingPermissionPlanner.recommendedModules
        try JSONEncoder().encode(prefs).write(to: OnboardingStorage.preferencesURL(in: dataDirectory))

        let mockPermissions = MockOnboardingPermissions()
        let coordinator = HubCoordinator(directory: dataDirectory, permissions: mockPermissions)
        coordinator.start(presentWindow: false)
        defer { coordinator.stop() }

        let baselineConfigureCalls = coordinator.configureCallCount
        for i in 0..<30 {
            coordinator.startRerunOnboarding(presentWindow: false)
            let session = try XCTUnwrap(coordinator.onboardingSession)
            session.setEnabled(.dock, i.isMultiple(of: 2))
            session.goNext()
            session.goBack()
            session.cancelRerun()
            XCTAssertNil(coordinator.onboardingSession)
        }
        XCTAssertEqual(coordinator.configureCallCount, baselineConfigureCalls)
        XCTAssertEqual(coordinator.state.preferences.enabled, OnboardingPermissionPlanner.recommendedModules)
    }

    func testZeroModulesOrNoPermissionModulesFinishCleanlyWithoutCheckingPermissions() async throws {
        let mockPermissions = MockOnboardingPermissions()
        let coordinator = HubCoordinator(directory: dataDirectory, permissions: mockPermissions)
        coordinator.start(presentWindow: false)
        defer { coordinator.stop() }

        let session = try XCTUnwrap(coordinator.onboardingSession)
        session.disableAll()
        session.setEnabled(.shelf, true)
        session.goNext()

        XCTAssertTrue(session.permissionPlan.isEmpty)
        XCTAssertEqual(mockPermissions.refreshCount, 0)
        let ok = await session.finish()
        XCTAssertTrue(ok)
        XCTAssertEqual(coordinator.state.preferences.enabled, [.shelf])
        XCTAssertEqual(coordinator.configureCallCount, 1)
    }

    func testLegacyUpgradePreservesExistingPreferences() throws {
        let legacyData = """
        {
          "enabled": ["dock", "switcher"],
          "language": "zh-Hans",
          "dockGlassFrost": 0.74
        }
        """.data(using: .utf8)!
        try legacyData.write(to: OnboardingStorage.preferencesURL(in: dataDirectory))

        let upgraded = HubCoordinator(directory: dataDirectory, permissions: MockOnboardingPermissions())
        upgraded.start(presentWindow: false)
        defer { upgraded.stop() }

        XCTAssertFalse(upgraded.isFirstRunOnboardingActive)
        XCTAssertNil(upgraded.onboardingSession)
        XCTAssertGreaterThanOrEqual(upgraded.configureCallCount, 1)
        XCTAssertEqual(upgraded.state.preferences.enabled, [.dock, .switcher])
        XCTAssertEqual(upgraded.state.preferences.dockGlassFrost, 0.74, accuracy: 0.001)
    }

    // MARK: - Offscreen Visual Verification (Gated by DESKTOPHUB_VERIFY_DIR)

    func testRendersOnboardingViewsForInspection() async throws {
        guard let output = ProcessInfo.processInfo.environment["DESKTOPHUB_VERIFY_DIR"], !output.isEmpty else {
            throw XCTSkip("DESKTOPHUB_VERIFY_DIR is not set")
        }
        let folder = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        if let iconPath = ProcessInfo.processInfo.environment["WISP_VERIFY_ICON"],
           let icon = NSImage(contentsOfFile: iconPath) {
            NSApp.applicationIconImage = icon
        }

        let mixedPermissions = MockOnboardingPermissions()
        mixedPermissions.statuses = [
            .accessibility: .granted,
            .screenRecording: .needsRestart,
            .finderExtension: .notGranted,
            .microphone: .denied,
            .fullDiskAccess: .probeError("Trash unreadable")
        ]

        func render(_ name: String, view: AnyView, dark: Bool, width: CGFloat, height: CGFloat) throws {
            let host = NSHostingView(rootView: view)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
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
            pump(0.45)

            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: folder.appendingPathComponent("\(name).png"))
            window.orderOut(nil)
        }

        func makeSession(step: OnboardingStep, enabled: Set<HubModule>, language: String, isFirstRun: Bool = true) -> OnboardingSession {
            OnboardingSession(
                isFirstRun: isFirstRun,
                draft: OnboardingDraft(step: step, enabled: enabled, language: language),
                permissionContext: OnboardingPermissionContext(),
                permissions: mixedPermissions,
                onCommit: { _, _, _, _ in }
            )
        }

        let step1ZH = makeSession(step: .chooseModules, enabled: OnboardingPermissionPlanner.recommendedModules, language: "zh-Hans")
        try render("r2-step1-zh-light", view: AnyView(OnboardingView(session: step1ZH)), dark: false, width: 1020, height: 720)
        try render("r2-step1-zh-dark", view: AnyView(OnboardingView(session: step1ZH)), dark: true, width: 1020, height: 720)
        try render("r2-step1-small-zh", view: AnyView(OnboardingView(session: step1ZH)), dark: false, width: 620, height: 440)

        let step1EN = makeSession(step: .chooseModules, enabled: OnboardingPermissionPlanner.recommendedModules, language: "en")
        try render("r2-step1-en-light", view: AnyView(OnboardingView(session: step1EN)), dark: false, width: 1020, height: 720)

        let step2AllZH = makeSession(step: .permissions, enabled: Set(HubModule.allCases), language: "zh-Hans")
        try render("r2-step2-states-zh-light", view: AnyView(OnboardingView(session: step2AllZH)), dark: false, width: 1020, height: 760)
        try render("r2-step2-states-zh-dark", view: AnyView(OnboardingView(session: step2AllZH)), dark: true, width: 1020, height: 760)

        let step2AllEN = makeSession(step: .permissions, enabled: Set(HubModule.allCases), language: "en", isFirstRun: false)
        try render("r2-step2-states-en-light", view: AnyView(OnboardingView(session: step2AllEN)), dark: false, width: 1020, height: 760)
        try render("r2-step2-small-en-dark", view: AnyView(OnboardingView(session: step2AllEN)), dark: true, width: 620, height: 440)

        let step2Empty = makeSession(step: .permissions, enabled: [.shelf], language: "zh-Hans")
        try render("r2-step2-empty-zh", view: AnyView(OnboardingView(session: step2Empty)), dark: false, width: 1020, height: 720)

        // Corrupted preferences protection banner in Settings Overview
        let corruptDir = dataDirectory.appendingPathComponent("corrupt-render", isDirectory: true)
        try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        try Data("{broken".utf8).write(to: OnboardingStorage.preferencesURL(in: corruptDir))
        let corruptCoordinator = HubCoordinator(directory: corruptDir, permissions: mixedPermissions)
        defer { corruptCoordinator.stop() }
        corruptCoordinator.route = .overview
        try render("r2-overview-corrupted-zh",
                   view: AnyView(DashboardView(coordinator: corruptCoordinator, state: corruptCoordinator.state)),
                   dark: false, width: 1020, height: 720)

        // Round 3: Draft save error banner on Step 2 (ZH Light, EN Dark, Small Window)
        struct SimulatedDraftError: LocalizedError {
            var errorDescription: String? { "The disk volume is read-only (simulated)" }
        }
        func makeFailingSession(language: String) async -> OnboardingSession {
            let session = OnboardingSession(
                isFirstRun: true,
                draft: OnboardingDraft(step: .permissions, enabled: Set(HubModule.allCases), language: language),
                permissionContext: OnboardingPermissionContext(),
                permissions: mixedPermissions,
                onFlushDraft: { _, _, _, _ in throw SimulatedDraftError() },
                onCommit: { _, _, _, _ in }
            )
            _ = await session.requestPermission(.finderExtension)
            return session
        }
        let errorZH = await makeFailingSession(language: "zh-Hans")
        try render("r3-step2-error-zh-light", view: AnyView(OnboardingView(session: errorZH)), dark: false, width: 1020, height: 760)
        try render("r3-step2-error-small-zh", view: AnyView(OnboardingView(session: errorZH)), dark: false, width: 620, height: 440)
        let errorEN = await makeFailingSession(language: "en")
        try render("r3-step2-error-en-dark", view: AnyView(OnboardingView(session: errorEN)), dark: true, width: 1020, height: 760)
    }

    private func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }
}
