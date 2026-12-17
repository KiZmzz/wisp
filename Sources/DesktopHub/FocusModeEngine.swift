import AppKit
import SwiftUI
import Combine
import HubCore
import OSLog

/// Focus mode: keep one application and hide the others until it ends.
///
/// Evidence from Glide3 3.4.0 (`glide3.focus-mode`, `FocusModeEngine`, `FocusHiddenApplication`,
/// `FocusRecoveryFile`, "focus mode ended") describes this shape: a set of applications
/// hidden on entry, a recovery file so a crash cannot strand them, and an explicit end
/// that unhides them.
///
/// ### Why this is a state machine and not a loop
///
/// The previous version waited for hides with `usleep` on the main actor: up to 1.2 s to
/// enter and up to 0.9 s per application to leave. That blocks the very notifications it
/// was waiting for, delays the next keystroke, and — measured in the acceptance run —
/// made the whole feature look broken while it was merely stuck.
///
/// This version is asynchronous and notification-driven:
///
/// * `hide()` / `unhide()` are requests. The outcome is read back asynchronously, woken by
///   `NSWorkspace.didHideApplicationNotification` / `didUnhideApplicationNotification`,
///   with a bounded `Task.sleep` as the fallback. No synchronous sleep, no nested run loop.
/// * Every record carries an explicit ownership state, because "we asked" and "it is
///   hidden" are different facts and the gap between them is where applications get
///   stranded:
///
///       notRequested → requested → hidden → released
///                          ↓         ↓
///                       refused   pendingRestore
///
/// * A request that has not been confirmed is **not** treated as "nothing happened". If
///   the application hides after the deadline, it is still ours; a record in `requested`
///   is verified against the real state on the way out instead of being skipped.
/// * `released` is the user taking over: once this session confirmed a hide, an
///   `didUnhide` that we did not ask for means the person showed the window again, and a
///   later hide of theirs must not be undone by us.
///
/// The record on disk still exists before the first request and is deleted only when every
/// record is resolved, so a crash at any point leaves something the next launch can use.
@MainActor
final class FocusModeEngine: ObservableObject {
    enum Phase: String, Codable { case preparing, active }
    enum State: Equatable { case idle, entering, active, restoring, failed }

    /// What this session knows about one application's hidden state.
    enum Ownership: String, Codable {
        /// We never asked this session (kept app, already hidden, out of scope).
        case notRequested
        /// `hide()` was sent; the outcome is not confirmed yet. It may still take effect.
        case requested
        /// Confirmed hidden by this session.
        case hidden
        /// The person showed it again while focus mode was active: no longer ours.
        case released
        /// `unhide()` was sent; waiting for confirmation.
        case pendingRestore
    }

    struct Record: Codable, Equatable {
        var bundleID: String
        var appName: String
        var pid: Int32
        var wasHidden: Bool
        var ownership: Ownership
        /// What `NSRunningApplication.hide()` returned, when it was called.
        var hideReturned: Bool?
        var requestedAt: Date?
        var confirmedAt: Date?
        /// When the process was launched. A different launch date means the record is
        /// about a process that no longer exists, even if the pid was reused.
        var launchedAt: Date?
    }
    struct Snapshot: Codable, Equatable {
        var phase: Phase
        var startedAt: Date
        var keptBundleID: String?
        var frontBundleID: String?
        var records: [Record]
    }
    struct KeepCandidate: Identifiable, Equatable {
        let bundleID: String
        let name: String
        var id: String { bundleID }
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var keptApp: String?
    @Published private(set) var hiddenCount = 0
    @Published private(set) var pendingHideCount = 0
    @Published private(set) var unresolvedCount = 0
    @Published private(set) var lastError: String?
    /// The application that was frontmost before DesktopHub, used as the default for the
    /// settings entry (where DesktopHub is frontmost by definition).
    @Published private(set) var lastExternalBundleID: String?
    /// Bounded, human-readable timeline of the last operation. Used by the acceptance run
    /// to say *why* a hide did or did not take effect instead of guessing.
    @Published private(set) var timeline: [String] = []

    private let hub: HubState
    private let logger = Logger(subsystem: "dev.local.DesktopHub", category: "FocusMode")
    private var snapshot: Snapshot?
    private var activationObserver: NSObjectProtocol?
    private var ownershipObserver: NSObjectProtocol?
    private var signal: WorkspaceSignal?
    private var operation: Task<Void, Never>?
    private var generation: UInt64 = 0
    /// A leave that arrived while `enter` was still running. Applied as soon as the entry
    /// transaction reaches a state that can be undone.
    private var deferredLeave: (reason: String, allowActivation: Bool)?
    /// Acceptance-only narrowing. `nil` means every regular application, which is what the
    /// product uses; a set means only those bundles may be hidden or kept, so the automated
    /// run never touches the desktop it is running on.
    private var allowedBundleIDs: Set<String>?
    private var failingHideBundleIDs: Set<String> = []

    init(state: HubState, scope: Set<String>? = nil) {
        self.hub = state
        self.allowedBundleIDs = scope
        self.lastExternalBundleID = Self.externalFrontmost()?.bundleIdentifier
        let workspace = NSWorkspace.shared.notificationCenter
        activationObserver = workspace.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            Task { @MainActor in self?.lastExternalBundleID = app.bundleIdentifier }
        }
        // Ownership follows the real desktop, not only our requests: a hide that arrives
        // after the deadline becomes ours, and a show we did not ask for means the person
        // took the window back.
        ownershipObserver = workspace.addObserver(
            forName: NSWorkspace.didUnhideApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            Task { @MainActor in self?.userShowed(app.bundleIdentifier, pid: app.processIdentifier) }
        }
        loadRecoveryRecord()
    }
    deinit {
        let workspace = NSWorkspace.shared.notificationCenter
        if let activationObserver { workspace.removeObserver(activationObserver) }
        if let ownershipObserver { workspace.removeObserver(ownershipObserver) }
    }

    private var fileURL: URL { hub.directory.appendingPathComponent(RecoveryRecordFiles.focusMode) }
    var isEngaged: Bool { state == .active || state == .failed || state == .restoring }

    var statusText: String {
        switch state {
        case .active: return keptApp ?? ""
        case .failed: return hub.text("\(unresolvedCount) 个应用待恢复", "\(unresolvedCount) apps pending")
        default: return ""
        }
    }

    /// Applications offered as "keep" in the settings entry: every regular app except us.
    func keepCandidates() -> [KeepCandidate] {
        let own = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != own && inScope($0) }
            .compactMap { app in
                guard let id = app.bundleIdentifier else { return nil }
                return KeepCandidate(bundleID: id, name: app.localizedName ?? id)
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The bundle the settings entry should preselect: the last non-DesktopHub app.
    var defaultKeepBundleID: String? {
        if let lastExternalBundleID, keepCandidates().contains(where: { $0.bundleID == lastExternalBundleID }) {
            return lastExternalBundleID
        }
        return keepCandidates().first?.bundleID
    }

    // MARK: - Acceptance hooks

    /// Narrows what this engine is allowed to hide. Acceptance uses it with a fixture
    /// bundle; the product never calls it.
    func restrictTo(bundleIDs: Set<String>?) { allowedBundleIDs = bundleIDs }
    /// Acceptance-only: pretend `hide()` was refused for these bundles, without asking the
    /// process. Used to prove the "explicitly refused" path is not confused with "late".
    func injectHideFailure(for bundleIDs: Set<String>) { failingHideBundleIDs = bundleIDs }
    /// One line per record, for the acceptance report.
    var debugDump: String {
        let records = snapshot?.records ?? []
        let values = records.map { record -> String in
            let live = NSRunningApplication(processIdentifier: record.pid)
            let hidden = live?.isHidden == true
            return "\(record.bundleID.suffix(22)):\(record.ownership.rawValue):hidden=\(hidden ? 1 : 0):ret=\(record.hideReturned.map { $0 ? "1" : "0" } ?? "-")"
        }
        return "state=\(state) hidden=\(hiddenCount) pending=\(pendingHideCount) records=[" + values.joined(separator: " ") + "]"
    }

    // MARK: - Entry

    func toggle(keeping bundleID: String? = nil) {
        switch state {
        case .active, .failed: leave(reason: "toggle")
        case .idle: enter(keeping: bundleID)
        // A second press while entering means "undo it": the entry transaction restores
        // what it hid and returns to idle.
        case .entering: leave(reason: "toggle-during-enter")
        case .restoring: break
        }
    }

    func enter(keeping bundleID: String? = nil) {
        guard state == .idle else { return }
        let own = ProcessInfo.processInfo.processIdentifier
        let front = NSWorkspace.shared.frontmostApplication
        let requested = bundleID
            ?? (front?.processIdentifier == own ? lastExternalBundleID : front?.bundleIdentifier)
        guard let kept = requested, !kept.isEmpty else {
            hub.notice = hub.text("没有可保留的应用：请先切换到要保留的应用，或在设置中选择。",
                                  "Nothing to keep: switch to the application you want to keep, or choose one in settings.")
            return
        }
        guard let keptApp = NSRunningApplication.runningApplications(withBundleIdentifier: kept)
            .first(where: { !$0.isTerminated }) else {
            hub.notice = hub.text("要保留的应用已经退出，未进入专注模式。",
                                  "The application to keep has quit; focus mode was not entered.")
            return
        }
        guard inScope(keptApp) else {
            hub.notice = hub.text("这个应用不在本次验收允许的范围内，未进入专注模式。",
                                  "That application is outside the scope of this run, so focus mode was not entered.")
            return
        }
        state = .entering
        beginTimeline("enter kept=\(kept)")
        generation &+= 1
        let gen = generation
        operation?.cancel()
        operation = Task { [weak self] in await self?.performEnter(kept: kept, generation: gen) }
    }

    private func performEnter(kept: String, generation gen: UInt64) async {
        let own = ProcessInfo.processInfo.processIdentifier
        let front = NSWorkspace.shared.frontmostApplication
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != own && inScope($0) }
        var records = apps.map { app in
            Record(bundleID: app.bundleIdentifier ?? "",
                   appName: app.localizedName ?? app.bundleIdentifier ?? "",
                   pid: app.processIdentifier, wasHidden: app.isHidden,
                   ownership: .notRequested, hideReturned: nil,
                   requestedAt: nil, confirmedAt: nil, launchedAt: app.launchDate)
        }
        // Phase 1: the conservative record, written before the desktop changes.
        var preparing = Snapshot(phase: .preparing, startedAt: Date(), keptBundleID: kept,
                                 frontBundleID: front?.processIdentifier == own ? nil : front?.bundleIdentifier,
                                 records: records)
        do { try RecoveryStore.write(preparing, to: fileURL) }
        catch {
            finishEnteringWithoutChange(error)
            return
        }
        guard isCurrent(gen) else { return cancelEntering(preparing, allowActivation: false, generation: gen) }

        // The kept application is recorded but never hidden and never owned.
        var targets: [(index: Int, app: NSRunningApplication)] = []
        for index in records.indices {
            guard records[index].bundleID != kept, !records[index].wasHidden else { continue }
            guard let app = NSRunningApplication(processIdentifier: records[index].pid),
                  app.bundleIdentifier == records[index].bundleID, !app.isTerminated else { continue }
            if failingHideBundleIDs.contains(records[index].bundleID) {
                records[index].hideReturned = false
                timelineAppend("hide-refused-injected \(records[index].bundleID)")
                continue
            }
            let returned = app.hide()
            records[index].hideReturned = returned
            records[index].ownership = .requested
            records[index].requestedAt = Date()
            timelineAppend("hide-request \(records[index].bundleID) returned=\(returned ? 1 : 0) hidden=\(app.isHidden ? 1 : 0)")
            targets.append((index, app))
        }
        preparing.records = records
        snapshot = preparing          // in-memory ownership while the requests are in flight

        let stillVisible = await waitForHidden(targets.map(\.app), timeout: 1.2)
        guard isCurrent(gen) else { return cancelEntering(preparing, allowActivation: false, generation: gen) }
        var hidden = 0, pending = 0, refused = 0
        for target in targets {
            if stillVisible.contains(target.app.processIdentifier) {
                // Not confirmed within the deadline. This is *not* "nothing happened": the
                // request is still outstanding and the record stays in `requested`, so a
                // hide that lands later is still restored on the way out.
                pending += 1
                timelineAppend("hide-pending \(records[target.index].bundleID)")
            } else {
                records[target.index].ownership = .hidden
                records[target.index].confirmedAt = Date()
                hidden += 1
                timelineAppend("hide-confirmed \(records[target.index].bundleID)")
            }
        }
        for index in records.indices where records[index].hideReturned == false && records[index].ownership == .notRequested {
            refused += 1
        }
        // Phase 2: what actually happened.
        var active = preparing
        active.phase = .active
        active.records = records
        var recordUpdated = true
        do { try RecoveryStore.write(active, to: fileURL) }
        catch {
            recordUpdated = false
            lastError = error.localizedDescription
            logger.error("focus mode outcome not persisted: \(error.localizedDescription)")
            timelineAppend("record-phase2-failed")
        }
        snapshot = active
        state = .active
        self.keptApp = kept
        hiddenCount = hidden
        pendingHideCount = pending
        unresolvedCount = 0
        PerfLog.mark("focus.enter",
                     "kept=\(kept) hidden=\(hidden) pending=\(pending) refused=\(refused) recorded=\(records.count) persisted=\(recordUpdated ? 1 : 0)")

        let name = appName(kept)
        var message = hub.text("专注模式：已隐藏 \(hidden) 个应用，保留 \(name)",
                               "Focus mode: \(hidden) apps hidden, keeping \(name)")
        if pending > 0 {
            message += hub.text("；\(pending) 个正在隐藏", "; \(pending) still hiding")
        }
        if !recordUpdated {
            message += hub.text("；恢复记录未能更新，退出时可能多恢复应用",
                                "; the recovery record could not be updated, so leaving may restore more than this session hid")
        }
        TransientToast.show(message)

        if let deferred = deferredLeave {
            deferredLeave = nil
            leave(reason: deferred.reason, allowActivation: deferred.allowActivation)
        }
    }

    private func finishEnteringWithoutChange(_ error: Error) {
        state = .idle
        lastError = error.localizedDescription
        logger.error("focus mode not entered: \(error.localizedDescription)")
        timelineAppend("enter-aborted:record-write-failed")
        hub.notice = hub.text("无法写入恢复记录，未进入专注模式。请检查磁盘空间或权限后重试。",
                              "Could not write the recovery record, so focus mode was not entered. Check disk space or permissions and retry.")
    }

    // MARK: - Leaving

    func leave(reason: String) { leave(reason: reason, allowActivation: reason != "quit" && reason != "module") }

    func leave(reason: String, allowActivation: Bool) {
        switch state {
        case .entering:
            // The entry transaction owns the desktop right now. Ask it to undo itself
            // instead of racing it: it restores what it already hid and then leaves.
            deferredLeave = (reason, allowActivation)
            operation?.cancel()
            beginTimeline("leave-deferred-from-entering reason=\(reason)")
        case .active, .failed:
            guard let value = snapshot else { return }
            state = .restoring
            beginTimeline("leave reason=\(reason) records=\(value.records.count)")
            generation &+= 1
            let gen = generation
            operation?.cancel()
            operation = Task { [weak self] in
                await self?.performRestore(value, allowActivation: allowActivation,
                                           reason: reason, generation: gen)
            }
        case .restoring, .idle:
            break
        }
    }

    /// App termination: no time for confirmation, but the record is the safety net.
    ///
    /// Every owned application is asked to show again; anything unconfirmed stays in the
    /// record and the next launch finishes the job. Blocking here to *verify* would either
    /// stall the quit or repeat the synchronous-sleep mistake this class was rewritten to
    /// remove.
    func prepareForQuit() {
        operation?.cancel()
        guard let value = snapshot, state == .active || state == .failed || state == .restoring else { return }
        var records = value.records
        var requested = 0
        for index in records.indices {
            guard owns(records[index], in: value) else { continue }
            guard let app = liveApp(records[index]), app.isHidden else { continue }
            app.unhide()
            records[index].ownership = .pendingRestore
            requested += 1
        }
        var remaining = value
        remaining.records = records
        _ = persist(remaining)
        PerfLog.mark("focus.quit", "requested=\(requested) kept=\(remaining.records.count)")
        timelineAppend("quit requested=\(requested)")
    }

    /// Called when the module is switched off: the mode must not keep hiding applications
    /// behind a settings page the user can no longer see.
    func suspendForModuleClose() {
        guard isEngaged || state == .entering else { return }
        leave(reason: "module", allowActivation: false)
    }

    private func performRestore(_ value: Snapshot, allowActivation: Bool,
                                reason: String, generation gen: UInt64) async {
        var records = value.records
        var pending: [(index: Int, app: NSRunningApplication)] = []
        var resolved = 0
        for index in records.indices {
            guard owns(records[index], in: value) else {
                if records[index].ownership != .notRequested { records[index].ownership = .notRequested }
                resolved += 1
                continue
            }
            guard let app = liveApp(records[index]) else {
                // The process is gone (quit or restarted); a new instance the user launched
                // is not ours to touch.
                records[index].ownership = .notRequested
                resolved += 1
                timelineAppend("restore-gone \(records[index].bundleID)")
                continue
            }
            guard app.isHidden else {
                // Already visible: either the hide never happened or the person showed it.
                records[index].ownership = .notRequested
                resolved += 1
                timelineAppend("restore-already-visible \(records[index].bundleID)")
                continue
            }
            app.unhide()
            records[index].ownership = .pendingRestore
            timelineAppend("unhide-request \(records[index].bundleID)")
            pending.append((index, app))
        }
        var working = value
        working.records = records
        working.phase = .active

        var stillHidden: Set<pid_t> = []
        if !pending.isEmpty {
            _ = persist(working)   // requests are on disk before we wait
            stillHidden = await waitForVisible(pending.map(\.app), timeout: 1.5)
            guard isCurrent(gen) else { return }
        }
        for (index, app) in pending {
            if stillHidden.contains(app.processIdentifier) {
                timelineAppend("unhide-unconfirmed \(records[index].bundleID)")
            } else {
                records[index].ownership = .notRequested
                resolved += 1
                timelineAppend("unhide-confirmed \(records[index].bundleID)")
            }
        }
        working.records = records

        let remaining = records.filter { owns($0, in: working) }
        var activated = false
        if allowActivation, remaining.isEmpty, let kept = value.keptBundleID,
           NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier,
           let app = NSRunningApplication.runningApplications(withBundleIdentifier: kept).first(where: { !$0.isTerminated }),
           // `activate()` also unhides. If the person hid the kept application during the
           // session, that is their decision and leaving must not reverse it.
           !app.isActive, !app.isHidden {
            // Only when the user is still in our own window: switching to a third app
            // during focus mode means they have chosen where to be.
            app.activate()
            activated = true
        }
        PerfLog.mark("focus.leave",
                     "reason=\(reason) resolved=\(resolved) remaining=\(remaining.count) activated=\(activated ? 1 : 0)")

        if let deferred = deferredLeave {
            deferredLeave = nil
            leave(reason: deferred.reason, allowActivation: deferred.allowActivation)
            return
        }
        if remaining.isEmpty {
            snapshot = nil
            RecoveryStore.remove(fileURL)
            state = .idle
            keptApp = nil; hiddenCount = 0; pendingHideCount = 0; unresolvedCount = 0; lastError = nil
            TransientToast.show(hub.text("已退出专注模式，隐藏的应用已恢复", "Focus mode ended; hidden apps restored"))
            return
        }
        working.records = remaining
        snapshot = working
        unresolvedCount = remaining.count
        state = .failed
        _ = persist(working)
        hub.notice = hub.text("有 \(remaining.count) 个应用未能恢复显示。可从状态栏菜单重试；恢复记录已保留。",
                              "\(remaining.count) applications could not be shown again. Retry from the status bar menu; the recovery record is kept.")
    }

    // MARK: - Recovery at launch

    /// Called once at launch so a stranded desktop is repaired before the user starts
    /// working. It never activates anything.
    func loadRecoveryRecord() {
        switch RecoveryStore.load(Snapshot.self, from: fileURL) {
        case .absent:
            return
        case .corrupt(let detail):
            lastError = detail
            logger.error("focus recovery record unreadable: \(detail)")
            state = .failed
            hub.notice = hub.text("上次的专注模式恢复记录无法读取，已保留在原处。请检查应用是否被隐藏。",
                                  "The last focus-mode record could not be read and has been left in place. Check whether any application is still hidden.")
            return
        case .stored(let value):
            logger.notice("focus mode recovery: \(value.records.count) records from \(value.startedAt)")
            snapshot = value
            state = .restoring
            keptApp = value.keptBundleID
            beginTimeline("recover phase=\(value.phase.rawValue) records=\(value.records.count)")
            generation &+= 1
            let gen = generation
            operation = Task { [weak self] in
                await self?.performRestore(value, allowActivation: false, reason: "recover", generation: gen)
            }
        }
    }

    // MARK: - Ownership

    /// Whether this session is responsible for showing the application again.
    ///
    /// `preparing` has no outcome yet: anything visible before the record that is hidden
    /// now may be ours, except the kept application. `requested` counts as ours because the
    /// request was sent and may still take effect — the alternative is an application that
    /// hides itself after our deadline and is never shown again.
    private func owns(_ record: Record, in value: Snapshot) -> Bool {
        if record.bundleID == value.keptBundleID { return false }
        switch record.ownership {
        case .hidden, .requested, .pendingRestore: return true
        case .released, .notRequested: return false
        }
    }

    private func liveApp(_ record: Record) -> NSRunningApplication? {
        guard let app = NSRunningApplication(processIdentifier: record.pid),
              !app.isTerminated, app.bundleIdentifier == record.bundleID else { return nil }
        if let launchedAt = record.launchedAt, let actual = app.launchDate,
           abs(actual.timeIntervalSince(launchedAt)) > 1 {
            return nil   // same pid, different process
        }
        return app
    }

    /// The person showed an application we had hidden. Ownership ends there: if they hide
    /// it again later, that is their decision and must not be undone by leaving.
    private func userShowed(_ bundleID: String?, pid: pid_t) {
        guard state == .active, var value = snapshot else { return }
        guard let index = value.records.firstIndex(where: { $0.pid == pid && $0.bundleID == bundleID }) else { return }
        guard value.records[index].ownership == .hidden || value.records[index].ownership == .requested else { return }
        // Our own unhide sets `pendingRestore` first, so a `hidden` record turning visible
        // without that is the person.
        value.records[index].ownership = .released
        snapshot = value
        _ = persist(value)
        timelineAppend("user-showed \(value.records[index].bundleID)")
    }

    // MARK: - Waiting (async, notification-driven, bounded)

    /// Waits until every application reports hidden, waking on workspace notifications and
    /// giving up after `timeout`. Returns the processes that are still visible.
    private func waitForHidden(_ apps: [NSRunningApplication], timeout: Double) async -> Set<pid_t> {
        await waitFor(apps, expectingHidden: true, timeout: timeout)
    }
    private func waitForVisible(_ apps: [NSRunningApplication], timeout: Double) async -> Set<pid_t> {
        await waitFor(apps, expectingHidden: false, timeout: timeout)
    }
    private func waitFor(_ apps: [NSRunningApplication], expectingHidden: Bool, timeout: Double) async -> Set<pid_t> {
        guard !apps.isEmpty else { return [] }
        signal = signal ?? WorkspaceSignal()
        let deadline = Date().addingTimeInterval(timeout)
        var pending = apps.filter { $0.isHidden != expectingHidden }
        while !pending.isEmpty, Date() < deadline {
            if Task.isCancelled { break }
            // Woken by didHide/didUnhide, or by the bounded fallback — never by a sleep
            // that blocks the main actor.
            await signal?.wait(0.05)
            pending = pending.filter { $0.isHidden != expectingHidden }
        }
        return Set(pending.map(\.processIdentifier))
    }

    // MARK: - Cancellation of an entry

    private func cancelEntering(_ value: Snapshot, allowActivation: Bool, generation gen: UInt64) {
        guard isCurrent(gen) else { return }
        state = .restoring
        beginTimeline("enter-cancelled")
        operation = Task { [weak self] in
            await self?.performRestore(value, allowActivation: allowActivation,
                                       reason: "enter-cancelled", generation: gen)
        }
    }

    private func isCurrent(_ gen: UInt64) -> Bool { generation == gen }

    // MARK: - Persistence

    @discardableResult
    private func persist(_ value: Snapshot) -> Bool {
        do { try RecoveryStore.write(value, to: fileURL); return true }
        catch {
            lastError = error.localizedDescription
            logger.error("focus record write failed: \(error.localizedDescription)")
            timelineAppend("record-write-failed phase=\(value.phase.rawValue)")
            return false
        }
    }

    // MARK: - Timeline

    private func beginTimeline(_ entry: String) {
        timeline = []
        timelineAppend(entry)
    }
    private func timelineAppend(_ entry: String) {
        let stamp = String(format: "%.3f", Date().timeIntervalSince1970)
        timeline.append("\(stamp) \(entry)")
        if timeline.count > 60 { timeline.removeFirst(timeline.count - 60) }
    }

    private func appName(_ bundleID: String) -> String {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.localizedName ?? bundleID
    }
    private static func externalFrontmost() -> NSRunningApplication? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        return app
    }
    private func inScope(_ app: NSRunningApplication) -> Bool {
        guard let allowedBundleIDs else { return true }
        return allowedBundleIDs.contains(app.bundleIdentifier ?? "")
    }
}

/// Suspends a task until a workspace notification arrives or a bounded delay expires.
///
/// The delay is a `Task.sleep`, not a blocking sleep: the main actor keeps running, so the
/// notifications this is waiting for can actually be delivered.
@MainActor
final class WorkspaceSignal {
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var observers: [NSObjectProtocol] = []

    init(names: [Notification.Name] = [NSWorkspace.didHideApplicationNotification,
                                       NSWorkspace.didUnhideApplicationNotification]) {
        for name in names {
            observers.append(NSWorkspace.shared.notificationCenter.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.fire() }
            })
        }
    }
    deinit {
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }
    private func fire() {
        let pending = waiters
        waiters.removeAll()
        for (_, continuation) in pending { continuation.resume() }
    }
    func wait(_ seconds: Double) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                waiters[id] = continuation
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(max(0.001, seconds) * 1_000_000_000))
                    if let continuation = self?.waiters.removeValue(forKey: id) { continuation.resume() }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if let continuation = self?.waiters.removeValue(forKey: id) { continuation.resume() }
            }
        }
    }
}
