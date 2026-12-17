import AppKit
import SwiftUI
import Combine
import HubCore
import OSLog

/// The operation a background AX read belongs to. A restore's reads run off the main
/// thread, so they cannot consult the main-actor `operation` property directly; a newer
/// enter/leave/retry replaces the gate value and the old read stops at its next window.
private final class WorkbenchOperationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UUID?
    func set(_ id: UUID?) { lock.lock(); value = id; lock.unlock() }
    func isCurrent(_ id: UUID) -> Bool { lock.lock(); defer { lock.unlock() }; return value == id }
}

/// Named sets of windows that can be arranged and put back.
///
/// Scope: a workbench is a *saved window set with a layout and a restore point*. Entering
/// arranges the member windows in a grid on the display under the pointer and records
/// where they were; leaving puts them back. Glide3's workbench is a full board with
/// drag-in members, thumbnails and a curtain — those parts are not implemented and are
/// listed as pending in the comparison matrix.
///
/// The lifecycle is explicit because the previous version could be re-entered while it
/// was still refreshing, and its delayed retry could overwrite a newer session:
///
///     idle → entering → active → restoring → idle
///                ↓         ↓         ↓
///              idle     failed ←─────┘   (record kept, retry offered)
///
/// Every batch of window moves carries an operation id. A new enter/leave replaces it,
/// and the older batch stops at the next window instead of writing a stale layout. The
/// record on disk is written *before* the first window moves, and it is deleted only when
/// every entry has been confirmed back at its original position.
@MainActor
final class WorkbenchService: ObservableObject {
    enum State: Equatable {
        case idle, entering, active, restoring, failed

        /// Blocks a second enter and the leave button while a transaction is in flight.
        var isBusy: Bool { self == .entering || self == .restoring }
    }

    @Published private(set) var workbenches: [Workbench] = []
    @Published private(set) var state: State = .idle
    @Published private(set) var activeWorkbench: UUID?
    @Published private(set) var unresolvedTitles: [String] = []
    @Published private(set) var ambiguousTitles: [String] = []
    @Published private(set) var missingTitles: [String] = []
    /// The same facts by member id. Titles are not unique — that is the whole point of the
    /// identity work — so the settings page has to ask by id.
    @Published private(set) var unresolvedMembers: Set<UUID> = []
    @Published private(set) var ambiguousMembers: Set<UUID> = []
    @Published private(set) var missingMembers: Set<UUID> = []
    @Published private(set) var lastError: String?
    /// True when a record exists but had to be read as unreadable; the file is kept.
    @Published private(set) var recordUnreadable = false
    /// True while the grid is being applied. "Active" only means the record exists; the
    /// windows may still be moving.
    private(set) var arranging = false

    private let hub: HubState
    private let windows: WindowService
    private let directory: URL
    private let logger = Logger(subsystem: "dev.local.DesktopHub", category: "Workbench")
    private var session: WorkbenchSession?
    private var pendingSession: WorkbenchSession?
    private var recoveryTask: Task<Void, Never>?
    private var operation: UUID?
    private let operationGate = WorkbenchOperationGate()
    private var restoreTask: Task<Void, Never>?
    private var verifyTask: Task<Void, Never>?

    init(state: HubState, windows: WindowService) {
        self.hub = state
        self.windows = windows
        self.directory = state.directory
        load()
    }
    private var storeURL: URL { directory.appendingPathComponent("workbenches.json") }
    private var sessionURL: URL { directory.appendingPathComponent(RecoveryRecordFiles.workbench) }

    // MARK: - Persistence

    private func load() {
        if let value = RecoveryStore.read([Workbench].self, from: storeURL) { workbenches = value }
        // A session file means the previous run ended while a workbench was active. It is
        // held until windows can actually be enumerated: restoring into an empty list
        // would silently drop the only record of where the windows were.
        switch RecoveryStore.load(WorkbenchSession.self, from: sessionURL) {
        case .stored(let value):
            pendingSession = value
        case .absent:
            break
        case .corrupt(let detail):
            // Never delete what we could not read: it may be a newer format, and it is
            // the only description of where those windows were.
            recordUnreadable = true
            lastError = detail
            logger.error("workbench session unreadable: \(detail)")
        }
    }
    private func save() {
        do { try RecoveryStore.write(workbenches, to: storeURL) }
        catch { logger.error("workbench store failed: \(error.localizedDescription)") }
    }
    private func persist(_ value: WorkbenchSession) -> Bool {
        do {
            try RecoveryStore.write(value, to: sessionURL)
            return true
        } catch {
            logger.error("workbench session failed: \(error.localizedDescription)")
            lastError = error.localizedDescription
            return false
        }
    }

    // MARK: - Definitions

    @discardableResult
    func create(name: String, from selected: [HubWindow]) -> Workbench? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var members: [WorkbenchMember] = []
        var seen = Set<String>()
        for window in selected {
            // Deduplicate by the window, not by bundle+title: two windows of the same app
            // with the same title are two different members.
            guard seen.insert(window.id).inserted else { continue }
            members.append(WorkbenchMember(bundleID: window.bundleID, appName: window.appName,
                                           title: window.title, windowIdentity: window.id))
        }
        let workbench = Workbench(name: trimmed, members: members)
        workbenches.append(workbench)
        save()
        return workbench
    }
    func rename(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = workbenches.firstIndex(where: { $0.id == id }) else { return }
        workbenches[index].name = trimmed
        save()
    }
    func remove(_ id: UUID) {
        if activeWorkbench == id { leave() }
        workbenches.removeAll { $0.id == id }
        save()
    }
    func add(_ member: WorkbenchMember, to id: UUID) {
        guard let index = workbenches.firstIndex(where: { $0.id == id }) else { return }
        guard !workbenches[index].members.contains(where: { $0.id == member.id }) else { return }
        workbenches[index].members.append(member)
        save()
    }

    /// Resolves an ambiguous or missing member by naming the window it should be.
    ///
    /// Two same-title windows after a restart are genuinely indistinguishable, so the
    /// product asks instead of picking the first one. The chosen runtime identity is
    /// stored as the member's hint and used the next time the workbench is entered.
    func rebind(_ member: WorkbenchMember, in id: UUID, identity: String) {
        guard let index = workbenches.firstIndex(where: { $0.id == id }),
              let memberIndex = workbenches[index].members.firstIndex(where: { $0.id == member.id }) else { return }
        workbenches[index].members[memberIndex].windowIdentity = identity
        save()
        refreshCoverage()
    }

    /// "Put back": the member leaves the set and its window returns to the position it
    /// had before the workbench was entered. Resolved by member id, never by title.
    func putBack(_ member: WorkbenchMember, from id: UUID) {
        guard let index = workbenches.firstIndex(where: { $0.id == id }) else { return }
        workbenches[index].members.removeAll { $0.id == member.id }
        save()
        guard let current = session, current.workbench == id,
              let entry = current.entries.first(where: { $0.member == member.id }),
              !entry.restored else {
            refreshCoverage()
            return
        }
        let op = operation ?? UUID()
        setOperation(op)
        guard let window = hub.windows.first(where: { $0.id == entry.identity }) else {
            if isUnreadable(entry) {
                // A modal notice alert in the open settings window costs a main-thread
                // display cycle and steals focus from the page the person is using. The
                // unresolved member and the status-bar retry are the durable feedback.
                TransientToast.show(hub.text("「\(entry.title)」所在应用没有响应，暂时无法放回；恢复记录已保留。",
                                             "\(entry.title)'s application is not responding, so it could not be put back; the recovery record is kept."))
                refreshCoverage(); return
            }
            var updated = current
            updated = updated.resolving([entry.member]); session = updated; _ = persist(updated)
            refreshCoverage(); return
        }
        // A timed-out write already forces the recorded original; reading the live frame
        // would only add the frozen application's AX timeout to the main thread's work.
        guard entry.writePending != true else {
            finishPutBack(window: window, member: member, op: op, current: nil)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let frames = await self.windows.liveFrames([window], timeout: 0.4,
                isCurrent: { [gate = self.operationGate] in gate.isCurrent(op) })
            guard self.operation == op, (self.state == .active || self.state == .failed),
                  !Task.isCancelled else {
                self.refreshCoverage(); return
            }
            self.finishPutBack(window: window, member: member, op: op, current: frames[window.id])
        }
    }

    private func finishPutBack(window: HubWindow, member: WorkbenchMember, op: UUID, current: CGRect?) {
        guard let latest = session,
              let entry = latest.entries.first(where: { $0.member == member.id }), !entry.restored else {
            refreshCoverage(); return
        }
        let decision: WorkbenchRestoreDecision = entry.writePending == true
            ? .putBack(entry.original)
            : WorkbenchRestorePolicy.decision(original: entry.original, target: entry.target,
                                              placed: entry.placed, current: current)
        switch decision {
        case .putBack(let frame):
            // Same operation id as the running session: a put-back must not cancel the
            // arrange that is still working through the other windows. The placement queue
            // is serial, so this batch runs after the current one.
            arranging = true
            windows.setFrames([(window, frame)], operation: op) { results in
                guard self.operation == op, let result = results.first else {
                    self.arranging = false
                    return
                }
                self.arranging = false
                guard var updated = self.session else { return }
                // A write that timed out may still land, so "applied" without a clean
                // request is not enough to retire the entry from the record.
                if result.applied, !result.pending {
                    if let index = updated.entries.firstIndex(where: { $0.member == member.id }) {
                        updated.entries[index].writePending = nil
                    }
                    updated = updated.resolving([member.id])
                    self.session = updated
                    _ = self.persist(updated)
                } else {
                    if result.pending, let index = updated.entries.firstIndex(where: { $0.member == member.id }) {
                        updated.entries[index].writePending = true
                        self.session = updated
                        _ = self.persist(updated)
                    }
                    TransientToast.show(self.hub.text("「\(entry.title)」未能放回原位置，可以从状态栏菜单重试。",
                                                      "\(entry.title) could not be put back; retry from the status bar menu."))
                }
                self.refreshCoverage()
            }
        case .keepUserPlacement, .alreadyInPlace:
            var updated = latest
            updated = updated.resolving([member.id])
            session = updated
            _ = persist(updated)
            refreshCoverage()
        }
    }

    func coverage(_ workbench: Workbench) -> Int {
        WorkbenchMatching.coverage(workbench.members, in: candidates())
    }
    /// Every window the matcher may bind to, with the runtime identity the session needs.
    func candidates() -> [WorkbenchCandidate] {
        hub.windows.map { WorkbenchCandidate(identity: $0.id, bundleID: $0.bundleID, title: $0.title) }
    }
    func candidates(for member: WorkbenchMember) -> [WorkbenchCandidate] {
        candidates().filter { $0.bundleID == member.bundleID && $0.title == member.title }
    }

    // MARK: - Lifecycle

    /// Every transition is logged with the operation that caused it. When a restore does
    /// not finish, the log has to say which state it was in and which operation owned it.
    private func transition(to newState: State, _ reason: String) {
        guard state != newState else { return }
        if PerfLog.enabled {
            PerfLog.mark("workbench.state", "\(state)->\(newState) reason=\(reason) op=\(operation.map { String($0.uuidString.prefix(6)) } ?? "nil")")
        }
        state = newState
    }

    /// Keeps the main-actor operation and the lock-protected gate in one place. Every
    /// assignment has to update both, or a background read would outlive its transaction.
    private func setOperation(_ id: UUID?) {
        operation = id
        operationGate.set(id)
        if id == nil { restoreTask = nil; verifyTask = nil }
    }

    private func processID(of entry: WorkbenchSessionEntry) -> pid_t? {
        guard let raw = entry.identity.split(separator: ":").first else { return nil }
        return Int32(raw)
    }

    /// The application this entry belongs to, but only if the PID still has the recorded
    /// bundle. A reused PID is a different app, and its missing window is really gone.
    private func runningApp(for entry: WorkbenchSessionEntry) -> NSRunningApplication? {
        guard let pid = processID(of: entry),
              let app = NSRunningApplication(processIdentifier: pid),
              app.bundleIdentifier == entry.bundleID, !app.isTerminated else { return nil }
        return app
    }

    /// Missing from the window list *and* the application's AX tree could not be read.
    /// That is not proof the window closed; the record has to survive.
    private func isUnreadable(_ entry: WorkbenchSessionEntry) -> Bool {
        guard let pid = processID(of: entry), runningApp(for: entry) != nil else { return false }
        return windows.unreadablePIDs.contains(pid)
    }

    func enter(_ id: UUID) {
        guard let workbench = workbenches.first(where: { $0.id == id }) else { return }
        guard Permissions.accessibility else { hub.requestPermissions?(); return }
        guard state == .idle else {
            hub.notice = state == .entering
                ? hub.text("正在准备工作台，请稍候。", "The workbench is still being prepared.")
                : hub.text("请先退出当前工作台。", "Leave the current workbench first.")
            return
        }
        transition(to: .entering, "enter")
        lastError = nil
        restoreTask?.cancel(); verifyTask?.cancel()
        let op = UUID()
        setOperation(op)
        Task { @MainActor in
            await windows.refresh()
            // Anything after the await has to re-check both the state and the operation
            // identity: a leave, a module close or a second enter may have happened while
            // the enumeration was in flight.
            guard operation == op, state == .entering else { return }
            let binding = WorkbenchMatching.bind(workbench.members, to: candidates())
            let byID = Dictionary(uniqueKeysWithValues: hub.windows.map { ($0.id, $0) })
            var bound: [(member: WorkbenchMember, window: HubWindow, identity: String)] = []
            for member in workbench.members {
                guard let identity = binding.bound[member.id], let window = byID[identity] else { continue }
                bound.append((member, window, identity))
            }
            // The originals are the transaction's only description of where the desktop was.
            // Reading them one by one on the main thread made one frozen member block the
            // panel for its full AX timeout; the bounded batch keeps that wait off-main and
            // still falls back to the enumerated frame exactly as the synchronous read did.
            var originals: [String: CGRect] = [:]
            if !bound.isEmpty {
                originals = await windows.liveFrames(bound.map(\.window), timeout: 0.5,
                    isCurrent: { [gate = operationGate] in gate.isCurrent(op) })
            }
            guard operation == op, state == .entering, !Task.isCancelled else { return }
            var entries: [WorkbenchSessionEntry] = []
            for item in bound {
                entries.append(WorkbenchSessionEntry(member: item.member.id, identity: item.identity,
                                                     bundleID: item.window.bundleID, title: item.window.title,
                                                     original: originals[item.identity] ?? item.window.frame))
            }
            ambiguousTitles = workbench.members.filter { binding.ambiguous.contains($0.id) }.map(\.title)
            missingTitles = workbench.members.filter { binding.unmatched.contains($0.id) }.map(\.title)
            ambiguousMembers = Set(binding.ambiguous)
            missingMembers = Set(binding.unmatched)
            guard !entries.isEmpty else {
                transition(to: .idle, "enter-no-entries"); setOperation(nil)
                if !ambiguousTitles.isEmpty {
                    hub.notice = hub.text("有 \(ambiguousTitles.count) 个同名窗口无法唯一匹配，未进入工作台。请在设置中指定要绑定的窗口。",
                                          "\(ambiguousTitles.count) windows share a title and could not be matched uniquely, so the workbench was not entered. Choose the window in settings.")
                } else {
                    hub.notice = hub.text("工作台中的窗口都已关闭。", "Every window in this workbench has been closed.")
                }
                return
            }
            var value = WorkbenchSession(workbench: id, startedAt: Date(), entries: entries)
            // The record has to exist before the first window moves. If it cannot be
            // written, nothing is arranged and the user is told why.
            guard persist(value) else {
                transition(to: .idle, "enter-record-failed"); setOperation(nil)
                hub.notice = hub.text("无法写入恢复记录，未进入工作台。请检查磁盘空间或权限后重试。",
                                      "Could not write the recovery record, so the workbench was not entered. Check disk space or permissions and retry.")
                return
            }
            let plan = placement(for: entries)
            // The target is recorded before moving anything; `placed` stays nil until the
            // window server confirms where the window actually is.
            for index in value.entries.indices {
                if let frame = plan[value.entries[index].identity] { value.entries[index].target = frame }
            }
            _ = persist(value)
            session = value
            activeWorkbench = id
            transition(to: .active, "enter")
            apply(plan: plan, operation: op)
            if let first = entries.compactMap({ byID[$0.identity] }).first { windows.focus(first) }
            PerfLog.mark("workbench.enter", "id=\(id.uuidString.prefix(8)) windows=\(entries.count) missing=\(missingTitles.count) ambiguous=\(ambiguousTitles.count)")
            if PerfLog.enabled {
                PerfLog.mark("workbench.enter.entries", entries.map {
                    "\($0.identity.suffix(6))@\(Int($0.original.minX)),\(Int($0.original.minY)),\(Int($0.original.width))x\(Int($0.original.height))"
                }.joined(separator: "|"))
            }
            if !ambiguousTitles.isEmpty {
                hub.notice = hub.text("已进入「\(workbench.name)」。有 \(ambiguousTitles.count) 个同名窗口无法唯一匹配，未移动它们。",
                                      "Entered \(workbench.name). \(ambiguousTitles.count) windows share a title and were not moved.")
            } else if !missingTitles.isEmpty {
                hub.notice = hub.text("已进入「\(workbench.name)」，\(missingTitles.count) 个窗口未找到。",
                                      "Entered \(workbench.name); \(missingTitles.count) windows were not found.")
            } else {
                TransientToast.show(hub.text("已进入工作台「\(workbench.name)」", "Entered workbench \(workbench.name)"))
            }
        }
    }

    func leave() {
        guard state == .active || state == .failed, let value = session else { return }
        // Leaving a failed session is a repair, not a fresh user decision: the record has
        // to win over "this window differs from the last confirmed placement".
        beginRestore(value, reason: "leave", mode: state == .failed ? .recovering : .leaving)
    }

    /// Retry after a failed restore. Same transaction, same record, and no user in the
    /// loop — a grid leftover from a queued write must not be read as a deliberate move.
    func retryRestore() {
        guard state == .failed, let value = session else { return }
        beginRestore(value, reason: "retry", mode: .recovering)
    }

    /// One restore transaction: decide per window, move only what should move, commit only
    /// what the window server confirmed.
    private func beginRestore(_ value: WorkbenchSession, reason: String,
                              mode requestedMode: WorkbenchRestorePolicy.Mode = .leaving,
                              attempt: Int = 0) {
        transition(to: .restoring, reason)
        lastError = nil
        // Leaving while the grid is still being applied: every window in the session is
        // still ours, and a frame read now describes an animation, not a decision by the
        // person. Treat it the way a crash recovery treats it, or the half-arranged
        // windows would be left in the grid for good.
        let mode: WorkbenchRestorePolicy.Mode = arranging ? .recovering : requestedMode
        let op = UUID()
        setOperation(op)
        restoreTask?.cancel(); verifyTask?.cancel()
        restoreTask = Task { @MainActor [weak self] in
            await self?.planRestore(value, reason: reason, mode: mode, attempt: attempt, op: op)
        }
    }

    /// The planning half of a restore. Reads happen off the main thread under one budget;
    /// a frozen application therefore delays this transaction, not the UI. Every await is
    /// followed by an operation check, and the background read stops at the next window
    /// when a newer enter/leave/retry or a quit replaces the gate.
    private func planRestore(_ value: WorkbenchSession, reason: String,
                             mode: WorkbenchRestorePolicy.Mode, attempt: Int, op: UUID) async {
        guard operation == op, state == .restoring else { return }
        var byID = Dictionary(uniqueKeysWithValues: hub.windows.map { ($0.id, $0) })
        // After a relaunch a frozen application may not have answered the first
        // enumeration at all, so its windows are absent rather than known to be gone.
        // Enumerate once before declaring them missing; if it still cannot answer, they
        // stay pending below.
        if value.pending.contains(where: { byID[$0.identity] == nil && runningApp(for: $0) != nil }) {
            await windows.refresh()
            guard operation == op, state == .restoring, !Task.isCancelled else { return }
            byID = Dictionary(uniqueKeysWithValues: hub.windows.map { ($0.id, $0) })
        }
        let targets = value.pending.compactMap { byID[$0.identity] }
        let readStart = CFAbsoluteTimeGetCurrent()
        let frames = await windows.liveFrames(targets, isCurrent: { [gate = operationGate] in gate.isCurrent(op) })
        guard operation == op, state == .restoring, !Task.isCancelled else { return }
        if PerfLog.enabled {
            PerfLog.since(readStart, "workbench.restore.read",
                          "phase=plan requested=\(targets.count) read=\(frames.count) op=\(op.uuidString.prefix(6))")
        }
        let currentByID = Dictionary(uniqueKeysWithValues: hub.windows.map { ($0.id, $0) })
        var moves: [(HubWindow, CGRect)] = []
        var settled = Set<UUID>()
        var decisions: [String] = []
        var keptByUser = Set<UUID>()
        for entry in value.pending {
            guard let window = currentByID[entry.identity] else {
                if isUnreadable(entry) {
                    decisions.append("\(entry.identity.suffix(6))=unreadable-missing")
                } else {
                    settled.insert(entry.member)
                    decisions.append("\(entry.identity.suffix(6))=gone")
                }
                continue
            }
            let current = frames[entry.identity]
            // A previous timeout left a request in the target application. The record's
            // original is the only safe destination, and this transaction has to write it
            // again cleanly before the entry can be retired — a correct read cannot clear
            // a request that is still queued.
            let decision: WorkbenchRestoreDecision = entry.writePending == true
                ? .putBack(entry.original)
                : WorkbenchRestorePolicy.decision(original: entry.original, target: entry.target,
                                                  placed: entry.placed, current: current, mode: mode)
            let now = current.map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width))x\(Int($0.height))" } ?? "unreadable"
            switch decision {
            case .putBack(let frame):
                moves.append((window, frame))
                decisions.append("\(entry.identity.suffix(6))=putBack@\(Int(frame.minX)),\(Int(frame.minY)) from=\(now)")
            case .keepUserPlacement:
                settled.insert(entry.member)
                keptByUser.insert(entry.member)
                decisions.append("\(entry.identity.suffix(6))=keepUser from=\(now)")
            case .alreadyInPlace:
                settled.insert(entry.member)
                decisions.append("\(entry.identity.suffix(6))=inPlace from=\(now)")
            }
        }
        if PerfLog.enabled {
            PerfLog.mark("workbench.restore.plan", "pending=\(value.pending.count) moves=\(moves.count) settled=\(settled.count) mode=\(mode) op=\(op.uuidString.prefix(6)) " + decisions.joined(separator: " | "))
        }
        // Deliberately kept windows stay resolved wherever they are: the session decided
        // not to touch them, so "not at the original frame" is their expected end state.
        var working = value.resolving(settled)
        if mode == .recovering {
            // A repair run has no user in the loop; a `keptByUser` flag written by an
            // earlier leave must not make this run skip its own read-back.
            for index in working.entries.indices { working.entries[index].keptByUser = nil }
        }
        for index in working.entries.indices where keptByUser.contains(working.entries[index].member) {
            working.entries[index].keptByUser = true
        }
        guard !moves.isEmpty else {
            let pending = Set(working.entries.filter { $0.writePending == true }.map(\.member))
            await settle(working, reason: reason, applied: 0, attempt: attempt, unconfirmed: pending)
            return
        }
        guard operation == op, state == .restoring, !Task.isCancelled else { return }
        windows.setFrames(moves, operation: op) { results in
            guard self.operation == op else { return }
            var done = Set<UUID>()
            var unconfirmed = Set<UUID>()
            let byIdentity = Dictionary(uniqueKeysWithValues: working.entries.map { ($0.identity, $0.member) })
            var applied = 0
            for result in results {
                guard let member = byIdentity[result.identity] else { continue }
                if result.pending { unconfirmed.insert(member) }
                if result.applied, !result.pending { done.insert(member); applied += 1 }
            }
            var next = working.resolving(done)
            for index in next.entries.indices {
                let member = next.entries[index].member
                if next.entries[index].keptByUser == true { next.entries[index].restored = true }
                // Only a clean placement in this transaction clears a previous timeout.
                if done.contains(member) { next.entries[index].writePending = nil }
                if unconfirmed.contains(member) { next.entries[index].writePending = true }
            }
            // Persist the outstanding marker before verifying: a crash here must still
            // tell the next launch that a request to this window may be in flight.
            _ = self.persist(next)
            self.verifyTask?.cancel()
            self.verifyTask = Task { @MainActor [weak self] in
                await self?.settle(next, reason: reason, applied: applied, attempt: attempt,
                                   unconfirmed: unconfirmed)
            }
        }
    }

    /// Proves the desktop is back before the record is deleted.
    ///
    /// `setFrames` reports what it *verified at the deadline*, and AX writes to a busy
    /// application are queued rather than dropped: a write that timed out before the
    /// deadline can land after any number of successful reads. A fixed re-read delay is
    /// therefore not proof — the only proof is that no request to these windows is
    /// outstanding and that every entry reads back at its recorded original.
    ///
    /// Entries with a timed-out write or no readable frame are **unproven**. They keep the
    /// record and end the operation as failed; no automatic round is attempted on top of a
    /// queue that may still deliver. Readable-but-off-target entries are a different case
    /// (a clamped resize), and those get one more placement round.
    private func settle(_ value: WorkbenchSession, reason: String, applied: Int, attempt: Int,
                        unconfirmed: Set<UUID> = []) async {
        guard let op = operation, operationGate.isCurrent(op) else { return }
        // A queued write lands within a frame or two of the application waking up. 180 ms
        // covers that without turning a normal leave into a visible wait.
        try? await Task.sleep(for: .milliseconds(180))
        guard operation == op, !Task.isCancelled else { return }

        let byID = Dictionary(uniqueKeysWithValues: hub.windows.map { ($0.id, $0) })
        let targets = value.entries
            .filter { !$0.restored && $0.keptByUser != true }
            .compactMap { byID[$0.identity] }
        let readStart = CFAbsoluteTimeGetCurrent()
        let frames = await windows.liveFrames(targets, isCurrent: { [gate = operationGate] in gate.isCurrent(op) })
        guard operation == op, !Task.isCancelled else { return }
        if PerfLog.enabled {
            PerfLog.since(readStart, "workbench.restore.read",
                          "phase=verify requested=\(targets.count) read=\(frames.count) op=\(op.uuidString.prefix(6))")
        }

        let currentByID = Dictionary(uniqueKeysWithValues: hub.windows.map { ($0.id, $0) })
        var resolved = Set<UUID>()
        var unproven: [(entry: WorkbenchSessionEntry, why: String)] = []
        var offTarget: [(entry: WorkbenchSessionEntry, why: String)] = []
        for entry in value.entries where !entry.restored {
            guard let window = currentByID[entry.identity] else {
                if isUnreadable(entry) {
                    unproven.append((entry, entry.writePending == true || unconfirmed.contains(entry.member)
                                     ? "pending-write" : "unreadable"))
                } else {
                    resolved.insert(entry.member)      // the application answered; the window is gone
                }
                continue
            }
            let current = frames[window.id]
            let requestPending = unconfirmed.contains(entry.member)
            switch WorkbenchRestorePolicy.check(entry: entry, current: current, requestPending: requestPending) {
            case .resolved:
                resolved.insert(entry.member)
            case .unproven:
                unproven.append((entry, requestPending || entry.writePending == true ? "pending-write" : "unreadable"))
            case .offTarget:
                let frame = current.map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width))x\(Int($0.height))" } ?? "unreadable"
                offTarget.append((entry, frame))
            }
        }
        let verified = value.resolving(resolved)
        if PerfLog.enabled {
            PerfLog.mark("workbench.restore.verify",
                         "attempt=\(attempt) resolved=\(resolved.count) unproven=\(unproven.count) offTarget=\(offTarget.count) "
                         + (unproven + offTarget).map { "\($0.entry.identity.suffix(6)):\($0.why)" }.joined(separator: " | "))
        }
        if unproven.isEmpty, offTarget.isEmpty {
            finish(verified, reason: reason, applied: applied)
            return
        }
        guard unproven.isEmpty else {
            // Not proven. Keep the record and say so; do not delete, do not claim success.
            finish(verified, reason: reason, applied: applied)
            return
        }
        guard attempt < Self.restoreAttempts else {
            finish(verified, reason: reason, applied: applied)
            return
        }
        self.session = verified
        beginRestore(verified, reason: reason, mode: .recovering, attempt: attempt + 1)
    }
    static let restoreAttempts = 2

    /// Commits the confirmed outcome. The file survives until every entry is resolved.
    private func finish(_ value: WorkbenchSession, reason: String, applied: Int) {
        setOperation(nil)
        if value.isClean {
            session = nil
            activeWorkbench = nil
            unresolvedTitles = []
            unresolvedMembers = []
            RecoveryStore.remove(sessionURL)
            transition(to: .idle, "\(reason)-clean")
            PerfLog.mark("workbench.leave", "reason=\(reason) restored=\(applied)")
            TransientToast.show(hub.text("已退出工作台并恢复窗口位置", "Left the workbench and restored the window positions"))
            return
        }
        session = value
        unresolvedTitles = value.pending.map(\.title)
        unresolvedMembers = Set(value.pending.map(\.member))
        // A failed write leaves the previous file, which is a safe superset: it only ever
        // contains entries that were not confirmed yet.
        if !persist(value) {
            lastError = hub.text("恢复记录未能更新，下次启动会继续尝试。", "The recovery record could not be updated; the next launch will keep trying.")
        }
        transition(to: .failed, "\(reason)-pending")
        PerfLog.mark("workbench.leave.incomplete", "reason=\(reason) restored=\(applied) remaining=\(value.pending.count)")
        hub.notice = hub.text("有 \(value.pending.count) 个窗口未能恢复到进入工作台前的位置。可从状态栏菜单重试；恢复记录已保留。",
                              "\(value.pending.count) windows could not be returned to their previous position. Retry from the status bar menu; the recovery record is kept.")
    }

    /// Called once the window list is available. A record that cannot be read yet (empty
    /// enumeration, permission not granted) is kept and retried, never discarded.
    func recoverIfNeeded(attempt: Int = 0) {
        guard let pending = pendingSession else { return }
        guard state == .idle || state == .failed else { return }
        guard !hub.windows.isEmpty else {
            // Empty can mean "no windows" or "the enumeration has not run yet". Retrying
            // is cheap and bounded; dropping the record would be irreversible.
            guard attempt < Self.recoveryAttempts else {
                logger.notice("workbench recovery deferred: no windows after \(attempt) attempts; keeping the record")
                return
            }
            recoveryTask?.cancel()
            recoveryTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled else { return }
                // The first enumeration can be skipped entirely when the accessibility
                // probe has not finished yet (it is asynchronous and starts at launch).
                // Retrying the recovery without enumerating again left the record pending
                // forever and the windows in the grid.
                await self.windows.refresh()
                guard !Task.isCancelled else { return }
                recoverIfNeeded(attempt: attempt + 1)
            }
            return
        }
        recoveryTask?.cancel(); recoveryTask = nil
        pendingSession = nil
        session = pending
        activeWorkbench = pending.workbench
        beginRestore(pending, reason: "recover", mode: .recovering)
    }
    static let recoveryAttempts = 20

    /// The module was switched off: do not keep a hidden session alive behind a settings
    /// page the user can no longer reach.
    func suspendForModuleClose() {
        recoveryTask?.cancel(); recoveryTask = nil
        switch state {
        case .entering:
            restoreTask?.cancel(); verifyTask?.cancel()
            setOperation(nil)
            state = .idle
        case .active, .failed:
            leave()
        case .restoring:
            // The restore is already running and must be allowed to finish: cancelling it
            // would leave windows in the grid with only a file to describe them.
            break
        case .idle:
            break
        }
    }

    /// Best-effort restore while the app is terminating. Anything not confirmed stays in
    /// the record and is restored on the next launch.
    ///
    /// A restore that was still running has writes in flight. No read can prove that a
    /// timed-out request will not land after this process exits, so that case does not
    /// touch the windows at all: it keeps every entry for the next launch and returns
    /// without AX or the placement queue. The old path called `actionQueue.sync` for each
    /// entry, which meant waiting for the in-flight batch (including its frozen-window
    /// budget) and made the worst quit ~1 s.
    ///
    /// A normal quit gets one short, deadline-checked attempt per window on the calling
    /// thread. Responsive windows take milliseconds; an application that cannot answer is
    /// skipped instead of being sent more writes.
    func restoreOnQuit(deadline: TimeInterval = 0.6) {
        let started = CFAbsoluteTimeGetCurrent()
        let deadlineAt = started + max(0.05, deadline)
        let inFlight = state == .restoring || state == .entering || arranging
        let mode: WorkbenchRestorePolicy.Mode = state == .failed ? .recovering : .leaving
        // Cancel before the session guard: an enter that has not written its record yet has
        // no session, but its task would otherwise keep enumerating and could still apply a
        // grid while the process is terminating.
        recoveryTask?.cancel(); recoveryTask = nil
        restoreTask?.cancel(); verifyTask?.cancel()
        setOperation(nil)
        windows.cancelFrameOperations()
        guard let value = session else { return }
        let pending = value.pending
        if pending.isEmpty, !inFlight {
            RecoveryStore.remove(sessionURL)
            PerfLog.markSync("workbench.quit", "unresolved=0 remaining=0 inFlight=0")
            return
        }
        if inFlight {
            var keep = value
            for index in keep.entries.indices { keep.entries[index].restored = false }
            _ = persist(keep)
            PerfLog.markSync("workbench.quit",
                             "unresolved=\(pending.count) remaining=\(keep.pending.count) inFlight=1 skipped=1")
            return
        }
        let byID = Dictionary(uniqueKeysWithValues: hub.windows.map { ($0.id, $0) })
        var updated = value
        var unresolved = 0
        var decisions: [String] = []
        var moves: [(window: HubWindow, frame: CGRect, member: UUID)] = []
        for entry in pending {
            // A request from before the quit may still be delivered. Writing now cannot
            // prove it will not land later, so leave the entry to the next launch.
            if entry.writePending == true { unresolved += 1; continue }
            guard let window = byID[entry.identity] else {
                if isUnreadable(entry) {
                    unresolved += 1       // the app did not answer; the window may still exist
                } else {
                    updated = updated.resolving([entry.member])
                }
                continue
            }
            guard CFAbsoluteTimeGetCurrent() < deadlineAt else { unresolved += 1; continue }
            // Unreadable is not evidence. One short read decides; queueing writes into an
            // application that cannot answer is what turns quit into a stall.
            guard let current = windows.liveFrameBounded(window, timeout: 0.05) else {
                unresolved += 1; continue
            }
            let decision = WorkbenchRestorePolicy.decision(original: entry.original, target: entry.target,
                                                          placed: entry.placed, current: current, mode: mode)
            switch decision {
            case .keepUserPlacement, .alreadyInPlace:
                updated = updated.resolving([entry.member])
                decisions.append("\(entry.identity.suffix(6))=settled")
            case .putBack(let frame):
                moves.append((window, frame, entry.member))
            }
        }
        // One batch, one settle beat. Writing and reading each window separately made the
        // ordinary two-window quit take ~1 s with the old polling path.
        if !moves.isEmpty {
            let results = windows.placeBatchForQuit(moves.map { ($0.window, $0.frame) }, deadline: deadlineAt)
            for move in moves {
                guard let result = results[move.window.id] else {
                    unresolved += 1; decisions.append("\(move.window.id.suffix(6))=missing"); continue
                }
                decisions.append("\(move.window.id.suffix(6))=place applied=\(result.applied ? 1 : 0) pending=\(result.pending ? 1 : 0)")
                if result.applied, !result.pending {
                    updated = updated.resolving([move.member])
                } else {
                    unresolved += 1
                    if result.pending, let index = updated.entries.firstIndex(where: { $0.member == move.member }) {
                        updated.entries[index].writePending = true
                    }
                }
            }
        }
        if updated.isClean {
            RecoveryStore.remove(sessionURL)
        } else {
            _ = persist(updated)
        }
        session = updated
        PerfLog.markSync("workbench.quit",
                         "unresolved=\(unresolved) remaining=\(updated.pending.count) inFlight=0 elapsedMs=\(String(format: "%.1f", (CFAbsoluteTimeGetCurrent() - started) * 1000)) decisions=\(decisions.joined(separator: "|"))")
    }

    // MARK: - Placement

    /// Target frame per window identity, in Quartz coordinates.
    private func placement(for entries: [WorkbenchSessionEntry]) -> [String: CGRect] {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return [:] }
        // Keep the grid away from the screen edges: a window that fills the visible frame
        // becomes a candidate for the system's own tiling, which then moves it back to the
        // top of the screen and breaks the layout the user just entered.
        let area = visible.insetBy(dx: max(24, visible.width * 0.06), dy: max(24, visible.height * 0.08))
        let frames = WorkbenchLayout.frames(count: entries.count, in: area, gap: 10)
        guard frames.count == entries.count else { return [:] }
        let primary = NSScreen.screens.first?.frame.height ?? 0
        var result: [String: CGRect] = [:]
        for (entry, frame) in zip(entries, frames) { result[entry.identity] = ScreenCoordinates.flip(frame, primaryHeight: primary) }
        return result
    }

    private func apply(plan: [String: CGRect], operation op: UUID) {
        let byID = Dictionary(uniqueKeysWithValues: hub.windows.map { ($0.id, $0) })
        let pairs = plan.compactMap { identity, frame in byID[identity].map { ($0, frame) } }
        guard !pairs.isEmpty else { return }
        arranging = true
        windows.setFrames(pairs, operation: op) { results in
            guard self.operation == op, self.state == .active, var current = self.session else {
                self.arranging = false
                return
            }
            self.arranging = false
            let failed = results.filter { !$0.applied || $0.pending }.count
            // Record only what was verified without a timed-out request. A frame read from a
            // window that is still animating would describe a position this session never
            // asked for, and a write that may still land would make "the person moved this
            // window" true for a window this session itself moved. The timed-out marker is
            // persisted so a later leave — or a crash — still knows a request is in flight.
            for result in results {
                guard let index = current.entries.firstIndex(where: { $0.identity == result.identity }) else { continue }
                if result.pending { current.entries[index].writePending = true }
                if result.applied, !result.pending {
                    if let frame = result.frame { current.entries[index].placed = frame }
                    current.entries[index].writePending = nil
                }
            }
            self.session = current
            _ = self.persist(current)
            if failed > 0 { PerfLog.mark("workbench.arrange.incomplete", "failed=\(failed)") }
        }
    }

    func refreshCoverage() {
        guard let id = activeWorkbench, let workbench = workbenches.first(where: { $0.id == id }) else {
            missingTitles = []; ambiguousTitles = []; missingMembers = []; ambiguousMembers = []; return
        }
        let binding = WorkbenchMatching.bind(workbench.members, to: candidates())
        ambiguousTitles = workbench.members.filter { binding.ambiguous.contains($0.id) }.map(\.title)
        missingTitles = workbench.members.filter { binding.unmatched.contains($0.id) }.map(\.title)
        ambiguousMembers = Set(binding.ambiguous)
        missingMembers = Set(binding.unmatched)
    }
}
