import AppKit
import ApplicationServices
import ScreenCaptureKit
import HubCore
import OSLog

struct HubWindow: Identifiable, @unchecked Sendable {
    let id: String
    let pid: pid_t
    let appName: String
    let bundleID: String
    let appURL: URL?
    let title: String
    let element: AXUIElement
    let frame: CGRect // Quartz global coordinates
    let minimized: Bool
    let hidden: Bool
    let windowID: CGWindowID?
    @MainActor var icon: NSImage { appURL.map { NSWorkspace.shared.icon(forFile: $0.path) } ?? NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil)! }
    /// Cheap identity for "did the window list actually change". Publishing an equal list
    /// still invalidates every view that observes `HubState`, which is what turned a
    /// periodic preview refresh into a whole-bar repaint.
    var signature: String {
        "\(id)|\(title)|\(minimized ? 1 : 0)\(hidden ? 1 : 0)|\(Int(frame.minX)),\(Int(frame.minY)),\(Int(frame.width)),\(Int(frame.height))"
    }
    /// A copy with one flag changed. `HubWindow` is immutable so the list can be
    /// compared by signature; an action that already succeeded updates the row
    /// immediately and the next enumeration only confirms it.
    func setting(minimized: Bool? = nil, hidden: Bool? = nil) -> HubWindow {
        HubWindow(id: id, pid: pid, appName: appName, bundleID: bundleID, appURL: appURL, title: title,
                  element: element, frame: frame, minimized: minimized ?? self.minimized,
                  hidden: hidden ?? self.hidden, windowID: windowID)
    }
}

enum Permissions {
    @MainActor static var accessibility: Bool { PermissionCenter.shared.accessibility }
    @MainActor static var screen: Bool { PermissionCenter.shared.screen }
    @MainActor static func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
    @MainActor static func requestScreen() { PermissionCenter.shared.requestScreen() }
    @MainActor static var fullDisk: Bool { PermissionCenter.shared.fullDisk }
    @MainActor static func openFullDisk() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
    }
}

func axValue(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
    return value
}
func axFrame(_ element: AXUIElement) -> CGRect? {
    guard let p = axValue(element, kAXPositionAttribute), let s = axValue(element, kAXSizeAttribute),
          CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
    var point = CGPoint.zero, size = CGSize.zero
    guard AXValueGetValue(p as! AXValue, .cgPoint, &point), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
    return CGRect(origin: point, size: size)
}

/// The identity of the window-placement batch that is allowed to run. A newer batch
/// replaces it; an older block sees the change and stops at its next window.
private final class FrameGate: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UUID?
    func set(_ id: UUID?) { lock.lock(); value = id; lock.unlock() }
    func isCurrent(_ id: UUID) -> Bool { lock.lock(); defer { lock.unlock() }; return value == id }
}

/// One snap or layout-button placement. A newer click replaces the generation, and the
/// placement queue reads it from off the main actor.
private final class PlacementGate: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    func bump() -> UInt64 {
        lock.lock(); generation += 1; let value = generation; lock.unlock(); return value
    }
    func isCurrent(_ generation: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }; return self.generation == generation
    }
}

/// One live-frame read. AX references are immutable handles; the read runs on a serial
/// queue so a frozen application cannot serialize a burst of IPC from several restores.
private struct LiveFrameTarget: @unchecked Sendable {
    let id: String
    let element: AXUIElement
}

/// Lets the caller cancel a batch read without waiting for the target application's
/// timeout. The continuation is resumed exactly once, from either the read queue or the
/// cancellation handler.
private final class LiveFrameRead: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[String: CGRect], Never>?
    private var cancelled = false

    func attach(_ continuation: CheckedContinuation<[String: CGRect], Never>) {
        lock.lock()
        if cancelled {
            lock.unlock()
            continuation.resume(returning: [:])
            return
        }
        self.continuation = continuation
        lock.unlock()
    }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() {
        lock.lock()
        cancelled = true
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: [:])
    }
    func finish(_ frames: [String: CGRect]) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: frames)
    }
}

/// `NSImage` is not `Sendable`, so the scheduler's result crosses back in a box. The
/// image is created and cached on the main actor and only read here.
private struct ThumbnailBox: @unchecked Sendable { let image: NSImage? }

/// AX references are immutable handles; actions are serialized on actionQueue.
private struct WindowActionTarget: @unchecked Sendable { let element: AXUIElement }

@MainActor
final class WindowService {
    let state: HubState
    private var refreshing = false
    private var refreshWaiters: [CheckedContinuation<Void, Never>] = []
    private var refreshedAt: [String: Date] = [:]
    /// Applications whose AX window list could not be read in the last enumeration.
    /// A missing window from one of these is not evidence that it was closed; recovery
    /// uses this to keep the record while the app is frozen.
    private(set) var unreadablePIDs: Set<pid_t> = []
    private var history: [String: [CGRect]] = [:]
    private var generation = 0
    private var cachedThumbnails: [String: (image: NSImage, time: Date, cost: Int)] = [:]
    private var thumbnailOrder: [String] = []
    private var previewGeneration = 0
    private var activationGeneration: UInt64 = 0
    private var captureCatalog: Task<SCShareableContent, Error>?
    private var captureCatalogAt = Date.distantPast
    private let previewScheduler = PreviewScheduler(limit: 2)
    /// Per-window recency. A switcher is only useful if the window you just came from
    /// is first, so the order follows real focus changes rather than enumeration order.
    /// The tracker owns an AX observer per running application; see `WindowMRUTracker`.
    private let recency = WindowMRUTracker()
    private var activationObservers: [NSObjectProtocol] = []
    private let focusReader = FocusedWindowReader()
    private let focusWorker = WindowFocusWorker()
    /// Identity of the window-placement transaction currently allowed to run. Guarded by
    /// its own lock because the placement queue reads it off the main actor.
    private let frameGate = FrameGate()
    /// Snap and the layout buttons share one placement at a time. A newer request
    /// replaces this generation so the older one stops instead of finishing afterwards.
    private let placementGate = PlacementGate()
    private let actionQueue = DispatchQueue(label: "dev.local.DesktopHub.windowActions", qos: .userInitiated)
    /// Reads are serialized separately from placements: a restore's read-back must not sit
    /// behind a 2 s placement batch, and a frozen app must not compete with itself.
    private let readQueue = DispatchQueue(label: "dev.local.DesktopHub.windowReads", qos: .userInitiated)
    init(state: HubState) { self.state = state }
    func stop() {
        focusWorker.cancel()
        _ = placementGate.bump()
        generation += 1; state.windows = []; clearPreviews(); history.removeAll(); refreshedAt.removeAll(); unreadablePIDs = []
        activationObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        activationObservers = []
        recency.stop()
    }
    func clearPreviews() {
        previewGeneration += 1
        previewScheduler.cancelAll()
        cachedThumbnails.removeAll(); thumbnailOrder = []; captureCatalog?.cancel(); captureCatalog = nil
    }
    private func observeActivations() {
        guard activationObservers.isEmpty else { return }
        recency.start()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didDeactivateApplicationNotification] {
            activationObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                Task { @MainActor in self?.recordFocusedWindow(of: app.processIdentifier) }
            })
        }
    }
    private func recordFocusedWindow(of pid: pid_t) {
        guard pid != ProcessInfo.processInfo.processIdentifier else { return }
        let revision = generation
        focusReader.read(pid) { [weak self] id in
            guard let self, self.generation == revision, let id else { return }
            self.recency.touch(id)
        }
    }
    func touch(_ id: String) { recency.touch(id) }
    func refresh(app bundleID: String? = nil) async {
        guard Permissions.accessibility else { return }
        observeActivations()
        let key = bundleID ?? "*"
        if let date = refreshedAt[key], Date().timeIntervalSince(date) < 0.35 { return }
        if refreshing {
            await withCheckedContinuation { refreshWaiters.append($0) }
            guard !Task.isCancelled else { return }; await refresh(app: bundleID); return
        }
        refreshing = true
        defer { refreshing = false; let waiters = refreshWaiters; refreshWaiters = []; waiters.forEach { $0.resume() } }
        let revision = generation
        let perfStart = PerfLog.enabled ? CFAbsoluteTimeGetCurrent() : 0
        let result = await Task.detached(priority: .userInitiated) { () -> (windows: [HubWindow], unreadable: Set<pid_t>, apps: [(pid_t, String, String, URL?, Bool)]) in
            // Launch Services answers this synchronously. With a dozen apps running it can
            // take tens of milliseconds, which on the main actor lands inside the switcher's
            // first frame — the worst stall in a warm open was exactly this call.
            let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && (bundleID == nil || $0.bundleIdentifier == bundleID) }
                .map { ($0.processIdentifier, $0.localizedName ?? "App", $0.bundleIdentifier ?? "", $0.bundleURL, $0.isHidden) }
            let visible = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
            let observations: [WindowIdentityObservation] = visible.compactMap { info in
                guard (info[kCGWindowLayer as String] as? Int ?? 0) == 0,
                      let pid = info[kCGWindowOwnerPID as String] as? Int32,
                      let id = info[kCGWindowNumber as String] as? UInt32,
                      let dictionary = info[kCGWindowBounds as String] as? NSDictionary,
                      let frame = CGRect(dictionaryRepresentation: dictionary) else { return nil }
                return WindowIdentityObservation(id: id, pid: pid, title: info[kCGWindowName as String] as? String, frame: frame)
            }
            var windows: [HubWindow] = []
            var unreadable = Set<pid_t>()
            for (pid, name, bundle, url, hidden) in apps {
                if WindowService.windowReadIsInjectedUnreadable(pid) {
                    unreadable.insert(pid); continue
                }
                let app = AXUIElementCreateApplication(pid)
                // 0.12 s was tight enough that minimizing a busy app made its own
                // enumeration time out, and the empty result was then treated as
                // "this app has no windows" — the list lost every window it owned.
                AXUIElementSetMessagingTimeout(app, 0.25)
                guard let raw = axValue(app, kAXWindowsAttribute) else { unreadable.insert(pid); continue }
                guard let list = raw as? [AXUIElement] else { unreadable.insert(pid); continue }
                for element in list {
                    AXUIElementSetMessagingTimeout(element, 0.12)
                    guard let frame = axFrame(element), frame.width > 30, frame.height > 30 else { continue }
                    let rawTitle = axValue(element, kAXTitleAttribute) as? String ?? ""
                    let minimized = axValue(element, kAXMinimizedAttribute) as? Bool ?? false
                    let windowID = WindowIdentityMatcher.match(pid: pid, title: rawTitle, frame: frame, observations: observations)
                    let captureTitle = observations.first { $0.id == windowID && $0.pid == pid }?.title ?? ""
                    let title = !rawTitle.isEmpty ? rawTitle : (!captureTitle.isEmpty ? captureTitle : name)
                    // AX object equality/hash remains stable for the lifetime of its represented window.
                    let id = "\(pid):\(CFHash(element))"
                    windows.append(HubWindow(id: id, pid: pid, appName: name, bundleID: bundle, appURL: url, title: title, element: element, frame: frame, minimized: minimized, hidden: hidden, windowID: windowID))
                }
            }
            return (windows, unreadable, apps)
        }.value
        let apps = result.apps
        guard generation == revision else { return }
        if PerfLog.enabled { PerfLog.since(perfStart, "windows.refresh", "apps=\(apps.count) windows=\(result.windows.count) unreadable=\(result.unreadable.count) scoped=\(bundleID ?? "*")") }
        if let bundleID {
            let scope = Set(apps.map { $0.0 })
            unreadablePIDs.subtract(scope)
            unreadablePIDs.formUnion(result.unreadable)
        } else {
            let live = Set(apps.map { $0.0 })
            unreadablePIDs.formIntersection(live)
            unreadablePIDs.formUnion(result.unreadable)
        }
        // An application whose AX tree could not be read this round keeps the rows it
        // had. Only a successful read that returns zero windows is allowed to empty it.
        let merged: [HubWindow]
        if let bundleID {
            merged = state.windows.filter { $0.bundleID != bundleID || result.unreadable.contains($0.pid) } + result.windows
        } else {
            let live = Set(apps.map { $0.0 })
            merged = result.windows + state.windows.filter { result.unreadable.contains($0.pid) && live.contains($0.pid) }
        }
        // Identical lists are not news. Assigning anyway republished `HubState.windows`,
        // which re-evaluated the app bar, the launcher and the switcher for nothing.
        if merged.map(\.signature) != state.windows.map(\.signature) { state.windows = merged }
        // A failed read is not cached: the next call retries instead of showing a
        // truncated list for the next third of a second.
        refreshedAt[key] = result.unreadable.isEmpty ? Date() : nil
        let valid = Set(state.windows.map(\.id)); history = history.filter { valid.contains($0.key) }
        recency.prune(keeping: valid)
        let ids = Set(state.windows.map { $0.id + ":" + $0.title }); cachedThumbnails = cachedThumbnails.filter { entry in ids.contains(entry.key) || ids.contains(where: { entry.key.hasPrefix($0 + "|w") }) }
        thumbnailOrder.removeAll { key in !ids.contains(key) && !ids.contains(where: { key.hasPrefix($0 + "|w") }) }
    }
    func filtered(query: String = "", app: String? = nil, respectVisibilityFilters: Bool = true) -> [HubWindow] {
        let p = state.preferences
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let primary = NSScreen.screens.first?.frame.height ?? 0
        let matches = state.windows.filter { w in
            if let app, w.bundleID != app { return false }
            if respectVisibilityFilters && !p.showMinimized && w.minimized { return false }
            if respectVisibilityFilters && !p.showHidden && w.hidden { return false }
            if p.excludedApps.contains(w.bundleID) { return false }
            if respectVisibilityFilters && p.currentScreenOnly, let screen, !screen.frame.intersects(ScreenCoordinates.flip(w.frame, primaryHeight: primary)) { return false }
            return query.isEmpty || (w.title + " " + w.appName).localizedCaseInsensitiveContains(query)
        }
        // Most recently used first. Windows never touched keep the order the
        // window server gave us, which is stable between refreshes.
        let rank = recency.ranker
        return matches.enumerated().sorted { left, right in
            let a = rank(left.element.id), b = rank(right.element.id)
            return a == b ? left.offset < right.offset : a > b
        }.map(\.element)
    }
    func lastFocusedWindowID(for pid: pid_t) -> String? {
        recency.lastFocusedWindowID(for: pid, in: state.windows)
    }
    func focus(_ window: HubWindow) { touch(window.id); focus(element: window.element, pid: window.pid) }
    /// Brings another application to the front.
    ///
    /// Three constraints come from measurement, not preference:
    ///
    /// 1. `NSRunningApplication.activate` is refused when the caller is not itself the
    ///    active app, and a bar click never activates us — the icon's `acceptsFirstMouse`
    ///    deliberately delivers the click without taking focus. The acceptance run measured
    ///    `activate` returning false while the app stayed behind Finder.
    /// 2. `AXFrontmost` is not enough on its own: some apps (measured: WeCom) accept the
    ///    attribute, return success, and ignore it. A LaunchServices open with
    ///    `activates = true` is the fallback that works regardless of who is frontmost.
    /// 3. The AX call is cross-process IPC. It must not run on the main thread, and a
    ///    superseded request must not keep running: clicking A then B must end on B, and
    ///    clicking A then switching to C by hand must not drag A back.
    @discardableResult
    func bringToFront(_ running: NSRunningApplication) -> UInt64 {
        let pid = running.processIdentifier
        let url = running.bundleURL
        let generation = nextActivationGeneration()
        let previousFront = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let app = AXUIElementCreateApplication(pid)
        PerfLog.mark("focus.activate.begin", "pid=\(pid) gen=\(generation) front=\(bundleName(previousFront))")
        actionQueue.async { [weak self] in
            AXUIElementSetMessagingTimeout(app, 0.2)
            let code = AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            Task { @MainActor [weak self] in
                guard let self, self.isCurrentActivation(generation) else { return }
                let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
                PerfLog.mark("focus.activate", "pid=\(pid) gen=\(generation) ax=\(code.rawValue) front=\(self.bundleName(front))")
                guard front != pid else { return }
                try? await Task.sleep(for: .milliseconds(220))
                guard self.isCurrentActivation(generation) else { return }
                let now = NSWorkspace.shared.frontmostApplication?.processIdentifier
                guard now != pid else { return }
                self.reopenApplication(pid: pid, url: url, generation: generation, previousFront: previousFront)
            }
        }
        return generation
    }

    /// AXFrontmost can succeed while raising a stale window fails. In that case
    /// being the frontmost process is not proof that a usable window appeared.
    /// A native reopen lets the application restore/recreate its own window.
    private func reopenApplication(pid: pid_t, url: URL?, generation: UInt64, previousFront: pid_t?) {
        let now = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard WindowActivationRecovery.mayReopen(current: isCurrentActivation(generation), front: now,
            target: pid, previousFront: previousFront, ownPID: ProcessInfo.processInfo.processIdentifier),
            let url, NSRunningApplication(processIdentifier: pid)?.isTerminated == false else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = false
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [weak self] _, error in
            Task { @MainActor in
                guard let self, self.isCurrentActivation(generation) else { return }
                PerfLog.mark("focus.activate.open",
                    "pid=\(pid) gen=\(generation) error=\(error?.localizedDescription ?? "nil") front=\(self.bundleName(NSWorkspace.shared.frontmostApplication?.processIdentifier))")
            }
        }
    }
    /// Invalidates any activation still in flight. Called when the module stops, so a
    /// queued request cannot touch another app after the bar is gone.
    func cancelActivation() { _ = nextActivationGeneration() }
    private func nextActivationGeneration() -> UInt64 { activationGeneration &+= 1; return activationGeneration }
    private func isCurrentActivation(_ generation: UInt64) -> Bool { activationGeneration == generation }
    private func bundleName(_ pid: pid_t?) -> String {
        guard let pid else { return "nil" }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "\(pid)"
    }

    func showAllWindows(of application: NSRunningApplication) {
        focusWorker.cancel()
        let pid = application.processIdentifier
        PerfLog.mark("focus.showAll.begin", "pid=\(pid) front=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil") usActive=\(NSApp.isActive)")
        application.unhide()
        bringToFront(application)
        guard Permissions.accessibility else { return }
        actionQueue.async { [weak self] in
            // Read at click time: the preview cache may predate a newly opened or
            // minimized window. Never block pointer tracking on another app's AX.
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.12)
            guard let windows = axValue(app, kAXWindowsAttribute) as? [AXUIElement] else { return }
            var restored = false
            for window in windows {
                AXUIElementSetMessagingTimeout(window, 0.12)
                guard axValue(window, kAXMinimizedAttribute) as? Bool == true else { continue }
                if AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse) == .success {
                    restored = true
                }
            }
            guard restored else { return }
            Task { @MainActor [weak self] in
                // Re-activate after restoring. The old guard (`running.isActive`) only fired
                // when the app was already in front — exactly the case that does not need it.
                // The acceptance run measured "windows restored, app not frontmost".
                // Stealing focus back is only wrong when the user has moved to another app.
                if let running = NSRunningApplication(processIdentifier: pid) {
                    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
                    let frontIsUs = front == ProcessInfo.processInfo.processIdentifier
                    let frontIsTarget = front == pid
                    PerfLog.mark("focus.showAll.afterRestore", "pid=\(pid) isActive=\(running.isActive) front=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil") frontIsUs=\(frontIsUs)")
                    // Re-assert frontmost: restoring a minimized window can hand focus back.
                    // Skip only if a third app took focus in the meantime.
                    if running.isActive || frontIsUs || frontIsTarget { self?.bringToFront(running) }
                }
                if let bundle = application.bundleIdentifier {
                    await self?.refreshAfterAction(bundleID: bundle)
                }
            }
        }
    }
    func focus(element: AXUIElement, pid: pid_t) {
        guard let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated else { return }
        let previousFront = NSWorkspace.shared.frontmostApplication?.processIdentifier
        running.unhide()
        let activation = bringToFront(running)
        guard Permissions.accessibility else {
            focusWorker.cancel()
            reopenApplication(pid: pid, url: running.bundleURL, generation: nextActivationGeneration(), previousFront: previousFront)
            PermissionCenter.shared.refresh()
            return
        }
        // AX is cross-process IPC; an unresponsive target must not stall the
        // bar's pointer tracking or the preview's dismissal animation.
        let target = WindowActionTarget(element: element)
        focusWorker.submit(activate: {}, operation: {
            AXUIElementSetMessagingTimeout(target.element, 0.12)
            AXUIElementSetAttributeValue(target.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            return AXUIElementPerformAction(target.element, kAXRaiseAction as CFString)
        }, completion: { [weak self] result in
            guard let self, self.isCurrentActivation(activation) else { return }
            if result != .success {
                Logger(subsystem: "dev.local.DesktopHub", category: "WindowFocus").notice("AX raise pid=\(pid) result=\(result.rawValue); requesting native window recovery")
                // Invalidate the earlier AXFrontmost/220 ms fallback, so recovery
                // cannot issue a second reopen or supersede a newer click.
                self.reopenApplication(pid: pid, url: running.bundleURL,
                    generation: self.nextActivationGeneration(), previousFront: previousFront)
            }
            switch WindowFocusRecovery.forResult(result) {
            case .refreshWindows:
                let id = "\(pid):\(CFHash(target.element))"
                self.state.windows.removeAll { $0.id == id }
                if let bundle = running.bundleIdentifier { Task { await self.refreshAfterAction(bundleID: bundle) } }
            case .recheckAccess: PermissionCenter.shared.refresh()
            case .none, .nativeActivation: break
            }
        })
    }
    /// The frontmost app's focused window. Working from the element alone means
    /// a shortcut or a drag can act immediately, without enumerating every window.
    func frontWindow() -> (element: AXUIElement, id: String, pid: pid_t, quartz: CGRect)? {
        guard Permissions.accessibility else { state.requestPermissions?(); return nil }
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let pid = app.processIdentifier
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.2)
        guard let raw = axValue(axApp, kAXFocusedWindowAttribute), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        let element = raw as! AXUIElement
        guard let frame = axFrame(element) else { return nil }
        return (element, "\(pid):\(CFHash(element))", pid, frame)
    }
    func placeOnFront(_ placement: WindowPlacement) {
        // Shortcuts run while another app is front, so its focused window is the target.
        // The layout buttons live in this app's settings window: by then we are frontmost
        // and `frontWindow()` is empty. Arrange the window that was just behind us.
        if let front = frontWindow() {
            apply(placement, element: front.element, id: front.id, pid: front.pid, quartz: front.quartz)
            return
        }
        guard let other = foremostOtherWindow() else {
            state.notice = state.text("没有可整理的窗口。", "No window to arrange.")
            return
        }
        apply(placement, element: other.element, id: other.id, pid: other.pid, quartz: other.quartz)
    }
    /// The on-screen window of another app that sits nearest the front.
    /// Window list order is front to back, so the first ordinary window that is not
    /// ours is the one the person was using before settings came forward.
    private func foremostOtherWindow() -> (element: AXUIElement, id: String, pid: pid_t, quartz: CGRect)? {
        let own = ProcessInfo.processInfo.processIdentifier
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for entry in info {
            guard (entry[kCGWindowLayer as String] as? Int ?? 0) == 0,
                  let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  pid != own, pid > 0 else { continue }
            let bounds = (entry[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } ?? .zero
            guard bounds.width >= 200, bounds.height >= 120 else { continue }
            let axApp = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(axApp, 0.2)
            guard let raw = axValue(axApp, kAXFocusedWindowAttribute), CFGetTypeID(raw) == AXUIElementGetTypeID() else { continue }
            let element = raw as! AXUIElement
            guard let frame = axFrame(element), frame.width > 30, frame.height > 30 else { continue }
            return (element, "\(pid):\(CFHash(element))", pid, frame)
        }
        return nil
    }
    /// Why a press that was accepted did not remove the window.
    enum CloseBlock: Equatable {
        /// A sheet or dialog is up. This is the only case that is actually asking the user.
        case confirmation
        /// The window is still on screen and nothing is asking.
        case refused
    }

    /// Outcome of a close request. "The button accepted the press" is not the same fact as
    /// "the window is gone": an application with unsaved changes keeps the window and
    /// shows a save sheet, and the switcher must not pretend otherwise.
    enum CloseOutcome: Equatable {
        case closed
        case stillOpen(CloseBlock)
        /// The press was accepted, but the window list could not be read afterwards, so
        /// "closed" cannot be claimed. The caller keeps the row; the next refresh settles it.
        case unconfirmed(AXError?)
        case failed(AXError)
    }

    func close(_ window: HubWindow, completion: (@MainActor (CloseOutcome) -> Void)? = nil) {
        actionQueue.async { [weak self] in
            AXUIElementSetMessagingTimeout(window.element, 0.12)
            // "No close button" is an answer from the app. A failed read is not: leaving the
            // default at `.actionUnsupported` reported a timed-out window as an app that
            // cannot close at all.
            var raw: CFTypeRef?
            let readError = AXUIElementCopyAttributeValue(window.element, kAXCloseButtonAttribute as CFString, &raw)
            let result: AXError
            if readError != .success {
                result = readError
            } else if let button = raw, CFGetTypeID(button) == AXUIElementGetTypeID() {
                AXUIElementSetMessagingTimeout(button as! AXUIElement, 0.12)
                result = AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString)
            } else {
                result = .actionUnsupported
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard result == .success else {
                    // The caller owns the message now: a close started from the switcher is
                    // reported in the panel, next to the card, instead of as an alert over
                    // whatever page happens to be open.
                    if result == .apiDisabled { PermissionCenter.shared.refresh() }
                    completion?(.failed(result))
                    await self.refreshAfterAction(bundleID: window.bundleID)
                    return
                }
                switch await self.confirmClosed(window) {
                case .closed:
                    // The list is the user's feedback loop: drop the row now and let the
                    // refresh confirm it, instead of leaving a dead card until the next
                    // enumeration returns.
                    self.state.windows.removeAll { $0.id == window.id }
                    completion?(.closed)
                case .confirmation:
                    completion?(.stillOpen(.confirmation))
                case .refused:
                    completion?(.stillOpen(.refused))
                case .unconfirmed:
                    // A window that could not be read is not a window that closed. Keep the
                    // row and say so; removing it on a timeout was the failure this tri-state
                    // exists to prevent.
                    completion?(.unconfirmed(.cannotComplete))
                }
                await self.refreshAfterAction(bundleID: window.bundleID)
            }
        }
    }

    /// Acceptance-only: pretend one application's window list cannot be read until the
    /// deadline. It exercises "the press was accepted but the result cannot be confirmed"
    /// without waiting for a real AX fault, and it is inert unless a bench data directory
    /// is in use.
    nonisolated(unsafe) static var injectedUnreadableUntil: CFAbsoluteTime = 0
    nonisolated(unsafe) static var injectedUnreadablePID: pid_t = 0
    nonisolated static func windowReadIsInjectedUnreadable(_ pid: pid_t) -> Bool {
        guard BenchConfig.dataDirectory != nil, injectedUnreadablePID == pid else { return false }
        return CFAbsoluteTimeGetCurrent() < injectedUnreadableUntil
    }

    private enum WindowPresence { case present, gone, unreadable }

    /// Waits for the window to leave, or for a real dialog to appear.
    ///
    /// The read is cross-process, so it runs off the main thread. A normal close is
    /// decided by the window server, which drops the window before accessibility does;
    /// waiting on the accessibility list was what turned a successful close into
    /// "still open, maybe save this?". A window that is still on screen with no sheet
    /// stays `.refused` until the budget ends, so a slow close is not reported early.
    /// Two unreadable reads in a row stop early: that is a failed read, not a slow close.
    private func confirmClosed(_ window: HubWindow) async -> SwitcherCloseVerdict {
        let windowID = window.windowID
        let target = WindowActionTarget(element: window.element)
        let pid = window.pid
        let started = CFAbsoluteTimeGetCurrent()
        let budget = 1.0
        var unreadable = 0
        var last = SwitcherCloseVerdict.unconfirmed
        while CFAbsoluteTimeGetCurrent() - started < budget {
            let reading = await Task.detached(priority: .userInitiated) {
                WindowService.observeClose(windowID: windowID, target: target, pid: pid)
            }.value
            let verdict = SwitcherCloseSettlement.verdict(reading)
            last = verdict
            switch verdict {
            case .closed, .confirmation:
                return verdict
            case .unconfirmed:
                unreadable += 1
                if unreadable >= 2 { return .unconfirmed }
            case .refused:
                unreadable = 0
            }
            let elapsed = CFAbsoluteTimeGetCurrent() - started
            try? await Task.sleep(for: .milliseconds(elapsed < 0.12 ? 16 : 40))
        }
        return last
    }

    /// One off-main-thread look at the close. The injected unreadable path returns before
    /// the window server is consulted, so the acceptance injection still means "we could
    /// not tell" even if the fixture window does close.
    nonisolated private static func observeClose(windowID: CGWindowID?, target: WindowActionTarget, pid: pid_t) -> SwitcherCloseReading {
        if windowReadIsInjectedUnreadable(pid) {
            return SwitcherCloseReading(processExited: false, windowServerGone: false, ax: .unreadable, sheet: false)
        }
        if processIsGone(pid) {
            return SwitcherCloseReading(processExited: true, windowServerGone: false, ax: .unreadable, sheet: false)
        }
        // Window id 0 is kCGNullWindowID: asking for it lists every window, and a
        // "none of them is 0" result would look like this window had closed.
        if let windowID, windowID != kCGNullWindowID, windowServerStillHas(windowID) == false {
            return SwitcherCloseReading(processExited: false, windowServerGone: true, ax: .present, sheet: false)
        }
        let ax: SwitcherCloseAX
        switch windowPresence(target, pid: pid) {
        case .gone: ax = .gone
        case .present: ax = .present
        case .unreadable: ax = .unreadable
        }
        let sheet = ax == .present && closeIsWaitingOnSheet(target.element, pid: pid)
        return SwitcherCloseReading(processExited: false, windowServerGone: false, ax: ax, sheet: sheet)
    }

    private nonisolated static func processIsGone(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        return kill(pid, 0) != 0 && errno == ESRCH
    }

    /// `nil` when the window server could not be asked. An empty list means that window
    /// number is gone; a hidden or minimized window is still listed and must not count
    /// as closed.
    private nonisolated static func windowServerStillHas(_ id: CGWindowID) -> Bool? {
        guard let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]] else { return nil }
        return info.contains { entry in
            let number = entry[kCGWindowNumber as String]
            let parsed: CGWindowID?
            if let value = number as? UInt32 {
                parsed = value
            } else if let value = number as? Int, value > 0 {
                parsed = CGWindowID(value)
            } else {
                parsed = nil
            }
            return parsed == id
        }
    }

    /// A save panel is either a sheet on this window or a focused dialog of the same app.
    /// A window that is merely slow to leave the accessibility tree has neither.
    private nonisolated static func closeIsWaitingOnSheet(_ element: AXUIElement, pid: pid_t) -> Bool {
        AXUIElementSetMessagingTimeout(element, 0.04)
        var sheets: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, "AXSheets" as CFString, &sheets) == .success,
           let listed = sheets as? [AXUIElement], !listed.isEmpty {
            return true
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.04)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focused) == .success,
              let raw = focused, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return false }
        let window = raw as! AXUIElement
        AXUIElementSetMessagingTimeout(window, 0.04)
        let dialogs: Set<String> = ["AXSheet", "AXDialog", "AXSystemDialog"]
        return dialogs.contains(axRole(window, kAXRoleAttribute)) || dialogs.contains(axRole(window, kAXSubroleAttribute))
    }

    private nonisolated static func axRole(_ element: AXUIElement, _ key: String) -> String {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &raw) == .success else { return "" }
        return raw as? String ?? ""
    }

    /// Three answers, not two. A failed read used to collapse into "gone", which removed a
    /// card for a window that was still open.
    nonisolated private static func windowPresence(_ target: WindowActionTarget, pid: pid_t) -> WindowPresence {
        if windowReadIsInjectedUnreadable(pid) { return .unreadable }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var raw: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw)
        guard error == .success, let windows = raw as? [AXUIElement] else { return .unreadable }
        let hash = CFHash(target.element)
        return windows.contains { CFHash($0) == hash } ? .present : .gone
    }
    func minimize(_ window: HubWindow) {
        actionQueue.async { [weak self] in
            AXUIElementSetMessagingTimeout(window.element, 0.12)
            let result = AXUIElementSetAttributeValue(window.element, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            Task { @MainActor [weak self] in
                guard let self else { return }
                if result == .success {
                    if self.state.preferences.showMinimized {
                        self.state.windows = self.state.windows.map { $0.id == window.id ? $0.setting(minimized: true) : $0 }
                    } else {
                        self.state.windows.removeAll { $0.id == window.id }
                    }
                } else {
                    self.state.notice = self.actionFailure(result, action: .minimize, app: window.appName)
                    if result == .apiDisabled { PermissionCenter.shared.refresh() }
                }
                await self.refreshAfterAction(bundleID: window.bundleID)
            }
        }
    }
    private enum WindowAction { case close, minimize }
    /// Glide3's "Minimize all windows on this display", with an explicit scope.
    ///
    /// It acts on the windows the switcher is showing for the display under the pointer:
    /// no hidden apps, no already-minimized windows, no excluded applications and never
    /// this process. Minimizing is reversible — every affected window stays listed in
    /// the switcher (when minimized windows are enabled) and can be restored one by one
    /// — so there is no separate undo, but the count is reported and nothing is closed.
    @discardableResult
    func minimizeAllOnPointerDisplay() -> Int {
        guard Permissions.accessibility else { state.requestPermissions?(); return 0 }
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let primary = NSScreen.screens.first?.frame.height ?? 0
        let excluded = state.preferences.excludedApps
        let targets = state.windows.filter { window in
            window.pid != ProcessInfo.processInfo.processIdentifier &&
            !window.minimized && !window.hidden &&
            !excluded.contains(window.bundleID) &&
            (screen.map { $0.frame.intersects(ScreenCoordinates.flip(window.frame, primaryHeight: primary)) } ?? true)
        }
        guard !targets.isEmpty else {
            state.notice = state.text("此显示器上没有可最小化的窗口。", "There are no windows to minimize on this display.")
            return 0
        }
        let display = screen?.localizedName ?? state.text("当前显示器", "this display")
        PerfLog.mark("switcher.minimizeAll.begin", "windows=\(targets.count) display=\(display)")
        actionQueue.async { [weak self] in
            var done: [String] = []
            var failed: [String] = []
            for window in targets {
                AXUIElementSetMessagingTimeout(window.element, 0.12)
                let result = AXUIElementSetAttributeValue(window.element, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
                if result == .success { done.append(window.id) } else { failed.append(window.appName) }
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                PerfLog.mark("switcher.minimizeAll.end", "done=\(done.count) failed=\(failed.count)")
                let affected = Set(done)
                if self.state.preferences.showMinimized {
                    self.state.windows = self.state.windows.map { affected.contains($0.id) ? $0.setting(minimized: true) : $0 }
                } else {
                    self.state.windows.removeAll { affected.contains($0.id) }
                }
                let summary = self.state.text("已最小化 \(done.count) 个窗口", "Minimized \(done.count) windows")
                if failed.isEmpty {
                    TransientToast.show(summary + self.state.text("，可随时切回。", "; they stay available in the switcher."))
                } else {
                    self.state.notice = summary + self.state.text("；\(failed.count) 个未能最小化：", "; \(failed.count) could not be minimized: ")
                        + Set(failed).sorted().joined(separator: "、")
                }
                await self.refresh()
            }
        }
        return targets.count
    }    /// A refused AX call is not automatically a permission problem. Only
    /// `.apiDisabled` means the Accessibility grant is missing; the rest are the
    /// target's own answers and deserve their own sentence.
    private func actionFailure(_ error: AXError, action: WindowAction, app: String) -> String {
        let close = action == .close
        switch error {
        case .apiDisabled:
            return state.text("辅助功能权限不可用，无法操作窗口。请在系统设置中重新授权。",
                              "Accessibility access is unavailable, so the window could not be changed. Re-authorise it in System Settings.")
        case .cannotComplete:
            return state.text("\(app) 没有响应，未能\(close ? "关闭" : "最小化")窗口。",
                              "\(app) is not responding, so the window was not \(close ? "closed" : "minimized").")
        case .invalidUIElement:
            return state.text("窗口已经关闭或不再存在。", "The window has already closed or no longer exists.")
        case .actionUnsupported:
            return close
                ? state.text("此窗口不支持关闭操作。", "This window does not support closing.")
                : state.text("此窗口不支持最小化。", "This window cannot be minimized.")
        case .attributeUnsupported:
            return state.text("此应用没有提供窗口的最小化属性。", "This app does not expose the window's minimized attribute.")
        case .notImplemented:
            return state.text("此应用没有实现该窗口操作。", "This app does not implement that window action.")
        default:
            return state.text("窗口操作失败（AX \(error.rawValue)）。", "The window action failed (AX \(error.rawValue)).")
        }
    }
    private func refreshAfterAction(bundleID: String) async {
        refreshedAt[bundleID] = nil; refreshedAt["*"] = nil
        await refresh(app: bundleID)
    }
    func place(_ placement: WindowPlacement, window: HubWindow) {
        apply(placement, element: window.element, id: window.id, pid: window.pid, quartz: axFrame(window.element) ?? window.frame)
    }
    func apply(_ placement: WindowPlacement, element: AXUIElement, id: String, pid: pid_t, quartz: CGRect) {
        guard Permissions.accessibility else { state.requestPermissions?(); return }
        touch(id)
        let primary = NSScreen.screens.first?.frame.height ?? 0
        let current = ScreenCoordinates.flip(quartz, primaryHeight: primary)
        let screens = NSScreen.screens
        guard let screen = screens.max(by: { intersectionArea($0.visibleFrame, current) < intersectionArea($1.visibleFrame, current) }) else { return }
        let target: CGRect
        if placement == .restore {
            guard let previous = history[id]?.popLast() else { return }
            target = previous
        } else {
            var entries = history[id] ?? []; entries.append(quartz); history[id] = Array(entries.suffix(12))
            if placement == .previousScreen || placement == .nextScreen {
                let i = screens.firstIndex(of: screen) ?? 0
                let next = screens[(i + (placement == .nextScreen ? 1 : screens.count - 1)) % screens.count].visibleFrame
                let bounds = CGRect(x: next.minX + (current.minX - screen.visibleFrame.minX) / max(1, screen.visibleFrame.width) * next.width,
                                    y: next.minY + (current.minY - screen.visibleFrame.minY) / max(1, screen.visibleFrame.height) * next.height,
                                    width: min(current.width, next.width), height: min(current.height, next.height))
                let constrained = CGRect(x: max(next.minX, min(bounds.minX, next.maxX - bounds.width)), y: max(next.minY, min(bounds.minY, next.maxY - bounds.height)), width: bounds.width, height: bounds.height)
                target = ScreenCoordinates.flip(constrained, primaryHeight: primary)
            } else {
                target = ScreenCoordinates.flip(placement.rect(in: screen.visibleFrame, current: current, gap: state.preferences.layoutGap), primaryHeight: primary)
            }
        }
        // Size-then-position on the main thread is what left a dragged window at the
        // tile's origin with its old height: the window server clamps a grow while the
        // window is still against the screen edge, and the error became a modal alert.
        // `place` moves first, then sizes, and checks the frame that actually landed.
        let generation = placementGate.bump()
        let handle = WindowActionTarget(element: element)
        let original = quartz
        actionQueue.async { [weak self] in
            guard let self else { return }
            let outcome = Self.place(handle.element, target, cancelled: { !self.placementGate.isCurrent(generation) }, budget: 0.8)
            if self.placementGate.isCurrent(generation), !outcome.applied {
                _ = Self.place(handle.element, original, cancelled: { !self.placementGate.isCurrent(generation) }, budget: 0.8)
            }
            Task { @MainActor [weak self] in
                guard let self, self.placementGate.isCurrent(generation) else { return }
                if outcome.applied {
                    self.focus(element: handle.element, pid: pid)
                } else {
                    self.state.notice = self.state.text("没能放到这个区域，窗口留在原处。", "Couldn't place it there. The window stayed put.")
                }
                Task { await self.refresh() }
            }
        }
    }
    /// Window thumbnails go through one scheduler for both the switcher and the
    /// Launchpad. `session` is the switcher session (0 for the Launchpad), which is what
    /// lets closing the panel drop its queued captures without touching the other
    /// module's requests.
    func thumbnail(_ window: HubWindow, pixelWidth: Int = 480, refresh: Bool = false,
                   priority: PreviewScheduler.Priority = .visible, session: UInt64 = 0) async -> NSImage? {
        guard state.preferences.previews, Permissions.screen else { return nil }
        let width = max(160, min(1440, pixelWidth))
        let key = window.id + ":" + window.title + (width == 480 ? "" : "|w\(width)")
        if !refresh, let cached = cachedThumbnails[key], Date().timeIntervalSince(cached.time) < 2 { return cached.image }
        let revision = previewGeneration
        let value = await previewScheduler.run(key: key, priority: priority, session: session) { [weak self] () -> ThumbnailBox in
            guard let self else { return ThumbnailBox(image: nil) }
            return ThumbnailBox(image: await self.captureThumbnail(window, key: key, width: width, revision: revision))
        }
        return value?.image
    }
    /// Everything a closing switcher session still had queued. Running captures are
    /// cancelled at their next suspension point and cannot publish into a new session.
    func cancelPreviews(session: UInt64) { previewScheduler.cancel(session: session) }
    private func captureThumbnail(_ window: HubWindow, key: String, width: Int, revision: Int) async -> NSImage? {
        guard !Task.isCancelled, revision == previewGeneration else { return nil }
        do {
            if captureCatalog == nil || Date().timeIntervalSince(captureCatalogAt) > 2 {
                captureCatalogAt = Date(); captureCatalog = Task { try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) }
            }
            guard let captureCatalog else { return nil }
            let content = try await captureCatalog.value
            let candidates = content.windows.filter { $0.owningApplication?.processID == window.pid }
            let matchedID = candidates.first(where: { $0.windowID == window.windowID })?.windowID ?? WindowIdentityMatcher.match(pid: window.pid, title: window.title, frame: window.frame,
                observations: candidates.map { WindowIdentityObservation(id: $0.windowID, pid: window.pid, title: $0.title, frame: $0.frame) })
            guard let target = candidates.first(where: { $0.windowID == matchedID }) else {
                Logger(subsystem: "dev.local.DesktopHub", category: "WindowPreview").debug("No unique capture target pid=\(window.pid) candidates=\(candidates.count)")
                return nil
            }
            let config = SCStreamConfiguration()
            config.width = width
            config.height = max(1, min(width, Int(CGFloat(width) * target.frame.height / max(1, target.frame.width))))
            config.showsCursor = false
            let captureStart = CFAbsoluteTimeGetCurrent()
            let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: target), configuration: config)
            guard state.preferences.previews, revision == previewGeneration, !Task.isCancelled else { return nil }
            if PerfLog.enabled { PerfLog.since(captureStart, "preview.capture", "ok=1 w=\(width) app=\(window.bundleID)") }
            let result = NSImage(cgImage: image, size: .zero)
            cachedThumbnails[key] = (result, Date(), image.width * image.height * 4)
            thumbnailOrder.removeAll { $0 == key }; thumbnailOrder.append(key)
            while cachedThumbnails.values.reduce(0, { $0 + $1.cost }) > 20 * 1024 * 1024, let oldest = thumbnailOrder.first {
                thumbnailOrder.removeFirst(); cachedThumbnails.removeValue(forKey: oldest)
            }
            return result
        } catch {
            if PerfLog.enabled { PerfLog.mark("preview.capture", "ok=0 app=\(window.bundleID) error=\(error.localizedDescription)") }
            Logger(subsystem: "dev.local.DesktopHub", category: "WindowPreview").error("Capture failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
    private func intersectionArea(_ a: CGRect, _ b: CGRect) -> CGFloat { let r = a.intersection(b); return r.isNull ? 0 : r.width * r.height }
    /// Current frame in Quartz coordinates, read at the moment the caller asks so a
    /// stale enumeration cannot become a restore point.
    func frameInQuartz(_ window: HubWindow) -> CGRect { axFrame(window.element) ?? window.frame }
    /// The live frame, or nil when the application did not answer.
    ///
    /// `frameInQuartz` falls back to the last enumerated frame, which is right for display
    /// but wrong for a decision: during a restore it made an unresponsive application look
    /// as if its windows had never moved, and the record was then committed as "already in
    /// place" and deleted.
    func liveFrameInQuartz(_ window: HubWindow) -> CGRect? { axFrame(window.element) }

    /// Reads several live frames off the main thread with one bounded budget.
    ///
    /// Each element keeps its short AX messaging timeout; a missing id means the window did
    /// not answer within the batch deadline and must remain pending. `isCurrent` stops a
    /// superseded restore at the next window, and cancelling the task resumes the caller
    /// with what was read so far instead of holding the read queue for a stale operation.
    func liveFrames(_ windows: [HubWindow], timeout: TimeInterval = 1.0,
                    isCurrent: @escaping @Sendable () -> Bool = { true }) async -> [String: CGRect] {
        let targets = windows.map { LiveFrameTarget(id: $0.id, element: $0.element) }
        let box = LiveFrameRead()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                box.attach(continuation)
                readQueue.async {
                    var frames: [String: CGRect] = [:]
                    let deadline = CFAbsoluteTimeGetCurrent() + timeout
                    for target in targets {
                        if box.isCancelled || !isCurrent() || CFAbsoluteTimeGetCurrent() >= deadline { break }
                        AXUIElementSetMessagingTimeout(target.element, 0.2)
                        if let frame = axFrame(target.element) { frames[target.id] = frame }
                    }
                    box.finish(frames)
                }
            }
        } onCancel: {
            box.cancel()
        }
    }
    func setFrame(_ frame: CGRect, for window: HubWindow) { setFrames([(window, frame)]) }
    /// Batch placement used by the workbench. One serial queue, short per-window
    /// timeouts, size before position (the order that keeps a window on screen while it
    /// is being resized), and a read-back pass.
    ///
    /// The read-back is not paranoia: a window that is still animating back from the
    /// Dock accepts `AXMinimized = false` and then silently drops the size that follows,
    /// which left a workbench "restored" at the arranged size. Each mismatch is retried
    /// once after the animation has had time to finish, and only verified windows count
    /// as applied.
    /// Places windows in one cancellable transaction.
    ///
    /// `operation` is the identity of the whole batch. A newer transaction (a new
    /// workbench, a leave, a retry) replaces it, and any older block stops at the next
    /// window instead of applying a stale layout after the user has moved on. The
    /// completion reports one result per window — applied *and* where the window actually
    /// ended up — so the caller can commit exactly what was verified and remember the real
    /// position instead of the one it asked for.
    func setFrames(_ pairs: [(HubWindow, CGRect)], operation: UUID = UUID(),
                   completion: (@MainActor ([(identity: String, applied: Bool, frame: CGRect?, pending: Bool)]) -> Void)? = nil) {
        guard !pairs.isEmpty else { completion?([]); return }
        guard Permissions.accessibility else {
            // Nothing was sent, so nothing is pending. The caller still sees `applied=false`
            // and keeps the window in its record.
            completion?(pairs.map { ($0.0.id, false, nil, false) }); return
        }
        frameGate.set(operation)
        let targets = pairs.map { (identity: $0.0.id, element: $0.0.element, frame: $0.1) }
        if PerfLog.enabled {
            PerfLog.mark("windows.setFrames.request", pairs.map { "\($0.0.title)@\(Int($0.1.minX)),\(Int($0.1.minY)),\(Int($0.1.width))x\(Int($0.1.height))" }.joined(separator: "|"))
        }
        actionQueue.async { [weak self] in
            guard let self else { return }
            func cancelled() -> Bool { !self.frameGate.isCurrent(operation) }
            var results: [(String, Bool, CGRect?, Bool)] = []
            for target in targets {
                if cancelled() { return }
                let outcome = Self.place(target.element, target.frame, cancelled: cancelled)
                results.append((target.identity, outcome.applied, outcome.frame, outcome.pending))
            }
            let observed = results.map { result in
                let value = result.2 ?? .zero
                return "\(Int(value.minX)),\(Int(value.minY)),\(Int(value.width))x\(Int(value.height))"
            }.joined(separator: "|")
            if PerfLog.enabled { PerfLog.mark("windows.setFrames.observed", observed) }
            Task { @MainActor [weak self] in
                guard let self, self.frameGate.isCurrent(operation) else { return }
                let applied = results.filter { $0.1 }.count
                let pending = results.filter { $0.3 }.count
                PerfLog.mark("windows.setFrames", "requested=\(targets.count) applied=\(applied) pending=\(pending)")
                completion?(results)
                await self.refresh()
            }
        }
    }

    /// Drops every queued placement. Called when the module is switched off or the app is
    /// quitting, so no stale batch can move a window afterwards.
    func cancelFrameOperations() { frameGate.set(nil); _ = placementGate.bump() }

    private static func frame(_ element: AXUIElement) -> CGRect? {
        var position = CGPoint.zero, size = CGSize.zero
        guard let rawPosition = axValue(element, kAXPositionAttribute), CFGetTypeID(rawPosition) == AXValueGetTypeID(),
              let rawSize = axValue(element, kAXSizeAttribute), CFGetTypeID(rawSize) == AXValueGetTypeID(),
              AXValueGetValue(rawPosition as! AXValue, .cgPoint, &position),
              AXValueGetValue(rawSize as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: position, size: size)
    }

    /// Applies position and size in alternating rounds, and verifies.
    ///
    /// History, because each version fixed the previous one's failure mode:
    ///
    /// 1. Size and position in one turn: the position is clamped against the old size.
    /// 2. Size, wait for a stable size, then position: a window that has to *grow* cannot
    ///    reach the target size while it still sits at the old position, because the window
    ///    server clamps it to the space left below the screen edge. The probe showed it
    ///    exactly: `setSize 839x833 → 839x533` at y=488, then the same write gave 721 after
    ///    the window had moved. Both phases waited out their budgets and gave up.
    ///
    /// So the position has to be written *first* to make room, then the size, then the
    /// position again (a grow can push the origin). Each round is short, the loop is
    /// bounded, and the reads are the only cost in the common case.
    private static func place(_ element: AXUIElement, _ target: CGRect,
                              cancelled: () -> Bool, budget: TimeInterval = 2.0) -> (applied: Bool, frame: CGRect?, pending: Bool) {
        AXUIElementSetMessagingTimeout(element, 0.2)
        // A setter that returns an error timed out; the request was still delivered and can
        // be applied later. That is different from "the window is not there yet", and the
        // caller has to keep the recovery record until a later transaction proves the
        // window without any timed-out write.
        var writeFailed = false
        if axValue(element, kAXMinimizedAttribute) as? Bool == true {
            if AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse) != .success {
                writeFailed = true
            }
            usleep(150_000)
        }
        func matches(_ value: CGRect) -> Bool {
            abs(value.minX - target.minX) <= 2 && abs(value.minY - target.minY) <= 2
                && abs(value.width - target.width) <= 2 && abs(value.height - target.height) <= 2
        }
        func writeSize() {
            var size = target.size
            if let value = AXValueCreate(.cgSize, &size),
               AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value) != .success {
                writeFailed = true
            }
        }
        func writePosition() {
            var position = target.origin
            if let value = AXValueCreate(.cgPoint, &position),
               AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) != .success {
                writeFailed = true
            }
        }

        let started = CFAbsoluteTimeGetCurrent()
        let deadline = started + budget
        var rounds = 0, reads = 0, readFailures = 0
        var observed: CGRect?
        while rounds < 3, CFAbsoluteTimeGetCurrent() < deadline {
            if cancelled() { return (false, observed, writeFailed) }
            rounds += 1
            writePosition()      // make room first: a grow is clamped by the free space below
            writeSize()
            let roundDeadline = min(deadline, CFAbsoluteTimeGetCurrent() + 0.45)
            var unresponsive = false
            while CFAbsoluteTimeGetCurrent() < roundDeadline {
                if cancelled() { return (false, observed, writeFailed) }
                // Not one successful read after 0.7 s means the application is not answering
                // at all (frozen, suspended, or gone). Stop issuing more writes: each one
                // would be queued and land later, and the caller already treats the entry as
                // unproven and keeps the record. No read count is used here because a
                // timeout per read can be 0.2 s, so 20 failures never fit in the budget.
                if reads == 0, CFAbsoluteTimeGetCurrent() - started > 0.7 {
                    unresponsive = true
                    break
                }
                if let value = frame(element) {
                    reads += 1
                    observed = value
                    if matches(value) {
                        if PerfLog.enabled {
                            PerfLog.mark("windows.place", "ok ms=\(Int((CFAbsoluteTimeGetCurrent() - started) * 1000)) rounds=\(rounds) reads=\(reads) fails=\(readFailures) writeFailed=\(writeFailed ? 1 : 0)")
                        }
                        return (true, value, writeFailed)
                    }
                } else {
                    readFailures += 1   // no data yet; an unreadable end state is unproven
                }
                usleep(25_000)
            }
            if unresponsive { break }
        }
        if PerfLog.enabled {
            let elapsed = Int((CFAbsoluteTimeGetCurrent() - started) * 1000)
            let last = observed.map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width))x\(Int($0.height))" } ?? "nil"
            PerfLog.mark("windows.place", "timeout ms=\(elapsed) rounds=\(rounds) reads=\(reads) fails=\(readFailures) writeFailed=\(writeFailed ? 1 : 0) last=\(last) target=\(Int(target.minX)),\(Int(target.minY)),\(Int(target.width))x\(Int(target.height))")
        }
        // A timed-out setter can still land. So can a batch whose window never became
        // readable: there is no confirmed placement, only a request in flight.
        return (false, observed, writeFailed || reads == 0)
    }
}

extension WindowService {
    /// A single short read used only at quit, after the caller has established that no
    /// placement batch is in flight. It never waits on `actionQueue`.
    func liveFrameBounded(_ window: HubWindow, timeout: TimeInterval) -> CGRect? {
        AXUIElementSetMessagingTimeout(window.element, Float(timeout))
        return axFrame(window.element)
    }

    /// One bounded batch placement used while quitting.
    ///
    /// The normal path polls each window until it stabilizes. At quit there is no run loop
    /// left, and polling per window made two ordinary windows cost ~1 s. Write every target
    /// first, wait once for the window server, then read every window back. A responsive
    /// batch costs one settle beat; a frozen application costs at most its short AX
    /// timeouts and is left unproven. No `actionQueue.sync`, so a stale batch cannot hold
    /// the caller hostage.
    func placeBatchForQuit(_ pairs: [(HubWindow, CGRect)], deadline: CFAbsoluteTime)
        -> [String: (applied: Bool, pending: Bool)] {
        guard !pairs.isEmpty else { return [:] }
        guard Permissions.accessibility else {
            return Dictionary(uniqueKeysWithValues: pairs.map { ($0.0.id, (false, false)) })
        }
        var results: [String: (applied: Bool, pending: Bool)] = [:]
        var written: [(identity: String, element: AXUIElement, target: CGRect, writeFailed: Bool)] = []
        // Phase one: move the origin first. A shrink from a near-screen-sized grid cell is
        // clamped against the space left below the edge, and the size write can be dropped
        // if the window is still processing that clamp.
        for (window, target) in pairs {
            guard CFAbsoluteTimeGetCurrent() < deadline else {
                results[window.id] = (false, false); continue
            }
            let element = window.element
            AXUIElementSetMessagingTimeout(element, 0.08)
            var writeFailed = false
            if axValue(element, kAXMinimizedAttribute) as? Bool == true {
                if AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse) != .success {
                    writeFailed = true
                }
                usleep(20_000)
            }
            var position = target.origin
            if CFAbsoluteTimeGetCurrent() < deadline, let value = AXValueCreate(.cgPoint, &position),
               AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) != .success {
                writeFailed = true
            }
            written.append((window.id, element, target, writeFailed))
        }
        // One settle beat for the whole batch, not one per window.
        var waitUntil = min(deadline, CFAbsoluteTimeGetCurrent() + 0.08)
        if waitUntil > CFAbsoluteTimeGetCurrent() {
            usleep(useconds_t((waitUntil - CFAbsoluteTimeGetCurrent()) * 1_000_000))
        }
        // Phase two: now that the origin has settled, shrink and place again.
        for index in written.indices {
            guard CFAbsoluteTimeGetCurrent() < deadline else { break }
            var size = written[index].target.size
            var position = written[index].target.origin
            if let value = AXValueCreate(.cgSize, &size),
               AXUIElementSetAttributeValue(written[index].element, kAXSizeAttribute as CFString, value) != .success {
                written[index].writeFailed = true
            }
            if CFAbsoluteTimeGetCurrent() < deadline,
               let value = AXValueCreate(.cgPoint, &position),
               AXUIElementSetAttributeValue(written[index].element, kAXPositionAttribute as CFString, value) != .success {
                written[index].writeFailed = true
            }
        }
        waitUntil = min(deadline, CFAbsoluteTimeGetCurrent() + 0.15)
        if waitUntil > CFAbsoluteTimeGetCurrent() {
            usleep(useconds_t((waitUntil - CFAbsoluteTimeGetCurrent()) * 1_000_000))
        }
        for item in written {
            guard CFAbsoluteTimeGetCurrent() < deadline else {
                results[item.identity] = (false, item.writeFailed); continue
            }
            AXUIElementSetMessagingTimeout(item.element, 0.08)
            guard let current = axFrame(item.element) else {
                results[item.identity] = (false, true); continue
            }
            let applied = abs(current.minX - item.target.minX) <= 3 && abs(current.minY - item.target.minY) <= 3
                && abs(current.width - item.target.width) <= 3 && abs(current.height - item.target.height) <= 3
            if PerfLog.enabled {
                PerfLog.mark("windows.quit.place",
                             "id=\(item.identity.suffix(6)) target=\(Int(item.target.minX)),\(Int(item.target.minY)),\(Int(item.target.width))x\(Int(item.target.height)) observed=\(Int(current.minX)),\(Int(current.minY)),\(Int(current.width))x\(Int(current.height)) applied=\(applied ? 1 : 0) writeFailed=\(item.writeFailed ? 1 : 0)")
            }
            // A timed-out setter may still land even when the current frame matches.
            results[item.identity] = (applied && !item.writeFailed, item.writeFailed)
        }
        return results
    }
}
