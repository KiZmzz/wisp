import Foundation

/// Whether the system Dock's reserved region changed enough to move the bar.
///
/// Hiding the Dock grows `NSScreen.visibleFrame` without a screen-parameter
/// notification. Sub-point differences are just backing-scale rounding.
public enum DockWorkArea {
    public static func moved(_ previous: CGRect, _ current: CGRect) -> Bool {
        abs(previous.minX - current.minX) > 0.5
            || abs(previous.minY - current.minY) > 0.5
            || abs(previous.width - current.width) > 0.5
            || abs(previous.height - current.height) > 0.5
    }

    /// Expands a work area that still reserves space for a Dock AppKit has not caught up with.
    ///
    /// `NSScreen.visibleFrame` stays at the old inset until some later display reconfiguration
    /// (a screenshot is enough). Hiding the Dock means that inset is gone: the bar belongs on
    /// the display edge, while the menu-bar edge of `reported` stays put. `edge` is `left`,
    /// `right`, or `bottom` when the Dock is hidden, and nil when it is showing.
    public static func clearingHiddenDock(reported: CGRect, display: CGRect, edge: String?) -> CGRect {
        guard let edge else { return reported }
        var frame = reported
        switch edge {
        case "left":
            guard reported.minX > display.minX + 8 else { return reported }
            frame.origin.x = display.minX
            frame.size.width = reported.maxX - display.minX
        case "right":
            guard reported.maxX < display.maxX - 8 else { return reported }
            frame.size.width = display.maxX - reported.minX
        default:
            guard reported.minY > display.minY + 8 else { return reported }
            frame.origin.y = display.minY
            frame.size.height = reported.maxY - display.minY
        }
        return frame
    }
}

public struct DockGeometry: Equatable, Sendable {
    public let size: CGSize
    public let contentLength: CGFloat
    public let scrolls: Bool
    public static func layout(items: Int, iconSize: Double, vertical: Bool, available: CGSize, separators: Int = 0) -> Self {
        let icon = min(64, max(24, iconSize.isFinite ? iconSize : 44))
        let count = max(1, items)
        // A separator is one point wide/high, plus two normal layout gaps.
        let length = CGFloat(count) * (icon + (vertical ? 12 : 4)) + CGFloat(count - 1) * 2 + 16 + CGFloat(max(0, separators)) * 3
        let limit = max(1, (vertical ? available.height : available.width) - 16)
        let thickness = icon + (vertical ? 20 : 28)
        return Self(size: vertical ? CGSize(width: thickness, height: min(length, limit)) : CGSize(width: min(length, limit), height: thickness), contentLength: length, scrolls: length > limit)
    }
}
