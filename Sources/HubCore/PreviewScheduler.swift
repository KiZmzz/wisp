import Foundation

/// Bounded, cancellable scheduling for window thumbnails.
///
/// The previous limiter was three `CheckedContinuation`s in a FIFO array. Two problems
/// showed up in use: a queued request could not be withdrawn, so a cancelled card kept
/// its slot until it finally ran (and only then noticed `Task.isCancelled`), and every
/// request had the same weight, so the window under the keyboard could wait behind
/// nine cards the pointer had already left.
///
/// This scheduler keeps the queue explicit:
///
/// - **Priority** — selected, expanded, visible, background. The queue is ordered, so a
///   promoted request runs before anything enqueued earlier at a lower weight.
/// - **Deduplication** — one entry per key. A second request for the same window while
///   one is queued or running does not start a second capture; it only raises the
///   queued priority.
/// - **Cancellation** — removing a queued entry frees its slot immediately. Cancelling a
///   running entry cancels its task and returns `nil` to the caller.
/// - **Sessions** — every entry carries the switcher session that asked for it, so
///   closing the panel can drop everything that belongs to it without touching the
///   Launchpad's requests (session `0`).
///
/// State is guarded by one lock instead of an actor on purpose: `run` has to decide
/// whether *this* call owns the queue entry before it suspends, or a cancelled duplicate
/// would cancel the original caller's capture.
public final class PreviewScheduler: @unchecked Sendable {
    public enum Priority: Int, Comparable, Sendable {
        case selected = 0
        case expanded = 1
        case visible = 2
        case background = 3
        public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    private struct Entry {
        let id: UUID
        let key: String
        let session: UInt64
        var priority: Priority
        let sequence: UInt64
        let operation: @Sendable () async -> Any?
        let resume: @Sendable (Any?) -> Void
    }

    private struct Running {
        let id: UUID
        let session: UInt64
        let task: Task<Void, Never>
    }

    private let lock = NSLock()
    private let limit: Int
    private var queue: [Entry] = []
    private var running: [String: Running] = [:]
    private var sequence: UInt64 = 0

    public init(limit: Int = 2) { self.limit = max(1, limit) }

    public var queuedCount: Int { lock.lock(); defer { lock.unlock() }; return queue.count }
    public var runningCount: Int { lock.lock(); defer { lock.unlock() }; return running.count }

    /// Runs `operation` when a slot is free. Returns `nil` when the request was
    /// deduplicated, cancelled, or superseded.
    public func run<T: Sendable>(key: String, priority: Priority, session: UInt64,
                                 operation: @escaping @Sendable () async -> T) async -> T? {
        let id = UUID()
        let value: Any? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let accepted = enqueue(Entry(id: id, key: key, session: session, priority: priority,
                                             sequence: 0, operation: { await operation() },
                                             resume: { continuation.resume(returning: $0) }))
                if !accepted { continuation.resume(returning: nil) }
            }
        } onCancel: {
            self.cancel(id: id)
        }
        return value as? T
    }

    /// Raises the priority of a queued request. Used when a card becomes the keyboard
    /// selection while its visible-priority capture is still waiting.
    public func promote(key: String, to priority: Priority) {
        lock.lock()
        if let index = queue.firstIndex(where: { $0.key == key }), queue[index].priority > priority {
            queue[index].priority = priority
            queue.sort(by: Self.order)
        }
        lock.unlock()
    }

    /// Drops everything a switcher session asked for. Launchpad requests use session 0
    /// and survive. A running capture keeps its slot until it actually returns — the
    /// slot bound is what protects the window server — but its task is cancelled so it
    /// stops at the next suspension point and never publishes into the new session.
    public func cancel(session: UInt64) {
        guard session != 0 else { return }
        lock.lock()
        let dropped = queue.filter { $0.session == session }
        queue.removeAll { $0.session == session }
        let cancelled = running.values.filter { $0.session == session }
        lock.unlock()
        dropped.forEach { $0.resume(nil) }
        cancelled.forEach { $0.task.cancel() }
        pump()
    }

    public func cancelAll() {
        lock.lock()
        let dropped = queue
        queue.removeAll()
        let cancelled = Array(running.values)
        lock.unlock()
        dropped.forEach { $0.resume(nil) }
        cancelled.forEach { $0.task.cancel() }
    }

    private func cancel(id: UUID) {
        lock.lock()
        if let index = queue.firstIndex(where: { $0.id == id }) {
            let entry = queue.remove(at: index)
            lock.unlock()
            entry.resume(nil)
            pump()
            return
        }
        let running = self.running.first { $0.value.id == id }?.value
        lock.unlock()
        running?.task.cancel()
    }

    /// Returns false when this call did not become the owner of the key.
    private func enqueue(_ entry: Entry) -> Bool {
        lock.lock()
        if let index = queue.firstIndex(where: { $0.key == entry.key }) {
            if queue[index].priority > entry.priority {
                queue[index].priority = entry.priority
                queue.sort(by: Self.order)
            }
            lock.unlock()
            return false
        }
        guard running[entry.key] == nil else { lock.unlock(); return false }
        sequence += 1
        queue.append(Entry(id: entry.id, key: entry.key, session: entry.session, priority: entry.priority,
                           sequence: sequence, operation: entry.operation, resume: entry.resume))
        queue.sort(by: Self.order)
        pumpLocked()
        lock.unlock()
        return true
    }

    private static func order(_ left: Entry, _ right: Entry) -> Bool {
        left.priority == right.priority ? left.sequence < right.sequence : left.priority < right.priority
    }

    /// Starts queued work while capacity remains. Runs under the lock and registers the
    /// task before releasing it, so two callers cannot both claim the same free slots
    /// and an operation that finishes immediately still finds its own entry to remove.
    private func pumpLocked() {
        while running.count < limit, !queue.isEmpty {
            let entry = queue.removeFirst()
            let task = Task { [weak self] in
                let value = await entry.operation()
                entry.resume(value)
                self?.finish(key: entry.key, id: entry.id)
            }
            running[entry.key] = Running(id: entry.id, session: entry.session, task: task)
        }
    }

    private func finish(key: String, id: UUID) {
        lock.lock()
        if running[key]?.id == id { running.removeValue(forKey: key) }
        pumpLocked()
        lock.unlock()
    }

    private func pump() {
        lock.lock()
        pumpLocked()
        lock.unlock()
    }
}
