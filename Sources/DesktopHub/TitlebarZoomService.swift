import AppKit
import ApplicationServices
import HubCore
import OSLog

private struct TitlebarTarget: @unchecked Sendable {
    let element: AXUIElement
    let pid: pid_t
    let id: String
    let point: CGPoint
    let time: Double
}

/// The event callback only reads a prepared hit test. AX IPC never runs in the
/// tap, so an unresponsive app cannot freeze input or our animation thread.
private final class TitlebarTargetStore: @unchecked Sendable {
    private let lock = NSLock()
    private var revision = 0
    private var target: TitlebarTarget?
    func begin() -> Int { lock.lock(); defer { lock.unlock() }; revision += 1; target = nil; return revision }
    func publish(_ target: TitlebarTarget?, revision expected: Int) {
        lock.lock(); defer { lock.unlock() }; if revision == expected { self.target = target }
    }
    func take(point: CGPoint, time: Double, interval: Double, pid: pid_t?) -> TitlebarTarget? {
        lock.lock(); defer { lock.unlock() }
        defer { target = nil; revision += 1 }
        guard let target, target.pid == pid, time >= target.time, time - target.time <= interval + 0.08,
              hypot(point.x - target.point.x, point.y - target.point.y) <= 5 else { return nil }
        return target
    }
    func isCurrent(_ expected: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return revision == expected }
}

@MainActor final class TitlebarZoomService {
    private let state: HubState
    private let workArea: (CGPoint) -> CGRect?
    private let worker = DispatchQueue(label: "dev.local.DesktopHub.titlebarZoom", qos: .userInitiated)
    private let store = TitlebarTargetStore()
    private let history = ZoomWorkerHistory()
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var consumedDown = false
    private var interval = 0.5
    init(state: HubState, workArea: @escaping (CGPoint) -> CGRect?) { self.state = state; self.workArea = workArea }

    func configure(_ p: HubPreferences) {
        guard p.enabled.contains(.layout), p.titlebarDoubleClickZoom, Permissions.accessibility else { stop(); return }
        guard tap == nil else { return }
        interval = NSEvent.doubleClickInterval
        let mask = CGEventMask((1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.leftMouseUp.rawValue) | (1 << CGEventType.leftMouseDragged.rawValue))
        let info = Unmanaged.passUnretained(self).toOpaque()
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: { _, type, event, info in
                guard let info else { return Unmanaged.passUnretained(event) }
                return MainActor.assumeIsolated {
                    Unmanaged<TitlebarZoomService>.fromOpaque(info).takeUnretainedValue().handle(type, event)
                }
            }, userInfo: info) else {
            Logger(subsystem: "dev.local.DesktopHub", category: "TitlebarZoom").error("Could not create titlebar event tap")
            return
        }
        tap = port; source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        state.titlebarZoomRunning = true
    }
    func stop() {
        _ = store.begin(); consumedDown = false
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil; source = nil
        if state.titlebarZoomRunning { state.titlebarZoomRunning = false }
    }
    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            consumedDown = false; _ = store.begin()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        if type == .leftMouseUp, consumedDown { consumedDown = false; return nil }
        if type == .leftMouseDragged, consumedDown { return nil }
        guard type == .leftMouseDown else { return Unmanaged.passUnretained(event) }
        let count = event.getIntegerValueField(.mouseEventClickState)
        if count == 2 { Logger(subsystem: "dev.local.DesktopHub", category: "TitlebarZoom").debug("Double-click input received") }
        let point = event.location, time = Double(event.timestamp) / 1_000_000_000
        let modified = !event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty
        if count == 1, !modified {
            consumedDown = false
            let token = store.begin(), store = store
            let excluded = state.preferences.excludedApps
            worker.async {
                let target = Self.inspectTitlebar(point: point, time: time, excluded: excluded)
                Logger(subsystem: "dev.local.DesktopHub", category: "TitlebarZoom").debug("Prepared titlebar match=\(target != nil)")
                store.publish(target, revision: token)
            }
        } else if count == 2, !modified,
                  let target = store.take(point: point, time: time, interval: interval, pid: NSWorkspace.shared.frontmostApplication?.processIdentifier),
                  let available = workArea(point) {
            // Consume only the confirmed second click, avoiding a native zoom
            // followed by a visible second resize to our Dock-aware rectangle.
            consumedDown = true
            let token = store.begin(), store = store, history = history
            let primary = NSScreen.screens.first?.frame.height ?? 0
            let quartz = ScreenCoordinates.flip(available, primaryHeight: primary)
            worker.async {
                guard store.isCurrent(token), let current = axFrame(target.element),
                      (axValue(target.element, "AXFullScreen") as? Bool) != true else { return }
                var nextHistory = history.value
                let destination = nextHistory.toggle(id: target.id, current: current, target: quartz)
                var position = destination.origin, size = destination.size
                guard let pos = AXValueCreate(.cgPoint, &position), let dim = AXValueCreate(.cgSize, &size), store.isCurrent(token) else { return }
                // AppKit may animate AXSize and AXPosition independently. A second
                // write can cancel the first even when both setters return success.
                // Scope the change to this application and this two-attribute edit.
                let app = AXUIElementCreateApplication(target.pid)
                AXUIElementSetMessagingTimeout(app, 0.08)
                let key = "AXEnhancedUserInterface"
                let enhanced = axValue(app, key) as? Bool == true
                if enhanced {
                    AXUIElementSetAttributeValue(app, key as CFString, kCFBooleanFalse)
                }
                defer {
                    // Some apps report an AX error despite applying the change.
                    if enhanced, axValue(app, key) as? Bool == false {
                        AXUIElementSetAttributeValue(app, key as CFString, kCFBooleanTrue)
                    }
                }
                guard store.isCurrent(token) else { return }
                // Free space before growing. Shrink before restoring an inset origin.
                let shrinking = destination.width <= current.width && destination.height <= current.height
                if shrinking {
                    AXUIElementSetAttributeValue(target.element, kAXSizeAttribute as CFString, dim)
                }
                AXUIElementSetAttributeValue(target.element, kAXPositionAttribute as CFString, pos)
                if !shrinking {
                    AXUIElementSetAttributeValue(target.element, kAXSizeAttribute as CFString, dim)
                }
                let applied = axFrame(target.element).map { WindowWorkArea.approximatelyEqual($0, destination) } ?? false
                if applied { history.value = nextHistory }
                Logger(subsystem: "dev.local.DesktopHub", category: "TitlebarZoom").info("Applied titlebar zoom pid=\(target.pid) verified=\(applied)")
            }
            return nil
        }
        return Unmanaged.passUnretained(event)
    }
    nonisolated private static func inspectTitlebar(point: CGPoint, time: Double, excluded: [String]) -> TitlebarTarget? {
        // Cheap coarse screening first. No AX queries for ordinary document clicks.
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        guard let item = list.first(where: { info in
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { return false }
            return frame.width > 100 && frame.height > 80 && frame.contains(point)
        }), let bounds = item[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: bounds), point.y <= frame.minY + WindowWorkArea.titlebarHeight,
              let pid = item[kCGWindowOwnerPID as String] as? pid_t,
              let app = NSRunningApplication(processIdentifier: pid), !excluded.contains(app.bundleIdentifier ?? "") else { return nil }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.06)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success, let hit else { return nil }
        AXUIElementSetMessagingTimeout(hit, 0.06)
        let role = axValue(hit, kAXRoleAttribute) as? String ?? ""
        let rawWindow = role == "AXWindow" ? hit : axValue(hit, kAXWindowAttribute)
        guard let rawWindow, CFGetTypeID(rawWindow) == AXUIElementGetTypeID() else { return nil }
        let window = rawWindow as! AXUIElement
        AXUIElementSetMessagingTimeout(window, 0.08)
        var owner: pid_t = 0, settable: DarwinBoolean = false
        guard AXUIElementGetPid(window, &owner) == .success, owner == pid,
              (axValue(window, "AXFullScreen") as? Bool) != true,
              AXUIElementIsAttributeSettable(window, kAXSizeAttribute as CFString, &settable) == .success, settable.boolValue,
              let actual = axFrame(window) else { return nil }
        let title = axValue(window, kAXTitleUIElementAttribute)
        // Only treat a group as chrome if it is empty, has no action and
        // belongs directly to a native toolbar. Never consume custom tabs.
        var hitRole = role
        if role == "AXGroup", axValue(hit, kAXSubroleAttribute) as? String == "AXEmptyGroup",
           let parent = axValue(hit, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID(),
           axValue(parent as! AXUIElement, kAXRoleAttribute) as? String == "AXToolbar" {
            var actions: CFArray?
            if AXUIElementCopyActionNames(hit, &actions) == .success, let actions, CFArrayGetCount(actions) == 0 {
                hitRole = "AXToolbar"
            }
        }
        var isTitle = title.map { CFEqual($0, hit) } ?? false
        if !isTitle, role == "AXStaticText" {
            // Some AppKit title bars expose their title as static text without
            // AXTitleUIElement. Require exact window-title text and exclude tabs.
            let windowTitle = axValue(window, kAXTitleAttribute) as? String ?? ""
            let text = (axValue(hit, kAXValueAttribute) as? String) ?? (axValue(hit, kAXTitleAttribute) as? String) ?? ""
            var ancestor = axValue(hit, kAXParentAttribute)
            var titleChrome = false
            for _ in 0..<4 {
                guard let current = ancestor, CFGetTypeID(current) == AXUIElementGetTypeID() else { break }
                let element = current as! AXUIElement
                AXUIElementSetMessagingTimeout(element, 0.06)
                let parentRole = axValue(element, kAXRoleAttribute) as? String ?? ""
                if ["AXTabGroup", "AXRadioButton", "AXWebArea", "AXTextArea"].contains(parentRole) { break }
                if parentRole == "AXWindow" || parentRole == "AXToolbar" { titleChrome = true; break }
                ancestor = axValue(element, kAXParentAttribute)
            }
            isTitle = !windowTitle.isEmpty && text == windowTitle && titleChrome
        }
        Logger(subsystem: "dev.local.DesktopHub", category: "TitlebarZoom").debug("Title hit role=\(role, privacy: .public) titleElement=\(isTitle)")
        guard WindowWorkArea.isTitlebar(point: point, window: actual, role: hitRole, isTitleElement: isTitle) else { return nil }
        return TitlebarTarget(element: window, pid: pid, id: "\(pid):\(CFHash(window))", point: point, time: time)
    }
}

/// Confined to TitlebarZoomService.worker, never accessed by the input callback.
private final class ZoomWorkerHistory: @unchecked Sendable { var value = WindowZoomHistory() }
