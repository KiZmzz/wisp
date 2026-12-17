import AppKit

/// AX is cross-process IPC and can wait for an unresponsive application.
/// Keep activation history queries off the thread that opens and animates Launchpad.
final class FocusedWindowReader: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.local.DesktopHub.focus-history", qos: .utility)
    private let query: @Sendable (pid_t) -> String?
    init(query: @escaping @Sendable (pid_t) -> String? = { FocusedWindowReader.readAX($0) }) { self.query = query }
    func read(_ pid: pid_t, completion: @escaping @MainActor @Sendable (String?) -> Void) {
        queue.async { [query] in
            let id = query(pid)
            DispatchQueue.main.async { completion(id) }
        }
    }
    private static func readAX(_ pid: pid_t) -> String? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        guard let raw = axValue(app, kAXFocusedWindowAttribute), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return "\(pid):\(CFHash(raw as! AXUIElement))"
    }
}
