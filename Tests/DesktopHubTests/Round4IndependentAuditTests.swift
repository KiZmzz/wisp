import AppKit
import Foundation
import XCTest
@testable import DesktopHub
import HubCore

@MainActor
final class Round4IndependentAuditTests: XCTestCase {
    private nonisolated func wait(_ semaphore: DispatchSemaphore) async -> DispatchTimeoutResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: semaphore.wait(timeout: .now() + .seconds(4)))
            }
        }
    }

    private nonisolated func waitBlocking(_ semaphore: DispatchSemaphore, seconds: Int = 3) -> DispatchTimeoutResult {
        semaphore.wait(timeout: .now() + .seconds(seconds))
    }

    /// Formal regression for P0-2 addendum:
    /// After `commitOnboarding` has written the new preferences (`en`, `58`) to disk,
    /// while draft cleanup is still blocked on the persistence queue (before memory applies
    /// `finalPreferences`), an interleaved `flushPreferences()` must NOT overwrite disk with
    /// the stale pre-commit snapshot (`zh-Hans`).
    func testExitDrainAfterCommitWriteBeforeDraftCleanupKeepsCommittedPreferences() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("wisp-r4-audit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let preferencesURL = OnboardingStorage.preferencesURL(in: directory)
        var initial = HubPreferences()
        initial.enabled = []
        initial.onboardingCompleted = true
        initial.language = "zh-Hans"
        initial.dockIconSize = 44
        try JSONEncoder().encode(initial).write(to: preferencesURL)

        let state = HubState(directory: directory)
        state.update { $0.dockIconSize = 58 }
        let commitStarted = DispatchSemaphore(value: 0)
        let letCommitWrite = DispatchSemaphore(value: 0)
        state.preferencesWriter = { bytes, url in
            commitStarted.signal()
            _ = letCommitWrite.wait(timeout: .now() + .seconds(4))
            try bytes.write(to: url, options: .atomic)
        }
        var chosen = state.preferences
        chosen.language = "en"
        let transaction = Task { try await state.commitOnboarding(chosen) }
        let commitEntered = await wait(commitStarted)
        XCTAssertEqual(commitEntered, .success)
        state.preferencesWriter = nil

        // Queue a controllable draft writer strictly between the preferences write and
        // `commitOnboarding`'s draft removal on the serial persistence queue.
        let draftStarted = DispatchSemaphore(value: 0)
        let allowCleanup = DispatchSemaphore(value: 0)
        state.draftWriter = { bytes, url in
            draftStarted.signal()
            _ = allowCleanup.wait(timeout: .now() + .seconds(4))
            try bytes.write(to: url, options: .atomic)
        }
        let draft = OnboardingRerunDraft(
            step: .permissions, enabled: [], language: "en",
            initialEnabled: [], initialLanguage: "zh-Hans"
        )
        let queuedWriter = Task { try? await state.flushRerunDraftNow(draft) }
        while !state.rerunDraftDirty { await Task.yield() }
        letCommitWrite.signal()
        // Keep the main actor here until the queued writer has entered on the serial queue,
        // proving `preferences.json` write has finished AND draft cleanup is blocked behind it.
        let draftEntered = waitBlocking(draftStarted)
        XCTAssertEqual(draftEntered, .success)

        // Yield so `commitOnboarding` advances past the preferences-write continuation into
        // its draft-cleanup suspension (still blocked behind `allowCleanup`).
        await Task.yield()
        XCTAssertTrue(state.isCommittingOnboarding, "Transaction must stay coordinated through draft cleanup until final state is applied")
        XCTAssertEqual(state.preferences.language, "zh-Hans", "New preferences have not yet been applied in memory")
        let beforeFlush = try JSONDecoder().decode(HubPreferences.self, from: Data(contentsOf: preferencesURL))
        XCTAssertEqual(beforeFlush.language, "en", "The new preferences have already been written to disk")
        XCTAssertEqual(beforeFlush.dockIconSize, 58)

        state.draftWriter = nil
        allowCleanup.signal()
        XCTAssertEqual(state.flushPreferences(), .saved)
        try await transaction.value
        await queuedWriter.value

        XCTAssertFalse(state.isCommittingOnboarding)
        XCTAssertEqual(state.preferences.language, "en")
        XCTAssertEqual(state.preferences.dockIconSize, 58)
        let reloaded = HubState(directory: directory)
        XCTAssertEqual(reloaded.preferences.language, "en")
        XCTAssertEqual(reloaded.preferences.dockIconSize, 58)
    }

    /// Exit-delegate integration test exercising `HubAppDelegate.quitFromMenu()` ->
    /// `Coordinator.quit()` -> `applicationShouldTerminate` -> `applicationWillTerminate`
    /// during the exact post-write / pre-draft-cleanup gap for BOTH Quit Anyway and Keep Waiting.
    func testExitDelegateShouldAndWillTerminateDuringDraftCleanupGapKeepsCommittedPreferences() async throws {
        // Case 1: User chooses "仍然退出" (Quit Anyway) during the post-write / pre-cleanup gap ->
        // `applicationShouldTerminate` returns `.terminateNow`, `applicationWillTerminate` drains
        // `flushPreferences()` and stops coordinator, and disk MUST retain `en` and `58`.
        do {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("wisp-r4-exit-now-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }

            let preferencesURL = OnboardingStorage.preferencesURL(in: directory)
            var initial = HubPreferences()
            initial.enabled = []
            initial.onboardingCompleted = true
            initial.language = "zh-Hans"
            initial.dockIconSize = 44
            try JSONEncoder().encode(initial).write(to: preferencesURL)

            let coordinator = HubCoordinator(directory: directory)
            coordinator.start(presentWindow: false)
            defer { coordinator.stop() }
            let state = coordinator.state
            state.update { $0.dockIconSize = 58 }

            let delegate = HubAppDelegate(coordinator: coordinator)
            _ = delegate.buildAppMenu()
            var alerts: [HubAppDelegate.QuitAlertKind] = []
            var shouldTerminateReplies: [NSApplication.TerminateReply] = []
            var willTerminateCount = 0
            coordinator.requestTermination = { [weak delegate] in
                guard let delegate else { return }
                let reply = delegate.applicationShouldTerminate(NSApp)
                shouldTerminateReplies.append(reply)
                if reply == .terminateNow {
                    delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
                    willTerminateCount += 1
                }
            }
            delegate.runQuitAlert = { kind in
                alerts.append(kind)
                return .alertSecondButtonReturn // "仍然退出" (Quit Anyway)
            }

            let commitStarted = DispatchSemaphore(value: 0)
            let letCommitWrite = DispatchSemaphore(value: 0)
            state.preferencesWriter = { bytes, url in
                commitStarted.signal()
                _ = letCommitWrite.wait(timeout: .now() + .seconds(4))
                try bytes.write(to: url, options: .atomic)
            }
            var chosen = state.preferences
            chosen.language = "en"
            let transaction = Task { try await state.commitOnboarding(chosen) }
            let commitEntered = await wait(commitStarted)
            XCTAssertEqual(commitEntered, .success)
            state.preferencesWriter = nil

            let draftStarted = DispatchSemaphore(value: 0)
            let allowCleanup = DispatchSemaphore(value: 0)
            state.draftWriter = { bytes, url in
                draftStarted.signal()
                _ = allowCleanup.wait(timeout: .now() + .seconds(4))
                try bytes.write(to: url, options: .atomic)
            }
            let draft = OnboardingRerunDraft(
                step: .permissions, enabled: [], language: "en",
                initialEnabled: [], initialLanguage: "zh-Hans"
            )
            let queuedWriter = Task { try? await state.flushRerunDraftNow(draft) }
            while !state.rerunDraftDirty { await Task.yield() }
            letCommitWrite.signal()
            XCTAssertEqual(waitBlocking(draftStarted), .success)
            await Task.yield()

            let beforeQuit = try JSONDecoder().decode(HubPreferences.self, from: Data(contentsOf: preferencesURL))
            XCTAssertEqual(beforeQuit.language, "en")
            XCTAssertEqual(beforeQuit.dockIconSize, 58)

            // Trigger menu quit during the exact gap -> Quit Anyway -> applicationWillTerminate runs flushPreferences()
            let item = try XCTUnwrap(delegate.quitMenuItem)
            let action = try XCTUnwrap(item.action)
            let target = try XCTUnwrap(item.target as? NSObject)
            target.perform(action, with: item)

            XCTAssertEqual(alerts, [.onboardingCommitting])
            XCTAssertEqual(shouldTerminateReplies, [.terminateNow])
            XCTAssertEqual(willTerminateCount, 1)

            state.draftWriter = nil
            allowCleanup.signal()
            try await transaction.value
            await queuedWriter.value

            XCTAssertEqual(state.preferences.language, "en")
            XCTAssertEqual(state.preferences.dockIconSize, 58)
            let reloaded = HubState(directory: directory)
            XCTAssertEqual(reloaded.preferences.language, "en")
            XCTAssertEqual(reloaded.preferences.dockIconSize, 58)
        }

        // Case 2: User chooses "继续等待" (Keep Waiting) during the gap -> cleanup finishes ->
        // second Quit from the same menu terminates cleanly and disk retains `en` and `58`.
        do {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("wisp-r4-exit-wait-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }

            let preferencesURL = OnboardingStorage.preferencesURL(in: directory)
            var initial = HubPreferences()
            initial.enabled = []
            initial.onboardingCompleted = true
            initial.language = "zh-Hans"
            initial.dockIconSize = 44
            try JSONEncoder().encode(initial).write(to: preferencesURL)

            let coordinator = HubCoordinator(directory: directory)
            coordinator.start(presentWindow: false)
            defer { coordinator.stop() }
            let state = coordinator.state
            state.update { $0.dockIconSize = 58 }

            let delegate = HubAppDelegate(coordinator: coordinator)
            _ = delegate.buildAppMenu()
            var alerts: [HubAppDelegate.QuitAlertKind] = []
            var shouldTerminateReplies: [NSApplication.TerminateReply] = []
            var willTerminateCount = 0
            coordinator.requestTermination = { [weak delegate] in
                guard let delegate else { return }
                let reply = delegate.applicationShouldTerminate(NSApp)
                shouldTerminateReplies.append(reply)
                if reply == .terminateNow {
                    delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
                    willTerminateCount += 1
                }
            }
            delegate.runQuitAlert = { kind in
                alerts.append(kind)
                return .alertFirstButtonReturn // "继续等待" (Keep Waiting)
            }

            let commitStarted = DispatchSemaphore(value: 0)
            let letCommitWrite = DispatchSemaphore(value: 0)
            state.preferencesWriter = { bytes, url in
                commitStarted.signal()
                _ = letCommitWrite.wait(timeout: .now() + .seconds(4))
                try bytes.write(to: url, options: .atomic)
            }
            var chosen = state.preferences
            chosen.language = "en"
            let transaction = Task { try await state.commitOnboarding(chosen) }
            let commitEntered = await wait(commitStarted)
            XCTAssertEqual(commitEntered, .success)
            state.preferencesWriter = nil

            let draftStarted = DispatchSemaphore(value: 0)
            let allowCleanup = DispatchSemaphore(value: 0)
            state.draftWriter = { bytes, url in
                draftStarted.signal()
                _ = allowCleanup.wait(timeout: .now() + .seconds(4))
                try bytes.write(to: url, options: .atomic)
            }
            let draft = OnboardingRerunDraft(
                step: .permissions, enabled: [], language: "en",
                initialEnabled: [], initialLanguage: "zh-Hans"
            )
            let queuedWriter = Task { try? await state.flushRerunDraftNow(draft) }
            while !state.rerunDraftDirty { await Task.yield() }
            letCommitWrite.signal()
            XCTAssertEqual(waitBlocking(draftStarted), .success)
            await Task.yield()

            let item = try XCTUnwrap(delegate.quitMenuItem)
            let action = try XCTUnwrap(item.action)
            let target = try XCTUnwrap(item.target as? NSObject)
            target.perform(action, with: item)

            XCTAssertEqual(alerts, [.onboardingCommitting])
            XCTAssertEqual(shouldTerminateReplies, [.terminateCancel])
            XCTAssertEqual(willTerminateCount, 0)

            state.draftWriter = nil
            allowCleanup.signal()
            try await transaction.value
            await queuedWriter.value

            // Second Quit from the same menu after commit finished -> clean exit without overwriting
            target.perform(action, with: item)
            XCTAssertEqual(shouldTerminateReplies, [.terminateCancel, .terminateNow])
            XCTAssertEqual(willTerminateCount, 1)
            XCTAssertEqual(alerts.count, 1)

            XCTAssertEqual(state.preferences.language, "en")
            XCTAssertEqual(state.preferences.dockIconSize, 58)
            let reloaded = HubState(directory: directory)
            XCTAssertEqual(reloaded.preferences.language, "en")
            XCTAssertEqual(reloaded.preferences.dockIconSize, 58)
        }
    }

    /// Verifies that a concurrent edit during the post-write / pre-draft-cleanup gap whose
    /// exit flush fails or times out retains dirty retry state, and retrying persists the
    /// merged `(en, 62)` result cleanly without reverting to `zh-Hans`.
    func testConcurrentEditDuringDraftCleanupGapFailureTimeoutAndRetryPreservesMergedResult() async throws {
        struct SimulatedFailure: LocalizedError { var errorDescription: String? { "disk busy" } }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("wisp-r4-gap-retry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let preferencesURL = OnboardingStorage.preferencesURL(in: directory)
        var initial = HubPreferences()
        initial.enabled = []
        initial.onboardingCompleted = true
        initial.language = "zh-Hans"
        initial.dockIconSize = 44
        try JSONEncoder().encode(initial).write(to: preferencesURL)

        let state = HubState(directory: directory)
        state.flushTimeout = .milliseconds(40)
        state.update { $0.dockIconSize = 58 }

        let commitStarted = DispatchSemaphore(value: 0)
        let letCommitWrite = DispatchSemaphore(value: 0)
        state.preferencesWriter = { bytes, url in
            commitStarted.signal()
            _ = letCommitWrite.wait(timeout: .now() + .seconds(4))
            try bytes.write(to: url, options: .atomic)
        }
        var chosen = state.preferences
        chosen.language = "en"
        let transaction = Task { try await state.commitOnboarding(chosen) }
        let commitEntered = await wait(commitStarted)
        XCTAssertEqual(commitEntered, .success)
        state.preferencesWriter = nil

        let draftStarted = DispatchSemaphore(value: 0)
        let allowCleanup = DispatchSemaphore(value: 0)
        state.draftWriter = { bytes, url in
            draftStarted.signal()
            _ = allowCleanup.wait(timeout: .now() + .seconds(4))
            try bytes.write(to: url, options: .atomic)
        }
        let draft = OnboardingRerunDraft(
            step: .permissions, enabled: [], language: "en",
            initialEnabled: [], initialLanguage: "zh-Hans"
        )
        let queuedWriter = Task { try? await state.flushRerunDraftNow(draft) }
        while !state.rerunDraftDirty { await Task.yield() }
        letCommitWrite.signal()
        XCTAssertEqual(waitBlocking(draftStarted), .success)
        await Task.yield()

        // Live edit during the cleanup gap -> first flush times out because persistence queue is blocked;
        // configure a failing writer beforehand so the timed-out item cannot succeed behind our back on unblock.
        state.preferencesWriter = { _, _ in throw SimulatedFailure() }
        state.update { $0.dockIconSize = 62 }
        XCTAssertEqual(state.flushPreferences(), .timedOut)
        XCTAssertTrue(state.preferencesDirty)
        XCTAssertNotNil(state.preferencesSaveError)

        // Unblock queue with failing writer still installed -> flush reports `.failed` and keeps retryable state
        state.draftWriter = nil
        state.flushTimeout = .milliseconds(1500)
        allowCleanup.signal()
        if case .failed = state.flushPreferences() {
            // Expected
        } else {
            XCTFail("Expected .failed when preferencesWriter throws during retry")
        }
        XCTAssertTrue(state.preferencesDirty)
        XCTAssertNotNil(state.preferencesSaveError)

        // Restore writer and retry -> merged (en, 62) persists cleanly
        state.preferencesWriter = nil
        XCTAssertEqual(state.flushPreferences(), .saved)
        try await transaction.value
        await queuedWriter.value

        XCTAssertFalse(state.preferencesDirty)
        XCTAssertEqual(state.preferences.language, "en")
        XCTAssertEqual(state.preferences.dockIconSize, 62)
        let reloaded = HubState(directory: directory)
        XCTAssertEqual(reloaded.preferences.language, "en")
        XCTAssertEqual(reloaded.preferences.dockIconSize, 62)
    }
}
