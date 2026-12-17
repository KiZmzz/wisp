import AppKit
import ApplicationServices
import HubCore

/// REA observations: LaunchOS listens to raw gesture events (29), converts
/// CGEvent to NSEvent and reads touching NSTouch positions; a separate active
/// tap handles magnify events (30). No MultitouchSupport private ABI is needed.
@MainActor final class LauncherPinchService {
    private var touchTap: CFMachPort?
    private var magnifyTap: CFMachPort?
    private var sources: [CFRunLoopSource] = []
    private var recognizer = LauncherPinchRecognizer()
    private var mode = "off"
    private var generation = 0
    private var suppressEndUntil = 0.0
    private var action: ((LauncherPinchAction) -> Void)?
    private var status: ((Bool) -> Void)?
    func configure(mode next: String, trusted: Bool, action: @escaping (LauncherPinchAction) -> Void, status: @escaping (Bool) -> Void) {
        self.action = action; self.status = status
        let enabled = ["three", "fourOrFive", "five"].contains(next) && trusted
        guard (enabled ? next : "off") != mode || (enabled && touchTap == nil) else { return }
        stop(); mode = enabled ? next : "off"
        guard enabled else { status(false); return }
        let info = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGEventTapCallBack = { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            return MainActor.assumeIsolated {
                Unmanaged<LauncherPinchService>.fromOpaque(info).takeUnretainedValue().receive(type, event: event)
            }
        }
        // Observe raw touch frames; leave them available to the target app.
        touchTap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                    eventsOfInterest: CGEventMask(1) << NSEvent.EventType.gesture.rawValue, callback: callback, userInfo: info)
        // Suppress only high-level magnification belonging to the configured
        // multi-finger sequence. Ordinary two-finger zoom stays untouched.
        magnifyTap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                      eventsOfInterest: CGEventMask(1) << NSEvent.EventType.magnify.rawValue, callback: callback, userInfo: info)
        guard let touchTap, let magnifyTap else { stop(); status(false); return }
        for tap in [touchTap, magnifyTap] {
            guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else { stop(); status(false); return }
            sources.append(source); CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes); CGEvent.tapEnable(tap: tap, enable: true)
        }
        status(true)
    }
    private func receive(_ type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let touchTap { CGEvent.tapEnable(tap: touchTap, enable: true) }; if let magnifyTap { CGEvent.tapEnable(tap: magnifyTap, enable: true) }
            recognizer.reset(); suppressEndUntil = 0; return Unmanaged.passUnretained(event)
        }
        if type.rawValue == NSEvent.EventType.magnify.rawValue {
            return recognizer.isArmed || ProcessInfo.processInfo.systemUptime < suppressEndUntil ? nil : Unmanaged.passUnretained(event)
        }
        guard let nsEvent = NSEvent(cgEvent: event) else { return Unmanaged.passUnretained(event) }
        let points = nsEvent.touches(matching: .touching, in: nil).filter { !$0.isResting && $0.type == .indirect }.map { touch in
            let aspect = touch.deviceSize.height > 0 ? touch.deviceSize.width / touch.deviceSize.height : 1
            return LauncherTouchPoint(id: Int(truncatingIfNeeded: CFHash(touch.identity as CFTypeRef)), position: CGPoint(x: touch.normalizedPosition.x * aspect, y: touch.normalizedPosition.y))
        }
        let armed = recognizer.isArmed
        let result = recognizer.update(points, mode: mode)
        if points.isEmpty, armed { suppressEndUntil = ProcessInfo.processInfo.systemUptime + 0.12 }
        else if !points.isEmpty { suppressEndUntil = 0 }
        if let result, let action {
            let revision = generation
            DispatchQueue.main.async { [weak self] in guard self?.generation == revision else { return }; action(result) }
        }
        return Unmanaged.passUnretained(event)
    }
    func stop() {
        generation += 1
        for source in sources { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }; sources = []
        if let touchTap { CFMachPortInvalidate(touchTap) }; if let magnifyTap { CFMachPortInvalidate(magnifyTap) }
        touchTap = nil; magnifyTap = nil; mode = "off"; recognizer.reset(); suppressEndUntil = 0; status?(false)
    }
}
