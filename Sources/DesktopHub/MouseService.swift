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
    private var location = CGPoint.zero
    private var gestureActive = false
    private var lastFrameTime = 0.0
    private let marker: Int64 = 0x44485542
    private var preferences = HubPreferences()
    var failure: ((String) -> Void)?
    func configure(_ value: HubPreferences) {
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
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { if let tap { CGEvent.tapEnable(tap: tap, enable: true) }; return Unmanaged.passUnretained(event) }
        guard event.getIntegerValueField(.eventSourceUserData) != marker else { return Unmanaged.passUnretained(event) }
        guard event.getIntegerValueField(.scrollWheelEventIsContinuous) == 0 else { finishGesture(); return Unmanaged.passUnretained(event) }
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        guard !preferences.excludedApps.contains(front), !event.flags.contains(.maskCommand) else { finishGesture(); return Unmanaged.passUnretained(event) }
        let sign = preferences.reverseScroll ? -1.0 : 1.0
        var y = event.getDoubleValueField(.scrollWheelEventDeltaAxis1) * 12 * preferences.scrollSpeed * sign
        var x = event.getDoubleValueField(.scrollWheelEventDeltaAxis2) * 12 * preferences.scrollSpeed * sign
        if event.flags.contains(.maskShift) { swap(&x, &y) }
        if !preferences.smoothScroll || event.flags.contains(.maskAlternate) {
            finishGesture()
            if preferences.reverseScroll {
                for field in [CGEventField.scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2, .scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2, .scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2] {
                    event.setDoubleValueField(field, value: -event.getDoubleValueField(field))
                }
            }
            return Unmanaged.passUnretained(event)
        }
        if y * remaining.y < 0 { remaining.y = 0 }; if x * remaining.x < 0 { remaining.x = 0 }
        if gestureActive, hypot(event.location.x - location.x, event.location.y - location.y) > 8 { finishGesture() }
        remaining.x = max(-3000, min(3000, remaining.x + x)); remaining.y = max(-3000, min(3000, remaining.y + y))
        flags = event.flags.subtracting(.maskShift); location = event.location
        if displayLink == nil, let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            let link = screen.displayLink(target: self, selector: #selector(tick(_:)))
            displayLink = link; lastFrameTime = CACurrentMediaTime(); link.add(to: .main, forMode: .common)
        }
        return nil
    }
    @objc private func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        let delta = max(0.001, min(0.05, now - lastFrameTime)); lastFrameTime = now
        let fraction = 1 - exp(-delta / max(0.02, preferences.scrollDuration))
        let dx = remaining.x * fraction, dy = remaining.y * fraction
        remaining.x -= dx; remaining.y -= dy
        emit(dx: dx, dy: dy, phase: gestureActive ? 2 : 1); gestureActive = true
        if abs(remaining.x) + abs(remaining.y) < 0.25 { finishGesture() }
    }
    private func emit(dx: Double, dy: Double, phase: Int64) {
        if let event = CGEvent(scrollWheelEvent2Source: CGEventSource(stateID: .privateState), units: .pixel, wheelCount: 2, wheel1: 0, wheel2: 0, wheel3: 0) {
            event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: dy)
            event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: dx)
            event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: dy)
            event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: dx)
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 0)
            event.setIntegerValueField(.eventSourceUserData, value: marker); event.flags = flags
            event.location = location
            event.post(tap: .cgSessionEventTap)
        }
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
