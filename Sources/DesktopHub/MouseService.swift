import AppKit
import QuartzCore
import HubCore

@MainActor
final class MouseService: NSObject {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var displayLink: CADisplayLink?
    private var remaining = CGPoint.zero
    private var flags: CGEventFlags = []
    private var wheelAnchor = CGPoint.zero
    private var gestureActive = false
    private var lastFrameTime = 0.0
    private let marker: Int64 = 0x44485542
    private var preferences = HubPreferences()
    var failure: ((String) -> Void)?
    func configure(_ value: HubPreferences) {
        if !value.smoothScroll || value.reverseScroll != preferences.reverseScroll { finishGesture() }
        preferences = value
        guard value.enabled.contains(.mouse) else { stop(); return }
        if tap == nil { start() }
    }
    private func start() {
        guard Permissions.accessibility else { failure?("需要辅助功能权限 / Accessibility access required"); return }
        let info = Unmanaged.passUnretained(self).toOpaque()
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(1 << CGEventType.scrollWheel.rawValue), callback: { _, type, event, info in
                guard let info else { return Unmanaged.passUnretained(event) }
                return MainActor.assumeIsolated {
                    Unmanaged<MouseService>.fromOpaque(info).takeUnretainedValue().handle(type: type, event: event)
                }
            }, userInfo: info) else { failure?("无法启动滚轮监听 / Could not start scroll listener"); return }
        tap = port; source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }
    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { finishGesture(); if let tap { CGEvent.tapEnable(tap: tap, enable: true) }; return Unmanaged.passUnretained(event) }
        guard event.getIntegerValueField(.eventSourceUserData) != marker else { return Unmanaged.passUnretained(event) }
        guard event.getIntegerValueField(.scrollWheelEventIsContinuous) == 0 else { finishGesture(); return Unmanaged.passUnretained(event) }
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        guard !preferences.excludedApps.contains(front), !event.flags.contains(.maskCommand) else { finishGesture(); return Unmanaged.passUnretained(event) }
        let sign = preferences.reverseScroll ? -1.0 : 1.0
        var y = event.getDoubleValueField(.scrollWheelEventDeltaAxis1) * 12 * preferences.scrollSpeed * sign
        var x = event.getDoubleValueField(.scrollWheelEventDeltaAxis2) * 12 * preferences.scrollSpeed * sign
        if event.flags.contains(.maskShift) { swap(&x, &y) }
        if !preferences.smoothScroll || event.flags.contains(.maskAlternate) || NSEvent.pressedMouseButtons != 0 {
            finishGesture()
            if preferences.reverseScroll {
                for field in [CGEventField.scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2, .scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2, .scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2] {
                    event.setDoubleValueField(field, value: -event.getDoubleValueField(field))
                }
            }
            return Unmanaged.passUnretained(event)
        }
        if y * remaining.y < 0 { remaining.y = 0 }; if x * remaining.x < 0 { remaining.x = 0 }
        if displayLink != nil, Self.pointerLeftAnchor(wheelAnchor, current: event.location) { finishGesture() }
        remaining.x = max(-3000, min(3000, remaining.x + x)); remaining.y = max(-3000, min(3000, remaining.y + y))
        flags = event.flags.subtracting(.maskShift); wheelAnchor = event.location
        if displayLink == nil {
            guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else {
                remaining = .zero
                return Unmanaged.passUnretained(event)
            }
            // Deliver an initial pixel immediately. If the pointer has already
            // moved past the anchor, pass the hardware event through instead.
            let first = 1 / max(1, abs(remaining.x), abs(remaining.y))
            let dx = remaining.x * first, dy = remaining.y * first
            guard emit(dx: dx, dy: dy, phase: 1) else {
                remaining = .zero
                return Unmanaged.passUnretained(event)
            }
            gestureActive = true
            remaining.x -= dx
            remaining.y -= dy
            let link = screen.displayLink(target: self, selector: #selector(tick(_:)))
            displayLink = link; lastFrameTime = CACurrentMediaTime(); link.add(to: .main, forMode: .common)
        }
        return nil
    }
    @objc private func tick(_ link: CADisplayLink) {
        guard link === displayLink else { return }
        // A physical click or drag takes priority over the remaining scroll tail.
        if NSEvent.pressedMouseButtons != 0 {
            finishGesture()
            return
        }
        let now = CACurrentMediaTime()
        let delta = max(0.001, min(0.05, now - lastFrameTime)); lastFrameTime = now
        let fraction = 1 - exp(-delta / max(0.02, preferences.scrollDuration))
        let dx = remaining.x * fraction, dy = remaining.y * fraction
        remaining.x -= dx; remaining.y -= dy
        guard emit(dx: dx, dy: dy, phase: gestureActive ? 2 : 1) else {
            finishGesture()
            return
        }
        gestureActive = true
        if abs(remaining.x) + abs(remaining.y) < 0.25 { finishGesture() }
    }
    static func pointerLeftAnchor(_ anchor: CGPoint, current: CGPoint) -> Bool {
        hypot(current.x - anchor.x, current.y - anchor.y) > 8
    }

    // Quartz initializes the new event at the live pointer in global coordinates.
    // Never overwrite it with the last hardware wheel event’s stale position.
    @discardableResult
    private func emit(dx: Double, dy: Double, phase: Int64) -> Bool {
        if let event = CGEvent(scrollWheelEvent2Source: CGEventSource(stateID: .privateState), units: .pixel, wheelCount: 2, wheel1: 0, wheel2: 0, wheel3: 0) {
            if phase != 4, Self.pointerLeftAnchor(wheelAnchor, current: event.location) { return false }
            event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: dy)
            event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: dx)
            event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: dy)
            event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: dx)
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 0)
            event.setIntegerValueField(.eventSourceUserData, value: marker); event.flags = flags
            event.post(tap: .cgSessionEventTap)
            return true
        }
        return false
    }
    private func finishGesture() {
        if gestureActive { emit(dx: 0, dy: 0, phase: 4) }
        gestureActive = false; displayLink?.invalidate(); displayLink = nil; remaining = .zero
    }
    func stop() {
        finishGesture()
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        source = nil; tap = nil
    }
}
