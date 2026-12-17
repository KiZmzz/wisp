import AppKit
import ApplicationServices

/// The system Dock remains the authority for application badges. No notification
/// database is read, and window counts are never presented as unread messages.
@MainActor final class DockApplicationBadges {
    private var task: Task<Void, Never>?
    func start(model: DockModel) {
        guard task == nil else { return }
        task = Task { [weak model] in
            while !Task.isCancelled {
                guard let model else { return }
                let urls = Dictionary(model.entries.map { ($0.app.url.standardizedFileURL.path, $0.id) }, uniquingKeysWith: { first, _ in first })
                let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier
                let allowed = Permissions.accessibility
                let result = await Task.detached(priority: .utility) {
                    guard allowed, let pid else { return [String: String]() }
                    return Self.read(pid: pid, urls: urls)
                }.value
                guard !Task.isCancelled else { return }
                if model.applicationBadges != result { model.applicationBadges = result }
                // Dock does not reliably emit AX notifications for status labels.
                // A single bounded background snapshot replaces per-icon timers.
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
    func stop() { task?.cancel(); task = nil }
    nonisolated private static func read(pid: pid_t, urls: [String: String]) -> [String: String] {
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.03)
        var badges: [String: String] = [:]
        var visited = 0
        func walk(_ element: AXUIElement, depth: Int) {
            guard depth <= 2, visited < 160, !Task.isCancelled else { return }
            visited += 1
            AXUIElementSetMessagingTimeout(element, 0.03)
            if let url = axValue(element, "AXURL") as? URL, let id = urls[url.standardizedFileURL.path],
               let raw = axValue(element, "AXStatusLabel") as? String {
                let label = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !label.isEmpty, label != "0" { badges[id] = Int(label).map { $0 > 99 ? "99+" : String($0) } ?? String(label.prefix(6)) }
            }
            if depth < 2 {
                for child in axValue(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { walk(child, depth: depth + 1) }
            }
        }
        walk(root, depth: 0)
        return badges
    }
}
