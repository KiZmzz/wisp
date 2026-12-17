import XCTest
import AppKit
import Combine
import Foundation
import os
@testable import DesktopHub
import HubCore

/// Dedicated Round 3 regression suite verifying all 5 independent review findings and
/// their edge cases with real files, controllable writers, and event-order assertions.
@MainActor
final class OnboardingRound3RegressionTests: XCTestCase {
    private var tempDir: URL!
    private var displacedBenchFile: URL?

    /// Awaits a `DispatchSemaphore` on a GCD background queue so `@MainActor` tasks
    /// make progress concurrently without Swift concurrency warnings or fixed sleeps.
    private func waitAsync(_ semaphore: DispatchSemaphore, seconds: Double = 2.0) async -> DispatchTimeoutResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: semaphore.wait(timeout: .now() + seconds))
            }
        }
    }

    /// Polls a MainActor condition briefly until it becomes true or a bounded deadline expires.
    private func waitUntil(timeoutSeconds: Double = 2.0, _ predicate: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !predicate() && Date() < deadline {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
        return predicate()
    }

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisp-r3-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let bench = BenchConfig.file
        if FileManager.default.fileExists(atPath: bench.path) {
            let aside = bench.appendingPathExtension("displaced-by-r3-tests")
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
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    // MARK: - P0-1: Recovering Corrupted Preferences Preserves Launchpad Layout & Independent Data

    func testP0_1_OverviewAndRerunRecoveryPreserveLaunchpadLayoutAndUserData() async throws {
        let corruptedPrefs = Data("{broken-preferences-json".utf8)
        try corruptedPrefs.write(to: OnboardingStorage.preferencesURL(in: tempDir))

        let customLayout: [LauncherItem] = [
            LauncherItem(appID: "com.apple.Safari"),
            LauncherItem(folder: "开发工具", children: [
                LauncherItem(appID: "com.apple.Terminal"),
                LauncherItem(appID: "com.microsoft.VSCode")
            ]),
            LauncherItem(appID: "com.apple.Notes")
        ]
        let layoutURL = tempDir.appendingPathComponent("launchpad.json")
        try JSONEncoder().encode(customLayout).write(to: layoutURL)

        let usageDate = Date(timeIntervalSince1970: 1_700_000_000)
        try JSONEncoder().encode(["com.apple.Safari": usageDate]).write(to: tempDir.appendingPathComponent("usage.json"))

        let extraAppDir = tempDir.appendingPathComponent("ExtraTool.app", isDirectory: true)
        try FileManager.default.createDirectory(at: extraAppDir, withIntermediateDirectories: true)
        let extraApp = InstalledApp(id: "dev.test.extratool", name: "ExtraTool", url: extraAppDir)
        try JSONEncoder().encode([extraApp]).write(to: tempDir.appendingPathComponent("extra-apps.json"))

        let capturesDir = tempDir.appendingPathComponent("Captures", isDirectory: true)
        try FileManager.default.createDirectory(at: capturesDir, withIntermediateDirectories: true)
        try Data("png".utf8).write(to: capturesDir.appendingPathComponent("shot-1.png"))

        // 1. Overview recovery with launcher OFF -> immediate flush -> relaunch preserves everything
        let coordinator = HubCoordinator(directory: tempDir)
        coordinator.start(presentWindow: false)
        defer { coordinator.stop() }
        XCTAssertTrue(coordinator.state.preferencesLoadFailed)
        XCTAssertEqual(coordinator.state.launcherLayoutState, .unloaded)

        var replacement = HubPreferences()
        replacement.enabled = [.shelf] // launcher OFF
        let backupURL = try await coordinator.recoverCorruptedPreferences(with: replacement)
        XCTAssertEqual(try Data(contentsOf: backupURL), corruptedPrefs, "Byte-verified backup must match original corrupted bytes")
        XCTAssertEqual(coordinator.state.launcherLayoutState, .loaded)
        XCTAssertEqual(coordinator.state.launcherItems, customLayout)
        XCTAssertEqual(coordinator.state.appUsage["com.apple.Safari"], usageDate)
        XCTAssertEqual(coordinator.state.extraApps.map(\.id), ["dev.test.extratool"])
        XCTAssertEqual(coordinator.state.captures.count, 1)

        // Immediate quit drain must NOT overwrite launchpad.json
        XCTAssertEqual(coordinator.state.flushPreferences(), .notNeeded)
        let diskLayoutAfterQuit = try JSONDecoder().decode([LauncherItem].self, from: Data(contentsOf: layoutURL))
        XCTAssertEqual(diskLayoutAfterQuit, customLayout)

        let relaunched = HubState(directory: tempDir)
        XCTAssertEqual(relaunched.launcherItems, customLayout)
        XCTAssertEqual(relaunched.appUsage["com.apple.Safari"], usageDate)
        XCTAssertEqual(relaunched.extraApps.map(\.id), ["dev.test.extratool"])
        XCTAssertEqual(relaunched.captures.count, 1)

        // 2. Rerun onboarding recovery path with launcher ON + catalog reconcile preserves folders & order
        let rerunDir = tempDir.appendingPathComponent("rerun-recover", isDirectory: true)
        try FileManager.default.createDirectory(at: rerunDir, withIntermediateDirectories: true)
        try corruptedPrefs.write(to: OnboardingStorage.preferencesURL(in: rerunDir))
        let rerunLayoutURL = rerunDir.appendingPathComponent("launchpad.json")
        try JSONEncoder().encode(customLayout).write(to: rerunLayoutURL)

        let rerunCoordinator = HubCoordinator(directory: rerunDir)
        rerunCoordinator.start(presentWindow: false)
        defer { rerunCoordinator.stop() }
        rerunCoordinator.startRerunOnboarding(presentWindow: false)
        let session = try XCTUnwrap(rerunCoordinator.onboardingSession)
        session.disableAll()
        session.setEnabled(.launcher, true)
        session.goNext()

        let ok = await session.backupCorruptedAndFinish()
        XCTAssertTrue(ok)
        XCTAssertEqual(rerunCoordinator.state.launcherLayoutState, .loaded)
        // Simulate catalog scan reconciling with the known apps + an extra newly scanned app
        let reconciled = LauncherOrganizer.reconcile(
            rerunCoordinator.state.launcherItems,
            available: ["com.apple.Safari", "com.apple.Terminal", "com.microsoft.VSCode", "com.apple.Notes", "com.apple.Finder"]
        )
        rerunCoordinator.state.saveLauncher(reconciled)
        _ = rerunCoordinator.state.flushPreferences()

        let reloaded = try JSONDecoder().decode([LauncherItem].self, from: Data(contentsOf: rerunLayoutURL))
        XCTAssertEqual(reloaded.first?.appID, "com.apple.Safari")
        XCTAssertEqual(reloaded[1].title, "开发工具")
        XCTAssertEqual(reloaded[1].children?.compactMap(\.appID), ["com.apple.Terminal", "com.microsoft.VSCode"])
        XCTAssertEqual(reloaded[2].appID, "com.apple.Notes")
    }

    func testP0_1_UnreadableLaunchpadAndFailedReplacementNeverDestroyOriginalFiles() async throws {
        let corruptedPrefs = Data("{broken-prefs".utf8)
        let corruptedLayout = Data("{broken-launchpad-layout".utf8)
        let prefsURL = OnboardingStorage.preferencesURL(in: tempDir)
        let layoutURL = tempDir.appendingPathComponent("launchpad.json")
        try corruptedPrefs.write(to: prefsURL)
        try corruptedLayout.write(to: layoutURL)

        let coordinator = HubCoordinator(directory: tempDir)
        coordinator.start(presentWindow: false)
        defer { coordinator.stop() }

        // 0. Backup write failure (read-only directory) keeps preferencesLoadFailed=true and preserves original files
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: tempDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tempDir.path) }
        do {
            _ = try await coordinator.recoverCorruptedPreferences()
            XCTFail("Expected backup failure when directory is read-only")
        } catch {
            XCTAssertTrue(coordinator.state.preferencesLoadFailed)
            XCTAssertEqual(try Data(contentsOf: prefsURL), corruptedPrefs)
            XCTAssertEqual(try Data(contentsOf: layoutURL), corruptedLayout)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tempDir.path)

        // 1. Replacement write failure keeps preferencesLoadFailed=true and original files intact
        struct ReplacementWriteError: LocalizedError { var errorDescription: String? { "disk write refused" } }
        coordinator.state.preferencesWriter = { _, _ in throw ReplacementWriteError() }
        do {
            _ = try await coordinator.recoverCorruptedPreferences()
            XCTFail("Expected replacement write failure")
        } catch {
            XCTAssertTrue(coordinator.state.preferencesLoadFailed)
            XCTAssertEqual(try Data(contentsOf: prefsURL), corruptedPrefs)
            XCTAssertEqual(try Data(contentsOf: layoutURL), corruptedLayout)
        }

        // 2. Successful preference recovery when launchpad.json is ALSO unreadable:
        // launchpadLayoutState must become .failed and NEVER overwrite corrupted launchpad.json!
        coordinator.state.preferencesWriter = nil
        _ = try await coordinator.recoverCorruptedPreferences(with: HubPreferences())
        XCTAssertFalse(coordinator.state.preferencesLoadFailed)
        if case .failed = coordinator.state.launcherLayoutState {
            // Expected
        } else {
            XCTFail("Expected .failed launcherLayoutState for unreadable launchpad.json, got \(coordinator.state.launcherLayoutState)")
        }
        coordinator.state.saveLauncher([LauncherItem(appID: "com.apple.Safari")])
        _ = coordinator.state.flushPreferences()
        XCTAssertEqual(try Data(contentsOf: layoutURL), corruptedLayout,
                       "Unreadable launchpad.json must NEVER be overwritten by saveLauncher or flushPreferences")
    }

    // MARK: - P0-2: Real Recovery Record Filenames (workbench-state.json & focus-mode.json)

    func testP0_2_DetectsRealWorkbenchAndFocusRecoveryFilesAcrossAllCombinations() async throws {
        // 1. Legacy launch detection (no preferences.json): workbench-state.json only
        let wbDir = tempDir.appendingPathComponent("wb-only", isDirectory: true)
        try FileManager.default.createDirectory(at: wbDir, withIntermediateDirectories: true)
        let wbFile = wbDir.appendingPathComponent(RecoveryRecordFiles.workbench)
        let unreadableWB = Data("{\"version\":1,\"corrupt\":true}".utf8)
        try unreadableWB.write(to: wbFile)

        if case .existingUser = OnboardingStorage.detectLaunch(in: wbDir) {} else {
            XCTFail("workbench-state.json must be recognized as existing user data")
        }

        // 2. Legacy launch detection (no preferences.json): focus-mode.json only
        let focusDir = tempDir.appendingPathComponent("focus-only", isDirectory: true)
        try FileManager.default.createDirectory(at: focusDir, withIntermediateDirectories: true)
        let focusFile = focusDir.appendingPathComponent(RecoveryRecordFiles.focusMode)
        let unreadableFocus = Data("{unreadable-focus".utf8)
        try unreadableFocus.write(to: focusFile)

        if case .existingUser = OnboardingStorage.detectLaunch(in: focusDir) {} else {
            XCTFail("focus-mode.json must be recognized as existing user data")
        }

        // 3. Zero-module launch with workbench-state.json only: activates workbenches (not focusMode), keeps unreadable file
        var zeroPrefs = HubPreferences()
        zeroPrefs.onboardingCompleted = true
        zeroPrefs.enabled = []
        try JSONEncoder().encode(zeroPrefs).write(to: OnboardingStorage.preferencesURL(in: wbDir))
        let wbCoord = HubCoordinator(directory: wbDir)
        wbCoord.start(presentWindow: false)
        defer { wbCoord.stop() }
        XCTAssertTrue(wbCoord.activatedServices.contains(.workbenches))
        XCTAssertFalse(wbCoord.activatedServices.contains(.focusMode))
        XCTAssertEqual(try Data(contentsOf: wbFile), unreadableWB, "Unreadable workbench-state.json must stay intact")

        // 4. Zero-module launch with focus-mode.json only: activates focusMode WITHOUT unnecessary windows refresh
        try JSONEncoder().encode(zeroPrefs).write(to: OnboardingStorage.preferencesURL(in: focusDir))
        let focusCoord = HubCoordinator(directory: focusDir)
        focusCoord.start(presentWindow: false)
        defer { focusCoord.stop() }
        XCTAssertTrue(focusCoord.activatedServices.contains(.focusMode))
        XCTAssertFalse(focusCoord.activatedServices.contains(.workbenches))
        XCTAssertFalse(focusCoord.activatedServices.contains(.windows))
        XCTAssertEqual(try Data(contentsOf: focusFile), unreadableFocus, "Unreadable focus-mode.json must stay intact")

        // 5. Both recovery files present while switcher is OFF (e.g. only shelf enabled)
        let bothDir = tempDir.appendingPathComponent("both-records", isDirectory: true)
        try FileManager.default.createDirectory(at: bothDir, withIntermediateDirectories: true)
        var shelfOnly = HubPreferences()
        shelfOnly.onboardingCompleted = true
        shelfOnly.enabled = [.shelf]
        try JSONEncoder().encode(shelfOnly).write(to: OnboardingStorage.preferencesURL(in: bothDir))
        try unreadableWB.write(to: bothDir.appendingPathComponent(RecoveryRecordFiles.workbench))
        try unreadableFocus.write(to: bothDir.appendingPathComponent(RecoveryRecordFiles.focusMode))

        let bothCoord = HubCoordinator(directory: bothDir)
        bothCoord.start(presentWindow: false)
        defer { bothCoord.stop() }
        XCTAssertTrue(bothCoord.activatedServices.contains(.workbenches))
        XCTAssertTrue(bothCoord.activatedServices.contains(.focusMode))

        // 6. Real valid FocusModeEngine.Snapshot (dead fixture PID -> never touches real apps):
        // zero-module launch detects focus-mode.json, runs recovery, and removes file upon clean completion!
        let validFocusDir = tempDir.appendingPathComponent("valid-focus-cleanup", isDirectory: true)
        try FileManager.default.createDirectory(at: validFocusDir, withIntermediateDirectories: true)
        try JSONEncoder().encode(zeroPrefs).write(to: OnboardingStorage.preferencesURL(in: validFocusDir))
        let validFocusFile = validFocusDir.appendingPathComponent(RecoveryRecordFiles.focusMode)
        let focusSnapshot = FocusModeEngine.Snapshot(
            phase: .active,
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            keptBundleID: "dev.local.kept-fixture",
            frontBundleID: "dev.local.kept-fixture",
            records: [
                FocusModeEngine.Record(
                    bundleID: "dev.local.nonexistent-fixture",
                    appName: "FixtureApp",
                    pid: 999_999,
                    wasHidden: false,
                    ownership: .hidden,
                    hideReturned: true,
                    requestedAt: Date(timeIntervalSince1970: 1_700_000_000),
                    confirmedAt: Date(timeIntervalSince1970: 1_700_000_001),
                    launchedAt: Date(timeIntervalSince1970: 1_699_999_000)
                )
            ]
        )
        try RecoveryStore.write(focusSnapshot, to: validFocusFile)
        XCTAssertTrue(FileManager.default.fileExists(atPath: validFocusFile.path))
        let validFocusCoord = HubCoordinator(directory: validFocusDir)
        validFocusCoord.start(presentWindow: false)
        defer { validFocusCoord.stop() }
        XCTAssertTrue(validFocusCoord.activatedServices.contains(.focusMode))
        let focusCleaned = await waitUntil(timeoutSeconds: 3.0) {
            validFocusCoord.focusMode.state == .idle && !FileManager.default.fileExists(atPath: validFocusFile.path)
        }
        XCTAssertTrue(focusCleaned, "Valid focus-mode.json must recover cleanly and be deleted once resolved")

        // 7. Real valid WorkbenchSession written via RecoveryStore.write:
        // zero-module launch detects workbench-state.json and activates .workbenches without deleting unresolved record
        let validWBDir = tempDir.appendingPathComponent("valid-wb-record", isDirectory: true)
        try FileManager.default.createDirectory(at: validWBDir, withIntermediateDirectories: true)
        try JSONEncoder().encode(zeroPrefs).write(to: OnboardingStorage.preferencesURL(in: validWBDir))
        let validWBFile = validWBDir.appendingPathComponent(RecoveryRecordFiles.workbench)
        let wbSession = WorkbenchSession(workbench: UUID(), entries: [])
        try RecoveryStore.write(wbSession, to: validWBFile)
        let validWBCoord = HubCoordinator(directory: validWBDir)
        validWBCoord.start(presentWindow: false)
        defer { validWBCoord.stop() }
        XCTAssertTrue(validWBCoord.activatedServices.contains(.workbenches))
        XCTAssertFalse(validWBCoord.workbenches.recordUnreadable)

        // 8. No recovery files + zero modules -> zero services activated, zero scans/prewarm
        let cleanDir = tempDir.appendingPathComponent("clean-zero", isDirectory: true)
        try FileManager.default.createDirectory(at: cleanDir, withIntermediateDirectories: true)
        try JSONEncoder().encode(zeroPrefs).write(to: OnboardingStorage.preferencesURL(in: cleanDir))
        let cleanCoord = HubCoordinator(directory: cleanDir)
        cleanCoord.start(presentWindow: false)
        defer { cleanCoord.stop() }
        XCTAssertTrue(cleanCoord.activatedServices.isEmpty)
        XCTAssertTrue(cleanCoord.monitoredPermissionKinds.isEmpty)
    }

    // MARK: - P1-1: Timed-Out / Failed Flushes Never Clear Dirty State & Reconcile Cleanly

    func testP1_1_FlushTimeoutFailureAndLateCompletionAcrossFirstRunRerunAndFormalPreferences() async throws {
        // 1. First-run draft timeout -> stays dirty, records error; late completion & retry converge cleanly
        let firstDir = tempDir.appendingPathComponent("flush-first", isDirectory: true)
        try FileManager.default.createDirectory(at: firstDir, withIntermediateDirectories: true)
        let coordinator = HubCoordinator(directory: firstDir)
        coordinator.state.flushTimeout = .milliseconds(40)
        coordinator.start(presentWindow: false)
        defer { coordinator.stop() }

        let blockFirst = DispatchSemaphore(value: 0)
        let firstUnblocked = OSAllocatedUnfairLock(initialState: false)
        coordinator.state.draftWriter = { data, url in
            if !firstUnblocked.withLock({ $0 }) {
                _ = blockFirst.wait(timeout: .now() + .seconds(2))
            }
            try data.write(to: url, options: .atomic)
        }

        let session = try XCTUnwrap(coordinator.onboardingSession)
        session.setEnabled(.dock, true)
        XCTAssertTrue(coordinator.state.onboardingDraftDirty)

        let timeoutOutcome = coordinator.state.flushPreferences()
        XCTAssertEqual(timeoutOutcome, .timedOut)
        XCTAssertTrue(coordinator.state.onboardingDraftDirty, "Timeout must keep onboardingDraftDirty true")
        XCTAssertNotNil(coordinator.state.draftSaveError)

        // Release blocked writer -> late completion reconciles cleanly on MainActor (deterministic wait, no fixed sleep)
        firstUnblocked.withLock { $0 = true }
        blockFirst.signal()
        blockFirst.signal()
        let firstReconciled = await waitUntil(timeoutSeconds: 2.0) { !coordinator.state.onboardingDraftDirty }
        XCTAssertTrue(firstReconciled, "Late completion of latest version reconciles dirty flag")
        XCTAssertEqual(OnboardingStorage.loadDraft(in: firstDir)?.enabled.contains(.dock), true)

        // 2. Rerun draft timeout & retry
        let rerunDir = tempDir.appendingPathComponent("flush-rerun", isDirectory: true)
        try FileManager.default.createDirectory(at: rerunDir, withIntermediateDirectories: true)
        var existing = HubPreferences()
        existing.onboardingCompleted = true
        existing.enabled = [.shelf]
        try JSONEncoder().encode(existing).write(to: OnboardingStorage.preferencesURL(in: rerunDir))

        let rerunCoord = HubCoordinator(directory: rerunDir)
        rerunCoord.state.flushTimeout = .milliseconds(40)
        rerunCoord.start(presentWindow: false)
        defer { rerunCoord.stop() }
        rerunCoord.startRerunOnboarding(presentWindow: false)
        let rerunSession = try XCTUnwrap(rerunCoord.onboardingSession)

        let blockRerun = DispatchSemaphore(value: 0)
        let rerunUnblocked = OSAllocatedUnfairLock(initialState: false)
        rerunCoord.state.draftWriter = { data, url in
            if !rerunUnblocked.withLock({ $0 }) {
                _ = blockRerun.wait(timeout: .now() + .seconds(2))
            }
            try data.write(to: url, options: .atomic)
        }
        rerunSession.setEnabled(.capture, true)
        XCTAssertEqual(rerunCoord.state.flushPreferences(), .timedOut)
        XCTAssertTrue(rerunCoord.state.rerunDraftDirty)
        rerunUnblocked.withLock { $0 = true }
        blockRerun.signal()
        blockRerun.signal()
        let rerunReconciled = await waitUntil(timeoutSeconds: 2.0) { !rerunCoord.state.rerunDraftDirty }
        XCTAssertTrue(rerunReconciled, "Late rerun draft completion reconciles rerunDraftDirty")
        XCTAssertEqual(OnboardingStorage.loadRerunDraft(in: rerunDir)?.enabled.contains(.capture), true)

        // 3. Formal preferences timeout -> failure -> retry writes exact latest value
        let prefDir = tempDir.appendingPathComponent("flush-prefs", isDirectory: true)
        try FileManager.default.createDirectory(at: prefDir, withIntermediateDirectories: true)
        try JSONEncoder().encode(existing).write(to: OnboardingStorage.preferencesURL(in: prefDir))

        let prefState = HubState(directory: prefDir)
        prefState.flushTimeout = .milliseconds(40)
        let blockPref = DispatchSemaphore(value: 0)
        prefState.preferencesWriter = { data, url in
            _ = blockPref.wait(timeout: .now() + .seconds(2))
            try data.write(to: url, options: .atomic)
        }
        prefState.update { $0.dockIconSize = 58 }
        XCTAssertEqual(prefState.flushPreferences(), .timedOut)
        XCTAssertTrue(prefState.preferencesDirty)
        XCTAssertNotNil(prefState.preferencesSaveError)

        // Update to newer value (62) while old writer finishes, then retry with normal writer & normal timeout
        prefState.preferencesWriter = nil
        prefState.flushTimeout = .milliseconds(1500)
        prefState.update { $0.dockIconSize = 62 }
        blockPref.signal()
        let retryOutcome = prefState.flushPreferences()
        XCTAssertEqual(retryOutcome, .saved)
        XCTAssertFalse(prefState.preferencesDirty)
        let reloadedPrefs = try JSONDecoder().decode(
            HubPreferences.self,
            from: Data(contentsOf: OnboardingStorage.preferencesURL(in: prefDir))
        )
        XCTAssertEqual(reloadedPrefs.dockIconSize, 62, "Newer value must never be overwritten by timed-out stale write")
    }

    // MARK: - P1-2: Disabling Files Module Cancels Active Archive Extraction & Isolates Old Callbacks

    func testP1_2_DisablingFilesModuleCancelsActiveArchiveFromFilesPageAndFinderRouteWithoutPollutingNextTask() async throws {
        var prefs = HubPreferences()
        prefs.onboardingCompleted = true
        prefs.enabled = [.files]
        try JSONEncoder().encode(prefs).write(to: OnboardingStorage.preferencesURL(in: tempDir))

        let coordinator = HubCoordinator(directory: tempDir)
        coordinator.start(presentWindow: false)
        defer { coordinator.stop() }

        // Unused archive service is NOT instantiated just because Files is enabled
        XCTAssertFalse(coordinator.hasCreatedArchiveService)

        // 0. Disabling .files when ArchiveService was never used must NOT instantiate ArchiveService
        coordinator.state.setEnabled(.files, false)
        XCTAssertFalse(coordinator.hasCreatedArchiveService, "Disabling .files must not lazily create unused ArchiveService")
        coordinator.state.setEnabled(.files, true)
        XCTAssertFalse(coordinator.hasCreatedArchiveService)

        // Create a real archive + an existing sibling file that must remain untouched
        let archiveURL = tempDir.appendingPathComponent("sample.zip")
        try Data("zip-placeholder".utf8).write(to: archiveURL)
        let existingSibling = tempDir.appendingPathComponent("keep-me.txt")
        try Data("original-content".utf8).write(to: existingSibling)

        // 0b. Active inspect() is also cancelled immediately when .files is disabled
        let inspectEntered = DispatchSemaphore(value: 0)
        let inspectFinished = DispatchSemaphore(value: 0)
        let inspectCancelled = OSAllocatedUnfairLock(initialState: false)
        coordinator.archives.listArchive = { _, _, token in
            defer { inspectFinished.signal() }
            inspectEntered.signal()
            let deadline = Date().addingTimeInterval(2.0)
            while !token.isCancelled && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            inspectCancelled.withLock { $0 = token.isCancelled }
            throw ArchiveFailure.cancelled
        }
        coordinator.archives.select(archiveURL, preview: true)
        XCTAssertTrue(coordinator.hasCreatedArchiveService)
        let inspectIn = await waitAsync(inspectEntered)
        XCTAssertEqual(inspectIn, .success)
        XCTAssertTrue(coordinator.archives.busy)
        coordinator.state.setEnabled(.files, false)
        let inspectDone = await waitAsync(inspectFinished)
        XCTAssertEqual(inspectDone, .success)
        XCTAssertTrue(inspectCancelled.withLock { $0 }, "Active archive inspect() must cancel when .files is disabled")
        XCTAssertFalse(coordinator.archives.busy)
        coordinator.state.setEnabled(.files, true)

        let workerEntered = DispatchSemaphore(value: 0)
        let allowOldWorkerToFinish = DispatchSemaphore(value: 0)
        let oldWorkerFinished = DispatchSemaphore(value: 0)
        let observedCancel = OSAllocatedUnfairLock(initialState: false)
        let stageDir = tempDir.appendingPathComponent(".wisp-stage-test", isDirectory: true)

        // 1. Files page route: select + extract enters worker, then disable .files
        coordinator.archives.extractArchive = { src, dst, secret, token, progress in
            defer { oldWorkerFinished.signal() }
            try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
            try Data("partial".utf8).write(to: stageDir.appendingPathComponent("part.bin"))
            progress(1, 1024)
            workerEntered.signal()
            // Wait until cancellation arrives (bounded)
            let deadline = Date().addingTimeInterval(2.0)
            while !token.isCancelled && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            observedCancel.withLock { $0 = token.isCancelled }
            // Simulate cleaning staging temp files on cancel
            try? FileManager.default.removeItem(at: stageDir)
            _ = allowOldWorkerToFinish.wait(timeout: .now() + .seconds(2))
            throw ArchiveFailure.cancelled
        }

        coordinator.archives.select(archiveURL, preview: false)
        coordinator.archives.password = "top-secret"
        coordinator.archives.extract()
        XCTAssertTrue(coordinator.hasCreatedArchiveService)
        let enteredResult = await waitAsync(workerEntered)
        XCTAssertEqual(enteredResult, .success)
        XCTAssertTrue(coordinator.archives.busy)

        // Disable Files module while extraction is genuinely running
        coordinator.state.setEnabled(.files, false)
        XCTAssertFalse(coordinator.archives.busy, "Disabling .files must immediately stop busy state")
        XCTAssertEqual(coordinator.archives.password, "", "In-memory archive password must be cleared on cancel")

        // Immediately re-enable Files and launch a SECOND extraction while old worker is still unwinding!
        let secondOutput = tempDir.appendingPathComponent("extracted-second", isDirectory: true)
        coordinator.state.setEnabled(.files, true)
        coordinator.archives.extractArchive = { _, _, _, _, progress in
            try FileManager.default.createDirectory(at: secondOutput, withIntermediateDirectories: true)
            progress(2, 4096)
            return secondOutput
        }
        coordinator.archives.select(archiveURL, preview: false)
        coordinator.archives.extract()

        // Now let old cancelled worker unwind and throw ArchiveFailure.cancelled
        allowOldWorkerToFinish.signal()
        let oldFinished = await waitAsync(oldWorkerFinished)
        XCTAssertEqual(oldFinished, .success)
        let secondSettled = await waitUntil { !coordinator.archives.busy && coordinator.archives.result == secondOutput }
        XCTAssertTrue(secondSettled, "Second extraction must finish cleanly on MainActor")

        XCTAssertTrue(observedCancel.withLock { $0 }, "Cancellation token must propagate to active worker")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stageDir.path), "Staging temp files must be cleaned")
        XCTAssertEqual(try Data(contentsOf: existingSibling), Data("original-content".utf8))
        XCTAssertEqual(coordinator.archives.result, secondOutput, "Old cancelled task must NEVER overwrite new task result")
        XCTAssertNil(coordinator.archives.error, "Old cancelled task must NEVER pollute new task error")
        XCTAssertFalse(coordinator.archives.busy)

        // 2. Finder URL route (`FinderArchiveRequest`) -> disable .files cancels extraction too
        let finderEntered = DispatchSemaphore(value: 0)
        let finderFinished = DispatchSemaphore(value: 0)
        let finderCancelled = OSAllocatedUnfairLock(initialState: false)
        coordinator.archives.extractArchive = { _, _, _, token, _ in
            defer { finderFinished.signal() }
            finderEntered.signal()
            let deadline = Date().addingTimeInterval(2.0)
            while !token.isCancelled && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            finderCancelled.withLock { $0 = token.isCancelled }
            throw ArchiveFailure.cancelled
        }
        var comps = URLComponents()
        comps.scheme = "desktophub"
        comps.host = "files"
        comps.queryItems = [
            URLQueryItem(name: "token", value: coordinator.files.commandToken),
            URLQueryItem(name: "action", value: FinderArchiveRequest.Action.here.rawValue),
            URLQueryItem(name: "path", value: archiveURL.path)
        ]
        let finderURL = try XCTUnwrap(comps.url)
        coordinator.handleURL(finderURL)
        let finderEnteredResult = await waitAsync(finderEntered)
        XCTAssertEqual(finderEnteredResult, .success)

        coordinator.state.setEnabled(.files, false)
        let finderDone = await waitAsync(finderFinished)
        XCTAssertEqual(finderDone, .success)
        XCTAssertTrue(finderCancelled.withLock { $0 }, "Finder-triggered extraction must cancel when .files is disabled")
        XCTAssertFalse(coordinator.archives.busy)
    }

    // MARK: - P1-3: Permission Request / Open Settings / Restart Strictly After Confirmed Draft Save

    func testP1_3_PermissionActionsWaitForDraftSaveMergeRepeatClicksAndAbortOnFailureOrInvalidation() async throws {
        final class EventRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var list: [String] = []
            func append(_ event: String) { lock.lock(); list.append(event); lock.unlock() }
            func snapshot() -> [String] { lock.lock(); defer { lock.unlock() }; return list }
            func clear() { lock.lock(); list.removeAll(); lock.unlock() }
        }

        @MainActor
        final class RecordingPermissions: OnboardingPermissionProviding {
            private let subject = PassthroughSubject<Void, Never>()
            var statusPublisher: AnyPublisher<Void, Never> { subject.eraseToAnyPublisher() }
            var checking = false
            var checkedAt: Date? = Date()
            let recorder: EventRecorder
            init(recorder: EventRecorder) { self.recorder = recorder }
            func status(for kind: OnboardingPermissionKind) -> OnboardingPermissionStatus { .notGranted }
            func isChecking(_ kind: OnboardingPermissionKind) -> Bool { false }
            func canOfferRestartHint(for kind: OnboardingPermissionKind) -> Bool { false }
            func refresh(kinds: Set<OnboardingPermissionKind>) {}
            func request(_ kind: OnboardingPermissionKind) { recorder.append("request:\(kind.rawValue)") }
            func openSystemSettings(for kind: OnboardingPermissionKind) { recorder.append("settings:\(kind.rawValue)") }
            func restartApp() { recorder.append("restart") }
        }

        let events = EventRecorder()
        let perms = RecordingPermissions(recorder: events)
        let coordinator = HubCoordinator(directory: tempDir, permissions: perms)
        coordinator.start(presentWindow: false)
        defer { coordinator.stop() }

        let session = try XCTUnwrap(coordinator.onboardingSession)
        session.setEnabled(.dock, true)
        session.goNext()

        // 1. Strict ordering & repeat-click coalescing (First-run)
        let writeEntered = DispatchSemaphore(value: 0)
        let releaseWrite = DispatchSemaphore(value: 0)
        coordinator.state.draftWriter = { data, url in
            events.append("draftWriteStart")
            writeEntered.signal()
            _ = releaseWrite.wait(timeout: .now() + .seconds(2))
            try data.write(to: url, options: .atomic)
            events.append("draftWriteDone")
        }

        let firstClick = Task { @MainActor in await session.requestPermission(.accessibility) }
        let writeEnteredResult = await waitAsync(writeEntered)
        XCTAssertEqual(writeEnteredResult, .success)
        // Before write finishes, permission request MUST NOT have fired!
        XCTAssertEqual(events.snapshot(), ["draftWriteStart"])
        // Rapid duplicate click while saving is merged / ignored
        let duplicateClick = await session.requestPermission(.accessibility)
        XCTAssertFalse(duplicateClick)

        releaseWrite.signal()
        let firstOK = await firstClick.value
        XCTAssertTrue(firstOK)
        XCTAssertEqual(events.snapshot(), ["draftWriteStart", "draftWriteDone", "request:accessibility"])

        // 2. Failure aborts request / openSystemSettings / restart (0 calls)
        events.clear()
        struct WriteErr: LocalizedError { var errorDescription: String? { "draft write failed" } }
        coordinator.state.draftWriter = { _, _ in throw WriteErr() }
        let reqFailed = await session.requestPermission(.screenRecording)
        let settingsFailed = await session.openSystemSettings(.microphone)
        let restartFailed = await session.restartForPermissions()
        XCTAssertFalse(reqFailed)
        XCTAssertFalse(settingsFailed)
        XCTAssertFalse(restartFailed)
        XCTAssertTrue(events.snapshot().isEmpty)
        XCTAssertNotNil(session.draftSaveError)

        // 3. User navigates Back while draft flush is in flight -> stale request MUST NOT fire!
        events.clear()
        let navWriteEntered = DispatchSemaphore(value: 0)
        let releaseNavWrite = DispatchSemaphore(value: 0)
        coordinator.state.draftWriter = { data, url in
            navWriteEntered.signal()
            _ = releaseNavWrite.wait(timeout: .now() + .seconds(2))
            try data.write(to: url, options: .atomic)
        }
        let pendingOpen = Task { @MainActor in await session.openSystemSettings(.accessibility) }
        let navEnteredResult = await waitAsync(navWriteEntered)
        XCTAssertEqual(navEnteredResult, .success)
        session.goBack() // Invalidates pending permission action!
        releaseNavWrite.signal()
        let navResult = await pendingOpen.value
        XCTAssertFalse(navResult)
        XCTAssertTrue(events.snapshot().isEmpty, "Stale openSystemSettings must NOT fire after user went Back")

        // 4. Re-run session obeys the exact same ordering and saves latest rerun draft before jumping
        let rerunDir = tempDir.appendingPathComponent("p1-3-rerun", isDirectory: true)
        try FileManager.default.createDirectory(at: rerunDir, withIntermediateDirectories: true)
        var existing = HubPreferences()
        existing.onboardingCompleted = true
        existing.enabled = [.shelf]
        try JSONEncoder().encode(existing).write(to: OnboardingStorage.preferencesURL(in: rerunDir))

        events.clear()
        let rerunCoord = HubCoordinator(directory: rerunDir, permissions: perms)
        rerunCoord.start(presentWindow: false)
        defer { rerunCoord.stop() }
        rerunCoord.startRerunOnboarding(presentWindow: false)
        let rerunSession = try XCTUnwrap(rerunCoord.onboardingSession)
        rerunSession.setEnabled(.layout, true)
        rerunSession.setLanguage("en")
        rerunSession.goNext()

        rerunCoord.state.draftWriter = { data, url in
            events.append("rerunDraftWriteStart")
            try data.write(to: url, options: .atomic)
            events.append("rerunDraftWriteDone")
        }
        let rerunOK = await rerunSession.openSystemSettings(.accessibility)
        XCTAssertTrue(rerunOK)
        XCTAssertEqual(events.snapshot(), ["rerunDraftWriteStart", "rerunDraftWriteDone", "settings:accessibility"])
        let savedRerun = try XCTUnwrap(OnboardingStorage.loadRerunDraft(in: rerunDir))
        XCTAssertEqual(savedRerun.step, .permissions)
        XCTAssertEqual(savedRerun.language, "en")
        XCTAssertTrue(savedRerun.enabled.contains(.layout))
    }

    // MARK: - Release Save / Exit Latency & Main-Thread Stall Sampling

    func testR3_SaveFlushAndQuitLatencyAndMainThreadStall() async throws {
        final class MainThreadStallSampler {
            private var timer: DispatchSourceTimer?
            private var lastTick = CFAbsoluteTimeGetCurrent()
            private(set) var worstGapMs: Double = 0
            private(set) var ticks: Int = 0
            func start() {
                lastTick = CFAbsoluteTimeGetCurrent()
                worstGapMs = 0
                ticks = 0
                let t = DispatchSource.makeTimerSource(queue: .main)
                t.schedule(deadline: .now() + .milliseconds(5), repeating: .milliseconds(5), leeway: .milliseconds(1))
                t.setEventHandler { [weak self] in
                    guard let self else { return }
                    let now = CFAbsoluteTimeGetCurrent()
                    let gapMs = (now - self.lastTick) * 1000.0
                    self.lastTick = now
                    self.ticks += 1
                    if gapMs > self.worstGapMs { self.worstGapMs = gapMs }
                }
                t.resume()
                timer = t
            }
            func stop() -> (worstGapMs: Double, ticks: Int) {
                timer?.cancel()
                timer = nil
                return (worstGapMs, ticks)
            }
        }

        let runs = 10
        var draftDispatchMs: [Double] = []
        var draftFlushMs: [Double] = []
        var prefsUpdateMs: [Double] = []
        var prefsFlushMs: [Double] = []
        var zeroStopMs: [Double] = []
        var stallPerRunMs: [Double] = []

        for i in 0..<runs {
            let runDir = tempDir.appendingPathComponent("bench-\(i)", isDirectory: true)
            try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)

            let sampler = MainThreadStallSampler()
            sampler.start()

            // 1. Onboarding draft dispatch + confirmed async flush
            let state = HubState(directory: runDir)
            let t0 = CFAbsoluteTimeGetCurrent()
            let draft = OnboardingDraft(step: .permissions, enabled: OnboardingPermissionPlanner.recommendedModules, language: "zh-Hans")
            state.saveOnboardingDraft(draft)
            draftDispatchMs.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)

            let t1 = CFAbsoluteTimeGetCurrent()
            try await state.flushOnboardingDraftNow(draft)
            draftFlushMs.append((CFAbsoluteTimeGetCurrent() - t1) * 1000.0)

            // 2. Formal preferences update + confirmed flushPreferences()
            var committed = HubPreferences()
            committed.onboardingCompleted = true
            committed.enabled = []
            try await state.commitOnboarding(committed)

            let t2 = CFAbsoluteTimeGetCurrent()
            state.update { $0.dockIconSize = Double(45 + (i % 10)) }
            prefsUpdateMs.append((CFAbsoluteTimeGetCurrent() - t2) * 1000.0)

            let t3 = CFAbsoluteTimeGetCurrent()
            let outcome = state.flushPreferences()
            prefsFlushMs.append((CFAbsoluteTimeGetCurrent() - t3) * 1000.0)
            XCTAssertEqual(outcome, .saved)

            // 3. Zero-module coordinator start + stop latency
            let coord = HubCoordinator(directory: runDir)
            coord.start(presentWindow: false)
            XCTAssertTrue(coord.activatedServices.isEmpty)
            let t4 = CFAbsoluteTimeGetCurrent()
            coord.stop()
            zeroStopMs.append((CFAbsoluteTimeGetCurrent() - t4) * 1000.0)

            await Task.yield()
            let (worstGap, _) = sampler.stop()
            stallPerRunMs.append(worstGap)
        }

        func fmt(_ xs: [Double]) -> String {
            let sorted = xs.sorted()
            let p50 = sorted[sorted.count / 2]
            let mx = sorted.last ?? 0
            let raw = xs.map { String(format: "%.2f", $0) }.joined(separator: ",")
            return String(format: "p50=%.2fms max=%.2fms raw=[%@]", p50, mx, raw)
        }
        print("R3_BENCH draft.dispatch: \(fmt(draftDispatchMs))")
        print("R3_BENCH draft.flushAsync: \(fmt(draftFlushMs))")
        print("R3_BENCH prefs.update: \(fmt(prefsUpdateMs))")
        print("R3_BENCH prefs.flushSync: \(fmt(prefsFlushMs))")
        print("R3_BENCH zero.stop: \(fmt(zeroStopMs))")
        print("R3_BENCH mainThread.worstGap: \(fmt(stallPerRunMs))")
    }
}
