import AppKit
import Foundation
import XCTest
import HubCore
@testable import DesktopHub

@MainActor
final class Round3IndependentAuditTests: XCTestCase {
    private func makeState() throws -> HubState {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var preferences = HubPreferences()
        preferences.enabled = []
        preferences.onboardingCompleted = true
        preferences.dockIconSize = 44
        try JSONEncoder().encode(preferences).write(to: OnboardingStorage.preferencesURL(in: root))
        return HubState(directory: root)
    }

    private nonisolated func wait(_ semaphore: DispatchSemaphore) async -> DispatchTimeoutResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: semaphore.wait(timeout: .now() + .seconds(3)))
            }
        }
    }

    func testEditDuringRerunCommitPreservesNewLanguageAndLiveIconSize() async throws {
        let state = try makeState()
        defer { try? FileManager.default.removeItem(at: state.directory) }
        let started = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        state.preferencesWriter = { data, target in
            started.signal()
            _ = resume.wait(timeout: .now() + .seconds(3))
            try data.write(to: target, options: .atomic)
        }
        var chosen = state.preferences
        chosen.language = "en"
        let transaction = Task { try await state.commitOnboarding(chosen) }
        let began = await wait(started)
        XCTAssertEqual(began, .success)
        state.preferencesWriter = nil
        state.update { $0.dockIconSize = 62 }
        resume.signal()
        try await transaction.value
        XCTAssertEqual(state.preferences.dockIconSize, 62)
        XCTAssertEqual(state.preferences.language, "en")
        XCTAssertEqual(state.flushPreferences(), .saved)
        let reloaded = HubState(directory: state.directory)
        XCTAssertEqual(reloaded.preferences.dockIconSize, 62)
        XCTAssertEqual(reloaded.preferences.language, "en")
    }

    func testExitDrainDoesNotOverwriteCommitWithOldPreferences() async throws {
        let state = try makeState()
        defer { try? FileManager.default.removeItem(at: state.directory) }
        state.update { $0.dockIconSize = 58 }
        XCTAssertTrue(state.hasUnsavedCriticalChanges)
        let started = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        state.preferencesWriter = { data, target in
            started.signal()
            _ = resume.wait(timeout: .now() + .seconds(3))
            try data.write(to: target, options: .atomic)
        }
        var chosen = state.preferences
        chosen.language = "en"
        let transaction = Task { try await state.commitOnboarding(chosen) }
        let began = await wait(started)
        XCTAssertEqual(began, .success)
        state.preferencesWriter = nil
        resume.signal()
        _ = state.flushPreferences()
        try await transaction.value
        XCTAssertEqual(state.preferences.language, "en")
        let reloaded = HubState(directory: state.directory)
        XCTAssertEqual(reloaded.preferences.language, "en")
    }

    // MARK: - P1: Cancel Quit From App Menu Then Quit Again From Same Menu

    private func waitUntil(timeoutSeconds: Double = 2.0, _ predicate: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !predicate() && Date() < deadline {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
        return predicate()
    }

    /// Simulates AppKit's `NSApp.terminate(nil)` contract against `HubAppDelegate`:
    /// invokes `applicationShouldTerminate`, and on `.terminateNow` invokes `applicationWillTerminate`.
    private func wireAppKitTerminationHarness(
        delegate: HubAppDelegate,
        shouldTerminateCalls: @escaping () -> Void,
        didTerminate: @escaping () -> Void
    ) {
        delegate.coordinator.requestTermination = { [weak delegate] in
            guard let delegate else { return }
            shouldTerminateCalls()
            let reply = delegate.applicationShouldTerminate(NSApp)
            if reply == .terminateNow {
                delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
                didTerminate()
            }
        }
    }

    private func triggerAppMenuQuit(_ delegate: HubAppDelegate) throws {
        let item = try XCTUnwrap(delegate.quitMenuItem)
        let action = try XCTUnwrap(item.action)
        let target = try XCTUnwrap(item.target as? NSObject)
        target.perform(action, with: item)
    }

    func testCancelQuitDuringOnboardingCommitAllowsQuittingAgainFromSameMenuZeroAndWorkbenchPaths() async throws {
        for enableSwitcher in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("wisp-r4-p1-commit-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            var prefs = HubPreferences()
            prefs.enabled = enableSwitcher ? [.switcher] : []
            prefs.onboardingCompleted = true
            try JSONEncoder().encode(prefs).write(to: OnboardingStorage.preferencesURL(in: root))

            let coordinator = HubCoordinator(directory: root)
            coordinator.start(presentWindow: false)
            defer { coordinator.stop() }
            if enableSwitcher {
                XCTAssertTrue(coordinator.activatedServices.contains(.workbenches))
            } else {
                XCTAssertFalse(coordinator.activatedServices.contains(.workbenches))
            }

            let delegate = HubAppDelegate(coordinator: coordinator)
            _ = delegate.buildAppMenu()

            var shouldTerminateCount = 0
            var terminatedCount = 0
            var alerts: [HubAppDelegate.QuitAlertKind] = []
            wireAppKitTerminationHarness(
                delegate: delegate,
                shouldTerminateCalls: { shouldTerminateCount += 1 },
                didTerminate: { terminatedCount += 1 }
            )
            delegate.runQuitAlert = { kind in
                alerts.append(kind)
                // Choose "继续等待" (Keep Waiting)
                return .alertFirstButtonReturn
            }

            // Start re-run onboarding and block its commit write
            coordinator.startRerunOnboarding(presentWindow: false)
            let session = try XCTUnwrap(coordinator.onboardingSession)
            session.setLanguage("en")

            let commitStarted = DispatchSemaphore(value: 0)
            let commitResume = DispatchSemaphore(value: 0)
            coordinator.state.preferencesWriter = { data, target in
                commitStarted.signal()
                _ = commitResume.wait(timeout: .now() + .seconds(3))
                try data.write(to: target, options: .atomic)
            }

            let commitTask = Task { @MainActor in await session.finish() }
            let entered = await wait(commitStarted)
            XCTAssertEqual(entered, .success)
            XCTAssertTrue(session.committing)

            // First Quit from the app menu while commit is running -> chooses Keep Waiting
            try triggerAppMenuQuit(delegate)
            let firstAsked = await waitUntil { shouldTerminateCount == 1 }
            XCTAssertTrue(firstAsked, "First Quit must reach applicationShouldTerminate (switcher=\(enableSwitcher))")
            XCTAssertEqual(alerts, [.onboardingCommitting])
            XCTAssertEqual(terminatedCount, 0, "Choosing Keep Waiting must NOT terminate the app")

            // App remains responsive and finishes commit
            coordinator.state.preferencesWriter = nil
            commitResume.signal()
            let finished = await commitTask.value
            XCTAssertTrue(finished)
            XCTAssertFalse(session.committing)
            XCTAssertEqual(coordinator.state.preferences.language, "en")
            XCTAssertEqual(coordinator.workbenchQuitPrepCount, 0, "Keep Waiting while committing must not disturb workbenches prematurely")

            // Second Quit from the SAME menu -> must enter quit flow and terminate cleanly
            try triggerAppMenuQuit(delegate)
            let secondTerminated = await waitUntil { terminatedCount == 1 }
            XCTAssertTrue(secondTerminated, "Second Quit after Keep Waiting must terminate cleanly (switcher=\(enableSwitcher))")
            XCTAssertEqual(shouldTerminateCount, 2)
            XCTAssertEqual(alerts.count, 1, "Second Quit after commit finished must not re-show committing alert")
            XCTAssertEqual(coordinator.workbenchQuitPrepCount, enableSwitcher ? 1 : 0, "Workbench prep must run exactly once on the second Quit")

            let reloaded = HubState(directory: root)
            XCTAssertEqual(reloaded.preferences.language, "en")
        }
    }

    func testCancelQuitOnSaveFailureAndTimeoutAllowsQuittingAgainFromSameMenuZeroAndWorkbenchPaths() async throws {
        struct SimulatedWriteFailure: LocalizedError {
            var errorDescription: String? { "disk full simulated" }
        }

        for enableSwitcher in [false, true] {
            for simulateTimeout in [false, true] {
                let root = FileManager.default.temporaryDirectory.appendingPathComponent("wisp-r4-p1-save-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: root) }

                var prefs = HubPreferences()
                prefs.enabled = enableSwitcher ? [.switcher] : []
                prefs.onboardingCompleted = true
                prefs.dockIconSize = 44
                try JSONEncoder().encode(prefs).write(to: OnboardingStorage.preferencesURL(in: root))

                let coordinator = HubCoordinator(directory: root)
                coordinator.state.flushTimeout = .milliseconds(40)
                coordinator.start(presentWindow: false)
                defer { coordinator.stop() }

                let delegate = HubAppDelegate(coordinator: coordinator)
                _ = delegate.buildAppMenu()

                var shouldTerminateCount = 0
                var terminatedCount = 0
                var alerts: [HubAppDelegate.QuitAlertKind] = []
                wireAppKitTerminationHarness(
                    delegate: delegate,
                    shouldTerminateCalls: { shouldTerminateCount += 1 },
                    didTerminate: { terminatedCount += 1 }
                )
                delegate.runQuitAlert = { kind in
                    alerts.append(kind)
                    // Choose "取消退出" (Cancel Quit)
                    return .alertSecondButtonReturn
                }

                let unblockTimeout = DispatchSemaphore(value: 0)
                if simulateTimeout {
                    coordinator.state.preferencesWriter = { data, target in
                        _ = unblockTimeout.wait(timeout: .now() + .seconds(2))
                        try data.write(to: target, options: .atomic)
                    }
                } else {
                    coordinator.state.preferencesWriter = { _, _ in throw SimulatedWriteFailure() }
                }

                coordinator.state.update { $0.dockIconSize = 60 }
                XCTAssertTrue(coordinator.state.hasUnsavedCriticalChanges)

                // First Quit from app menu -> fails or times out -> user chooses Cancel Quit
                try triggerAppMenuQuit(delegate)
                let firstCancelled = await waitUntil { shouldTerminateCount == 1 }
                XCTAssertTrue(firstCancelled, "First Quit must reach applicationShouldTerminate")
                XCTAssertEqual(terminatedCount, 0, "Cancel Quit must keep app running")
                XCTAssertEqual(alerts.count, 1)

                // App remains usable: user edits another setting after restoring write capability
                coordinator.state.preferencesWriter = nil
                coordinator.state.flushTimeout = .milliseconds(1500)
                if simulateTimeout { unblockTimeout.signal() }
                coordinator.state.update { $0.dockIconSize = 66 }
                XCTAssertTrue(coordinator.state.hasUnsavedCriticalChanges)

                // Second Quit from the SAME menu -> must check/save pending edits and terminate
                try triggerAppMenuQuit(delegate)
                let secondTerminated = await waitUntil { terminatedCount == 1 }
                XCTAssertTrue(secondTerminated, "Second Quit after Cancel Quit must save and terminate (switcher=\(enableSwitcher), timeout=\(simulateTimeout))")
                XCTAssertEqual(shouldTerminateCount, 2)
                XCTAssertEqual(alerts.count, 1, "No duplicate failure alert once disk write succeeds")
                XCTAssertEqual(coordinator.workbenchQuitPrepCount, enableSwitcher ? 2 : 0)
                XCTAssertFalse(coordinator.state.hasUnsavedCriticalChanges)

                let reloaded = HubState(directory: root)
                XCTAssertEqual(reloaded.preferences.dockIconSize, 66)
            }
        }
    }

    func testFirstRunOnboardingCancelQuitAllowsQuittingAgainFromSameMenu() async throws {
        struct DraftWriteError: LocalizedError { var errorDescription: String? { "readonly draft volume" } }

        // 1. First-run draft save failure -> Cancel Quit -> restore writer -> Quit again saves draft and terminates
        let draftRoot = FileManager.default.temporaryDirectory.appendingPathComponent("wisp-r4-p1-first-draft-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: draftRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: draftRoot) }

        let draftCoord = HubCoordinator(directory: draftRoot)
        draftCoord.start(presentWindow: false)
        defer { draftCoord.stop() }
        XCTAssertTrue(draftCoord.isFirstRunOnboardingActive)

        let draftDelegate = HubAppDelegate(coordinator: draftCoord)
        _ = draftDelegate.buildAppMenu()
        var draftShouldTerminate = 0
        var draftTerminated = 0
        wireAppKitTerminationHarness(
            delegate: draftDelegate,
            shouldTerminateCalls: { draftShouldTerminate += 1 },
            didTerminate: { draftTerminated += 1 }
        )
        draftDelegate.runQuitAlert = { _ in .alertSecondButtonReturn } // Cancel Quit

        draftCoord.state.draftWriter = { _, _ in throw DraftWriteError() }
        let draftSession = try XCTUnwrap(draftCoord.onboardingSession)
        draftSession.setEnabled(.dock, true)
        XCTAssertTrue(draftCoord.state.hasUnsavedCriticalChanges)

        try triggerAppMenuQuit(draftDelegate)
        XCTAssertEqual(draftShouldTerminate, 1)
        XCTAssertEqual(draftTerminated, 0)

        draftCoord.state.draftWriter = nil
        draftSession.setLanguage("en")
        try triggerAppMenuQuit(draftDelegate)
        XCTAssertEqual(draftShouldTerminate, 2)
        XCTAssertEqual(draftTerminated, 1)
        let savedDraft = try XCTUnwrap(OnboardingStorage.loadDraft(in: draftRoot))
        XCTAssertEqual(savedDraft.language, "en")
        XCTAssertTrue(savedDraft.enabled.contains(.dock))

        // 2. First-run commit in progress -> Keep Waiting -> finishes -> Quit again terminates cleanly
        let commitRoot = FileManager.default.temporaryDirectory.appendingPathComponent("wisp-r4-p1-first-commit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: commitRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: commitRoot) }

        let commitCoord = HubCoordinator(directory: commitRoot)
        commitCoord.start(presentWindow: false)
        defer { commitCoord.stop() }

        let commitDelegate = HubAppDelegate(coordinator: commitCoord)
        _ = commitDelegate.buildAppMenu()
        var commitShouldTerminate = 0
        var commitTerminated = 0
        wireAppKitTerminationHarness(
            delegate: commitDelegate,
            shouldTerminateCalls: { commitShouldTerminate += 1 },
            didTerminate: { commitTerminated += 1 }
        )
        commitDelegate.runQuitAlert = { _ in .alertFirstButtonReturn } // Keep Waiting

        let session = try XCTUnwrap(commitCoord.onboardingSession)
        session.disableAll()
        session.setLanguage("en")
        let started = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        commitCoord.state.preferencesWriter = { data, target in
            started.signal()
            _ = resume.wait(timeout: .now() + .seconds(3))
            try data.write(to: target, options: .atomic)
        }
        let finishTask = Task { @MainActor in await session.finish() }
        let entered = await wait(started)
        XCTAssertEqual(entered, .success)

        try triggerAppMenuQuit(commitDelegate)
        XCTAssertEqual(commitShouldTerminate, 1)
        XCTAssertEqual(commitTerminated, 0)

        commitCoord.state.preferencesWriter = nil
        resume.signal()
        let ok = await finishTask.value
        XCTAssertTrue(ok)

        try triggerAppMenuQuit(commitDelegate)
        let exited = await waitUntil { commitTerminated == 1 }
        XCTAssertTrue(exited)
        XCTAssertEqual(commitShouldTerminate, 2)
        let reloaded = HubState(directory: commitRoot)
        XCTAssertTrue(reloaded.preferences.onboardingCompleted)
        XCTAssertEqual(reloaded.preferences.language, "en")
    }

    // MARK: - P0-1 & P0-2 Extended Ordering, Failure & Retry Coverage

    func testCoordinatorRerunCommitFailureAndRetryPreservesLiveConcurrentEdit() async throws {
        struct CommitFailure: LocalizedError { var errorDescription: String? { "transient commit failure" } }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wisp-r4-p01-retry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        var initial = HubPreferences()
        initial.enabled = []
        initial.onboardingCompleted = true
        initial.language = "zh-Hans"
        initial.dockIconSize = 44
        try JSONEncoder().encode(initial).write(to: OnboardingStorage.preferencesURL(in: root))

        let coordinator = HubCoordinator(directory: root)
        coordinator.start(presentWindow: false)
        defer { coordinator.stop() }
        coordinator.startRerunOnboarding(presentWindow: false)
        let session = try XCTUnwrap(coordinator.onboardingSession)
        session.setLanguage("en")

        // 1. Block & fail commit while user edits dockIconSize = 62 concurrently
        let started = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        coordinator.state.preferencesWriter = { _, _ in
            started.signal()
            _ = resume.wait(timeout: .now() + .seconds(3))
            throw CommitFailure()
        }

        let firstAttempt = Task { @MainActor in await session.finish() }
        let entered = await wait(started)
        XCTAssertEqual(entered, .success)

        coordinator.state.update { $0.dockIconSize = 62 }
        resume.signal()
        let firstOK = await firstAttempt.value
        XCTAssertFalse(firstOK)
        XCTAssertNotNil(session.saveError)
        XCTAssertEqual(coordinator.state.preferences.dockIconSize, 62, "Failed commit must preserve live concurrent edit")
        XCTAssertEqual(coordinator.state.preferences.language, "zh-Hans", "Failed commit must not apply uncommitted language")

        // 2. Restore writer and retry finish() -> both en and 62 persist to memory, live services, and disk
        coordinator.state.preferencesWriter = nil
        let retryOK = await session.finish()
        XCTAssertTrue(retryOK)
        XCTAssertEqual(coordinator.state.preferences.language, "en")
        XCTAssertEqual(coordinator.state.preferences.dockIconSize, 62)
        _ = coordinator.state.flushPreferences()

        let reloaded = HubState(directory: root)
        XCTAssertEqual(reloaded.preferences.language, "en")
        XCTAssertEqual(reloaded.preferences.dockIconSize, 62)
    }

    func testExitDrainInterleavingBothOrdersAndTimeoutRetryPreservesEnAnd58() async throws {
        // Order A: update(58) -> commit(en) blocked -> flushPreferences() times out without overwriting disk -> unblock & verify (en, 58)
        let stateA = try makeState()
        defer { try? FileManager.default.removeItem(at: stateA.directory) }
        stateA.flushTimeout = .milliseconds(40)
        stateA.update { $0.dockIconSize = 58 }

        let startedA = DispatchSemaphore(value: 0)
        let resumeA = DispatchSemaphore(value: 0)
        stateA.preferencesWriter = { data, target in
            startedA.signal()
            _ = resumeA.wait(timeout: .now() + .seconds(3))
            try data.write(to: target, options: .atomic)
        }
        var chosenA = stateA.preferences
        chosenA.language = "en"
        let txA = Task { try await stateA.commitOnboarding(chosenA) }
        let beganA = await wait(startedA)
        XCTAssertEqual(beganA, .success)

        // Interleaved flush while commit is still blocked must time out and NOT overwrite with zh-Hans
        XCTAssertEqual(stateA.flushPreferences(), .timedOut)
        XCTAssertTrue(stateA.hasUnsavedCriticalChanges)

        stateA.preferencesWriter = nil
        stateA.flushTimeout = .milliseconds(1500)
        resumeA.signal()
        try await txA.value
        _ = stateA.flushPreferences()

        let reloadedA = HubState(directory: stateA.directory)
        XCTAssertEqual(reloadedA.preferences.language, "en")
        XCTAssertEqual(reloadedA.preferences.dockIconSize, 58)

        // Order B: commit(en) blocked -> concurrent update(62) -> resume + interleaved flushPreferences() BEFORE commit resumes on MainActor
        let stateB = try makeState()
        defer { try? FileManager.default.removeItem(at: stateB.directory) }
        let startedB = DispatchSemaphore(value: 0)
        let resumeB = DispatchSemaphore(value: 0)
        stateB.preferencesWriter = { data, target in
            startedB.signal()
            _ = resumeB.wait(timeout: .now() + .seconds(3))
            try data.write(to: target, options: .atomic)
        }
        var chosenB = stateB.preferences
        chosenB.language = "en"
        let txB = Task { try await stateB.commitOnboarding(chosenB) }
        let beganB = await wait(startedB)
        XCTAssertEqual(beganB, .success)

        stateB.preferencesWriter = nil
        stateB.update { $0.dockIconSize = 62 }
        resumeB.signal()
        XCTAssertEqual(stateB.flushPreferences(), .saved)
        try await txB.value

        XCTAssertEqual(stateB.preferences.language, "en")
        XCTAssertEqual(stateB.preferences.dockIconSize, 62)
        let reloadedB = HubState(directory: stateB.directory)
        XCTAssertEqual(reloadedB.preferences.language, "en")
        XCTAssertEqual(reloadedB.preferences.dockIconSize, 62)
    }
}
