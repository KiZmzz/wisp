import XCTest
import AppKit
@testable import DesktopHub
@testable import HubCore

private final class SupplementMockBackend: UpdateBackend {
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

/// Thread-safe helper box so `@Sendable` writer closures in Swift 5/6 produce zero warnings.
private final class LockedState<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func withLock<R>(_ body: (inout T) -> R) -> R {
        lock.lock(); defer { lock.unlock() }
        return body(&value)
    }
    var current: T { withLock { $0 } }
}

/// Round 3 Supplement Regression Suite covering **C01–C18**:
/// P1-1 — Auto-update persistence timeout + late disk write reconciliation without false 24h throttle,
/// preserving concurrent user edits, subsequent valid update timestamps, and exit-save safety.
@MainActor
final class UpdateRound3SupplementTests: XCTestCase {
    private var dataDir: URL!

    override func setUpWithError() throws {
        dataDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisp-update-r3-supp-\(UUID().uuidString)", isDirectory: true)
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
        lastAutoUpdateAttemptAt: Date? = nil,
        lastUpdateCheckAt: Date? = nil,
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
        prefs.lastAutoUpdateAttemptAt = lastAutoUpdateAttemptAt
        prefs.lastUpdateCheckAt = lastUpdateCheckAt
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

    private func waitUntilClean(_ state: HubState, timeout: TimeInterval = 2.0) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while state.preferencesDirty && Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return !state.preferencesDirty
    }

    private func readDiskPreferences(in dir: URL? = nil) throws -> HubPreferences {
        let url = OnboardingStorage.preferencesURL(in: dir ?? dataDir!)
        return try JSONDecoder().decode(HubPreferences.self, from: Data(contentsOf: url))
    }

    // MARK: - C01: Codex Independent Reproduction Test (Preserved Verbatim Semantics & Assertions)

    func testLateWriterDoesNotThrottleNextLaunch() async throws {
        let state = makeState()
        let backend = SupplementMockBackend()
        let release = DispatchSemaphore(value: 0)
        let done = expectation(description: "late disk completion")
        state.preferencesWriter = { data, url in
            _ = release.wait(timeout: .now() + 3)
            try data.write(to: url, options: .atomic)
            done.fulfill()
        }
        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        service.autoCheckPersistTimeout = 0.08
        defer { service.stop() }

        let started = await service.performAutomaticCheckIfDueAsync()
        XCTAssertFalse(started)
        XCTAssertNil(state.preferences.lastAutoUpdateAttemptAt)

        state.preferencesWriter = nil
        release.signal()
        await fulfillment(of: [done], timeout: 2)
        for _ in 0..<1000 where state.preferencesDirty { await Task.yield() }

        let flushOutcome = state.flushPreferences()
        print("dirty", state.preferencesDirty, "flush", flushOutcome, "requests", backend.backgroundCheckCount)

        let next = HubState(directory: dataDir)
        XCTAssertNil(next.preferences.lastAutoUpdateAttemptAt)

        let retry = UpdateService(state: next, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: SupplementMockBackend())
        defer { retry.stop() }
        retry.nowProvider = { Date().addingTimeInterval(3600) }
        let result = await retry.performAutomaticCheckIfDueAsync()
        XCTAssertTrue(result, "one hour later should be due")
    }

    // MARK: - C02: Nil Initial Attempt Reconciles to Nil Automatically Without Flush

    func testC02_NilInitialAttemptLateWriteReconcilesToNilWithoutFlush() async throws {
        let state = makeState(lastAutoUpdateAttemptAt: nil)
        let backend = SupplementMockBackend()
        let release = DispatchSemaphore(value: 0)
        let lateDone = expectation(description: "late write done")
        let compDone = expectation(description: "compensation write done")
        let writeCount = LockedState(0)

        state.preferencesWriter = { data, url in
            let idx = writeCount.withLock { $0 += 1; return $0 }
            if idx == 1 {
                _ = release.wait(timeout: .now() + 3)
                try data.write(to: url, options: .atomic)
                lateDone.fulfill()
            } else {
                try data.write(to: url, options: .atomic)
                if idx == 2 { compDone.fulfill() }
            }
        }

        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        service.autoCheckPersistTimeout = 0.08
        defer { service.stop() }

        let started = await service.performAutomaticCheckIfDueAsync()
        XCTAssertFalse(started)
        XCTAssertEqual(backend.backgroundCheckCount, 0)
        XCTAssertNil(state.preferences.lastAutoUpdateAttemptAt)
        XCTAssertTrue(state.preferencesDirty, "Must remain dirty while timed-out writer is still in flight")

        release.signal()
        await fulfillment(of: [lateDone, compDone], timeout: 2.0)
        let cleaned = await waitUntilClean(state)
        XCTAssertTrue(cleaned)
        XCTAssertEqual(writeCount.current, 2, "Expected exactly 1 late write + 1 compensation write")
        XCTAssertNil(state.preferences.lastAutoUpdateAttemptAt)

        // Verify disk directly and via fresh HubState WITHOUT calling flushPreferences()
        XCTAssertNil(try readDiskPreferences().lastAutoUpdateAttemptAt)
        let fresh = HubState(directory: dataDir)
        XCTAssertNil(fresh.preferences.lastAutoUpdateAttemptAt)
    }

    // MARK: - C03: Historical Initial Attempt Timestamp Restored Intact

    func testC03_HistoricalInitialAttemptLateWriteRestoresExactOriginalTimestamp() async throws {
        let historical = Date(timeIntervalSince1970: 1_800_000_000)
        let attemptNow = historical.addingTimeInterval(25 * 3600) // >24h later, so due
        let state = makeState(lastAutoUpdateAttemptAt: historical)
        let backend = SupplementMockBackend()
        let release = DispatchSemaphore(value: 0)
        let lateDone = expectation(description: "late write done")
        let compDone = expectation(description: "compensation write done")
        let writeCount = LockedState(0)

        state.preferencesWriter = { data, url in
            let idx = writeCount.withLock { $0 += 1; return $0 }
            if idx == 1 {
                _ = release.wait(timeout: .now() + 3)
                try data.write(to: url, options: .atomic)
                lateDone.fulfill()
            } else {
                try data.write(to: url, options: .atomic)
                if idx == 2 { compDone.fulfill() }
            }
        }

        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        service.nowProvider = { attemptNow }
        service.autoCheckPersistTimeout = 0.08
        defer { service.stop() }

        let started = await service.performAutomaticCheckIfDueAsync()
        XCTAssertFalse(started)
        XCTAssertEqual(state.preferences.lastAutoUpdateAttemptAt, historical)

        release.signal()
        await fulfillment(of: [lateDone, compDone], timeout: 2.0)
        _ = await waitUntilClean(state)

        let fresh = HubState(directory: dataDir)
        XCTAssertEqual(fresh.preferences.lastAutoUpdateAttemptAt, historical, "Must restore exact historical timestamp, not nil or timed-out attempt")
        XCTAssertEqual(backend.backgroundCheckCount, 0)
    }

    // MARK: - C04 & C05: Timeout -> Late Write -> Normal Exit -> 1h Later Relaunch Succeeds

    func testC04_C05_TimeoutLateWriteNormalExitAndOneHourRelaunchIsDue() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_810_000_000)
        let state = makeState(lastAutoUpdateAttemptAt: nil)
        let backend = SupplementMockBackend()
        let release = DispatchSemaphore(value: 0)
        let lateDone = expectation(description: "late write done")

        state.preferencesWriter = { data, url in
            _ = release.wait(timeout: .now() + 3)
            try data.write(to: url, options: .atomic)
            lateDone.fulfill()
        }

        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        service.nowProvider = { baseNow }
        service.autoCheckPersistTimeout = 0.08
        defer { service.stop() }

        let started = await service.performAutomaticCheckIfDueAsync()
        XCTAssertFalse(started)

        state.preferencesWriter = nil
        release.signal()
        await fulfillment(of: [lateDone], timeout: 2.0)
        _ = await waitUntilClean(state)
        let flushOutcome = state.flushPreferences()
        XCTAssertTrue(flushOutcome == .saved || flushOutcome == .notNeeded)

        let relaunchedState = HubState(directory: dataDir)
        XCTAssertNil(relaunchedState.preferences.lastAutoUpdateAttemptAt)

        let relaunchedBackend = SupplementMockBackend()
        let relaunchedService = UpdateService(
            state: relaunchedState,
            bundleVersion: sampleVersion(),
            channelConfig: openChannel(),
            backend: relaunchedBackend
        )
        let oneHourLater = baseNow.addingTimeInterval(3600)
        relaunchedService.nowProvider = { oneHourLater }
        defer { relaunchedService.stop() }

        let due = await relaunchedService.performAutomaticCheckIfDueAsync()
        XCTAssertTrue(due)
        XCTAssertEqual(relaunchedBackend.backgroundCheckCount, 1)
        XCTAssertEqual(try readDiskPreferences().lastAutoUpdateAttemptAt, oneHourLater)
    }

    // MARK: - C06 & C07: Concurrent Language & Icon Size Edits During Blocked Write Survive

    func testC06_C07_ConcurrentLanguageAndIconSizeDuringBlockedWriteSurviveTimeoutAndLateReconciliation() async throws {
        let state = makeState(language: "zh-Hans", dockIconSize: 44)
        let backend = SupplementMockBackend()
        let entered = expectation(description: "writer entered")
        let release = DispatchSemaphore(value: 0)
        let lateDone = expectation(description: "late write done")
        let writeCount = LockedState(0)

        state.preferencesWriter = { data, url in
            let idx = writeCount.withLock { $0 += 1; return $0 }
            if idx == 1 {
                entered.fulfill()
                _ = release.wait(timeout: .now() + 3)
                try data.write(to: url, options: .atomic)
                lateDone.fulfill()
            } else {
                try data.write(to: url, options: .atomic)
            }
        }

        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        service.autoCheckPersistTimeout = 0.12
        defer { service.stop() }

        let autoTask = Task { @MainActor in await service.performAutomaticCheckIfDueAsync() }
        await fulfillment(of: [entered], timeout: 2.0)

        // User edits language AND dockIconSize WHILE the write is blocked (before timeout!)
        state.update { prefs in
            prefs.language = "en"
            prefs.dockIconSize = 64
        }

        let started = await autoTask.value
        XCTAssertFalse(started)
        XCTAssertEqual(state.preferences.language, "en")
        XCTAssertEqual(state.preferences.dockIconSize, 64)
        XCTAssertNil(state.preferences.lastAutoUpdateAttemptAt)

        release.signal()
        await fulfillment(of: [lateDone], timeout: 2.0)
        let cleaned = await waitUntilClean(state)
        XCTAssertTrue(cleaned)

        let fresh = HubState(directory: dataDir)
        XCTAssertEqual(fresh.preferences.language, "en", "Concurrent language edit must survive timeout reconciliation")
        XCTAssertEqual(fresh.preferences.dockIconSize, 64, "Concurrent icon size edit must survive timeout reconciliation")
        XCTAssertNil(fresh.preferences.lastAutoUpdateAttemptAt)
    }

    // MARK: - C08: Module Toggles After Timeout Survive Late Write Reconciliation

    func testC08_ModuleToggleEditsAfterTimeoutSurviveLateWriteReconciliation() async throws {
        let state = makeState()
        let backend = SupplementMockBackend()
        let release = DispatchSemaphore(value: 0)
        let lateDone = expectation(description: "late write done")

        state.preferencesWriter = { data, url in
            _ = release.wait(timeout: .now() + 3)
            try data.write(to: url, options: .atomic)
            lateDone.fulfill()
        }

        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        service.autoCheckPersistTimeout = 0.08
        defer { service.stop() }

        let started = await service.performAutomaticCheckIfDueAsync()
        XCTAssertFalse(started)

        // After timeout, user toggles multiple modules before the slow writer unblocks
        state.preferencesWriter = nil
        state.update { prefs in
            prefs.enabled.insert(.dock)
            prefs.enabled.insert(.capture)
            prefs.enabled.remove(.shelf)
        }

        release.signal()
        await fulfillment(of: [lateDone], timeout: 2.0)
        let cleaned = await waitUntilClean(state)
        XCTAssertTrue(cleaned)

        let fresh = HubState(directory: dataDir)
        XCTAssertTrue(fresh.preferences.enabled.contains(.dock))
        XCTAssertTrue(fresh.preferences.enabled.contains(.capture))
        XCTAssertFalse(fresh.preferences.enabled.contains(.shelf))
        XCTAssertNil(fresh.preferences.lastAutoUpdateAttemptAt)
    }

    // MARK: - C09: Disabling Auto-Updates After Timeout Persists Off & Blocks Requests

    func testC09_DisableAutoUpdatesAfterTimeoutPersistsOffAndBlocksBackgroundRequests() async throws {
        let state = makeState(autoCheckUpdates: true)
        let backend = SupplementMockBackend()
        let release = DispatchSemaphore(value: 0)
        let lateDone = expectation(description: "late write done")

        state.preferencesWriter = { data, url in
            _ = release.wait(timeout: .now() + 3)
            try data.write(to: url, options: .atomic)
            lateDone.fulfill()
        }

        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        service.autoCheckPersistTimeout = 0.08
        defer { service.stop() }

        let started = await service.performAutomaticCheckIfDueAsync()
        XCTAssertFalse(started)

        state.preferencesWriter = nil
        service.autoCheckEnabled = false

        release.signal()
        await fulfillment(of: [lateDone], timeout: 2.0)
        let cleaned = await waitUntilClean(state)
        XCTAssertTrue(cleaned)

        let fresh = HubState(directory: dataDir)
        XCTAssertFalse(fresh.preferences.autoCheckUpdates)
        XCTAssertNil(fresh.preferences.lastAutoUpdateAttemptAt)

        let nextBackend = SupplementMockBackend()
        let nextService = UpdateService(state: fresh, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: nextBackend)
        defer { nextService.stop() }
        let ran = await nextService.performAutomaticCheckIfDueAsync()
        XCTAssertFalse(ran)
        XCTAssertEqual(nextBackend.backgroundCheckCount, 0)
    }

    // MARK: - C10: Manual Check Immediately After Timeout Preserves lastUpdateCheckAt

    func testC10_ManualCheckImmediatelyAfterTimeoutSucceedsAndLastUpdateCheckAtNotOverwrittenByLateWrite() async throws {
        let t0 = Date(timeIntervalSince1970: 1_811_000_000)
        let tManual = t0.addingTimeInterval(30)
        let state = makeState()
        let backend = SupplementMockBackend()
        let release = DispatchSemaphore(value: 0)
        let lateDone = expectation(description: "late write done")

        state.preferencesWriter = { data, url in
            _ = release.wait(timeout: .now() + 3)
            try data.write(to: url, options: .atomic)
            lateDone.fulfill()
        }

        var fakeNow = t0
        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        service.nowProvider = { fakeNow }
        service.autoCheckPersistTimeout = 0.08
        defer { service.stop() }

        let started = await service.performAutomaticCheckIfDueAsync()
        XCTAssertFalse(started)

        // Immediately perform a manual check which succeeds and records `lastUpdateCheckAt = tManual`
        state.preferencesWriter = nil
        fakeNow = tManual
        service.checkForUpdatesManually(presentWindow: false)
        XCTAssertEqual(backend.manualCheckCount, 1)
        backend.delegate?.backendDidFindNoUpdate(incompatibleCategory: nil, userInitiated: true)
        XCTAssertEqual(state.preferences.lastUpdateCheckAt, tManual)

        // Now late writer unblocks and writes stale pre-manual snapshot -> reconciliation restores tManual!
        release.signal()
        await fulfillment(of: [lateDone], timeout: 2.0)
        let cleaned = await waitUntilClean(state)
        XCTAssertTrue(cleaned)

        let fresh = HubState(directory: dataDir)
        XCTAssertEqual(fresh.preferences.lastUpdateCheckAt, tManual, "Manual check timestamp must NOT be overwritten by late write")
        XCTAssertNil(fresh.preferences.lastAutoUpdateAttemptAt)
    }

    // MARK: - C11: Newer Valid Automatic Check Record Must Not Be Overwritten by Earlier Timed-Out Write

    func testC11_NewValidAutoCheckRecordNotOverwrittenByEarlierTimedOutWrite() async throws {
        let t1 = Date(timeIntervalSince1970: 1_812_000_000)
        let t2 = t1.addingTimeInterval(4000)
        let state = makeState()
        let backend = SupplementMockBackend()
        let release = DispatchSemaphore(value: 0)
        let lateDone = expectation(description: "late write 1 done")
        let writeCount = LockedState(0)

        state.preferencesWriter = { data, url in
            let idx = writeCount.withLock { $0 += 1; return $0 }
            if idx == 1 {
                _ = release.wait(timeout: .now() + 3)
                try data.write(to: url, options: .atomic)
                lateDone.fulfill()
            } else {
                try data.write(to: url, options: .atomic)
            }
        }

        var fakeNow = t1
        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        service.nowProvider = { fakeNow }
        service.autoCheckPersistTimeout = 0.08
        service.autoPersistFailureCooldown = 3600
        defer { service.stop() }

        // Check #1 times out at t1
        let first = await service.performAutomaticCheckIfDueAsync()
        XCTAssertFalse(first)
        XCTAssertEqual(backend.backgroundCheckCount, 0)

        // Advance past cooldown and start Check #2 at t2 (queued behind #1 on serial persistence queue)
        fakeNow = t2
        service.autoCheckPersistTimeout = 2.0
        let secondTask = Task { @MainActor in await service.performAutomaticCheckIfDueAsync() }

        // Unblock writer #1 -> #1 writes stale t1, then #2 writes valid t2 right after!
        release.signal()
        await fulfillment(of: [lateDone], timeout: 2.0)
        let second = await secondTask.value
        XCTAssertTrue(second)
        XCTAssertEqual(backend.backgroundCheckCount, 1)
        let cleaned = await waitUntilClean(state)
        XCTAssertTrue(cleaned)

        let fresh = HubState(directory: dataDir)
        XCTAssertEqual(fresh.preferences.lastAutoUpdateAttemptAt, t2, "Valid check #2 timestamp t2 must not be overwritten by #1")
    }

    // MARK: - C12: Compensation Save Failure Keeps Dirty & Allows Recovery on Retry

    func testC12_CompensationFailureKeepsDirtyAndAllowsRecoveryOnRetry() async throws {
        let state = makeState()
        let backend = SupplementMockBackend()
        let release = DispatchSemaphore(value: 0)
        let lateDone = expectation(description: "late write done")
        let compFailed = expectation(description: "compensation failed")
        let compFailedOnce = LockedState(false)
        let mode = LockedState("block_first")

        state.preferencesWriter = { data, url in
            let current = mode.current
            if current == "block_first" {
                mode.withLock { $0 = "fail_comp" }
                _ = release.wait(timeout: .now() + 3)
                try data.write(to: url, options: .atomic)
                lateDone.fulfill()
            } else if current == "fail_comp" {
                let first = compFailedOnce.withLock { let was = $0; $0 = true; return !was }
                if first { compFailed.fulfill() }
                throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)
            } else {
                try data.write(to: url, options: .atomic)
            }
        }

        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        service.autoCheckPersistTimeout = 0.08
        defer { service.stop() }

        let started = await service.performAutomaticCheckIfDueAsync()
        XCTAssertFalse(started)

        release.signal()
        await fulfillment(of: [lateDone, compFailed], timeout: 2.0)
        // Give MainActor completion a turn to process failure
        try? await Task.sleep(nanoseconds: 30_000_000)

        XCTAssertTrue(state.preferencesDirty, "Failed compensation MUST keep preferencesDirty == true")
        XCTAssertNotNil(state.preferencesSaveError)

        // While disk is still failing, flushPreferences() MUST report .failed (never .notNeeded or .saved)
        if case .failed = state.flushPreferences() {} else {
            XCTFail("Expected .failed while disk is still unwritable")
        }

        // Disk heals -> retry flushPreferences() succeeds and reconciles disk to nil!
        mode.withLock { $0 = "ok" }
        XCTAssertEqual(state.flushPreferences(), .saved)
        XCTAssertFalse(state.preferencesDirty)
        XCTAssertNil(state.preferencesSaveError)

        let fresh = HubState(directory: dataDir)
        XCTAssertNil(fresh.preferences.lastAutoUpdateAttemptAt)
    }

    // MARK: - C13: Normal Exit During Pending Compensation Reconciles Disk Without Old Overwrite

    func testC13_NormalExitDuringPendingCompensationReconcilesDiskWithoutOldOverwrite() async throws {
        let state = makeState()
        let backend = SupplementMockBackend()
        let release = DispatchSemaphore(value: 0)
        let writeCount = LockedState(0)

        state.preferencesWriter = { data, url in
            let idx = writeCount.withLock { $0 += 1; return $0 }
            if idx == 1 {
                _ = release.wait(timeout: .now() + 3)
            }
            try data.write(to: url, options: .atomic)
        }

        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        service.autoCheckPersistTimeout = 0.08
        defer { service.stop() }

        let started = await service.performAutomaticCheckIfDueAsync()
        XCTAssertFalse(started)
        XCTAssertTrue(state.preferencesDirty)

        // Unblock the slow write 40ms from now WHILE flushPreferences() is synchronously draining on exit
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(40)) {
            release.signal()
        }

        let outcome = state.flushPreferences()
        XCTAssertEqual(outcome, .saved, "Exit drain must wait behind slow writer and persist reconciled snapshot")
        XCTAssertFalse(state.preferencesDirty)

        // Wait briefly for late writer's MainActor completion to run and confirm it cannot corrupt disk
        try? await Task.sleep(nanoseconds: 50_000_000)
        let fresh = HubState(directory: dataDir)
        XCTAssertNil(fresh.preferences.lastAutoUpdateAttemptAt)
    }

    // MARK: - C14: Save Failure -> Cancel Quit -> Continued Use -> Second Quit Succeeds

    func testC14_CancelQuitAfterSaveFailureAllowsContinuedUseAndSecondQuitSavesReconciledState() async throws {
        var initial = HubPreferences()
        initial.enabled = []
        initial.onboardingCompleted = true
        initial.autoCheckUpdates = true
        initial.dockIconSize = 44
        try JSONEncoder().encode(initial).write(to: OnboardingStorage.preferencesURL(in: dataDir))

        let coordinator = HubCoordinator(directory: dataDir)
        let state = coordinator.state
        let delegate = HubAppDelegate(coordinator: coordinator)
        let backend = SupplementMockBackend()
        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        service.autoCheckPersistTimeout = 0.08
        defer { service.stop(); coordinator.stop() }

        let release = DispatchSemaphore(value: 0)
        let lateDone = expectation(description: "late write done")
        let failWrites = LockedState(true)
        let writeCount = LockedState(0)

        state.preferencesWriter = { data, url in
            let idx = writeCount.withLock { $0 += 1; return $0 }
            if idx == 1 {
                _ = release.wait(timeout: .now() + 3)
                try data.write(to: url, options: .atomic)
                lateDone.fulfill()
                return
            }
            if failWrites.current {
                throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)
            }
            try data.write(to: url, options: .atomic)
        }

        let started = await service.performAutomaticCheckIfDueAsync()
        XCTAssertFalse(started)
        release.signal()
        await fulfillment(of: [lateDone], timeout: 2.0)
        try? await Task.sleep(nanoseconds: 40_000_000)

        // First quit attempt: disk fails -> user picks "取消退出" (.alertSecondButtonReturn)
        var quitAlertKinds: [HubAppDelegate.QuitAlertKind] = []
        delegate.runQuitAlert = { kind -> NSApplication.ModalResponse in
            quitAlertKinds.append(kind)
            return .alertSecondButtonReturn
        }
        let firstReply: NSApplication.TerminateReply = delegate.applicationShouldTerminate(NSApplication.shared)
        XCTAssertEqual(firstReply, .terminateCancel)
        XCTAssertEqual(quitAlertKinds.count, 1)

        // App stays usable: user edits dockIconSize = 60, disk heals
        state.update { $0.dockIconSize = 60 }
        failWrites.withLock { $0 = false }

        // Second quit attempt from the same delegate path saves cleanly and terminates
        let secondReply: NSApplication.TerminateReply = delegate.applicationShouldTerminate(NSApplication.shared)
        XCTAssertEqual(secondReply, .terminateNow)
        XCTAssertEqual(quitAlertKinds.count, 1, "Second quit must succeed without another failure alert")

        let fresh = HubState(directory: dataDir)
        XCTAssertNil(fresh.preferences.lastAutoUpdateAttemptAt)
        XCTAssertEqual(fresh.preferences.dockIconSize, 60)
    }

    // MARK: - C15: 20 Consecutive Slow-Disk Timeout & Recovery Cycles (Stability & Resource Check)

    func testC15_TwentyConsecutiveSlowDiskTimeoutsAndRecoveriesStayCleanWithoutLeakOrDuplicateNetwork() async throws {
        let state = makeState()
        let backend = SupplementMockBackend()
        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        service.autoCheckPersistTimeout = 0.04
        service.autoPersistFailureCooldown = 0 // Allow testing 20 back-to-back timeout rounds
        defer { service.stop() }

        let totalWrites = LockedState(0)
        let tStart = CFAbsoluteTimeGetCurrent()

        for round in 0..<20 {
            let release = DispatchSemaphore(value: 0)
            let lateDone = expectation(description: "round \(round) late")
            let compDone = expectation(description: "round \(round) comp")
            let roundWrites = LockedState(0)

            state.preferencesWriter = { data, url in
                let idx = roundWrites.withLock { $0 += 1; return $0 }
                totalWrites.withLock { $0 += 1 }
                if idx == 1 {
                    _ = release.wait(timeout: .now() + 2)
                    try data.write(to: url, options: .atomic)
                    lateDone.fulfill()
                } else {
                    try data.write(to: url, options: .atomic)
                    if idx == 2 { compDone.fulfill() }
                }
            }

            let started = await service.performAutomaticCheckIfDueAsync()
            XCTAssertFalse(started)
            XCTAssertNil(state.preferences.lastAutoUpdateAttemptAt)

            release.signal()
            await fulfillment(of: [lateDone, compDone], timeout: 2.0)
            let cleaned = await waitUntilClean(state)
            XCTAssertTrue(cleaned, "Round \(round) must settle cleanly")
            XCTAssertEqual(roundWrites.current, 2, "Round \(round) must perform exactly 1 late + 1 compensation write")
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - tStart) * 1000.0
        XCTAssertEqual(backend.backgroundCheckCount, 0, "Zero network requests across 20 timed-out rounds")
        XCTAssertEqual(totalWrites.current, 40, "Exactly 20 late writes + 20 compensation writes (zero infinite retry)")
        XCTAssertNil(try readDiskPreferences().lastAutoUpdateAttemptAt)
        print(String(format: "R3_SUPP_20ROUNDS elapsed_ms=%.1f total_writes=%d net_requests=%d", elapsedMs, totalWrites.current, backend.backgroundCheckCount))
    }

    // MARK: - C16 & C17: Normal Persistence Before Network + HTTP 503 Preserves Daily Throttle

    func testC16_C17_NormalPersistenceBeforeNetworkAndHttp503PreservesDailyThrottle() async throws {
        let t0 = Date(timeIntervalSince1970: 1_815_000_000)
        let state = makeState()
        let backend = SupplementMockBackend()
        let prefsURL = OnboardingStorage.preferencesURL(in: dataDir)
        var diskAttemptAtBackendCall: Date?

        backend.onCheckForUpdates = { userInitiated in
            if !userInitiated {
                diskAttemptAtBackendCall = (try? JSONDecoder().decode(HubPreferences.self, from: Data(contentsOf: prefsURL)))?.lastAutoUpdateAttemptAt
            }
        }

        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        service.nowProvider = { t0 }
        defer { service.stop() }

        let started = await service.performAutomaticCheckIfDueAsync()
        XCTAssertTrue(started)
        XCTAssertEqual(backend.backgroundCheckCount, 1)
        XCTAssertEqual(diskAttemptAtBackendCall, t0, "Disk must ALREADY contain t0 at exact moment network call begins")

        // Server responds HTTP 503 -> daily throttle must remain intact across relaunch!
        backend.delegate?.backendDidFail(.githubUnavailable(statusCode: 503), detail: "503", userInitiated: false)
        let relaunchedState = HubState(directory: dataDir)
        XCTAssertEqual(relaunchedState.preferences.lastAutoUpdateAttemptAt, t0)
        XCTAssertNil(relaunchedState.preferences.lastUpdateCheckAt)

        let relaunchedBackend = SupplementMockBackend()
        let relaunched = UpdateService(state: relaunchedState, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: relaunchedBackend)
        defer { relaunched.stop() }

        relaunched.nowProvider = { t0.addingTimeInterval(3600) }
        let blockedOneHourLater = await relaunched.performAutomaticCheckIfDueAsync()
        XCTAssertFalse(blockedOneHourLater, "Real HTTP 503 attempt must preserve 24h throttle")
        XCTAssertEqual(relaunchedBackend.backgroundCheckCount, 0)

        relaunched.nowProvider = { t0.addingTimeInterval(25 * 3600) }
        let allowedNextDay = await relaunched.performAutomaticCheckIfDueAsync()
        XCTAssertTrue(allowedNextDay)
        XCTAssertEqual(relaunchedBackend.backgroundCheckCount, 1)
    }

    // MARK: - C18: Continuous Settings Edits During Slow Disk Keep Main Thread Responsive

    func testC18_ContinuousSettingsEditsDuringSlowDiskKeepMainThreadResponsiveAndPreserveAllEdits() async throws {
        let state = makeState(language: "zh-Hans", dockIconSize: 44)
        let backend = SupplementMockBackend()
        let entered = expectation(description: "slow writer entered")
        let release = DispatchSemaphore(value: 0)
        let lateDone = expectation(description: "late write done")
        let writeCount = LockedState(0)

        state.preferencesWriter = { data, url in
            let idx = writeCount.withLock { $0 += 1; return $0 }
            if idx == 1 {
                entered.fulfill()
                _ = release.wait(timeout: .now() + 3)
                try data.write(to: url, options: .atomic)
                lateDone.fulfill()
            } else {
                try data.write(to: url, options: .atomic)
            }
        }

        let service = UpdateService(state: state, bundleVersion: sampleVersion(), channelConfig: openChannel(), backend: backend)
        service.autoCheckPersistTimeout = 0.12
        defer { service.stop() }

        let autoTask = Task { @MainActor in await service.performAutomaticCheckIfDueAsync() }
        await fulfillment(of: [entered], timeout: 2.0)

        // Continuously mutate settings on MainActor while slow disk blocks the persistence queue
        var worstEditMs: Double = 0
        for step in 1...12 {
            let t0 = CFAbsoluteTimeGetCurrent()
            state.update { prefs in
                prefs.dockIconSize = Double(44 + step)
                prefs.language = step.isMultiple(of: 2) ? "en" : "zh-Hans"
            }
            worstEditMs = max(worstEditMs, (CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
            try? await Task.sleep(nanoseconds: 12_000_000)
        }

        let started = await autoTask.value
        XCTAssertFalse(started)
        XCTAssertLessThan(worstEditMs, 25.0, "Main-thread settings edits must remain fast during slow disk")

        release.signal()
        await fulfillment(of: [lateDone], timeout: 2.0)
        let cleaned = await waitUntilClean(state)
        XCTAssertTrue(cleaned)

        let fresh = HubState(directory: dataDir)
        XCTAssertEqual(fresh.preferences.dockIconSize, 56)
        XCTAssertEqual(fresh.preferences.language, "en")
        XCTAssertNil(fresh.preferences.lastAutoUpdateAttemptAt)
        print(String(format: "R3_SUPP_SLOWDISK worst_edit_ms=%.2f", worstEditMs))
    }
}
