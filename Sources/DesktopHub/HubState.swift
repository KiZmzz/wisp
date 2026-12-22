import AppKit
import SwiftUI
import Combine
import HubCore

/// Thread-safe generation & latest-version gate shared between `@MainActor` and the serial
/// persistence queue so stale or post-completion draft writes are dropped before touching disk.
private final class DraftPersistenceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var latestVersion: UInt64 = 0

    func nextVersion() -> (generation: UInt64, version: UInt64) {
        lock.lock(); defer { lock.unlock() }
        latestVersion &+= 1
        return (generation, latestVersion)
    }

    @discardableResult
    func invalidate() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        generation &+= 1
        latestVersion = 0
        return generation
    }

    func isCurrent(generation g: UInt64, version v: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return generation == g && latestVersion == v
    }

    func isGenerationCurrent(_ g: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return generation == g
    }
}

/// Explicit load state of `launchpad.json`, kept separate from `preferences.json` so
/// recovering preferences never overwrites an unloaded or unreadable Launchpad layout.
enum LauncherLayoutLoadState: Equatable, Sendable {
    case unloaded
    case loadedEmpty
    case loaded
    case failed(String)

    var isWritable: Bool {
        switch self {
        case .loaded, .loadedEmpty: return true
        case .unloaded, .failed: return false
        }
    }
}

/// Explicit outcome for bounded preference/draft flush operations on exit or test drain.
enum FlushOutcome: Equatable, Sendable {
    case notNeeded
    case saved
    case superseded
    case failed(String)
    case timedOut
}

/// Thread-safe value box so background persistence workers and bounded semaphore waiters
/// never share unsynchronized mutable state across threads.
private final class SynchronizedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ initial: Value) { self.storage = initial }

    func set(_ value: Value) {
        lock.lock(); storage = value; lock.unlock()
    }

    func get() -> Value {
        lock.lock(); defer { lock.unlock() }
        return storage
    }
}

/// Reusable one-shot completion latch backed by `NSCondition` so any number of bounded
/// exit-drain waiters observe the exact persistence outcome without losing signals.
private final class CompletionLatch<Value>: @unchecked Sendable {
    private let condition = NSCondition()
    private var value: Value?

    func complete(_ result: Value) {
        condition.lock()
        if value == nil {
            value = result
            condition.broadcast()
        }
        condition.unlock()
    }

    func wait(timeout: DispatchTimeInterval) -> Value? {
        condition.lock()
        defer { condition.unlock() }
        if let value { return value }
        let seconds: TimeInterval?
        switch timeout {
        case .seconds(let s): seconds = Double(s)
        case .milliseconds(let ms): seconds = Double(ms) / 1_000.0
        case .microseconds(let us): seconds = Double(us) / 1_000_000.0
        case .nanoseconds(let ns): seconds = Double(ns) / 1_000_000_000.0
        case .never: seconds = nil
        @unknown default: seconds = 1.5
        }
        if let seconds {
            let deadline = Date().addingTimeInterval(max(0, seconds))
            while value == nil {
                if !condition.wait(until: deadline) { break }
            }
        } else {
            while value == nil {
                condition.wait()
            }
        }
        return value
    }
}

/// Tracks an in-flight `commitOnboarding` disk transaction so concurrent `update()` calls
/// and `flushPreferences()` drains preserve live edits and never overwrite the commit with
/// a stale pre-commit snapshot. All mutable properties are confined to `@MainActor`;
/// `writeLatch` is thread-safe and shared with the serial persistence queue.
@MainActor
private final class InFlightOnboardingCommit {
    let id = UUID()
    let token: (generation: UInt64, version: UInt64)
    let basePreferences: HubPreferences
    let targetPreferences: HubPreferences
    nonisolated let writeLatch = CompletionLatch<FlushOutcome>()
    var flushedMergedPreferences: HubPreferences?
    var flushedMergedVersion: UInt64?

    init(
        token: (generation: UInt64, version: UInt64),
        basePreferences: HubPreferences,
        targetPreferences: HubPreferences
    ) {
        self.token = token
        self.basePreferences = basePreferences
        self.targetPreferences = targetPreferences
    }
}

/// Independent user data snapshot loaded off-thread without touching `preferences.json`.
private struct AuxiliaryUserDataSnapshot: Sendable {
    let launcherItems: [LauncherItem]
    let launcherLayoutState: LauncherLayoutLoadState
    let appUsage: [String: Date]
    let extraApps: [InstalledApp]
    let cachedApps: [InstalledApp]
    let captures: [URL]
}

@MainActor
final class HubState: ObservableObject {
    @Published private(set) var preferences: HubPreferences
    @Published var launcherItems: [LauncherItem] = []
    @Published var apps: [InstalledApp] = [] { didSet { rebuildAppIndex() } }
    /// Apps added by hand, by dropping a bundle on the app bar. Kept apart from
    /// the scan so a rescan does not throw them away — an app sitting in
    /// ~/Downloads is not in any of the scanned folders.
    @Published var extraApps: [InstalledApp] = [] { didSet { rebuildAppIndex() } }
    private(set) var appIndex: [String: InstalledApp] = [:]
    private(set) var appRevision = 0
    var launcherApps: [InstalledApp] {
        let known = Set(apps.map(\.id))
        return apps + extraApps.filter { !known.contains($0.id) }
    }
    private func rebuildAppIndex() {
        appIndex = Dictionary((apps + extraApps).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        appRevision += 1
    }
    /// The identifier the app bar and Launchpad use for an application bundle.
    nonisolated static func appID(for url: URL) -> String { Bundle(url: url)?.bundleIdentifier ?? url.path }
    /// Registers a bundle that was dropped on the app bar, returning its id.
    @discardableResult
    func registerApp(at url: URL) -> String {
        let id = Self.appID(for: url)
        guard appIndex[id] == nil else { return id }
        let name = (try? url.resourceValues(forKeys: [.localizedNameKey]).localizedName) ?? url.deletingPathExtension().lastPathComponent
        registerApp(InstalledApp(id: id, name: name, url: url))
        return id
    }
    func registerApp(_ app: InstalledApp) {
        guard appIndex[app.id] == nil else { return }
        extraApps.append(app); saveExtraApps()
    }
    func registerApps(_ imported: [InstalledApp]) {
        var known = Set(appIndex.keys)
        let added = imported.filter { known.insert($0.id).inserted }
        guard !added.isEmpty else { return }
        extraApps.append(contentsOf: added)
        saveExtraApps()
    }
    func removeRegisteredApp(_ id: String) {
        extraApps.removeAll { $0.id == id }; saveExtraApps()
    }
    private func saveExtraApps() {
        let value = extraApps, target = directory.appendingPathComponent("extra-apps.json")
        Task.detached(priority: .utility) { if let data = try? JSONEncoder().encode(value) { try? data.write(to: target, options: .atomic) } }
    }
    @Published var windows: [HubWindow] = []
    @Published var notice: String?
    @Published var isScanning = false
    @Published var recording = false
    @Published var recordingBusy = false
    /// Set when the stream actually starts, so the HUD can count elapsed time.
    @Published var recordingStartedAt: Date?
    @Published var captures: [URL] = []
    @Published var permissionRevision = 0
    @Published var titlebarZoomRunning = false
    @Published var launcherGestureReady = false
    @Published var launcherDataNotice: String?
    @Published var systemDockImportBusy = false
    @Published var systemDockImportMessage: String?
    /// Bundle identifier to the last time the app was activated. Only used to
    /// order Launchpad search results.
    @Published var appUsage: [String: Date] = [:]
    /// Combinations the system refused at registration time, which in practice
    /// means another app already owns them.
    @Published var shortcutConflicts: [ShortcutConflict] = []
    /// First-run onboarding state derived before any files are created or mutated.
    let launchDecision: OnboardingLaunchDecision
    @Published private(set) var onboardingPending: Bool
    @Published private(set) var preferencesLoadFailed: Bool
    @Published private(set) var preferencesLoadFailureReason: String?
    @Published private(set) var launcherLayoutState: LauncherLayoutLoadState = .unloaded
    @Published private(set) var preferencesSaveError: String?
    /// Set by `HubCoordinator.start()` while first-run onboarding is active so nothing
    /// can write `preferences.json` prematurely before user confirmation.
    var onboardingBlocksPersistence = false
    private(set) var onboardingDraft: OnboardingDraft?
    private(set) var rerunDraft: OnboardingRerunDraft?
    @Published private(set) var onboardingDraftDirty = false
    @Published private(set) var rerunDraftDirty = false
    @Published private(set) var draftSaveError: String?
    private(set) var preferencesDirty = false
    private(set) var launcherLayoutDirty = false
    private var latestDraftVersion: UInt64 = 0
    private var persistedDraftVersion: UInt64 = 0
    private var latestRerunDraftVersion: UInt64 = 0
    private var persistedRerunDraftVersion: UInt64 = 0
    private var latestPreferencesVersion: UInt64 = 0
    private var persistedPreferencesVersion: UInt64 = 0
    private var immediatePersistInFlight = 0
    private var hadPreExistingUnsavedEditsBeforeImmediatePersist = false
    private var concurrentEditDuringImmediatePersist = false
    private let draftGate = DraftPersistenceGate()
    private let rerunDraftGate = DraftPersistenceGate()
    private let preferencesGate = DraftPersistenceGate()
    /// Configurable bounded wait for `flushPreferences()` (default 1.5s; tests may shorten
    /// deterministically without sleeping for seconds).
    var flushTimeout: DispatchTimeInterval = .milliseconds(1500)
    /// Test-only write seams so persistence failure, timeout, concurrency, and retry can be verified deterministically.
    var preferencesWriter: (@Sendable (Data, URL) throws -> Void)?
    var draftWriter: (@Sendable (Data, URL) throws -> Void)?
    var preferencesChanged: ((HubPreferences) -> Void)?
    var requestPermissions: (() -> Void)?
    let directory: URL
    private let persistence = DispatchQueue(label: "dev.local.DesktopHub.preferences", qos: .utility)
    private var pendingSave: DispatchWorkItem?
    private var pendingDraftSave: DispatchWorkItem?
    private var pendingRerunDraftSave: DispatchWorkItem?
    private var pendingLauncherSave: DispatchWorkItem?
    private var inFlightCommit: InFlightOnboardingCommit?

    var isCommittingOnboarding: Bool { inFlightCommit != nil }

    var hasUnsavedCriticalChanges: Bool {
        if inFlightCommit != nil { return true }
        if onboardingBlocksPersistence { return onboardingDraftDirty }
        if rerunDraftDirty { return true }
        if preferencesLoadFailed { return false }
        return preferencesDirty || pendingSave != nil || (launcherLayoutState.isWritable && (launcherLayoutDirty || pendingLauncherSave != nil))
    }

    init(directory: URL? = nil) {
        let root = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("DesktopHub")
        self.directory = root
        let decision = OnboardingStorage.detectLaunch(in: root)
        self.launchDecision = decision
        switch decision {
        case .freshInstall(let draft):
            self.preferences = HubPreferences()
            self.onboardingPending = true
            self.preferencesLoadFailed = false
            self.preferencesLoadFailureReason = nil
            self.onboardingDraft = draft
            self.launcherLayoutState = .unloaded
        case .resumeDraft(let draft):
            var p = HubPreferences()
            p.language = draft.language
            self.preferences = p
            self.onboardingPending = true
            self.preferencesLoadFailed = false
            self.preferencesLoadFailureReason = nil
            self.onboardingDraft = draft
            self.launcherLayoutState = .unloaded
        case .existingUser(let loaded):
            self.preferences = loaded
            self.onboardingPending = false
            self.preferencesLoadFailed = false
            self.preferencesLoadFailureReason = nil
            self.onboardingDraft = nil
            self.rerunDraft = OnboardingStorage.loadRerunDraft(in: root)
        case .unreadablePreferences(let reason):
            // Keep all business modules disabled while preferences.json is unreadable so we
            // never silently enable default modules, register shortcuts, or alter system Dock.
            var safe = HubPreferences()
            safe.enabled = []
            safe.hidesSystemDock = false
            self.preferences = safe
            self.onboardingPending = false
            self.preferencesLoadFailed = true
            self.preferencesLoadFailureReason = reason
            self.onboardingDraft = nil
            self.rerunDraft = nil
            self.launcherLayoutState = .unloaded
            self.notice = PreferencesProtectionError.unreadableExistingPreferences(reason).message(english: false)
        }
        if !onboardingPending && !preferencesLoadFailed {
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            applyAuxiliaryUserData(Self.loadAuxiliaryUserData(from: root))
        }
    }

    /// Reads independent user data files (`launchpad.json`, `usage.json`, `extra-apps.json`,
    /// `application-index.json`, `Captures/`) safely without mutating any files. Distinguishes
    /// absent (`loadedEmpty`), decoded (`loaded`), and unreadable (`failed`) Launchpad layouts.
    private nonisolated static func loadAuxiliaryUserData(from root: URL) -> AuxiliaryUserDataSnapshot {
        let fm = FileManager.default
        let layoutURL = root.appendingPathComponent("launchpad.json")
        let launcherItems: [LauncherItem]
        let layoutState: LauncherLayoutLoadState
        if fm.fileExists(atPath: layoutURL.path) {
            do {
                let data = try Data(contentsOf: layoutURL)
                let decoded = try JSONDecoder().decode([LauncherItem].self, from: data)
                launcherItems = decoded
                layoutState = decoded.isEmpty ? .loadedEmpty : .loaded
            } catch {
                launcherItems = []
                layoutState = .failed(error.localizedDescription)
            }
        } else {
            launcherItems = []
            layoutState = .loadedEmpty
        }

        let appUsage: [String: Date]
        if let data = try? Data(contentsOf: root.appendingPathComponent("usage.json")),
           let decoded = try? JSONDecoder().decode([String: Date].self, from: data) {
            appUsage = decoded
        } else {
            appUsage = [:]
        }

        let extraApps: [InstalledApp]
        if let data = try? Data(contentsOf: root.appendingPathComponent("extra-apps.json")),
           let decoded = try? JSONDecoder().decode([InstalledApp].self, from: data) {
            extraApps = decoded.filter { fm.fileExists(atPath: $0.url.path) }
        } else {
            extraApps = []
        }

        let cachedApps: [InstalledApp]
        if let data = try? Data(contentsOf: root.appendingPathComponent("application-index.json")),
           let decoded = try? JSONDecoder().decode([InstalledApp].self, from: data) {
            cachedApps = decoded
        } else {
            cachedApps = []
        }

        let capturesFolder = root.appendingPathComponent("Captures")
        let captures = ((try? fm.contentsOfDirectory(at: capturesFolder, includingPropertiesForKeys: nil)) ?? [])
            .filter { ["png", "jpg", "jpeg"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }

        return AuxiliaryUserDataSnapshot(
            launcherItems: launcherItems,
            launcherLayoutState: layoutState,
            appUsage: appUsage,
            extraApps: extraApps,
            cachedApps: cachedApps,
            captures: captures
        )
    }

    private func applyAuxiliaryUserData(_ snapshot: AuxiliaryUserDataSnapshot) {
        if launcherLayoutState == .unloaded {
            launcherItems = snapshot.launcherItems
            launcherLayoutState = snapshot.launcherLayoutState
            launcherLayoutDirty = false
            if case .failed(let reason) = snapshot.launcherLayoutState {
                launcherDataNotice = text(
                    "启动台布局文件 launchpad.json 无法读取，已保留原文件且不会覆盖（\(reason)）。",
                    "launchpad.json could not be read and is preserved without overwriting (\(reason))."
                )
            }
        }
        if appUsage.isEmpty && !snapshot.appUsage.isEmpty {
            appUsage = snapshot.appUsage
        }
        if extraApps.isEmpty && !snapshot.extraApps.isEmpty {
            extraApps = snapshot.extraApps
        }
        if apps.isEmpty && !snapshot.cachedApps.isEmpty {
            apps = snapshot.cachedApps
            appIndex = Dictionary(snapshot.cachedApps.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
        if captures.isEmpty && !snapshot.captures.isEmpty {
            captures = snapshot.captures
        }
    }

    var english: Bool { preferences.english }
    func text(_ zh: String, _ en: String) -> String { english ? en : zh }
    func enabled(_ module: HubModule) -> Bool { preferences.enabled.contains(module) }
    func update(_ body: (inout HubPreferences) -> Void) {
        // Refuse silent mutations/writes when existing preferences.json is unreadable so we
        // never diverge from disk or silently activate modules on top of a corrupted file.
        guard !preferencesLoadFailed else { return }
        var value = preferences; body(&value)
        guard value != preferences else { return }
        if !onboardingBlocksPersistence {
            value.onboardingCompleted = true
        }
        preferences = value; preferencesChanged?(value)
        guard !onboardingBlocksPersistence else { return }
        if inFlightCommit != nil {
            // An onboarding commit is currently writing to disk. Record the dirty version
            // immediately without queuing an unmerged snapshot that could overwrite the commit;
            // commit completion or `flushPreferences()` will persist the exact merged result.
            let token = preferencesGate.nextVersion()
            latestPreferencesVersion = token.version
            preferencesDirty = true
            pendingSave?.cancel()
            pendingSave = nil
            return
        }
        if immediatePersistInFlight > 0 {
            concurrentEditDuringImmediatePersist = true
        }
        schedulePreferencesSave(value)
    }

    private func schedulePreferencesSave(_ value: HubPreferences) {
        let token = preferencesGate.nextVersion()
        latestPreferencesVersion = token.version
        preferencesDirty = true
        pendingSave?.cancel()
        let target = directory.appendingPathComponent("preferences.json")
        let writer = preferencesWriter
        let gate = preferencesGate
        let work = DispatchWorkItem { [weak self] in
            guard gate.isCurrent(generation: token.generation, version: token.version) else { return }
            let result: Result<Void, Error> = Result {
                let data = try JSONEncoder().encode(value)
                if let writer { try writer(data, target) }
                else {
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: target, options: .atomic)
                }
            }
            Task { @MainActor [weak self] in
                guard let self, gate.isGenerationCurrent(token.generation) else { return }
                switch result {
                case .success:
                    if token.version > self.persistedPreferencesVersion {
                        self.persistedPreferencesVersion = token.version
                    }
                    if self.persistedPreferencesVersion == self.latestPreferencesVersion {
                        self.preferencesDirty = false
                        self.preferencesSaveError = nil
                    }
                case .failure(let error):
                    self.preferencesDirty = true
                    self.preferencesSaveError = error.localizedDescription
                    self.report(error)
                }
            }
        }
        pendingSave = work; persistence.asyncAfter(deadline: .now() + .milliseconds(180), execute: work)
    }

    /// Atomically applies `body` to `preferences` in memory and immediately persists the latest
    /// snapshot on the background `persistence` serial queue (bypassing the 180ms interactive
    /// debounce without ever blocking the main thread).
    ///
    /// Concurrency & durability guarantees (Round 3 P1-1):
    /// - Refuses writes while `preferencesLoadFailed`, `onboardingBlocksPersistence`, or an
    ///   onboarding commit (`inFlightCommit`) is active.
    /// - Coordinates via `preferencesGate` on the single serial `persistence` queue so older
    ///   snapshots can never overwrite concurrent user edits (`language`, `dockIconSize`, etc.).
    /// - If a concurrent edit supersedes this queued write before disk I/O starts, re-captures
    ///   the merged latest snapshot and persists it immediately so both mutations land on disk.
    /// - Bounded asynchronously by `timeout`; failure or timeout leaves `preferencesDirty = true`
    ///   and never blocks the main thread or pops up a modal alert.
    func persistPreferencesImmediately(
        timeout: TimeInterval = 5.0,
        silentOnFailure: Bool = false,
        _ body: (inout HubPreferences) -> Void
    ) async -> FlushOutcome {
        guard !preferencesLoadFailed else {
            return .failed("Preferences are read-only because existing preferences.json could not be loaded.")
        }
        guard !onboardingBlocksPersistence else {
            return .failed("Onboarding is in progress.")
        }
        guard inFlightCommit == nil else {
            return .superseded
        }

        hadPreExistingUnsavedEditsBeforeImmediatePersist = preferencesDirty || pendingSave != nil
        concurrentEditDuringImmediatePersist = false
        immediatePersistInFlight += 1
        defer { immediatePersistInFlight = max(0, immediatePersistInFlight - 1) }

        var updated = preferences
        body(&updated)
        updated.onboardingCompleted = true
        if updated != preferences {
            preferences = updated
            preferencesChanged?(updated)
        }

        let deadline = Date().addingTimeInterval(max(0.01, timeout))
        let maxAttempts = 4
        for _ in 0..<maxAttempts {
            guard !preferencesLoadFailed else {
                return .failed("Preferences became read-only during persistence.")
            }
            guard !onboardingBlocksPersistence, inFlightCommit == nil else {
                return .superseded
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                preferencesDirty = true
                return .timedOut
            }
            let outcome = await persistLatestPreferencesOnce(
                snapshot: preferences,
                timeout: remaining,
                silentOnFailure: silentOnFailure
            )
            switch outcome {
            case .saved, .failed, .timedOut, .notNeeded:
                return outcome
            case .superseded:
                // A concurrent `update()` bumped `preferencesGate` before our queued write ran.
                // Loop and persist the merged `self.preferences` (which includes both edits).
                continue
            }
        }
        return .timedOut
    }

    /// Reverts an unpersisted automatic update check timestamp in memory when immediate
    /// persistence failed or timed out, WITHOUT discarding any concurrent user edits.
    ///
    /// Round 3 Supplement (P1-1):
    /// - When `mayHaveLateInFlightWrite == true` (persistence timed out while an underlying
    ///   disk write may still complete later on the serial `persistence` queue):
    ///   1. Cancels any pending debounced save that may have captured the stale timestamp.
    ///   2. Advances `preferencesGate.nextVersion()` and marks `preferencesDirty = true` so
    ///      the timed-out writer's late completion can NEVER match `latestPreferencesVersion`
    ///      or clear `preferencesDirty`, and `flushPreferences()` can NEVER return `.notNeeded`.
    ///   3. When the late writer finishes on the serial queue, its `@MainActor` completion
    ///      immediately triggers `scheduleImmediateCompensationSave()` using the live merged
    ///      `preferences` (preserving every concurrent user edit and any newer valid check).
    /// - When `mayHaveLateInFlightWrite == false` (write failed cleanly before touching disk):
    ///   preserves `preferencesDirty` & schedules a debounced save if any user edits were
    ///   pending; otherwise restores clean state so a silent background check disk error does
    ///   not trigger spurious quit warnings.
    func revertUnpersistedAutoUpdateAttempt(
        expected: Date,
        restoreTo previous: Date?,
        mayHaveLateInFlightWrite: Bool = false
    ) {
        guard !preferencesLoadFailed else { return }
        let didMutateMemory: Bool
        if preferences.lastAutoUpdateAttemptAt == expected {
            var restored = preferences
            restored.lastAutoUpdateAttemptAt = previous
            preferences = restored
            didMutateMemory = true
        } else {
            didMutateMemory = false
        }

        let hasOtherUnsavedUserEdits = hadPreExistingUnsavedEditsBeforeImmediatePersist
            || concurrentEditDuringImmediatePersist
            || pendingSave != nil

        if mayHaveLateInFlightWrite {
            // Advance version and cancel any debounced snapshot that captured `expected` so
            // neither the late timed-out writer nor an older debounced write can clear dirty
            // or leave stale `expected` on disk.
            if didMutateMemory || hasOtherUnsavedUserEdits {
                pendingSave?.cancel()
                pendingSave = nil
                let token = preferencesGate.nextVersion()
                latestPreferencesVersion = token.version
                preferencesDirty = true
            }
        } else if hasOtherUnsavedUserEdits {
            // Write failed without touching disk, but user had concurrent/prior edits:
            // re-schedule normal debounced persistence with the reverted timestamp + user edits.
            if inFlightCommit == nil && !onboardingBlocksPersistence {
                schedulePreferencesSave(preferences)
            }
        } else if didMutateMemory {
            // Disk was untouched and memory matches disk again.
            preferencesDirty = false
            preferencesSaveError = nil
        }
    }

    /// Reconciles `preferences.json` asynchronously on the serial `persistence` queue after
    /// a timed-out immediate write eventually finishes on disk with a stale snapshot.
    /// Runs at most once per late completion (zero polling, zero infinite retry loop) and
    /// always captures the latest live `preferences` & `preferencesWriter`.
    private func scheduleImmediateCompensationSave() {
        guard !preferencesLoadFailed,
              !onboardingBlocksPersistence,
              inFlightCommit == nil,
              immediatePersistInFlight == 0,
              preferencesDirty else {
            return
        }
        let snapshot = preferences
        let token = preferencesGate.nextVersion()
        latestPreferencesVersion = token.version
        preferencesDirty = true
        pendingSave?.cancel()
        pendingSave = nil

        let target = directory.appendingPathComponent("preferences.json")
        let writer = preferencesWriter
        let gate = preferencesGate

        persistence.async { [weak self] in
            let outcome: FlushOutcome
            if !gate.isCurrent(generation: token.generation, version: token.version) {
                outcome = .superseded
            } else {
                do {
                    let data = try JSONEncoder().encode(snapshot)
                    if let writer {
                        try writer(data, target)
                    } else {
                        try FileManager.default.createDirectory(
                            at: target.deletingLastPathComponent(),
                            withIntermediateDirectories: true
                        )
                        try data.write(to: target, options: .atomic)
                    }
                    outcome = .saved
                } catch {
                    outcome = .failed(error.localizedDescription)
                }
            }

            Task { @MainActor [weak self] in
                guard let self, gate.isGenerationCurrent(token.generation) else { return }
                switch outcome {
                case .saved:
                    if token.version > self.persistedPreferencesVersion {
                        self.persistedPreferencesVersion = token.version
                    }
                    if self.persistedPreferencesVersion == self.latestPreferencesVersion {
                        self.preferencesDirty = false
                        self.preferencesSaveError = nil
                    }
                case .failed(let msg):
                    if token.version >= self.persistedPreferencesVersion {
                        self.preferencesDirty = true
                        self.preferencesSaveError = msg
                    }
                case .superseded, .notNeeded, .timedOut:
                    break
                }
            }
        }
    }

    private func persistLatestPreferencesOnce(
        snapshot: HubPreferences,
        timeout: TimeInterval,
        silentOnFailure: Bool
    ) async -> FlushOutcome {
        let token = preferencesGate.nextVersion()
        latestPreferencesVersion = token.version
        preferencesDirty = true
        pendingSave?.cancel()
        pendingSave = nil

        let target = directory.appendingPathComponent("preferences.json")
        let writer = preferencesWriter
        let gate = preferencesGate

        return await withCheckedContinuation { continuation in
            var resumed = false
            var didTimeOut = false
            var timeoutTask: Task<Void, Never>?

            let finish: @MainActor (FlushOutcome) -> Void = { outcome in
                guard !resumed else { return }
                resumed = true
                timeoutTask?.cancel()
                timeoutTask = nil
                continuation.resume(returning: outcome)
            }

            timeoutTask = Task { @MainActor [weak self] in
                let ns = UInt64(max(0.005, timeout) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: ns)
                guard !Task.isCancelled else { return }
                didTimeOut = true
                if let self, gate.isGenerationCurrent(token.generation) {
                    self.preferencesDirty = true
                    self.preferencesSaveError = self.text("保存偏好设置超时，请重试。", "Saving preferences timed out. Please retry.")
                }
                finish(.timedOut)
            }

            persistence.async { [weak self] in
                let outcome: FlushOutcome
                var caughtError: Error?
                if !gate.isCurrent(generation: token.generation, version: token.version) {
                    outcome = .superseded
                } else {
                    do {
                        let data = try JSONEncoder().encode(snapshot)
                        if let writer {
                            try writer(data, target)
                        } else {
                            try FileManager.default.createDirectory(
                                at: target.deletingLastPathComponent(),
                                withIntermediateDirectories: true
                            )
                            try data.write(to: target, options: .atomic)
                        }
                        outcome = .saved
                    } catch {
                        caughtError = error
                        outcome = .failed(error.localizedDescription)
                    }
                }

                Task { @MainActor [weak self] in
                    if let self, gate.isGenerationCurrent(token.generation) {
                        if didTimeOut {
                            // This write already timed out and its caller aborted/reverted.
                            // NEVER clear `preferencesDirty` on a late completion!
                            // If the stale snapshot actually landed on disk (`.saved`), or if
                            // concurrent user edits are still dirty, immediately reconcile disk
                            // with the current merged `preferences` on the serial queue.
                            switch outcome {
                            case .saved:
                                if self.preferencesDirty {
                                    self.scheduleImmediateCompensationSave()
                                }
                            case .failed(let msg):
                                if self.preferencesDirty {
                                    self.preferencesSaveError = msg
                                    if self.hadPreExistingUnsavedEditsBeforeImmediatePersist || self.concurrentEditDuringImmediatePersist {
                                        self.scheduleImmediateCompensationSave()
                                    }
                                }
                            case .superseded:
                                if self.preferencesDirty && self.pendingSave == nil {
                                    self.scheduleImmediateCompensationSave()
                                }
                            case .notNeeded, .timedOut:
                                break
                            }
                        } else {
                            switch outcome {
                            case .saved:
                                if token.version > self.persistedPreferencesVersion {
                                    self.persistedPreferencesVersion = token.version
                                }
                                if self.persistedPreferencesVersion == self.latestPreferencesVersion {
                                    self.preferencesDirty = false
                                    self.preferencesSaveError = nil
                                }
                            case .failed(let msg):
                                if token.version >= self.persistedPreferencesVersion {
                                    self.preferencesDirty = true
                                    self.preferencesSaveError = msg
                                    if !silentOnFailure, let caughtError {
                                        self.report(caughtError)
                                    }
                                }
                            case .superseded, .notNeeded, .timedOut:
                                break
                            }
                        }
                    }
                    finish(outcome)
                }
            }
        }
    }

    /// Schedules an asynchronous, version-guarded save of the first-run onboarding draft to
    /// `onboarding-draft.json`. Never blocks the main thread, never swallows write errors,
    /// and never lets an older write clear the dirty flag for a newer user selection.
    func saveOnboardingDraft(_ draft: OnboardingDraft) {
        guard onboardingPending else { return }
        onboardingDraft = draft
        let token = draftGate.nextVersion()
        latestDraftVersion = token.version
        onboardingDraftDirty = true
        if preferences.language != draft.language {
            var updated = preferences
            updated.language = draft.language
            preferences = updated
        }
        pendingDraftSave?.cancel()
        let dir = directory
        let writer = draftWriter
        let gate = draftGate
        let work = DispatchWorkItem { [weak self] in
            guard gate.isCurrent(generation: token.generation, version: token.version) else { return }
            let result: Result<Void, Error> = Result {
                try OnboardingStorage.saveDraft(draft, in: dir, writer: writer)
            }
            Task { @MainActor [weak self] in
                guard let self, gate.isGenerationCurrent(token.generation) else { return }
                switch result {
                case .success:
                    if token.version > self.persistedDraftVersion {
                        self.persistedDraftVersion = token.version
                    }
                    if self.persistedDraftVersion == self.latestDraftVersion {
                        self.onboardingDraftDirty = false
                        self.draftSaveError = nil
                    }
                case .failure(let error):
                    // Keep dirty flag set so caller/UI knows disk does not have latest draft.
                    self.onboardingDraftDirty = true
                    self.draftSaveError = error.localizedDescription
                }
            }
        }
        pendingDraftSave = work
        persistence.asyncAfter(deadline: .now() + .milliseconds(80), execute: work)
    }

    /// Asynchronously flushes the latest first-run draft off the main thread and throws on
    /// write failure (used before restarting for permissions or manual retry).
    func flushOnboardingDraftNow(_ draft: OnboardingDraft? = nil) async throws {
        guard onboardingPending else { return }
        if let draft {
            onboardingDraft = draft
            if preferences.language != draft.language {
                var updated = preferences
                updated.language = draft.language
                preferences = updated
            }
        }
        guard let targetDraft = onboardingDraft else { return }
        let token = draftGate.nextVersion()
        latestDraftVersion = token.version
        onboardingDraftDirty = true
        pendingDraftSave?.cancel()
        pendingDraftSave = nil
        let dir = directory
        let writer = draftWriter
        let gate = draftGate

        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                persistence.async {
                    guard gate.isCurrent(generation: token.generation, version: token.version) else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        try OnboardingStorage.saveDraft(targetDraft, in: dir, writer: writer)
                        continuation.resume(returning: ())
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
            guard gate.isGenerationCurrent(token.generation),
                  gate.isCurrent(generation: token.generation, version: token.version) else {
                throw CancellationError()
            }
            if token.version > persistedDraftVersion {
                persistedDraftVersion = token.version
            }
            if persistedDraftVersion == latestDraftVersion {
                onboardingDraftDirty = false
                draftSaveError = nil
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if gate.isGenerationCurrent(token.generation) {
                onboardingDraftDirty = true
                draftSaveError = error.localizedDescription
            }
            throw PreferencesProtectionError.draftPersistenceFailed(error.localizedDescription)
        }
    }

    /// Schedules an asynchronous, version-guarded save of a Settings re-run draft to
    /// `onboarding-rerun-draft.json`, keeping `preferences.json` completely untouched.
    func saveRerunDraft(_ draft: OnboardingRerunDraft) {
        guard !onboardingPending else { return }
        rerunDraft = draft
        let token = rerunDraftGate.nextVersion()
        latestRerunDraftVersion = token.version
        rerunDraftDirty = true
        pendingRerunDraftSave?.cancel()
        let dir = directory
        let writer = draftWriter
        let gate = rerunDraftGate
        let work = DispatchWorkItem { [weak self] in
            guard gate.isCurrent(generation: token.generation, version: token.version) else { return }
            let result: Result<Void, Error> = Result {
                try OnboardingStorage.saveRerunDraft(draft, in: dir, writer: writer)
            }
            Task { @MainActor [weak self] in
                guard let self, gate.isGenerationCurrent(token.generation) else { return }
                switch result {
                case .success:
                    if token.version > self.persistedRerunDraftVersion {
                        self.persistedRerunDraftVersion = token.version
                    }
                    if self.persistedRerunDraftVersion == self.latestRerunDraftVersion {
                        self.rerunDraftDirty = false
                        self.draftSaveError = nil
                    }
                case .failure(let error):
                    self.rerunDraftDirty = true
                    self.draftSaveError = error.localizedDescription
                }
            }
        }
        pendingRerunDraftSave = work
        persistence.asyncAfter(deadline: .now() + .milliseconds(80), execute: work)
    }

    /// Asynchronously flushes the re-run draft before restarting Wisp for permissions.
    func flushRerunDraftNow(_ draft: OnboardingRerunDraft? = nil) async throws {
        if let draft { rerunDraft = draft }
        guard let targetDraft = rerunDraft else { return }
        let token = rerunDraftGate.nextVersion()
        latestRerunDraftVersion = token.version
        rerunDraftDirty = true
        pendingRerunDraftSave?.cancel()
        pendingRerunDraftSave = nil
        let dir = directory
        let writer = draftWriter
        let gate = rerunDraftGate

        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                persistence.async {
                    guard gate.isCurrent(generation: token.generation, version: token.version) else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        try OnboardingStorage.saveRerunDraft(targetDraft, in: dir, writer: writer)
                        continuation.resume(returning: ())
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
            guard gate.isGenerationCurrent(token.generation),
                  gate.isCurrent(generation: token.generation, version: token.version) else {
                throw CancellationError()
            }
            if token.version > persistedRerunDraftVersion {
                persistedRerunDraftVersion = token.version
            }
            if persistedRerunDraftVersion == latestRerunDraftVersion {
                rerunDraftDirty = false
                draftSaveError = nil
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if gate.isGenerationCurrent(token.generation) {
                rerunDraftDirty = true
                draftSaveError = error.localizedDescription
            }
            throw PreferencesProtectionError.draftPersistenceFailed(error.localizedDescription)
        }
    }

    /// Cancels any pending re-run draft write and removes `onboarding-rerun-draft.json` off-thread.
    func clearRerunDraft() {
        rerunDraftGate.invalidate()
        pendingRerunDraftSave?.cancel()
        pendingRerunDraftSave = nil
        rerunDraft = nil
        rerunDraftDirty = false
        draftSaveError = nil
        let dir = directory
        persistence.async {
            OnboardingStorage.clearRerunDraft(in: dir)
        }
    }

    /// Asynchronously writes committed preferences on the background persistence queue.
    /// Strictly refuses to overwrite an unreadable existing `preferences.json`.
    /// Preserves concurrent `update()` edits made while the write is in flight via three-way
    /// field merging, and coordinates with `flushPreferences()` so exit drains never overwrite
    /// a committed configuration with a stale pre-commit snapshot.
    /// On failure, preserves original files, pending state, live edits, and drafts for safe retry.
    func commitOnboarding(_ nextPreferences: HubPreferences) async throws {
        if preferencesLoadFailed {
            let reason = preferencesLoadFailureReason ?? "unreadable preferences.json"
            throw PreferencesProtectionError.unreadableExistingPreferences(reason)
        }
        pendingSave?.cancel()
        pendingSave = nil
        pendingDraftSave?.cancel()
        pendingDraftSave = nil
        pendingRerunDraftSave?.cancel()
        pendingRerunDraftSave = nil

        var committed = nextPreferences
        committed.onboardingCompleted = true
        let baseSnapshot = preferences
        let target = directory.appendingPathComponent("preferences.json")
        let dir = directory
        let writer = preferencesWriter
        let prefToken = preferencesGate.nextVersion()
        latestPreferencesVersion = prefToken.version

        let commit = InFlightOnboardingCommit(
            token: prefToken,
            basePreferences: baseSnapshot,
            targetPreferences: committed
        )
        inFlightCommit = commit
        let writeLatch = commit.writeLatch

        let auxSnapshot: AuxiliaryUserDataSnapshot
        do {
            auxSnapshot = try await withCheckedThrowingContinuation { continuation in
                persistence.async {
                    do {
                        let data = try JSONEncoder().encode(committed)
                        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        if let writer {
                            try writer(data, target)
                        } else {
                            try data.write(to: target, options: .atomic)
                        }
                        writeLatch.complete(.saved)
                        let aux = Self.loadAuxiliaryUserData(from: dir)
                        continuation.resume(returning: aux)
                    } catch {
                        writeLatch.complete(.failed(error.localizedDescription))
                        continuation.resume(throwing: error)
                    }
                }
            }
        } catch {
            if inFlightCommit?.id == commit.id {
                inFlightCommit = nil
            }
            preferencesSaveError = error.localizedDescription
            if !onboardingBlocksPersistence && preferencesDirty {
                schedulePreferencesSave(preferences)
            }
            throw error
        }

        // Write succeeded: keep `inFlightCommit` active through draft cleanup AND final
        // memory/dirty-state reconciliation so an interleaved `flushPreferences()` or exit
        // delegate drain can NEVER see `inFlightCommit == nil` while `preferences` still
        // holds the stale pre-commit snapshot.
        // Invalidate both draft gates BEFORE removing draft files so no previously queued
        // or in-flight delayed draft task can recreate a stale draft.
        draftGate.invalidate()
        rerunDraftGate.invalidate()
        onboardingDraft = nil
        onboardingDraftDirty = false
        rerunDraft = nil
        rerunDraftDirty = false
        draftSaveError = nil
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            persistence.async {
                OnboardingStorage.clearDraft(in: dir)
                OnboardingStorage.clearRerunDraft(in: dir)
                continuation.resume(returning: ())
            }
        }

        let liveAfterWrite = preferences
        let finalPreferences = OnboardingStorage.mergedConcurrentPreferences(
            base: baseSnapshot,
            committed: committed,
            latest: liveAfterWrite
        )

        if prefToken.version > persistedPreferencesVersion {
            persistedPreferencesVersion = prefToken.version
        }

        applyAuxiliaryUserData(auxSnapshot)
        onboardingPending = false
        onboardingBlocksPersistence = false
        preferences = finalPreferences

        if finalPreferences != committed {
            // Concurrent edits landed while the commit write was in flight. Unless an
            // interleaved `flushPreferences()` already persisted this exact merged state,
            // schedule persistence of `finalPreferences` so both auto-save and exit flush
            // write the merged result rather than reverting to `committed`.
            let alreadyFlushedExact = (
                commit.flushedMergedPreferences == finalPreferences &&
                commit.flushedMergedVersion == latestPreferencesVersion &&
                persistedPreferencesVersion == latestPreferencesVersion
            )
            if alreadyFlushedExact {
                preferencesDirty = false
                preferencesSaveError = nil
            } else {
                schedulePreferencesSave(finalPreferences)
            }
        } else if persistedPreferencesVersion == latestPreferencesVersion {
            preferencesDirty = false
            preferencesSaveError = nil
        }

        if inFlightCommit?.id == commit.id {
            inFlightCommit = nil
        }
        preferencesChanged?(finalPreferences)
    }

    /// Reveals `preferences.json` (or the support folder if missing) in Finder for manual inspection.
    func revealPreferencesInFinder() {
        let prefsURL = OnboardingStorage.preferencesURL(in: directory)
        if FileManager.default.fileExists(atPath: prefsURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([prefsURL])
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([directory])
        }
    }

    /// Safe recovery for corrupted `preferences.json`: creates a byte-verified timestamped
    /// backup copy first, writes a clean configuration atomically, and loads independent
    /// user data (`launchpad.json`, `usage.json`, `extra-apps.json`, `Captures/`) BEFORE
    /// releasing protection or notifying services so existing layouts are never overwritten.
    @discardableResult
    func backupCorruptedPreferencesAndRecover(with replacement: HubPreferences? = nil) async throws -> URL {
        let dir = directory
        let writer = preferencesWriter
        var next = replacement ?? HubPreferences()
        next.onboardingCompleted = true
        next.hidesSystemDock = false
        let target = OnboardingStorage.preferencesURL(in: dir)
        let prefToken = preferencesGate.nextVersion()
        latestPreferencesVersion = prefToken.version

        let (backupURL, auxSnapshot): (URL, AuxiliaryUserDataSnapshot) = try await withCheckedThrowingContinuation { continuation in
            persistence.async {
                do {
                    let backup = try OnboardingStorage.backupCorruptedPreferences(in: dir)
                    let data = try JSONEncoder().encode(next)
                    if let writer {
                        try writer(data, target)
                    } else {
                        try data.write(to: target, options: .atomic)
                    }
                    OnboardingStorage.clearDraft(in: dir)
                    OnboardingStorage.clearRerunDraft(in: dir)
                    let aux = Self.loadAuxiliaryUserData(from: dir)
                    continuation.resume(returning: (backup, aux))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        draftGate.invalidate()
        rerunDraftGate.invalidate()
        if prefToken.version > persistedPreferencesVersion {
            persistedPreferencesVersion = prefToken.version
        }
        if persistedPreferencesVersion == latestPreferencesVersion {
            preferencesDirty = false
            preferencesSaveError = nil
        }
        // Apply independent user data BEFORE enabling services via preferencesChanged.
        applyAuxiliaryUserData(auxSnapshot)
        preferencesLoadFailed = false
        preferencesLoadFailureReason = nil
        onboardingPending = false
        onboardingBlocksPersistence = false
        onboardingDraft = nil
        onboardingDraftDirty = false
        rerunDraft = nil
        rerunDraftDirty = false
        draftSaveError = nil
        preferences = next
        preferencesChanged?(next)
        return backupURL
    }

    /// Bounded persistence drain for termination and explicit tests.
    /// Explicitly distinguishes saved, superseded, failed, and timedOut using thread-safe
    /// synchronization; NEVER clears dirty flags when timed out or failed, and reconciles
    /// late completions safely without overwriting newer versions.
    @discardableResult
    func flushPreferences() -> FlushOutcome {
        pendingSave?.cancel()
        pendingSave = nil
        pendingDraftSave?.cancel()
        pendingDraftSave = nil
        pendingRerunDraftSave?.cancel()
        pendingRerunDraftSave = nil
        let hadPendingLauncher = pendingLauncherSave != nil
        pendingLauncherSave?.cancel()
        pendingLauncherSave = nil

        // If an onboarding commit write is currently in flight, wait (bounded by `flushTimeout`)
        // for it to settle BEFORE deciding what to flush so an exit drain can NEVER overwrite
        // the newly committed configuration with a stale pre-commit snapshot.
        if let commit = inFlightCommit {
            guard let commitOutcome = commit.writeLatch.wait(timeout: flushTimeout) else {
                preferencesDirty = true
                preferencesSaveError = text("保存偏好设置超时，请重试。", "Saving preferences timed out. Please retry.")
                return .timedOut
            }
            switch commitOutcome {
            case .saved:
                if commit.token.version > persistedPreferencesVersion {
                    persistedPreferencesVersion = commit.token.version
                }
                let merged = OnboardingStorage.mergedConcurrentPreferences(
                    base: commit.basePreferences,
                    committed: commit.targetPreferences,
                    latest: preferences
                )
                let shouldWriteLauncher = launcherLayoutState.isWritable && (launcherLayoutDirty || hadPendingLauncher)
                if merged == commit.targetPreferences {
                    // Disk already holds the committed preferences (which supersede any older
                    // pre-commit dirty snapshot). Never overwrite disk with stale `preferences`.
                    if persistedPreferencesVersion == latestPreferencesVersion {
                        preferencesDirty = false
                        preferencesSaveError = nil
                    }
                    guard shouldWriteLauncher else { return .saved }
                    return flushPreferencesAndLauncher(
                        writePreferences: nil,
                        writeLauncher: true,
                        forCommit: nil
                    )
                }
                // Concurrent edits happened while commit was writing: persist the merged result.
                return flushPreferencesAndLauncher(
                    writePreferences: merged,
                    writeLauncher: shouldWriteLauncher,
                    forCommit: commit
                )
            case .failed(let msg):
                if onboardingBlocksPersistence {
                    preferencesSaveError = msg
                    return .failed(msg)
                }
                // Re-run commit failed; fall through if there are pre-commit/live edits to flush,
                // otherwise report the failure so caller can retry.
                if !preferencesDirty {
                    preferencesSaveError = msg
                    return .failed(msg)
                }
            case .superseded, .notNeeded, .timedOut:
                break
            }
        }

        if onboardingBlocksPersistence {
            guard onboardingDraftDirty, let draft = onboardingDraft else { return .notNeeded }
            let token = draftGate.nextVersion()
            latestDraftVersion = token.version
            let dir = directory
            let writer = draftWriter
            let gate = draftGate
            let box = SynchronizedBox<FlushOutcome>(.timedOut)
            let done = DispatchSemaphore(value: 0)
            persistence.async { [weak self] in
                let outcome: FlushOutcome
                if !gate.isCurrent(generation: token.generation, version: token.version) {
                    outcome = .superseded
                } else {
                    do {
                        try OnboardingStorage.saveDraft(draft, in: dir, writer: writer)
                        outcome = .saved
                    } catch {
                        outcome = .failed(error.localizedDescription)
                    }
                }
                box.set(outcome)
                done.signal()
                Task { @MainActor [weak self] in
                    guard let self, gate.isGenerationCurrent(token.generation) else { return }
                    switch outcome {
                    case .saved:
                        if token.version > self.persistedDraftVersion {
                            self.persistedDraftVersion = token.version
                        }
                        if self.persistedDraftVersion == self.latestDraftVersion {
                            self.onboardingDraftDirty = false
                            self.draftSaveError = nil
                        }
                    case .failed(let msg):
                        if token.version >= self.persistedDraftVersion {
                            self.onboardingDraftDirty = true
                            self.draftSaveError = msg
                        }
                    case .superseded, .notNeeded, .timedOut:
                        break
                    }
                }
            }
            let waitResult = done.wait(timeout: .now() + flushTimeout)
            if waitResult == .timedOut {
                onboardingDraftDirty = true
                draftSaveError = text("保存进度超时，请重试。", "Saving setup progress timed out. Please retry.")
                return .timedOut
            }
            let outcome = box.get()
            switch outcome {
            case .saved:
                if token.version > persistedDraftVersion { persistedDraftVersion = token.version }
                if persistedDraftVersion == latestDraftVersion {
                    onboardingDraftDirty = false
                    draftSaveError = nil
                }
            case .failed(let msg):
                onboardingDraftDirty = true
                draftSaveError = msg
            case .superseded, .notNeeded, .timedOut:
                break
            }
            return outcome
        }

        if rerunDraftDirty, let draft = rerunDraft {
            let token = rerunDraftGate.nextVersion()
            latestRerunDraftVersion = token.version
            let dir = directory
            let writer = draftWriter
            let gate = rerunDraftGate
            let box = SynchronizedBox<FlushOutcome>(.timedOut)
            let done = DispatchSemaphore(value: 0)
            persistence.async { [weak self] in
                let outcome: FlushOutcome
                if !gate.isCurrent(generation: token.generation, version: token.version) {
                    outcome = .superseded
                } else {
                    do {
                        try OnboardingStorage.saveRerunDraft(draft, in: dir, writer: writer)
                        outcome = .saved
                    } catch {
                        outcome = .failed(error.localizedDescription)
                    }
                }
                box.set(outcome)
                done.signal()
                Task { @MainActor [weak self] in
                    guard let self, gate.isGenerationCurrent(token.generation) else { return }
                    switch outcome {
                    case .saved:
                        if token.version > self.persistedRerunDraftVersion {
                            self.persistedRerunDraftVersion = token.version
                        }
                        if self.persistedRerunDraftVersion == self.latestRerunDraftVersion {
                            self.rerunDraftDirty = false
                            self.draftSaveError = nil
                        }
                    case .failed(let msg):
                        if token.version >= self.persistedRerunDraftVersion {
                            self.rerunDraftDirty = true
                            self.draftSaveError = msg
                        }
                    case .superseded, .notNeeded, .timedOut:
                        break
                    }
                }
            }
            let waitResult = done.wait(timeout: .now() + flushTimeout)
            if waitResult == .timedOut {
                rerunDraftDirty = true
                draftSaveError = text("保存重新配置进度超时，请重试。", "Saving setup progress timed out. Please retry.")
                return .timedOut
            }
            let outcome = box.get()
            switch outcome {
            case .saved:
                if token.version > persistedRerunDraftVersion { persistedRerunDraftVersion = token.version }
                if persistedRerunDraftVersion == latestRerunDraftVersion {
                    rerunDraftDirty = false
                    draftSaveError = nil
                }
            case .failed(let msg):
                rerunDraftDirty = true
                draftSaveError = msg
            case .superseded, .notNeeded, .timedOut:
                break
            }
            if outcome != .saved { return outcome }
        }

        guard !preferencesLoadFailed else { return .notNeeded }
        let shouldWritePrefs = preferencesDirty
        let shouldWriteLauncher = launcherLayoutState.isWritable && (launcherLayoutDirty || hadPendingLauncher)
        guard shouldWritePrefs || shouldWriteLauncher else { return .notNeeded }

        return flushPreferencesAndLauncher(
            writePreferences: shouldWritePrefs ? preferences : nil,
            writeLauncher: shouldWriteLauncher,
            forCommit: nil
        )
    }

    private func flushPreferencesAndLauncher(
        writePreferences value: HubPreferences?,
        writeLauncher shouldWriteLauncher: Bool,
        forCommit commit: InFlightOnboardingCommit?
    ) -> FlushOutcome {
        let shouldWritePrefs = value != nil
        let prefToken = shouldWritePrefs ? preferencesGate.nextVersion() : nil
        if let prefToken { latestPreferencesVersion = prefToken.version }
        let target = directory.appendingPathComponent("preferences.json")
        let items = launcherItems
        let layout = directory.appendingPathComponent("launchpad.json")
        let writer = preferencesWriter
        let gate = preferencesGate
        let box = SynchronizedBox<FlushOutcome>(.timedOut)
        let done = DispatchSemaphore(value: 0)
        let commitID = commit?.id
        persistence.async { [weak self] in
            let outcome: FlushOutcome
            if let prefToken, !gate.isCurrent(generation: prefToken.generation, version: prefToken.version) {
                outcome = .superseded
            } else {
                do {
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if let value {
                        let data = try JSONEncoder().encode(value)
                        if let writer { try writer(data, target) }
                        else { try data.write(to: target, options: .atomic) }
                    }
                    if shouldWriteLauncher {
                        let data = try JSONEncoder().encode(items)
                        try data.write(to: layout, options: .atomic)
                    }
                    outcome = .saved
                } catch {
                    outcome = .failed(error.localizedDescription)
                }
            }
            box.set(outcome)
            done.signal()
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch outcome {
                case .saved:
                    if let prefToken, gate.isGenerationCurrent(prefToken.generation) {
                        if prefToken.version > self.persistedPreferencesVersion {
                            self.persistedPreferencesVersion = prefToken.version
                        }
                        if self.persistedPreferencesVersion == self.latestPreferencesVersion {
                            self.preferencesDirty = false
                            self.preferencesSaveError = nil
                        }
                        if let commitID, let activeCommit = self.inFlightCommit, activeCommit.id == commitID, let value {
                            activeCommit.flushedMergedPreferences = value
                            activeCommit.flushedMergedVersion = prefToken.version
                        }
                    }
                    if shouldWriteLauncher && self.pendingLauncherSave == nil {
                        self.launcherLayoutDirty = false
                    }
                case .failed(let msg):
                    if shouldWritePrefs {
                        self.preferencesDirty = true
                        self.preferencesSaveError = msg
                    }
                case .superseded, .notNeeded, .timedOut:
                    break
                }
            }
        }
        let waitResult = done.wait(timeout: .now() + flushTimeout)
        if waitResult == .timedOut {
            if shouldWritePrefs {
                preferencesDirty = true
                preferencesSaveError = text("保存偏好设置超时，请重试。", "Saving preferences timed out. Please retry.")
            }
            return .timedOut
        }
        let outcome = box.get()
        switch outcome {
        case .saved:
            if let prefToken {
                if prefToken.version > persistedPreferencesVersion { persistedPreferencesVersion = prefToken.version }
                if persistedPreferencesVersion == latestPreferencesVersion {
                    preferencesDirty = false
                    preferencesSaveError = nil
                }
                if let commit, let value {
                    commit.flushedMergedPreferences = value
                    commit.flushedMergedVersion = prefToken.version
                }
            }
            if shouldWriteLauncher { launcherLayoutDirty = false }
        case .failed(let msg):
            if shouldWritePrefs {
                preferencesDirty = true
                preferencesSaveError = msg
            }
        case .superseded, .notNeeded, .timedOut:
            break
        }
        return outcome
    }
    func setEnabled(_ module: HubModule, _ enabled: Bool) {
        update { if enabled { $0.enabled.insert(module) } else { $0.enabled.remove(module) } }
    }
    func binding<T>(_ keyPath: WritableKeyPath<HubPreferences, T>) -> Binding<T> {
        Binding(get: { self.preferences[keyPath: keyPath] }, set: { value in self.update { $0[keyPath: keyPath] = value } })
    }
    func moduleBinding(_ module: HubModule) -> Binding<Bool> {
        Binding(get: { self.enabled(module) }, set: { self.setEnabled(module, $0) })
    }
    /// The binding currently in force, including the shipped default.
    func shortcut(_ action: ShortcutAction) -> KeyCombo { preferences.shortcut(action) }
    func isCustomized(_ action: ShortcutAction) -> Bool { preferences.isCustomized(action) }
    func setShortcut(_ action: ShortcutAction, to combo: KeyCombo) { update { $0.setShortcut(action, to: combo) } }
    func resetShortcut(_ action: ShortcutAction) { update { $0.resetShortcut(action) } }
    func resetAllShortcuts() { update { $0.shortcuts.removeAll() } }
    /// Every binding problem that can be seen without asking the system, plus
    /// the ones registration already rejected.
    func shortcutProblems() -> [ShortcutConflict] {
        var seen = Set(shortcutConflicts.map(\.id))
        var result = shortcutConflicts
        for conflict in ShortcutInspector.conflicts(preferences) where seen.insert(conflict.id).inserted {
            result.append(conflict)
        }
        return result
    }
    func saveLauncher(_ items: [LauncherItem]) {
        // Never overwrite an unloaded or unreadable launchpad.json!
        if !launcherLayoutState.isWritable {
            // Standalone tests creating HubState on a brand-new directory with no preferences.json
            // may directly call saveLauncher without onboarding; only allow if file is absent.
            let layoutPath = directory.appendingPathComponent("launchpad.json").path
            if launcherLayoutState == .unloaded && !FileManager.default.fileExists(atPath: layoutPath) {
                launcherLayoutState = .loadedEmpty
            } else {
                return
            }
        }
        guard items != launcherItems else { return }
        launcherItems = items
        launcherLayoutState = items.isEmpty ? .loadedEmpty : .loaded
        launcherLayoutDirty = true
        pendingLauncherSave?.cancel()
        let target = directory.appendingPathComponent("launchpad.json")
        let work = DispatchWorkItem { [weak self] in
            do {
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(items).write(to: target, options: .atomic)
                Task { @MainActor [weak self] in
                    if self?.pendingLauncherSave == nil {
                        self?.launcherLayoutDirty = false
                    }
                }
            }
            catch { Task { @MainActor in self?.report(error) } }
        }
        pendingLauncherSave = work
        persistence.asyncAfter(deadline: .now() + .milliseconds(80), execute: work)
    }
    func pin(_ app: InstalledApp) {
        update { if $0.pinnedApps.contains(app.id) { $0.pinnedApps.removeAll { $0 == app.id } } else { $0.pinnedApps.append(app.id) } }
    }
    /// Item-level operations. `pinnedApps` is a projection of `dockItems`, so anything
    /// that has to land next to a spacer or a stack works on the list itself.
    func moveDockItem(id: String, before target: String?, after: Bool) {
        update {
            let order = $0.dockItemOrder.isEmpty ? $0.dockItems.map(\.id) : $0.dockItemOrder
            $0.dockItems = DockLayout.moving(id: id, before: target, after: after, into: $0.dockItems)
            $0.dockItemOrder = DockOrdering.inserting(id, before: target, into: order, after: after)
        }
    }
    /// Both native and provider drops share one payload decoder. Folder/spacer ids
    /// must never be interpreted as app bundle identifiers.
    @discardableResult func placeDockPayload(_ payload: String, before target: String?, after: Bool) -> Bool {
        guard !preferences.dockLocked else { return false }
        let target = target.map { value in
            value.hasPrefix("app:") || value.hasPrefix("stack:") || value.hasPrefix("spacer:") ? value : DockLayout.appItemID(for: value)
        }
        let itemID = preferences.dockItems.contains(where: { $0.id == payload }) ? payload : DockLayout.appItemID(for: payload)
        if preferences.dockItems.contains(where: { $0.id == itemID }) {
            moveDockItem(id: itemID, before: target, after: after)
            return true
        }
        let appID = payload.hasPrefix("app:") ? String(payload.dropFirst(4)) : payload
        guard appIndex[appID] != nil || extraApps.contains(where: { $0.id == appID }) else { return false }
        insertApp(id: appID, before: target, after: after)
        return true
    }
    /// Save the exact rendered order, including unpinned running applications.
    /// Only the dragged app becomes pinned; its running neighbours stay unpinned.
    @discardableResult func reorderDockPayload(_ payload: String, before target: String?, after: Bool, visible: [DockItem]) -> Bool {
        guard !preferences.dockLocked else { return false }
        let source = visible.first(where: { $0.id == payload || ($0.kind == .app && $0.value == payload) })
        guard let source else { return false }
        if source.id == target { return true }
        let ordered = DockLayout.moving(id: source.id, before: target, after: after, into: visible)
        update { p in
            var persistent = Set(p.dockItems.map(\.id))
            persistent.insert(source.id)
            p.dockItems = ordered.filter { persistent.contains($0.id) }
            p.dockItemOrder = ordered.map(\.id)
            p.dockAppOrder = DockLayout.appIDs(ordered)
        }
        return true
    }
    func removeDockItem(id: String) {
        update { $0.dockItems = DockLayout.removing(id: id, from: $0.dockItems); $0.dockItemOrder.removeAll { $0 == id } }
    }
    /// Adds an app at a position, or moves it there when it is already on the bar.
    func insertApp(id: String, before target: String?, after: Bool) {
        update { preferences in
            let item = DockItem(app: id)
            let order = preferences.dockItemOrder.isEmpty ? preferences.dockItems.map(\.id) : preferences.dockItemOrder
            preferences.dockItemOrder = DockOrdering.inserting(item.id, before: target, into: order, after: after)
            if preferences.dockItems.contains(where: { $0.id == item.id }) {
                preferences.dockItems = DockLayout.moving(id: item.id, before: target, after: after, into: preferences.dockItems)
                return
            }
            var items = preferences.dockItems
            if let target, let index = items.firstIndex(where: { $0.id == target }) {
                items.insert(item, at: index + (after ? 1 : 0))
            } else { items.append(item) }
            preferences.dockItems = items
        }
    }
    func addSpacer(_ variant: DockSpacer, before target: String?, after: Bool) {
        update { preferences in
            let item = DockItem(spacer: variant)
            var items = preferences.dockItems
            if let target, let index = items.firstIndex(where: { $0.id == target }) {
                items.insert(item, at: index + (after ? 1 : 0))
            } else { items.append(item) }
            preferences.dockItems = items
        }
    }
    /// Dropping an app onto the bar or onto one of its icons. `before` is the
    /// icon it was dropped on, or nil for "at the end".
    func pin(id: String, before target: String?, after: Bool = false, visibleOrder: [String]? = nil) {
        update {
            $0.pinnedApps = DockOrdering.inserting(id, before: target, into: $0.pinnedApps, after: after)
            if let visibleOrder {
                let ordered = DockOrdering.inserting(id, before: target, into: visibleOrder, after: after)
                let seen = Set(ordered)
                $0.dockAppOrder = ordered + $0.dockAppOrder.filter { !seen.contains($0) }
            }
        }
    }
    func report(_ error: Error) { notice = error.localizedDescription }
    func noteAppUsage(_ id: String) {
        appUsage[id] = Date()
        let value = appUsage, target = directory.appendingPathComponent("usage.json")
        Task.detached(priority: .utility) { if let data = try? JSONEncoder().encode(value) { try? data.write(to: target, options: .atomic) } }
    }
    func loadCaptureHistory() {
        let folder = directory.appendingPathComponent("Captures")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        captures = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { ["png", "jpg", "jpeg"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
}

struct InstalledApp: Identifiable, Equatable, Codable, @unchecked Sendable {
    let id: String
    let name: String
    let url: URL
    let addedAt: Date?
    let category: String?
    private let searchTerms: [String]
    init(id: String, name: String, url: URL, addedAt: Date? = nil, category: String? = nil) {
        self.id = id; self.name = name; self.url = url
        self.addedAt = addedAt; self.category = category
        let latin = name.applyingTransform(.toLatin, reverse: false)?.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current) ?? ""
        searchTerms = [name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current), id.lowercased(), latin.replacingOccurrences(of: " ", with: ""), latin.split(separator: " ").compactMap(\.first).map(String.init).joined()]
    }
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    @MainActor var icon: NSImage { NSWorkspace.shared.icon(forFile: url.path) }
    func matches(_ query: String) -> Bool {
        let q = query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current).replacingOccurrences(of: " ", with: "")
        if q.isEmpty { return true }
        return searchTerms.contains { $0.contains(q) }
    }
}

@MainActor
final class ApplicationCatalog {
    let state: HubState
    private var observers: [NSObjectProtocol] = []
    private var generation = 0
    init(state: HubState) { self.state = state }
    func start() {
        guard observers.isEmpty else { return }
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didActivateApplicationNotification] {
            observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let running = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let id = running?.bundleIdentifier
                Task { @MainActor in
                    guard let self else { return }
                    if name == NSWorkspace.didActivateApplicationNotification {
                        if let id, self.state.appIndex[id] != nil { self.state.noteAppUsage(id) }
                        return
                    }
                    if name == NSWorkspace.didLaunchApplicationNotification, let id, self.state.appIndex[id] != nil { return }
                    self.refresh()
                }
            })
        }
        refresh()
    }
    func stop() { generation += 1; observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }; observers.removeAll(); state.isScanning = false; state.apps = [] }
    func refresh() {
        guard !state.isScanning else { return }; state.isScanning = true
        let revision = generation
        let additionalRoots = state.preferences.launcher.sourceFolders
        Task {
            let scan: @Sendable () -> [InstalledApp] = {
                var found: [String: InstalledApp] = [:]
                let roots = ["/Applications", "/System/Applications", NSHomeDirectory() + "/Applications", "/System/Library/CoreServices/Finder.app"] + additionalRoots
                func add(_ url: URL) {
                    guard let bundle = Bundle(url: url), let info = bundle.infoDictionary,
                          !(info["LSBackgroundOnly"] as? Bool ?? false) else { return }
                    let id = bundle.bundleIdentifier ?? url.path
                    guard id != Bundle.main.bundleIdentifier else { return }
                    let name = (bundle.localizedInfoDictionary?["CFBundleDisplayName"] as? String) ?? (bundle.localizedInfoDictionary?["CFBundleName"] as? String) ?? (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String) ?? url.deletingPathExtension().lastPathComponent
                    if found[id] == nil {
                        let dates = try? url.resourceValues(forKeys: [.addedToDirectoryDateKey, .creationDateKey])
                        found[id] = InstalledApp(id: id, name: name, url: url, addedAt: dates?.addedToDirectoryDate ?? dates?.creationDate, category: info["LSApplicationCategoryType"] as? String)
                    }
                }
                for root in roots {
                    let url = URL(fileURLWithPath: root)
                    if url.pathExtension == "app" { add(url); continue }
                    guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
                    for case let item as URL in e where item.pathExtension == "app" { add(item) }
                }
                return found.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            }
            let result = await Task.detached(priority: .utility, operation: scan).value
            guard generation == revision else { return }
            // Equality of InstalledApp intentionally compares identity elsewhere;
            // metadata/name changes must still refresh the launcher's sorting index.
            state.apps = result
            // Hidden apps leave the grid but stay installed, so they are removed
            // from the available set rather than from the scan. Never reconcile/write
            // when launchpad.json has not been safely loaded (e.g. unreadable layout).
            if state.launcherLayoutState.isWritable {
                state.saveLauncher(LauncherOrganizer.reconcile(state.launcherItems, available: result.map(\.id) + state.extraApps.map(\.id)))
            }
            state.isScanning = false
            let cache = state.directory.appendingPathComponent("application-index.json")
            Task.detached(priority: .utility) { if let data = try? JSONEncoder().encode(result) { try? data.write(to: cache, options: .atomic) } }
        }
    }
}

enum HubFailure: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}
