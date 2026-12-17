import AppKit
import HubCore

@MainActor final class LauncherHotCorner {
    private var global: Any?
    private var local: Any?
    private var corner = "off"
    private var pending: Task<Void, Never>?
    private var entered = false
    private var action: (() -> Void)?
    func configure(_ options: LauncherOptions, enabled: Bool, action: @escaping () -> Void) {
        self.action = action
        let next = enabled ? options.hotCorner : "off"
        guard corner != next else { return }
        stop(); corner = next
        guard corner != "off" else { return }
        global = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            MainActor.assumeIsolated { self?.moved() }
        }
        local = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            MainActor.assumeIsolated { self?.moved() }; return event
        }
    }
    static func point(_ point: CGPoint, isIn corner: String, screen: CGRect) -> Bool {
        let left = abs(point.x - screen.minX) <= 3, right = abs(point.x - screen.maxX) <= 3
        let bottom = abs(point.y - screen.minY) <= 3, top = abs(point.y - screen.maxY) <= 3
        switch corner {
        case "topLeft": return left && top
        case "topRight": return right && top
        case "bottomLeft": return left && bottom
        case "bottomRight": return right && bottom
        default: return false
        }
    }
    static func systemConflict(_ corner: String) -> Bool {
        let keys = ["topLeft": "wvous-tl-corner", "topRight": "wvous-tr-corner", "bottomLeft": "wvous-bl-corner", "bottomRight": "wvous-br-corner"]
        guard let key = keys[corner] else { return false }
        let value = UserDefaults.standard.persistentDomain(forName: "com.apple.dock")?[key] as? Int ?? 0
        return value > 1
    }
    private func moved() {
        let point = NSEvent.mouseLocation
        let inside = NSEvent.pressedMouseButtons == 0 && NSScreen.screens.contains { Self.point(point, isIn: corner, screen: $0.frame) }
        guard inside != entered else { return }; entered = inside; pending?.cancel(); pending = nil
        guard inside, !Self.systemConflict(corner) else { return }
        pending = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard let self, self.entered else { return }; self.action?()
        }
    }
    func stop() {
        if let global { NSEvent.removeMonitor(global) }; if let local { NSEvent.removeMonitor(local) }
        global = nil; local = nil; pending?.cancel(); pending = nil; entered = false; corner = "off"
    }
}
