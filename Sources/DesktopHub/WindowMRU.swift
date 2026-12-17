import AppKit
import ApplicationServices
import HubCore

/// Per-window recency from focus notifications.
///
/// `recentRank` used to be fed only by application activation, which cannot see a
/// change of focus *inside* one application: pressing ⌘` or clicking a second window
/// of the same app never activated the app again, so both windows kept their old
/// rank and the same-app switcher cycled in enumeration order.
///
/// This listens to each application's own `AXFocusedWindowChanged` /
/// `AXMainWindowChanged` notifications instead. That is an event stream owned by the
/// target process, not a scan: nothing is polled, and an application that never
/// changes focus costs nothing. Observers are installed when an app launches and
/// removed when it terminates, so the set follows the running applications.
///
/// All state sits behind one lock. Reads happen while sorting the window list on the
/// main thread, so they must never wait on another process; the AX read that resolves
/// a notification runs on its own queue and only the resulting id is published.
final class WindowMRUTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var ranks: [String: Int] = [:]
    private var counter = 0
    private var observers: [pid_t: AXObserver] = [:]
    private var pending: Set<pid_t> = []
    private var started = false
    private var launchObservers: [NSObjectProtocol] = []
    private let queue = DispatchQueue(label: "dev.local.DesktopHub.window-mru", qos: .utility)
    private let reader = FocusedWindowReader()

    /// The callback has to be a C function; the tracker arrives as an unretained
    /// refcon, which is safe because every observer is removed in `stop()` and the
    /// tracker outlives the observers it installs.
    private static let callback: AXObserverCallback = { _, element, notification, refcon in
        guard let refcon else { return }
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success else { return }
        let name = notification as String
        let tracker = Unmanaged<WindowMRUTracker>.fromOpaque(refcon).takeUnretainedValue()
        DispatchQueue.main.async { tracker.note(name, pid: pid) }
    }

    var ranker: (String) -> Int { { [weak self] id in self?.rank(id) ?? 0 } }

    func start() {
        lock.lock()
        guard !started else { lock.unlock(); return }
        started = true
        lock.unlock()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            launchObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                let pid = app.processIdentifier
                if name == NSWorkspace.didTerminateApplicationNotification { self?.remove(pid: pid) }
                else if app.activationPolicy == .regular { self?.install(pid: pid) }
            })
        }
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            install(pid: app.processIdentifier)
        }
        // Activation is still the cheapest signal for the first window of an app, and
        // the only one that also fires when the app was already frontmost but changed
        // Space. It complements the per-window notifications rather than replacing them.
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didDeactivateApplicationNotification] {
            launchObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                self?.note(name == NSWorkspace.didActivateApplicationNotification ? "activate" : "deactivate", pid: app.processIdentifier)
            })
        }
    }

    func stop() {
        lock.lock()
        started = false
        let installed = observers
        observers.removeAll()
        ranks.removeAll(); counter = 0; pending.removeAll()
        lock.unlock()
        for (_, observer) in installed {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        let center = NSWorkspace.shared.notificationCenter
        launchObservers.forEach { center.removeObserver($0) }
        launchObservers.removeAll()
    }

    /// Called by the window service after it performs an activation itself, so the
    /// switcher's next open starts from the window it just focused even if the target
    /// app is slow to publish its own notification.
    func touch(_ id: String) {
        lock.lock(); counter += 1; ranks[id] = counter; lock.unlock()
    }

    func rank(_ id: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return ranks[id] ?? 0
    }

    func lastFocusedWindowID(for pid: pid_t, in windows: [HubWindow]) -> String? {
        lock.lock()
        let snapshot = ranks
        lock.unlock()
        return windows.filter { $0.pid == pid && snapshot[$0.id] != nil }
            .max { (snapshot[$0.id] ?? 0) < (snapshot[$1.id] ?? 0) }?.id
    }

    /// Drops identities that no longer exist. Without this the dictionary grows with
    /// every window ever seen in the session.
    func prune(keeping ids: Set<String>) {
        lock.lock()
        ranks = ranks.filter { ids.contains($0.key) }
        lock.unlock()
    }

    private func note(_ notification: String, pid: pid_t) {
        guard pid != ProcessInfo.processInfo.processIdentifier else { return }
        lock.lock()
        guard started, observers[pid] != nil || notification == "activate" || notification == "deactivate" else {
            lock.unlock(); return
        }
        // A burst of notifications (window created, focused, main changed) is one
        // question: which window has focus now. Coalesce until that read returns.
        guard pending.insert(pid).inserted else { lock.unlock(); return }
        lock.unlock()
        reader.read(pid) { [weak self] id in
            guard let self else { return }
            self.lock.lock(); self.pending.remove(pid); self.lock.unlock()
            guard let id else { return }
            self.touch(id)
        }
    }

    private func install(pid: pid_t) {
        guard pid != ProcessInfo.processInfo.processIdentifier else { return }
        lock.lock(); let known = observers[pid] != nil; lock.unlock()
        guard !known else { return }
        queue.async { [weak self] in
            guard let self else { return }
            var observer: AXObserver?
            guard AXObserverCreate(pid, Self.callback, &observer) == .success, let observer else { return }
            let app = AXUIElementCreateApplication(pid)
            // A hung target must not stall installation; the timeout only bounds the
            // registration calls, never the notification stream itself.
            AXUIElementSetMessagingTimeout(app, 0.1)
            let refcon = Unmanaged.passUnretained(self).toOpaque()
            var added = 0
            for name in [kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification, kAXWindowCreatedNotification] {
                if AXObserverAddNotification(observer, app, name as CFString, refcon) == .success { added += 1 }
            }
            guard added > 0 else { return }
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
            self.lock.lock()
            if self.started { self.observers[pid] = observer }
            let keep = self.started
            self.lock.unlock()
            if !keep { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        }
    }

    private func remove(pid: pid_t) {
        lock.lock()
        let observer = observers.removeValue(forKey: pid)
        lock.unlock()
        guard let observer else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }
}
