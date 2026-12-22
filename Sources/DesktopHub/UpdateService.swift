import AppKit
import Combine
import Foundation
import HubCore
import OSLog
import Sparkle

/// Current observable state of Wisp's online update subsystem.
enum UpdatePhase: Equatable {
    case developmentPreview
    case idle
    case checking(userInitiated: Bool)
    case upToDate(checkedAt: Date)
    case available(UpdateReleaseInfo)
    case downloading(release: UpdateReleaseInfo, receivedBytes: UInt64, expectedBytes: UInt64)
    case extracting(release: UpdateReleaseInfo, progress: Double)
    case readyToInstall(release: UpdateReleaseInfo)
    case scheduledOnQuit(release: UpdateReleaseInfo)
    case installing(release: UpdateReleaseInfo)
    case failed(category: UpdateErrorCategory, detail: String?)

    var isBusy: Bool {
        switch self {
        case .checking, .downloading, .extracting, .installing:
            return true
        default:
            return false
        }
    }

    var activeRelease: UpdateReleaseInfo? {
        switch self {
        case .available(let r),
             .downloading(let r, _, _),
             .extracting(let r, _),
             .readyToInstall(let r),
             .scheduledOnQuit(let r),
             .installing(let r):
            return r
        default:
            return nil
        }
    }
}

/// User response to an injected test failure alert seam (production uses non-blocking UI).
enum UpdateFailureAlertAction: Equatable {
    case cancel
    case retry
    case openGitHub
}

/// User response to an injected test blocked-install seam (production uses non-blocking inline notice).
enum UpdateBlockedInstallAction: Equatable {
    case deferUntilQuit
    case later
}

/// Abstraction over Sparkle 2 (`SPUUpdater` + `SPUUserDriver`) so every update path,
/// timeout, stall, HTTP status error, signature failure, cancellation, and install-deferral
/// is deterministically unit-testable without real network traffic.
@MainActor
protocol UpdateBackend: AnyObject {
    var delegate: UpdateBackendDelegate? { get set }
    func start(channel: UpdateChannelConfiguration) throws
    func checkForUpdates(userInitiated: Bool)
    func cancelActiveOperation()
    func chooseInstallAction(_ choice: UpdateUserDecision)
    func chooseReadyToInstallAction(_ choice: UpdateReadyDecision)
    func retryTerminationForInstall()
    func invalidate()

    /// Optional live-reply availability queries (default `true` for simple test mocks;
    /// `SparkleUpdateBackend` inspects actual closure state so nil replies are never silently ignored).
    var hasAvailableInstallAction: Bool { get }
    var hasAvailableReadyAction: Bool { get }
    var hasAvailableRetryTermination: Bool { get }
}

extension UpdateBackend {
    var hasAvailableInstallAction: Bool { true }
    var hasAvailableReadyAction: Bool { true }
    var hasAvailableRetryTermination: Bool { true }
}

enum UpdateUserDecision: Equatable {
    case install
    case dismiss
    case skip
}

enum UpdateReadyDecision: Equatable {
    case installNow
    case installOnQuit
    case cancelStaged
}

@MainActor
protocol UpdateBackendDelegate: AnyObject {
    func backendDidStartCheck(userInitiated: Bool)
    func backendDidFindUpdate(_ release: UpdateReleaseInfo, alreadyDownloaded: Bool, alreadyInstalling: Bool, userInitiated: Bool)
    func backendDidReceiveReleaseNotes(_ notes: String)
    func backendDidFindNoUpdate(incompatibleCategory: UpdateErrorCategory?, userInitiated: Bool)
    func backendDidStartDownload(expectedBytes: UInt64)
    func backendDidReceiveDownloadExpectedLength(_ expectedBytes: UInt64)
    func backendDidReceiveDownloadBytes(_ delta: UInt64)
    func backendDidStartExtracting()
    func backendDidReceiveExtractionProgress(_ progress: Double)
    func backendDidBecomeReadyToInstall()
    func backendDidBeginInstalling(applicationTerminated: Bool)
    func backendDidFail(_ category: UpdateErrorCategory, detail: String?, userInitiated: Bool)
    func backendDidDismiss()
    func backendCanCheckForUpdates() -> Bool
    func backendAutoCheckEnabled() -> Bool
}

// MARK: - Per-Session Delegate Proxy (P0-2 Session Isolation)

/// Isolates every update check session behind its own lightweight delegate proxy carrying
/// an immutable `sessionID`. Once a session is cancelled, timed out, superseded, or stopped,
/// its proxy is invalidated so no late Sparkle or async callback can ever mutate or dismiss
/// a newer update session.
@MainActor
private final class UpdateSessionDelegateProxy: UpdateBackendDelegate {
    let sessionID: UInt64
    private weak var owner: UpdateService?
    var invalidated = false

    init(sessionID: UInt64, owner: UpdateService) {
        self.sessionID = sessionID
        self.owner = owner
    }

    private var isActive: Bool {
        guard !invalidated, let owner else { return false }
        return owner.isActiveSession(sessionID)
    }

    func backendDidStartCheck(userInitiated: Bool) {
        guard isActive else { return }
        owner?.handleSessionDidStartCheck(sessionID: sessionID, userInitiated: userInitiated)
    }

    func backendDidFindUpdate(_ release: UpdateReleaseInfo, alreadyDownloaded: Bool, alreadyInstalling: Bool, userInitiated: Bool) {
        guard isActive else {
            owner?.handleStaleSessionFoundUpdate(sessionID: sessionID)
            return
        }
        owner?.handleSessionDidFindUpdate(
            sessionID: sessionID,
            release: release,
            alreadyDownloaded: alreadyDownloaded,
            alreadyInstalling: alreadyInstalling,
            userInitiated: userInitiated
        )
    }

    func backendDidReceiveReleaseNotes(_ notes: String) {
        guard isActive else { return }
        owner?.handleSessionDidReceiveReleaseNotes(sessionID: sessionID, notes: notes)
    }

    func backendDidFindNoUpdate(incompatibleCategory: UpdateErrorCategory?, userInitiated: Bool) {
        guard isActive else { return }
        owner?.handleSessionDidFindNoUpdate(sessionID: sessionID, incompatibleCategory: incompatibleCategory, userInitiated: userInitiated)
    }

    func backendDidStartDownload(expectedBytes: UInt64) {
        guard isActive else { return }
        owner?.handleSessionDidStartDownload(sessionID: sessionID, expectedBytes: expectedBytes)
    }

    func backendDidReceiveDownloadExpectedLength(_ expectedBytes: UInt64) {
        guard isActive else { return }
        owner?.handleSessionDidReceiveDownloadExpectedLength(sessionID: sessionID, expectedBytes: expectedBytes)
    }

    func backendDidReceiveDownloadBytes(_ delta: UInt64) {
        guard isActive else { return }
        owner?.handleSessionDidReceiveDownloadBytes(sessionID: sessionID, delta: delta)
    }

    func backendDidStartExtracting() {
        guard isActive else { return }
        owner?.handleSessionDidStartExtracting(sessionID: sessionID)
    }

    func backendDidReceiveExtractionProgress(_ progress: Double) {
        guard isActive else { return }
        owner?.handleSessionDidReceiveExtractionProgress(sessionID: sessionID, progress: progress)
    }

    func backendDidBecomeReadyToInstall() {
        guard isActive else {
            owner?.handleStaleSessionReadyToInstall(sessionID: sessionID)
            return
        }
        owner?.handleSessionDidBecomeReadyToInstall(sessionID: sessionID)
    }

    func backendDidBeginInstalling(applicationTerminated: Bool) {
        guard isActive else { return }
        owner?.handleSessionDidBeginInstalling(sessionID: sessionID, applicationTerminated: applicationTerminated)
    }

    func backendDidFail(_ category: UpdateErrorCategory, detail: String?, userInitiated: Bool) {
        guard isActive else { return }
        owner?.handleSessionDidFail(sessionID: sessionID, category: category, detail: detail, userInitiated: userInitiated)
    }

    func backendDidDismiss() {
        guard isActive else { return }
        owner?.handleSessionDidDismiss(sessionID: sessionID)
    }

    func backendCanCheckForUpdates() -> Bool {
        owner?.canPerformUpdateCheckNow() ?? false
    }

    func backendAutoCheckEnabled() -> Bool {
        owner?.autoCheckEnabled ?? false
    }
}

// MARK: - Production Sparkle 2 Backend

/// Minimal internal abstraction over `SPUUpdater` so production runs directly on Sparkle 2.11.0
/// while unit tests can inject a deterministic controller exercising the exact `SparkleUpdateBackend`
/// queuing, cancellation, and driver-teardown paths without touching the network.
protocol SparkleUpdaterControlling: AnyObject {
    var sessionInProgress: Bool { get }
    var automaticallyChecksForUpdates: Bool { get set }
    var automaticallyDownloadsUpdates: Bool { get set }
    var sendsSystemProfile: Bool { get set }
    func start() throws
    func checkForUpdates()
    func checkForUpdatesInBackground()
}

extension SPUUpdater: SparkleUpdaterControlling {}

/// Bridges Sparkle 2.11.0 (`SPUUpdater` + custom `SPUUserDriver` + `SPUUpdaterDelegate`) into
/// `UpdateService` without ever running Sparkle's default UI or polling timers.
///
/// Session & lifecycle guarantees aligned with Sparkle 2.11.0 source (`SPUUpdater.m`,
/// `SPUUIBasedUpdateDriver.m`, `SPUScheduledUpdateDriver.m`):
/// - Owns one `ActiveDriverContext` per active Sparkle driver cycle, strongly retaining its
///   `UpdateSessionDelegateProxy` until `didFinishUpdateCycleFor` or `invalidate()`. Because
///   `UpdateSessionDelegateProxy` holds only `weak var owner: UpdateService?`, there is zero
///   retain cycle and an old driver's proxy stays bound to its own invalidated session until
///   teardown completes — NEVER falling back to a newer session's `delegate` (Round 3 P0-1).
/// - All cycle/progress/reply callbacks route strictly through the active driver context and
///   never fall back to `self.delegate`; orphaned or cancelled callbacks unwind Sparkle replies
///   safely without touching any newer session's phase, timeouts, or reply closures.
/// - Queues an immediate retry (`pendingCheck`) if Sparkle's prior cancelled driver is still
///   unwinding (`updater.sessionInProgress == true` or `activeDriver != nil`), launching it
///   automatically once `didFinishUpdateCycleFor` completes.
/// - Routes background `SUNoUpdateError` (1001) from `didFinishUpdateCycleFor` to
///   `backendDidFindNoUpdate` (since `SPUScheduledUpdateDriver` skips `showUpdateNotFoundWithError`).
/// - Clears every reply closure immediately upon single invocation so no Sparkle reply is ever
///   invoked twice.
@MainActor
final class SparkleUpdateBackend: NSObject, UpdateBackend, SPUUserDriver, SPUUpdaterDelegate {
    private final class ActiveDriverContext {
        let sessionDelegate: UpdateBackendDelegate
        let userInitiated: Bool
        var checkCancellation: (() -> Void)?
        var downloadCancellation: (() -> Void)?
        var updateChoiceReply: ((SPUUserUpdateChoice) -> Void)?
        var readyReply: ((SPUUserUpdateChoice) -> Void)?
        var retryTerminateBlock: (() -> Void)?
        var currentRelease: UpdateReleaseInfo?
        var reportedTerminalOutcome = false
        var cancelled = false

        init(sessionDelegate: UpdateBackendDelegate, userInitiated: Bool) {
            self.sessionDelegate = sessionDelegate
            self.userInitiated = userInitiated
        }

        func clearClosures() {
            checkCancellation = nil
            downloadCancellation = nil
            updateChoiceReply = nil
            readyReply = nil
            retryTerminateBlock = nil
        }
    }

    private struct PendingQueuedCheck {
        let userInitiated: Bool
        weak var sessionDelegate: UpdateBackendDelegate?
    }

    weak var delegate: UpdateBackendDelegate?

    /// Context owning the currently running Sparkle driver cycle (strongly retains its session
    /// proxy until `didFinishUpdateCycleFor` / `invalidate()`, preventing weak-release fallback).
    private var activeDriver: ActiveDriverContext?
    /// Queued check waiting for Sparkle's previous cancelled driver to finish async teardown.
    private var pendingCheck: PendingQueuedCheck?

    private var updater: SparkleUpdaterControlling?
    private var channelConfig: UpdateChannelConfiguration?
    private let hostBundle: Bundle
    private let updaterFactory: ((Bundle, SPUUserDriver, SPUUpdaterDelegate) -> SparkleUpdaterControlling)?
    private let logger = Logger(subsystem: "dev.local.DesktopHub", category: "Updater")

    /// Read-only lifecycle visibility for deterministic regression verification.
    var hasActiveDriverContext: Bool { activeDriver != nil }
    var hasPendingQueuedCheck: Bool { pendingCheck != nil }

    /// Returns the active driver context ONLY when it belongs to the current live `delegate`
    /// and has not been cancelled. Never falls back to `self.delegate` for orphaned callbacks.
    private var currentSessionDriver: ActiveDriverContext? {
        guard let ctx = activeDriver, !ctx.cancelled, ctx.sessionDelegate === delegate else {
            return nil
        }
        return ctx
    }

    var hasAvailableInstallAction: Bool { currentSessionDriver?.updateChoiceReply != nil }
    var hasAvailableReadyAction: Bool { currentSessionDriver?.readyReply != nil }
    var hasAvailableRetryTermination: Bool { currentSessionDriver?.retryTerminateBlock != nil }

    init(
        hostBundle: Bundle = .main,
        updaterFactory: ((Bundle, SPUUserDriver, SPUUpdaterDelegate) -> SparkleUpdaterControlling)? = nil
    ) {
        self.hostBundle = hostBundle
        self.updaterFactory = updaterFactory
        super.init()
    }

    func start(channel: UpdateChannelConfiguration) throws {
        self.channelConfig = channel
        guard updater == nil else { return }
        let instance: SparkleUpdaterControlling
        if let updaterFactory {
            instance = updaterFactory(hostBundle, self, self)
        } else {
            instance = SPUUpdater(
                hostBundle: hostBundle,
                applicationBundle: hostBundle,
                userDriver: self,
                delegate: self
            )
        }
        // Wisp manages its own single daily schedule and never sends telemetry or forces downloads.
        instance.automaticallyChecksForUpdates = false
        instance.automaticallyDownloadsUpdates = false
        instance.sendsSystemProfile = false
        try instance.start()
        updater = instance
    }

    func checkForUpdates(userInitiated: Bool) {
        guard let updater else {
            delegate?.backendDidFail(.channelUnavailable, detail: "Sparkle updater not started", userInitiated: userInitiated)
            return
        }
        // If Sparkle is still tearing down a previously cancelled driver asynchronously,
        // queue this check so it begins immediately once `didFinishUpdateCycleFor` completes
        // rather than being dropped by Sparkle's `if (_sessionInProgress) return;` guard.
        if updater.sessionInProgress || activeDriver != nil {
            pendingCheck = PendingQueuedCheck(userInitiated: userInitiated, sessionDelegate: delegate)
            return
        }
        startSparkleCheck(updater: updater, userInitiated: userInitiated, sessionDelegate: delegate)
    }

    private func startSparkleCheck(
        updater: SparkleUpdaterControlling,
        userInitiated: Bool,
        sessionDelegate: UpdateBackendDelegate?
    ) {
        pendingCheck = nil
        guard let sessionDelegate else { return }
        activeDriver = ActiveDriverContext(sessionDelegate: sessionDelegate, userInitiated: userInitiated)
        if userInitiated {
            updater.checkForUpdates()
        } else {
            updater.checkForUpdatesInBackground()
        }
    }

    func cancelActiveOperation() {
        pendingCheck = nil
        guard let ctx = activeDriver else { return }
        ctx.cancelled = true
        let downloadCancel = ctx.downloadCancellation
        let checkCancel = ctx.checkCancellation
        let choiceReply = ctx.updateChoiceReply
        ctx.downloadCancellation = nil
        ctx.checkCancellation = nil
        ctx.updateChoiceReply = nil
        downloadCancel?()
        checkCancel?()
        choiceReply?(.dismiss)
    }

    func chooseInstallAction(_ choice: UpdateUserDecision) {
        guard let ctx = currentSessionDriver, let reply = ctx.updateChoiceReply else { return }
        ctx.updateChoiceReply = nil
        switch choice {
        case .install: reply(.install)
        case .dismiss: reply(.dismiss)
        case .skip: reply(.skip)
        }
    }

    func chooseReadyToInstallAction(_ choice: UpdateReadyDecision) {
        guard let ctx = currentSessionDriver, let reply = ctx.readyReply else { return }
        ctx.readyReply = nil
        switch choice {
        case .installNow:
            reply(.install)
        case .installOnQuit:
            // Per Sparkle 2 `SPUUserDriver.h`: replying `.dismiss` to `showReadyToInstallAndRelaunch`
            // keeps the staged update and installs it automatically when the app terminates.
            reply(.dismiss)
        case .cancelStaged:
            // Per Sparkle 2 `SPUUserDriver.h`: replying `.skip` to `showReadyToInstallAndRelaunch`
            // cancels the staged installation without skipping this version in future checks.
            reply(.skip)
        }
    }

    func retryTerminationForInstall() {
        guard let ctx = currentSessionDriver else { return }
        ctx.retryTerminateBlock?()
    }

    func invalidate() {
        pendingCheck = nil
        cancelActiveOperation()
        if let ctx = activeDriver {
            let reply = ctx.readyReply
            ctx.clearClosures()
            activeDriver = nil
            reply?(.skip)
        }
    }

    /// Clean internal test hooks for binding/completing driver cycles deterministically without network I/O.
    func bindActiveDriverSessionForTesting(userInitiated: Bool = true) {
        guard let delegate else { return }
        activeDriver = ActiveDriverContext(sessionDelegate: delegate, userInitiated: userInitiated)
    }

    func queuePendingCheckForTesting(userInitiated: Bool = true) {
        pendingCheck = PendingQueuedCheck(userInitiated: userInitiated, sessionDelegate: delegate)
    }

    func finishUpdateCycleForTesting(updateCheck: SPUUpdateCheck = .updates, error: (any Error)? = nil) {
        handleDidFinishUpdateCycle(updateCheck: updateCheck, error: error)
    }

    // MARK: SPUUpdaterDelegate

    func feedURLString(for updater: SPUUpdater) -> String? {
        channelConfig?.feedURL?.absoluteString
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        let target = activeDriver?.sessionDelegate ?? delegate
        guard target?.backendCanCheckForUpdates() == true else {
            throw NSError(
                domain: UpdateErrorClassifier.sparkleErrorDomain,
                code: Int(SUError.invalidUpdaterError.rawValue),
                userInfo: [NSLocalizedDescriptionKey: "Update channel is unavailable or onboarding is incomplete."]
            )
        }
    }

    func updaterShouldPromptForPermissionToCheck(forUpdates updater: SPUUpdater) -> Bool {
        false
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        handleDidFinishUpdateCycle(updateCheck: updateCheck, error: error)
    }

    private func handleDidFinishUpdateCycle(updateCheck: SPUUpdateCheck, error: (any Error)?) {
        let finished = activeDriver
        activeDriver = nil
        finished?.clearClosures()

        if let finished, !finished.cancelled, !finished.reportedTerminalOutcome, finished.sessionDelegate === delegate {
            let wasUserInitiated = (updateCheck == .updates) || finished.userInitiated
            if let error {
                let nsError = error as NSError
                if nsError.domain == UpdateErrorClassifier.sparkleErrorDomain && nsError.code == 1001 {
                    // Per `SPUScheduledUpdateDriver.m`: background checks with no update DO NOT invoke
                    // `showUpdateNotFoundWithError`. Deliver completion here so background checks finish
                    // cleanly without waiting for the 15-second timeout!
                    if !wasUserInitiated {
                        let incompatible = UpdateErrorClassifier.classifyNoUpdateError(nsError)
                        finished.sessionDelegate.backendDidFindNoUpdate(incompatibleCategory: incompatible, userInitiated: false)
                    }
                } else if !wasUserInitiated {
                    // Background errors skip `SPUUserDriver.showUpdaterError`, so route silently here.
                    let category = UpdateErrorClassifier.classify(nsError)
                    finished.sessionDelegate.backendDidFail(category, detail: nsError.localizedDescription, userInitiated: false)
                }
            } else if !wasUserInitiated {
                // Background cycle completed cleanly without showing an update.
                finished.sessionDelegate.backendDidFindNoUpdate(incompatibleCategory: nil, userInitiated: false)
            }
        }

        // If a newer check was queued while the previous cancelled driver was still unwinding,
        // kick it off on the next main-queue turn once Sparkle clears `sessionInProgress`.
        if let queued = pendingCheck {
            pendingCheck = nil
            DispatchQueue.main.async { [weak self] in
                guard let self, let updater = self.updater else { return }
                guard let target = queued.sessionDelegate, target === self.delegate else { return }
                guard self.activeDriver == nil, !updater.sessionInProgress else { return }
                self.startSparkleCheck(updater: updater, userInitiated: queued.userInitiated, sessionDelegate: target)
            }
        }
    }

    // MARK: SPUUserDriver

    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        let allowAuto = (activeDriver?.sessionDelegate ?? delegate)?.backendAutoCheckEnabled() ?? false
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: allowAuto, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        guard let ctx = currentSessionDriver else {
            // Stale/cancelled/orphaned driver callback: abort immediately without touching `delegate`.
            cancellation()
            return
        }
        ctx.checkCancellation = cancellation
        ctx.sessionDelegate.backendDidStartCheck(userInitiated: true)
    }

    func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        let notes = UpdateReleaseInfo.cleanReleaseNotes(from: appcastItem.itemDescription)
        let release = UpdateReleaseInfo(
            shortVersion: appcastItem.displayVersionString,
            buildVersion: appcastItem.versionString,
            contentLength: appcastItem.contentLength,
            releaseNotes: notes,
            publishedAt: appcastItem.date,
            isCritical: appcastItem.isCriticalUpdate,
            isInformationalOnly: appcastItem.isInformationOnlyUpdate
        )
        handleShowUpdateFound(
            release: release,
            alreadyDownloaded: state.stage == .downloaded,
            alreadyInstalling: state.stage == .installing,
            userInitiated: state.userInitiated,
            reply: reply
        )
    }

    func handleShowUpdateFound(
        release: UpdateReleaseInfo,
        alreadyDownloaded: Bool,
        alreadyInstalling: Bool,
        userInitiated: Bool,
        reply: @escaping (SPUUserUpdateChoice) -> Void
    ) {
        activeDriver?.checkCancellation = nil
        // If this Sparkle driver belongs to a cancelled, orphaned, or superseded session, unwind
        // Sparkle cleanly without touching the active session's state or reply closures.
        guard let ctx = currentSessionDriver else {
            reply(.dismiss)
            return
        }
        ctx.currentRelease = release
        ctx.updateChoiceReply = reply
        ctx.sessionDelegate.backendDidFindUpdate(
            release,
            alreadyDownloaded: alreadyDownloaded,
            alreadyInstalling: alreadyInstalling,
            userInitiated: userInitiated
        )
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {
        guard let ctx = currentSessionDriver else { return }
        if let raw = String(data: downloadData.data, encoding: .utf8) {
            let cleaned = UpdateReleaseInfo.cleanReleaseNotes(from: raw)
            if !cleaned.isEmpty {
                ctx.sessionDelegate.backendDidReceiveReleaseNotes(cleaned)
            }
        }
    }

    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {
        logger.debug("Release notes download failed (non-fatal): \(error.localizedDescription, privacy: .public)")
    }

    func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        let ctx = activeDriver
        let shouldDeliver = (ctx != nil && !ctx!.cancelled && ctx!.sessionDelegate === delegate)
        ctx?.checkCancellation = nil
        ctx?.reportedTerminalOutcome = true
        let nsError = error as NSError
        let incompatible = UpdateErrorClassifier.classifyNoUpdateError(nsError)
        let initiated = ctx?.userInitiated ?? false
        acknowledgement()
        if shouldDeliver, let ctx {
            ctx.sessionDelegate.backendDidFindNoUpdate(incompatibleCategory: incompatible, userInitiated: initiated)
        }
    }

    func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        let ctx = activeDriver
        let shouldDeliver = (ctx != nil && !ctx!.cancelled && ctx!.sessionDelegate === delegate)
        ctx?.checkCancellation = nil
        ctx?.downloadCancellation = nil
        ctx?.reportedTerminalOutcome = true
        let nsError = error as NSError
        let category = UpdateErrorClassifier.classify(nsError)
        let initiated = ctx?.userInitiated ?? false
        acknowledgement()
        if shouldDeliver, let ctx {
            ctx.sessionDelegate.backendDidFail(category, detail: nsError.localizedDescription, userInitiated: initiated)
        }
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        guard let ctx = currentSessionDriver else {
            cancellation()
            return
        }
        ctx.downloadCancellation = cancellation
        ctx.sessionDelegate.backendDidStartDownload(expectedBytes: ctx.currentRelease?.contentLength ?? 0)
    }

    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        guard let ctx = currentSessionDriver else { return }
        // Guard against NSURLResponseUnknownLength (Int64.max / UInt64.max).
        let safeLength = expectedContentLength >= UInt64(Int64.max) ? 0 : expectedContentLength
        ctx.sessionDelegate.backendDidReceiveDownloadExpectedLength(safeLength)
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        guard let ctx = currentSessionDriver else { return }
        ctx.sessionDelegate.backendDidReceiveDownloadBytes(length)
    }

    func showDownloadDidStartExtractingUpdate() {
        guard let ctx = currentSessionDriver else { return }
        ctx.downloadCancellation = nil
        ctx.sessionDelegate.backendDidStartExtracting()
    }

    func showExtractionReceivedProgress(_ progress: Double) {
        guard let ctx = currentSessionDriver else { return }
        ctx.sessionDelegate.backendDidReceiveExtractionProgress(max(0, min(1, progress)))
    }

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        activeDriver?.downloadCancellation = nil
        guard let ctx = currentSessionDriver else {
            reply(.skip)
            return
        }
        ctx.readyReply = reply
        ctx.sessionDelegate.backendDidBecomeReadyToInstall()
    }

    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {
        guard let ctx = currentSessionDriver else { return }
        ctx.retryTerminateBlock = applicationTerminated ? nil : retryTerminatingApplication
        ctx.sessionDelegate.backendDidBeginInstalling(applicationTerminated: applicationTerminated)
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        activeDriver?.retryTerminateBlock = nil
        acknowledgement()
    }

    func dismissUpdateInstallation() {
        // Never fall back to `self.delegate` when `activeDriver == nil` or belongs to an older
        // superseded/cancelled session; only clear this driver's own closures and notify its own
        // live session proxy if still active.
        guard let ctx = activeDriver else { return }
        ctx.clearClosures()
        if !ctx.cancelled, ctx.sessionDelegate === delegate {
            ctx.sessionDelegate.backendDidDismiss()
        }
    }

    func showUpdateInFocus() {
        // Handled by `UpdateService` non-blocking window presentation.
    }
}

// MARK: - UpdateService Coordinator

/// Fault-isolated, non-blocking macOS online update coordinator for Wisp.
///
/// Design invariants:
/// - Never performs network requests while onboarding is incomplete or the update channel is closed.
/// - Tracks last automatic check *attempt* independently from last *successful* check so failed
///   background checks strictly honor the once-per-24h cap and never retry every 30s (P0-1).
/// - Isolates every session behind a dedicated per-session delegate proxy (`sessionID`) so late
///   callbacks from cancelled, timed-out, or superseded sessions can never pollute a newer check (P0-2).
/// - Tracks exact Sparkle 2.11.0 reply ownership (`updateChoice(stage:)` vs `readyToInstall` vs
///   `retryTermination`) so resumed downloads and staged installs always invoke the exact matching
///   reply once and never silently pretend to install with a nil reply (P1-1).
/// - Zero `NSAlert.runModal()` calls: all errors, blocker warnings, and browser-open copy-link
///   fallbacks present inside the single non-blocking update window so every other Wisp module
///   remains 100% interactive at all times (P1-2).
@MainActor
final class UpdateService: ObservableObject {
    private enum FoundUpdateStage: Equatable {
        case notDownloaded
        case downloaded
        case installing
    }

    private enum PendingReplyKind: Equatable {
        case none
        case updateChoice(FoundUpdateStage)
        case readyToInstall
        case retryTermination
    }

    @Published private(set) var phase: UpdatePhase
    @Published private(set) var lastCheckedAt: Date?
    @Published private(set) var lastAutoAttemptAt: Date?
    @Published private(set) var lastKnownReleaseNotes: String?
    @Published private(set) var initializationError: String?
    @Published private(set) var activeBlockersNotice: String?
    @Published private(set) var browserOpenFallbackURL: URL?
    @Published private(set) var browserFallbackLinkCopied = false
    /// True when the currently `.available` release was already downloaded previously and
    /// clicking "Update Now" will extract & verify directly via `updateChoiceReply`.
    @Published private(set) var availableReleaseAlreadyDownloaded = false

    let currentVersion: UpdateBundleVersion
    let channelConfig: UpdateChannelConfiguration

    private let state: HubState
    private let backend: UpdateBackend
    private let logger = Logger(subsystem: "dev.local.DesktopHub", category: "UpdateService")

    /// Configurable watchdogs (production defaults: 15s check timeout, 30s download stall).
    var checkTimeoutInterval: TimeInterval = 15.0
    var downloadStallInterval: TimeInterval = 30.0
    var manualOpenDebounceInterval: TimeInterval = 1.2
    var initialAutoCheckGrace: TimeInterval = 30.0
    /// Bounded async wait for persisting `lastAutoUpdateAttemptAt` before starting a background check.
    var autoCheckPersistTimeout: TimeInterval = 5.0
    /// Cooldown after a disk persistence failure/timeout so automatic scheduling never loops rapidly.
    var autoPersistFailureCooldown: TimeInterval = UpdateCheckSchedulerPolicy.dailyInterval
    var nowProvider: () -> Date = { Date() }

    /// Coordinator-supplied hook reporting live active tasks that must block immediate restart.
    var activeInstallBlockers: () -> [UpdateInstallBlocker] = { [] }

    /// Non-blocking update window presentation seam.
    /// `activate == true` for explicit user actions; `false` for background discovery so
    /// keyboard focus is never stolen from the user's active work.
    var presentUpdateWindow: ((_ activate: Bool) -> Void)?

    /// Optional test seams only — production leaves these `nil` and NEVER calls `NSAlert.runModal()`.
    var presentFailureAlert: ((UpdateErrorCategory, String?, Bool) -> UpdateFailureAlertAction)?
    var presentBlockedInstallAlert: (([UpdateInstallBlocker]) -> UpdateBlockedInstallAction)?
    var presentBrowserOpenFailureAlert: ((URL) -> Bool)?

    var openURLHandler: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    var copyToPasteboard: (String) -> Void = { text in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private var activeSessionID: UInt64 = 0
    private var activeSessionProxy: UpdateSessionDelegateProxy?
    private var pendingReply: PendingReplyKind = .none
    private var backendStarted = false
    private var checkTimeoutTask: Task<Void, Never>?
    private var downloadStallTask: Task<Void, Never>?
    private var dailyScheduleTask: Task<Void, Never>?
    private var pendingAutoCheckTask: Task<Void, Never>?
    private var autoCheckPersistInFlight = false
    private var lastAutoPersistFailureAt: Date?
    private var wakeObserver: NSObjectProtocol?
    private var currentUserInitiated = false
    private var activeRelease: UpdateReleaseInfo?
    private var downloadedBytes: UInt64 = 0
    private var expectedBytes: UInt64 = 0
    private var lastManualDownloadOpenAt: Date = .distantPast
    private var stopped = false
    private var deferredReadyPending = false
    /// Armed when the user previously chose "Install on Quit" (consuming `readyReply`) and
    /// then clicks "Restart & Install", asking Sparkle to re-attach via `resumeInstallingUpdate`.
    private var autoConfirmResumedInstall = false
    private(set) var checkRequestCount = 0
    private(set) var scheduledAutoCheckActive = false

    init(
        state: HubState,
        bundle: Bundle = .main,
        bundleVersion: UpdateBundleVersion? = nil,
        channelConfig: UpdateChannelConfiguration? = nil,
        backend: UpdateBackend? = nil
    ) {
        self.state = state
        self.currentVersion = bundleVersion ?? UpdateBundleVersion.from(bundle: bundle)
        let resolvedChannel = channelConfig ?? UpdateChannelConfiguration.resolve(bundle: bundle)
        self.channelConfig = resolvedChannel
        self.backend = backend ?? SparkleUpdateBackend(hostBundle: bundle)
        self.lastCheckedAt = state.preferences.lastUpdateCheckAt
        self.lastAutoAttemptAt = state.preferences.lastAutoUpdateAttemptAt
        self.phase = resolvedChannel.isChannelOpen ? .idle : .developmentPreview
        // Attach an initial proxy so `backend.delegate` is non-nil immediately upon construction.
        let initialProxy = UpdateSessionDelegateProxy(sessionID: 0, owner: self)
        self.activeSessionProxy = initialProxy
        self.backend.delegate = initialProxy
    }

    var isChannelOpen: Bool { channelConfig.isChannelOpen }

    var autoCheckEnabled: Bool {
        get { state.preferences.autoCheckUpdates }
        set {
            state.update { $0.autoCheckUpdates = newValue }
            if !newValue {
                pendingAutoCheckTask?.cancel()
                pendingAutoCheckTask = nil
            }
            syncAutomaticSchedule()
        }
    }

    var canManuallyCheck: Bool {
        !phase.isBusy
    }

    fileprivate func isActiveSession(_ id: UInt64) -> Bool {
        !stopped && id == activeSessionID
    }

    fileprivate func canPerformUpdateCheckNow() -> Bool {
        !stopped && channelConfig.isChannelOpen && !state.onboardingPending && !state.preferencesLoadFailed
    }

    /// Starts automatic scheduling ONLY when onboarding is complete, preferences are healthy,
    /// the update channel is open, and the user has enabled automatic checks.
    /// Never blocks launch and never initiates network traffic when the channel is closed.
    func startIfEligible() {
        guard !stopped else { return }
        lastCheckedAt = state.preferences.lastUpdateCheckAt
        lastAutoAttemptAt = state.preferences.lastAutoUpdateAttemptAt
        installWakeObserverIfNeeded()
        syncAutomaticSchedule()
    }

    private func installWakeObserverIfNeeded() {
        guard wakeObserver == nil, channelConfig.isChannelOpen else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.stopped else { return }
                self.syncAutomaticSchedule()
            }
        }
    }

    /// Re-evaluates automatic daily scheduling after onboarding completes, wake from sleep,
    /// or user toggling `autoCheckUpdates`. Turning auto-check OFF immediately cancels any pending timer.
    func syncAutomaticSchedule() {
        dailyScheduleTask?.cancel()
        dailyScheduleTask = nil
        scheduledAutoCheckActive = false

        guard !stopped,
              !autoCheckPersistInFlight,
              pendingAutoCheckTask == nil,
              channelConfig.isChannelOpen,
              !state.onboardingPending,
              !state.preferencesLoadFailed,
              state.preferences.onboardingCompleted,
              state.preferences.autoCheckUpdates else {
            return
        }

        let now = nowProvider()
        var delay = UpdateCheckSchedulerPolicy.nextAutomaticCheckDelay(
            lastCheckedAt: lastCheckedAt ?? state.preferences.lastUpdateCheckAt,
            lastAutoAttemptAt: lastAutoAttemptAt ?? state.preferences.lastAutoUpdateAttemptAt,
            now: now,
            initialLaunchGrace: initialAutoCheckGrace
        )
        // If a prior attempt-timestamp persistence failed or timed out, enforce a non-rapid
        // cooldown instead of falling back to the 30s launch grace.
        if let failedAt = lastAutoPersistFailureAt {
            let elapsed = now.timeIntervalSince(failedAt)
            if elapsed >= 0 && elapsed < autoPersistFailureCooldown {
                delay = max(delay, autoPersistFailureCooldown - elapsed)
            }
        }
        scheduledAutoCheckActive = true
        dailyScheduleTask = Task(priority: .utility) { [weak self] in
            if delay > 0 {
                let ns = UInt64(max(0, delay) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: ns)
            }
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, !self.stopped else { return }
                self.scheduledAutoCheckActive = false
                self.performAutomaticCheckIfDue()
            }
        }
    }

    /// Stops all timers, removes wake observer, invalidates active session proxy, and cleans
    /// up staged/active update sessions safely on app shutdown.
    func stop() {
        stopped = true
        dailyScheduleTask?.cancel()
        dailyScheduleTask = nil
        pendingAutoCheckTask?.cancel()
        pendingAutoCheckTask = nil
        autoCheckPersistInFlight = false
        scheduledAutoCheckActive = false
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        cancelWatchdogs()
        invalidateCurrentSessionProxy()

        // If user explicitly chose "稍后安装" (not "退出时安装"), cancel Sparkle's staged
        // reply on exit so it never installs unexpectedly against the user's choice.
        if deferredReadyPending {
            deferredReadyPending = false
            switch pendingReply {
            case .readyToInstall:
                pendingReply = .none
                backend.chooseReadyToInstallAction(.cancelStaged)
            case .updateChoice(.installing):
                pendingReply = .none
                backend.chooseInstallAction(.skip)
            case .updateChoice:
                pendingReply = .none
                backend.chooseInstallAction(.dismiss)
            case .retryTermination, .none:
                break
            }
        } else if case .checking = phase {
            pendingReply = .none
            backend.cancelActiveOperation()
        } else if case .downloading = phase {
            pendingReply = .none
            backend.cancelActiveOperation()
        }

        switch phase {
        case .scheduledOnQuit, .installing:
            break
        default:
            backend.invalidate()
        }
        activeSessionProxy = nil
    }

    // MARK: - Session Management Helpers

    private func invalidateCurrentSessionProxy() {
        activeSessionProxy?.invalidated = true
        activeSessionID &+= 1
    }

    @discardableResult
    private func beginNewSession() -> UInt64 {
        activeSessionProxy?.invalidated = true
        activeSessionID &+= 1
        let id = activeSessionID
        let proxy = UpdateSessionDelegateProxy(sessionID: id, owner: self)
        activeSessionProxy = proxy
        backend.delegate = proxy
        pendingReply = .none
        availableReleaseAlreadyDownloaded = false
        return id
    }

    // MARK: - User Actions

    /// Manual check initiated from the app menu, status menu, or Settings card.
    /// Always bypasses the daily throttle, coalesces rapid repeat clicks, and guarantees
    /// a clear non-blocking outcome.
    func checkForUpdatesManually(presentWindow: Bool = true) {
        guard !stopped else { return }
        activeBlockersNotice = nil
        browserOpenFallbackURL = nil
        browserFallbackLinkCopied = false

        if !channelConfig.isChannelOpen {
            phase = .developmentPreview
            if presentWindow { presentUpdateWindow?(true) }
            return
        }

        // Coalesce repeat clicks when an update check/download/install is already in progress,
        // or surface an already-discovered / ready-to-install release without starting a duplicate check.
        switch phase {
        case .checking, .downloading, .extracting, .installing, .available, .readyToInstall, .scheduledOnQuit:
            if presentWindow { presentUpdateWindow?(true) }
            return
        case .developmentPreview, .idle, .upToDate, .failed:
            break
        }

        // Cancel any pending background attempt-persistence task so a manual check never races
        // with or duplicates an automatic check.
        pendingAutoCheckTask?.cancel()
        pendingAutoCheckTask = nil

        let sessionID = beginNewSession()
        guard ensureBackendStarted(userInitiated: true) else { return }

        currentUserInitiated = true
        autoConfirmResumedInstall = false
        activeRelease = nil
        downloadedBytes = 0
        expectedBytes = 0
        phase = .checking(userInitiated: true)
        checkRequestCount += 1
        armCheckTimeout(for: sessionID)
        if presentWindow { presentUpdateWindow?(true) }
        backend.checkForUpdates(userInitiated: true)
    }

    /// Triggers an asynchronous silent background update check if due.
    /// Durably persists `lastAutoUpdateAttemptAt` off the main thread BEFORE initiating any
    /// network/backend request (Round 3 P1-1), never blocking the main thread.
    func performAutomaticCheckIfDue() {
        guard !stopped, !autoCheckPersistInFlight, pendingAutoCheckTask == nil else { return }
        let now = nowProvider()
        guard canStartAutomaticCheck(at: now) else { return }
        pendingAutoCheckTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performAutomaticCheckIfDueAsync()
        }
    }

    /// Deterministic async entry point for persisting `lastAutoUpdateAttemptAt` to disk on the
    /// background persistence queue before starting the Sparkle background check.
    @discardableResult
    func performAutomaticCheckIfDueAsync() async -> Bool {
        defer {
            autoCheckPersistInFlight = false
            pendingAutoCheckTask = nil
        }
        guard !stopped, !Task.isCancelled, !autoCheckPersistInFlight else { return false }
        let now = nowProvider()
        guard canStartAutomaticCheck(at: now) else { return false }

        autoCheckPersistInFlight = true
        let previousAttemptAt = state.preferences.lastAutoUpdateAttemptAt
        let outcome = await state.persistPreferencesImmediately(
            timeout: autoCheckPersistTimeout,
            silentOnFailure: true
        ) { prefs in
            prefs.lastAutoUpdateAttemptAt = now
        }

        guard outcome == .saved else {
            // Persistence failed, timed out, or was superseded by onboarding commit:
            // DO NOT initiate background network traffic, revert unpersisted timestamp in memory
            // (advancing version & scheduling reconciliation if a timed-out writer may still land),
            // and apply cooldown so scheduling never enters a tight retry loop.
            state.revertUnpersistedAutoUpdateAttempt(
                expected: now,
                restoreTo: previousAttemptAt,
                mayHaveLateInFlightWrite: outcome == .timedOut
            )
            lastAutoPersistFailureAt = now
            autoCheckPersistInFlight = false
            pendingAutoCheckTask = nil
            syncAutomaticSchedule()
            return false
        }

        // Disk now durably contains `lastAutoUpdateAttemptAt = now`.
        lastAutoAttemptAt = now
        lastAutoPersistFailureAt = nil

        // Re-verify all preconditions after async persistence completed: if the user disabled
        // auto-check, stopped the app, started a manual check, or onboarding/corruption intervened
        // while disk I/O was in flight, abort cleanly without starting a network check.
        guard !stopped,
              !Task.isCancelled,
              channelConfig.isChannelOpen,
              state.preferences.autoCheckUpdates,
              state.preferences.onboardingCompleted && !state.onboardingPending,
              !state.preferencesLoadFailed,
              !state.isCommittingOnboarding,
              !phase.isBusy,
              phase.activeRelease == nil else {
            return false
        }

        let sessionID = beginNewSession()
        guard ensureBackendStarted(userInitiated: false) else {
            autoCheckPersistInFlight = false
            pendingAutoCheckTask = nil
            syncAutomaticSchedule()
            return false
        }

        currentUserInitiated = false
        autoConfirmResumedInstall = false
        activeRelease = nil
        phase = .checking(userInitiated: false)
        checkRequestCount += 1
        armCheckTimeout(for: sessionID)
        backend.checkForUpdates(userInitiated: false)
        return true
    }

    private func canStartAutomaticCheck(at now: Date) -> Bool {
        guard !state.isCommittingOnboarding else { return false }
        if let failedAt = lastAutoPersistFailureAt {
            let elapsed = now.timeIntervalSince(failedAt)
            if elapsed >= 0 && elapsed < autoPersistFailureCooldown {
                return false
            }
        }
        guard UpdateCheckSchedulerPolicy.shouldPerformAutomaticCheck(
            onboardingCompleted: state.preferences.onboardingCompleted && !state.onboardingPending,
            preferencesLoadFailed: state.preferencesLoadFailed,
            autoCheckEnabled: state.preferences.autoCheckUpdates,
            channelOpen: channelConfig.isChannelOpen,
            lastCheckedAt: lastCheckedAt ?? state.preferences.lastUpdateCheckAt,
            lastAutoAttemptAt: lastAutoAttemptAt ?? state.preferences.lastAutoUpdateAttemptAt,
            now: now
        ) else {
            return false
        }
        return !phase.isBusy && phase.activeRelease == nil
    }

    /// User clicked "立即更新" in the update-available window or Settings card.
    /// Properly handles both un-downloaded updates (`notDownloaded` → downloading) and
    /// already-downloaded resumable updates (`downloaded` → extracting via `updateChoiceReply`) (P1-1).
    func startDownloadAndInstall() {
        guard case .available(let release) = phase else { return }
        activeBlockersNotice = nil
        browserOpenFallbackURL = nil
        browserFallbackLinkCopied = false

        if release.isInformationalOnly {
            openManualDownloadPage()
            return
        }

        guard case .updateChoice(let stage) = pendingReply, backend.hasAvailableInstallAction else {
            recoverFromMissingReply(for: release)
            return
        }

        currentUserInitiated = true
        activeRelease = release
        pendingReply = .none

        switch stage {
        case .notDownloaded:
            downloadedBytes = 0
            expectedBytes = release.contentLength
            phase = .downloading(release: release, receivedBytes: 0, expectedBytes: release.contentLength)
            armDownloadStallWatchdog(for: activeSessionID)
            backend.chooseInstallAction(.install)

        case .downloaded:
            // Per Sparkle 2.11.0 `SPUUIBasedUpdateDriver.m:270`: replying `.install` on
            // `SPUUserUpdateStageDownloaded` calls `extractDownloadedUpdate`, which transitions
            // to `showDownloadDidStartExtractingUpdate` -> `showReady(toInstallAndRelaunch:)`.
            availableReleaseAlreadyDownloaded = false
            phase = .extracting(release: release, progress: 0)
            backend.chooseInstallAction(.install)

        case .installing:
            // Safety guard if an installing stage somehow landed in `.available`: check blockers first.
            let blockers = currentInstallBlockers()
            if !blockers.isEmpty {
                pendingReply = .updateChoice(.installing)
                phase = .readyToInstall(release: release)
                handleBlockedInstall(blockers: blockers, release: release)
                return
            }
            phase = .installing(release: release)
            backend.chooseInstallAction(.install)
        }
    }

    /// User clicked "跳过此版本". Persists skipped build version and dismisses the prompt.
    func skipAvailableVersion() {
        guard case .available(let release) = phase else { return }
        activeBlockersNotice = nil
        browserOpenFallbackURL = nil
        state.update { $0.skippedUpdateVersion = release.buildVersion }
        activeRelease = nil
        availableReleaseAlreadyDownloaded = false
        let reply = pendingReply
        pendingReply = .none
        phase = .idle
        if case .updateChoice = reply {
            backend.chooseInstallAction(.skip)
        }
    }

    /// User clicked "稍后提醒". Dismisses the prompt without skipping future reminders.
    func remindLater() {
        guard case .available = phase else { return }
        activeBlockersNotice = nil
        browserOpenFallbackURL = nil
        activeRelease = nil
        availableReleaseAlreadyDownloaded = false
        let reply = pendingReply
        pendingReply = .none
        phase = .idle
        if case .updateChoice = reply {
            backend.chooseInstallAction(.dismiss)
        }
    }

    /// User clicked "取消" during checking or downloading.
    /// Ends cleanly without error alert, invalidates the active session immediately so no
    /// late callbacks can contaminate a subsequent check (P0-2), and restores idle state.
    func cancelActiveOperation() {
        guard phase.isBusy else { return }
        invalidateCurrentSessionProxy()
        cancelWatchdogs()
        activeBlockersNotice = nil
        browserOpenFallbackURL = nil
        activeRelease = nil
        availableReleaseAlreadyDownloaded = false
        autoConfirmResumedInstall = false
        downloadedBytes = 0
        expectedBytes = 0
        pendingReply = .none
        backend.cancelActiveOperation()
        phase = channelConfig.isChannelOpen ? .idle : .developmentPreview
    }

    /// User clicked "稍后安装" after download completed: keeps Wisp running normally,
    /// does not force restart, and lets the user install later from Settings.
    func deferInstallForLater() {
        guard case .readyToInstall(let release) = phase else { return }
        activeBlockersNotice = nil
        deferredReadyPending = true
        activeRelease = release
    }

    /// User clicked "退出时安装" after download completed: stages update with Sparkle
    /// to install automatically when the user quits Wisp normally.
    func scheduleInstallOnQuit() {
        guard case .readyToInstall(let release) = phase else { return }
        activeBlockersNotice = nil
        deferredReadyPending = false

        switch pendingReply {
        case .readyToInstall:
            pendingReply = .none
            phase = .scheduledOnQuit(release: release)
            backend.chooseReadyToInstallAction(.installOnQuit)
        case .updateChoice(.installing):
            // Per Sparkle 2.11.0 `SPUUIBasedUpdateDriver.m:311`: replying `.dismiss` in
            // `SPUUserUpdateStageInstalling` keeps installation scheduled on app quit.
            pendingReply = .none
            phase = .scheduledOnQuit(release: release)
            backend.chooseInstallAction(.dismiss)
        case .retryTermination:
            // Already installing and waiting for app exit; quitting naturally installs it.
            phase = .scheduledOnQuit(release: release)
        case .updateChoice, .none:
            // Still mark scheduledOnQuit if reply was already dismissed earlier, otherwise recover.
            recoverFromMissingReply(for: release)
        }
    }

    /// User clicked "立即重启并安装". Checks ALL 9 active Wisp tasks first (Sections 8 & 13.3);
    /// invokes the EXACT Sparkle reply matching the current lifecycle stage (P1-1), deduplicates
    /// rapid clicks, and never silently enters `.installing` when no live reply is available.
    @discardableResult
    func installAndRelaunchNow() -> Bool {
        let release: UpdateReleaseInfo
        let fromScheduledOnQuit: Bool
        switch phase {
        case .available where availableReleaseAlreadyDownloaded:
            // If a caller invokes `installAndRelaunchNow()` while a resumed download is in
            // `.available`, route through `startDownloadAndInstall()` so `updateChoiceReply(.install)`
            // extracts it rather than misusing `readyReply`.
            startDownloadAndInstall()
            return true
        case .readyToInstall(let r):
            release = r
            fromScheduledOnQuit = false
        case .scheduledOnQuit(let r):
            release = r
            fromScheduledOnQuit = true
        case .installing:
            // Deduplicate rapid double-clicks while termination/installation is already in progress.
            return false
        default:
            return false
        }

        let blockers = currentInstallBlockers()
        if !blockers.isEmpty {
            handleBlockedInstall(blockers: blockers, release: release)
            return false
        }

        activeBlockersNotice = nil
        browserOpenFallbackURL = nil
        deferredReadyPending = false

        switch pendingReply {
        case .readyToInstall:
            guard backend.hasAvailableReadyAction else {
                recoverFromMissingReply(for: release)
                return false
            }
            pendingReply = .none
            phase = .installing(release: release)
            backend.chooseReadyToInstallAction(.installNow)
            return true

        case .updateChoice(.installing):
            guard backend.hasAvailableInstallAction else {
                recoverFromMissingReply(for: release)
                return false
            }
            pendingReply = .none
            phase = .installing(release: release)
            backend.chooseInstallAction(.install)
            return true

        case .updateChoice(.downloaded):
            guard backend.hasAvailableInstallAction else {
                recoverFromMissingReply(for: release)
                return false
            }
            pendingReply = .none
            availableReleaseAlreadyDownloaded = false
            phase = .extracting(release: release, progress: 0)
            backend.chooseInstallAction(.install)
            return true

        case .retryTermination:
            guard backend.hasAvailableRetryTermination else {
                recoverFromMissingReply(for: release)
                return false
            }
            pendingReply = .none
            phase = .installing(release: release)
            backend.retryTerminationForInstall()
            return true

        case .updateChoice(.notDownloaded):
            startDownloadAndInstall()
            return true

        case .none:
            if fromScheduledOnQuit {
                // `scheduleInstallOnQuit()` already sent `.dismiss` to Sparkle. If the backend
                // still holds a live retry-termination handler (or mock), invoke it; otherwise
                // ask Sparkle to re-attach to the staged installer (`resumeInstallingUpdate`)
                // and auto-confirm once `showUpdateFound(stage: .installing)` arrives.
                if backend.hasAvailableRetryTermination && !(backend is SparkleUpdateBackend) {
                    phase = .installing(release: release)
                    backend.retryTerminationForInstall()
                    return true
                }
                let sessionID = beginNewSession()
                guard ensureBackendStarted(userInitiated: true) else { return false }
                currentUserInitiated = true
                autoConfirmResumedInstall = true
                activeRelease = release
                phase = .checking(userInitiated: true)
                checkRequestCount += 1
                armCheckTimeout(for: sessionID)
                backend.checkForUpdates(userInitiated: true)
                return true
            }
            recoverFromMissingReply(for: release)
            return false
        }
    }

    /// Called by `HubAppDelegate` whenever `applicationShouldTerminate` returns `.terminateCancel`
    /// while an update installation was attempting to quit the app. Restores `.readyToInstall`
    /// with `.retryTermination` reply ownership so the user can keep working and retry later.
    func handleTerminationCancelledDuringInstall() {
        guard case .installing(let release) = phase else { return }
        pendingReply = .retryTermination
        activeBlockersNotice = state.text(
            "已取消本次退出，新版本 Wisp \(release.shortVersion) 仍已准备就绪，稍后可随时再次安装。",
            "Quit was cancelled. Wisp \(release.shortVersion) is still ready whenever you want to install."
        )
        phase = .readyToInstall(release: release)
    }

    /// Opens the validated official GitHub Releases page in the default browser ONLY when
    /// explicitly triggered by the user. Debounces rapid clicks and provides non-blocking
    /// inline copy-link fallback if the browser fails to open (P1-2).
    @discardableResult
    func openManualDownloadPage() -> Bool {
        guard let url = UpdateURLPolicy.validatedManualDownloadURL(channelConfig.manualDownloadURL.absoluteString) else {
            return false
        }
        let now = nowProvider()
        if now.timeIntervalSince(lastManualDownloadOpenAt) < manualOpenDebounceInterval {
            return false
        }
        lastManualDownloadOpenAt = now

        if openURLHandler(url) {
            browserOpenFallbackURL = nil
            browserFallbackLinkCopied = false
            return true
        }

        // Browser failed to open: publish non-blocking inline fallback (never NSAlert.runModal()).
        browserOpenFallbackURL = url
        browserFallbackLinkCopied = false
        if let presentBrowserOpenFailureAlert {
            if presentBrowserOpenFailureAlert(url) {
                copyManualDownloadURLToPasteboard()
            }
        } else {
            presentUpdateWindow?(true)
        }
        return false
    }

    /// Copies the validated official GitHub Releases URL to the clipboard (used by inline fallback UI).
    func copyManualDownloadURLToPasteboard() {
        let target = browserOpenFallbackURL ?? UpdateURLPolicy.validatedManualDownloadURL(channelConfig.manualDownloadURL.absoluteString)
        guard let target else { return }
        copyToPasteboard(target.absoluteString)
        browserFallbackLinkCopied = true
    }

    // MARK: - Session-Scoped Delegate Handlers (Invoked Only Via Active `UpdateSessionDelegateProxy`)

    fileprivate func handleSessionDidStartCheck(sessionID: UInt64, userInitiated: Bool) {
        guard isActiveSession(sessionID) else { return }
        if case .checking = phase { return }
        currentUserInitiated = userInitiated
        phase = .checking(userInitiated: userInitiated)
    }

    fileprivate func handleSessionDidFindUpdate(
        sessionID: UInt64,
        release: UpdateReleaseInfo,
        alreadyDownloaded: Bool,
        alreadyInstalling: Bool,
        userInitiated: Bool
    ) {
        guard isActiveSession(sessionID) else { return }
        guard case .checking = phase else {
            backend.chooseInstallAction(.dismiss)
            return
        }
        cancelWatchdogs()
        recordSuccessfulCheckTimestamp()
        activeRelease = release
        if !release.releaseNotes.isEmpty {
            lastKnownReleaseNotes = release.releaseNotes
        }

        // Respect skipped version during silent background checks; manual checks always show latest.
        if !userInitiated && !autoConfirmResumedInstall && state.preferences.skippedUpdateVersion == release.buildVersion {
            activeRelease = nil
            pendingReply = .none
            phase = .idle
            backend.chooseInstallAction(.dismiss)
            syncAutomaticSchedule()
            return
        }

        if alreadyInstalling {
            pendingReply = .updateChoice(.installing)
            availableReleaseAlreadyDownloaded = false
            phase = .readyToInstall(release: release)
            if autoConfirmResumedInstall {
                autoConfirmResumedInstall = false
                _ = installAndRelaunchNow()
                return
            }
        } else if alreadyDownloaded {
            // P1-1: Sparkle handed us `updateChoiceReply` for `SPUUserUpdateStageDownloaded`
            // (NOT `readyReply`!). Keep `.available` with `availableReleaseAlreadyDownloaded = true`
            // so confirming calls `backend.chooseInstallAction(.install)` to extract & verify.
            pendingReply = .updateChoice(.downloaded)
            availableReleaseAlreadyDownloaded = true
            phase = .available(release)
            if autoConfirmResumedInstall {
                autoConfirmResumedInstall = false
                startDownloadAndInstall()
                return
            }
        } else {
            pendingReply = .updateChoice(.notDownloaded)
            availableReleaseAlreadyDownloaded = false
            autoConfirmResumedInstall = false
            phase = .available(release)
        }

        // Only activate app / take focus for explicit user-initiated checks; background
        // discovery must never steal keyboard focus from the user's current work.
        presentUpdateWindow?(userInitiated)
        syncAutomaticSchedule()
    }

    fileprivate func handleStaleSessionFoundUpdate(sessionID: UInt64) {
        logger.debug("Discarded stale didFindUpdate callback from session \(sessionID)")
        // If no newer session is active, dismiss the orphaned reply so the backend doesn't stall.
        if !phase.isBusy && phase.activeRelease == nil {
            backend.chooseInstallAction(.dismiss)
        }
    }

    fileprivate func handleStaleSessionReadyToInstall(sessionID: UInt64) {
        logger.debug("Discarded stale didBecomeReadyToInstall callback from session \(sessionID)")
        if !phase.isBusy && phase.activeRelease == nil {
            backend.chooseReadyToInstallAction(.cancelStaged)
        }
    }

    fileprivate func handleSessionDidReceiveReleaseNotes(sessionID: UInt64, notes: String) {
        guard isActiveSession(sessionID), !notes.isEmpty else { return }
        lastKnownReleaseNotes = notes
        guard let current = activeRelease else { return }
        let updated = UpdateReleaseInfo(
            shortVersion: current.shortVersion,
            buildVersion: current.buildVersion,
            contentLength: current.contentLength,
            releaseNotes: notes,
            publishedAt: current.publishedAt,
            isCritical: current.isCritical,
            isInformationalOnly: current.isInformationalOnly
        )
        activeRelease = updated
        switch phase {
        case .available:
            phase = .available(updated)
        case .downloading(_, let received, let expected):
            phase = .downloading(release: updated, receivedBytes: received, expectedBytes: expected)
        case .extracting(_, let progress):
            phase = .extracting(release: updated, progress: progress)
        case .readyToInstall:
            phase = .readyToInstall(release: updated)
        case .scheduledOnQuit:
            phase = .scheduledOnQuit(release: updated)
        case .installing:
            phase = .installing(release: updated)
        default:
            break
        }
    }

    fileprivate func handleSessionDidFindNoUpdate(
        sessionID: UInt64,
        incompatibleCategory: UpdateErrorCategory?,
        userInitiated: Bool
    ) {
        guard isActiveSession(sessionID) else { return }
        guard case .checking = phase else { return }
        cancelWatchdogs()
        pendingReply = .none
        autoConfirmResumedInstall = false
        recordSuccessfulCheckTimestamp()

        if let incompatibleCategory {
            phase = .failed(category: incompatibleCategory, detail: nil)
            if userInitiated {
                handleUserFacingFailure(category: incompatibleCategory, detail: nil)
            }
        } else {
            let now = nowProvider()
            phase = .upToDate(checkedAt: now)
            // Automatic check when already up to date MUST NOT pop up any window/alert.
        }
        syncAutomaticSchedule()
    }

    fileprivate func handleSessionDidStartDownload(sessionID: UInt64, expectedBytes: UInt64) {
        guard isActiveSession(sessionID) else { return }
        guard let release = activeRelease else { return }
        switch phase {
        case .available, .downloading:
            break
        default:
            return
        }
        cancelCheckTimeout()
        downloadedBytes = 0
        self.expectedBytes = expectedBytes > 0 ? expectedBytes : release.contentLength
        phase = .downloading(release: release, receivedBytes: 0, expectedBytes: self.expectedBytes)
        armDownloadStallWatchdog(for: sessionID)
    }

    fileprivate func handleSessionDidReceiveDownloadExpectedLength(sessionID: UInt64, expectedBytes expectedLength: UInt64) {
        guard isActiveSession(sessionID), case .downloading(let release, let received, _) = phase else { return }
        if expectedLength > 0 {
            self.expectedBytes = expectedLength
            phase = .downloading(release: release, receivedBytes: received, expectedBytes: expectedLength)
        }
    }

    fileprivate func handleSessionDidReceiveDownloadBytes(sessionID: UInt64, delta: UInt64) {
        guard isActiveSession(sessionID), case .downloading(let release, _, _) = phase else { return }
        downloadedBytes &+= delta
        let effectiveExpected = max(expectedBytes, downloadedBytes)
        phase = .downloading(release: release, receivedBytes: downloadedBytes, expectedBytes: effectiveExpected)
        armDownloadStallWatchdog(for: sessionID)
    }

    fileprivate func handleSessionDidStartExtracting(sessionID: UInt64) {
        guard isActiveSession(sessionID) else { return }
        switch phase {
        case .downloading, .extracting, .available:
            break
        default:
            return
        }
        cancelDownloadStallWatchdog()
        guard let release = activeRelease else { return }
        phase = .extracting(release: release, progress: 0)
    }

    fileprivate func handleSessionDidReceiveExtractionProgress(sessionID: UInt64, progress: Double) {
        guard isActiveSession(sessionID), case .extracting(let release, _) = phase else { return }
        phase = .extracting(release: release, progress: max(0, min(1, progress)))
    }

    fileprivate func handleSessionDidBecomeReadyToInstall(sessionID: UInt64) {
        guard isActiveSession(sessionID) else { return }
        switch phase {
        case .downloading, .extracting, .available, .readyToInstall:
            break
        default:
            backend.chooseReadyToInstallAction(.cancelStaged)
            return
        }
        cancelWatchdogs()
        guard let release = activeRelease else { return }
        pendingReply = .readyToInstall
        availableReleaseAlreadyDownloaded = false
        phase = .readyToInstall(release: release)
        presentUpdateWindow?(currentUserInitiated)
    }

    fileprivate func handleSessionDidBeginInstalling(sessionID: UInt64, applicationTerminated: Bool) {
        guard isActiveSession(sessionID) else { return }
        switch phase {
        case .readyToInstall, .scheduledOnQuit, .installing:
            break
        default:
            return
        }
        cancelWatchdogs()
        if !applicationTerminated {
            pendingReply = .retryTermination
        } else {
            pendingReply = .none
        }
        guard let release = activeRelease else { return }
        phase = .installing(release: release)
    }

    fileprivate func handleSessionDidFail(
        sessionID: UInt64,
        category: UpdateErrorCategory,
        detail: String?,
        userInitiated: Bool
    ) {
        guard isActiveSession(sessionID) else { return }
        // Ignore late errors when we are no longer in an active check/download/install phase.
        guard phase.isBusy || phase.activeRelease != nil else { return }
        cancelWatchdogs()
        pendingReply = .none
        autoConfirmResumedInstall = false
        availableReleaseAlreadyDownloaded = false

        if category == .userCancelled {
            activeRelease = nil
            downloadedBytes = 0
            expectedBytes = 0
            phase = channelConfig.isChannelOpen ? .idle : .developmentPreview
            return
        }

        // Security invariant: signature failure ALWAYS clears staged release and NEVER allows bypass.
        if category == .signatureInvalid {
            activeRelease = nil
        }

        phase = .failed(category: category, detail: detail)
        if userInitiated || currentUserInitiated {
            handleUserFacingFailure(category: category, detail: detail)
        } else {
            // P0-1: Background failure keeps `lastAutoAttemptAt` recorded so next schedule is 24h away.
            syncAutomaticSchedule()
        }
    }

    fileprivate func handleSessionDidDismiss(sessionID: UInt64) {
        guard isActiveSession(sessionID) else { return }
        cancelWatchdogs()
        pendingReply = .none
        autoConfirmResumedInstall = false
        if case .scheduledOnQuit = phase {
            return
        }
        if case .failed = phase {
            return
        }
        if case .upToDate = phase {
            return
        }
        if !deferredReadyPending {
            activeRelease = nil
            availableReleaseAlreadyDownloaded = false
            phase = channelConfig.isChannelOpen ? .idle : .developmentPreview
        }
    }

    // MARK: - Helpers & Watchdogs

    private func recoverFromMissingReply(for release: UpdateReleaseInfo) {
        pendingReply = .none
        availableReleaseAlreadyDownloaded = false
        activeRelease = nil
        activeBlockersNotice = state.text(
            "更新会话已过期，请重新检查更新以继续安装 Wisp \(release.shortVersion)。",
            "The previous update session expired. Check for updates again to install Wisp \(release.shortVersion)."
        )
        phase = .failed(category: .installFailed, detail: "Missing active update session reply")
        presentUpdateWindow?(true)
    }

    private func ensureBackendStarted(userInitiated: Bool) -> Bool {
        guard !backendStarted else { return true }
        do {
            try backend.start(channel: channelConfig)
            backendStarted = true
            initializationError = nil
            return true
        } catch {
            initializationError = error.localizedDescription
            logger.error("Sparkle initialization failed (isolated): \(error.localizedDescription, privacy: .public)")
            let category = UpdateErrorClassifier.classify(error as NSError)
            let effective: UpdateErrorCategory = category == .unknown ? .installFailed : category
            phase = .failed(category: effective, detail: error.localizedDescription)
            if userInitiated {
                handleUserFacingFailure(category: effective, detail: error.localizedDescription)
            }
            return false
        }
    }

    private func recordSuccessfulCheckTimestamp() {
        let now = nowProvider()
        lastCheckedAt = now
        if !state.onboardingPending && !state.preferencesLoadFailed {
            state.update { $0.lastUpdateCheckAt = now }
        }
    }

    private func currentInstallBlockers() -> [UpdateInstallBlocker] {
        var blockers = activeInstallBlockers()
        if state.onboardingPending || state.isCommittingOnboarding {
            if !blockers.contains(.onboarding) { blockers.append(.onboarding) }
        }
        if state.preferencesSaveError != nil || state.isCommittingOnboarding {
            if !blockers.contains(.savingPreferences) { blockers.append(.savingPreferences) }
        }
        return blockers
    }

    /// P1-2: Non-blocking active-task deferral notice rendered inline inside the update window
    /// (zero `NSAlert.runModal()`), keeping every other Wisp module fully interactive.
    private func handleBlockedInstall(blockers: [UpdateInstallBlocker], release: UpdateReleaseInfo) {
        let list = UpdateInstallBlocker.describe(blockers, english: state.english)
        activeBlockersNotice = state.text(
            "当前正在进行：\(list)。为避免中断任务或丢失数据，已延后立即重启。你可以选择「退出时安装」或「稍后安装」。",
            "Active tasks in progress: \(list). Immediate restart has been deferred to protect your work. Choose Install on Quit or Install Later."
        )
        if let presentBlockedInstallAlert {
            switch presentBlockedInstallAlert(blockers) {
            case .deferUntilQuit:
                if case .readyToInstall = phase {
                    scheduleInstallOnQuit()
                }
            case .later:
                if case .readyToInstall = phase {
                    deferInstallForLater()
                }
            }
            return
        }
        // Production path: keep `.readyToInstall` active with inline blocker banner inside the
        // single non-blocking update window so the user can finish their ongoing task freely.
        presentUpdateWindow?(true)
    }

    /// P1-2: Non-blocking failure presentation (zero `NSAlert.runModal()`).
    /// Surfaces the single non-blocking `UpdateWindowController` showing the exact bilingual
    /// failure copy and `[取消] [重新尝试] [前往 GitHub 下载 ↗]` buttons while leaving Settings,
    /// Launchpad, Switcher, Dock, Shelf, Capture, and Recorder 100% interactive.
    private func handleUserFacingFailure(category: UpdateErrorCategory, detail: String?) {
        let offerGitHub = category.canOfferManualDownload && channelConfig.isChannelOpen
        if let presentFailureAlert {
            let action = presentFailureAlert(category, detail, offerGitHub)
            switch action {
            case .cancel:
                break
            case .retry:
                if category.canRetry {
                    checkForUpdatesManually(presentWindow: false)
                }
            case .openGitHub:
                if offerGitHub {
                    _ = openManualDownloadPage()
                }
            }
            return
        }
        presentUpdateWindow?(true)
    }

    private func armCheckTimeout(for sessionID: UInt64) {
        cancelCheckTimeout()
        let timeoutSeconds = max(0.01, checkTimeoutInterval)
        checkTimeoutTask = Task(priority: .utility) { [weak self] in
            let ns = UInt64(timeoutSeconds * 1_000_000_000)
            try? await Task.sleep(nanoseconds: ns)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.isActiveSession(sessionID) else { return }
                guard case .checking(let initiated) = self.phase else { return }
                self.invalidateCurrentSessionProxy()
                self.cancelWatchdogs()
                self.pendingReply = .none
                self.autoConfirmResumedInstall = false
                self.backend.cancelActiveOperation()
                self.phase = .failed(category: .checkTimedOut, detail: nil)
                if initiated {
                    self.handleUserFacingFailure(category: .checkTimedOut, detail: nil)
                } else {
                    self.syncAutomaticSchedule()
                }
            }
        }
    }

    private func armDownloadStallWatchdog(for sessionID: UInt64) {
        cancelDownloadStallWatchdog()
        let stallSeconds = max(0.01, downloadStallInterval)
        downloadStallTask = Task(priority: .utility) { [weak self] in
            let ns = UInt64(stallSeconds * 1_000_000_000)
            try? await Task.sleep(nanoseconds: ns)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.isActiveSession(sessionID) else { return }
                guard case .downloading = self.phase else { return }
                self.invalidateCurrentSessionProxy()
                self.cancelWatchdogs()
                self.pendingReply = .none
                self.backend.cancelActiveOperation()
                self.activeRelease = nil
                self.downloadedBytes = 0
                self.expectedBytes = 0
                self.phase = .failed(category: .downloadStalled, detail: nil)
                self.handleUserFacingFailure(category: .downloadStalled, detail: nil)
            }
        }
    }

    private func cancelCheckTimeout() {
        checkTimeoutTask?.cancel()
        checkTimeoutTask = nil
    }

    private func cancelDownloadStallWatchdog() {
        downloadStallTask?.cancel()
        downloadStallTask = nil
    }

    private func cancelWatchdogs() {
        cancelCheckTimeout()
        cancelDownloadStallWatchdog()
    }
}
