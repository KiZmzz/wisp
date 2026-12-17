import AppKit
import ApplicationServices

enum WindowFocusRecovery: Equatable {
    case none, refreshWindows, recheckAccess, nativeActivation
    static func forResult(_ result: AXError) -> Self {
        switch result {
        case .success: return .none
        case .invalidUIElement: return .refreshWindows
        case .apiDisabled: return .recheckAccess
        default: return .nativeActivation
        }
    }
}

/// Shared by normal activation and failed-window recovery. A target process
/// already at the front still needs reopening when its old AX window is invalid.
enum WindowActivationRecovery {
    static func mayReopen(current: Bool, front: pid_t?, target: pid_t, previousFront: pid_t?, ownPID: pid_t) -> Bool {
        current && (front == nil || front == target || front == previousFront || front == ownPID)
    }
}

/// Native activation is immediate. Slow AX work is serialized off the UI thread;
/// superseded requests cannot activate an old application or publish old errors.
final class WindowFocusWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.local.DesktopHub.window-focus", qos: .userInitiated)
    private let lock = NSLock()
    private var revision: UInt64 = 0
    private func next() -> UInt64 { lock.lock(); defer { lock.unlock() }; revision &+= 1; return revision }
    private func current(_ ticket: UInt64) -> Bool { lock.lock(); defer { lock.unlock() }; return ticket == revision }
    @MainActor func cancel() { _ = next() }
    @MainActor func submit(activate: () -> Void, operation: @escaping @Sendable () -> AXError,
                           completion: @escaping @MainActor @Sendable (AXError) -> Void) {
        let ticket = next()
        activate()
        queue.async { [weak self] in
            guard let self, self.current(ticket) else { return }
            let result = operation()
            DispatchQueue.main.async { [weak self] in
                guard self?.current(ticket) == true else { return }
                completion(result)
            }
        }
    }
}
