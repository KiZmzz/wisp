import Foundation

public enum WindowWorkArea {
    /// `visible` already excludes a visible system Dock and the menu bar.
    /// Reserve the custom bar once, including its gap to the screen edge.
    public static func available(visible: CGRect, dock: CGRect?, edge: String) -> CGRect {
        guard let dock, visible.intersects(dock) else { return visible }
        var result = visible
        switch edge {
        case "left": result.origin.x = max(visible.minX, dock.maxX); result.size.width = visible.maxX - result.minX
        case "right": result.size.width = min(visible.maxX, dock.minX) - visible.minX
        default: result.origin.y = max(visible.minY, dock.maxY); result.size.height = visible.maxY - result.minY
        }
        return result.width >= 200 && result.height >= 160 ? result : visible
    }

    // Unified toolbars can expose their blank lower strip as AXWindow.
    public static let titlebarHeight: CGFloat = 44
    public static func isTitlebar(point: CGPoint, window: CGRect, role: String, isTitleElement: Bool) -> Bool {
        guard window.contains(point), point.y <= window.minY + titlebarHeight else { return false }
        if isTitleElement && role == "AXStaticText" { return true }
        // A toolbar itself is blank draggable chrome; its buttons/text fields
        // have their own roles and are excluded. No generic group/tab fallback.
        guard role == "AXWindow" || role == "AXToolbar" || role == "AXTitleBar" else { return false }
        return point.x >= window.minX + 90 && point.x <= window.maxX - 12
    }
    public static func approximatelyEqual(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 3 && abs(a.minY - b.minY) <= 3 && abs(a.width - b.width) <= 3 && abs(a.height - b.height) <= 3
    }
}

public struct WindowZoomHistory {
    private var originals: [String: CGRect] = [:]
    private var applied: [String: CGRect] = [:]
    private var order: [String] = []
    public init() {}
    public mutating func toggle(id: String, current: CGRect, target: CGRect) -> CGRect {
        let stillZoomed = WindowWorkArea.approximatelyEqual(current, target) || applied[id].map { WindowWorkArea.approximatelyEqual(current, $0) } == true
        if stillZoomed, let original = originals.removeValue(forKey: id) {
            applied.removeValue(forKey: id)
            order.removeAll { $0 == id }; return original
        }
        originals[id] = current
        applied[id] = target
        order.removeAll { $0 == id }; order.append(id)
        while order.count > 64 { let oldest = order.removeFirst(); originals.removeValue(forKey: oldest); applied.removeValue(forKey: oldest) }
        return target
    }
}
