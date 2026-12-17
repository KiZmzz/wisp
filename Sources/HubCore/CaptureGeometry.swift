import Foundation
import CoreGraphics

/// Screen-coordinate helpers shared by the capture overlay and the recorder.
///
/// AppKit screen frames use a bottom-left origin on the primary display, while
/// `CGWindowList`/ScreenCaptureKit rectangles use a top-left origin. Secondary
/// displays may sit above, below, or left of the primary display, so every
/// conversion has to go through the primary height instead of assuming zero.
public enum CaptureGeometry {
    public static func appKitPoint(fromQuartz point: CGPoint, primaryHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryHeight - point.y)
    }

    public static func quartzPoint(fromAppKit point: CGPoint, primaryHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryHeight - point.y)
    }

    /// A global Quartz rectangle (top-left origin) as a rectangle local to one
    /// AppKit screen (bottom-left origin), clamped to that screen.
    public static func localRect(fromQuartz rect: CGRect, screenFrame: CGRect, primaryHeight: CGFloat) -> CGRect {
        let local = CGRect(x: rect.minX - screenFrame.minX,
                           y: primaryHeight - rect.maxY - screenFrame.minY,
                           width: rect.width, height: rect.height)
        return local.intersection(CGRect(origin: .zero, size: screenFrame.size))
    }

    public static func localPoint(fromQuartz point: CGPoint, screenFrame: CGRect, primaryHeight: CGFloat) -> CGPoint {
        let appKit = appKitPoint(fromQuartz: point, primaryHeight: primaryHeight)
        return CGPoint(x: appKit.x - screenFrame.minX, y: appKit.y - screenFrame.minY)
    }

    /// A selection in AppKit view points (bottom-left) as ScreenCaptureKit's
    /// display-local source rectangle (top-left, still in points).
    public static func displaySourceRect(selection: CGRect, screenHeight: CGFloat) -> CGRect {
        CGRect(x: selection.minX, y: screenHeight - selection.maxY, width: selection.width, height: selection.height)
    }

    /// The two capture strips as one group: the main strip is right-aligned to
    /// the selection, and the property page shares its left edge. When the
    /// selection sits at a screen edge, both are translated together so neither
    /// layer is squeezed or clipped.
    public struct ToolLayout: Equatable {
        public var toolbar: CGRect
        public var panel: CGRect
        public init(toolbar: CGRect, panel: CGRect) {
            self.toolbar = toolbar
            self.panel = panel
        }
    }

    public static func toolLayout(selection: CGRect, toolbarSize: CGSize, panelSize: CGSize,
                                  within bounds: CGRect, margin: CGFloat = 10, gap: CGFloat = 12,
                                  panelGap: CGFloat = 8) -> ToolLayout {
        // The property page is left-aligned, so the group is as wide as the
        // wider of the two. It is positioned as a unit; the panel is never
        // independently pushed sideways.
        let groupWidth = max(toolbarSize.width, panelSize.width)
        let groupHeight = toolbarSize.height + panelGap + panelSize.height
        let minX = bounds.minX + margin
        let maxX = max(minX, bounds.maxX - margin - groupWidth)
        var groupX = min(max(selection.maxX - toolbarSize.width, minX), maxX)
        if bounds.width < groupWidth + margin * 2 { groupX = minX }

        let minY = bounds.minY + margin
        let maxY = bounds.maxY - margin
        let belowSelection = selection.minY - gap - toolbarSize.height
        let aboveSelection = selection.maxY + gap
        var toolbarBelowSelection = false
        var toolbarY: CGFloat
        if belowSelection >= minY {
            toolbarY = belowSelection
            toolbarBelowSelection = true
        } else if aboveSelection + toolbarSize.height <= maxY {
            toolbarY = aboveSelection
        } else {
            // The selection is tall enough to occupy both sides. Keep the
            // toolbar over the selection rather than pushing it off-screen.
            toolbarY = min(max(selection.maxY - toolbarSize.height - gap, minY), maxY - toolbarSize.height)
            toolbarBelowSelection = toolbarY + toolbarSize.height <= selection.minY + 1
        }

        var panelY: CGFloat
        if toolbarBelowSelection {
            panelY = toolbarY - panelGap - panelSize.height
        } else {
            panelY = toolbarY + toolbarSize.height + panelGap
        }
        // Translate both layers together to make the whole group visible. The
        // toolbar may end up closer to (or over) the selection, but the two
        // strips stay aligned and fully operable.
        if groupHeight <= maxY - minY {
            if panelY < minY {
                let delta = minY - panelY
                panelY += delta; toolbarY += delta
            } else if panelY + panelSize.height > maxY {
                let delta = maxY - (panelY + panelSize.height)
                panelY += delta; toolbarY += delta
            }
            toolbarY = min(max(toolbarY, minY), maxY - toolbarSize.height)
            panelY = min(max(panelY, minY), maxY - panelSize.height)
        } else {
            toolbarY = minY
            panelY = minY + toolbarSize.height + panelGap
        }

        return ToolLayout(toolbar: CGRect(x: groupX, y: toolbarY, width: toolbarSize.width, height: toolbarSize.height),
                          panel: CGRect(x: groupX, y: panelY, width: panelSize.width, height: panelSize.height))
    }

    /// Where the main tool strip should sit, in AppKit view coordinates.
    /// Its right edge follows the selection's right edge, then it prefers the
    /// space below the selection and flips above when that would leave the
    /// screen. Every result is fully inside `bounds`.
    public static func toolbarOrigin(selection: CGRect, size: CGSize, within bounds: CGRect,
                                     margin: CGFloat = 10, gap: CGFloat = 12) -> CGPoint {
        let maxX = max(bounds.minX + margin, bounds.maxX - size.width - margin)
        var x = selection.maxX - size.width
        x = min(max(x, bounds.minX + margin), maxX)
        if bounds.width < size.width + margin * 2 { x = bounds.minX + margin }

        let minY = bounds.minY + margin
        let maxY = max(minY, bounds.maxY - size.height - margin)
        var y: CGFloat
        if selection.minY - gap - size.height >= minY {
            y = selection.minY - gap - size.height
        } else if selection.maxY + gap + size.height <= bounds.maxY - margin {
            y = selection.maxY + gap
        } else if selection.height > size.height + gap * 2 {
            y = selection.maxY - size.height - gap
        } else {
            y = bounds.midY - size.height / 2
        }
        y = min(max(y, minY), maxY)
        return CGPoint(x: x, y: y)
    }

    /// The property page hangs off the tool strip without moving it. It first
    /// uses the space beyond the toolbar, then the opposite side of the
    /// selection, and only finally settles inside the screen.
    public static func propertyOrigin(toolbar: CGRect, panel size: CGSize, selection: CGRect,
                                      within bounds: CGRect, margin: CGFloat = 10, gap: CGFloat = 8) -> CGPoint {
        let maxX = max(bounds.minX + margin, bounds.maxX - size.width - margin)
        var x = toolbar.maxX - size.width
        x = min(max(x, bounds.minX + margin), maxX)

        let minY = bounds.minY + margin
        let maxY = max(minY, bounds.maxY - size.height - margin)
        let aboveToolbar = toolbar.maxY + gap
        let belowToolbar = toolbar.minY - gap - size.height
        let aboveSelection = selection.maxY + gap
        let belowSelection = selection.minY - gap - size.height
        let toolbarIsBelow = toolbar.maxY <= selection.minY + 1
        let candidates = toolbarIsBelow
            ? [belowToolbar, aboveSelection, aboveToolbar, belowSelection]
            : [aboveToolbar, belowSelection, belowToolbar, aboveSelection]
        let y = candidates.first { $0 >= minY && $0 <= maxY }
            ?? bounds.midY - size.height / 2
        return CGPoint(x: x, y: min(max(y, minY), maxY))
    }

    /// Moves a selection without changing its size and keeps all of it visible.
    public static func nudged(_ rect: CGRect, dx: CGFloat, dy: CGFloat, within bounds: CGRect) -> CGRect {
        var result = rect.offsetBy(dx: dx, dy: dy)
        if result.minX < bounds.minX { result.origin.x = bounds.minX }
        if result.maxX > bounds.maxX { result.origin.x = bounds.maxX - result.width }
        if result.minY < bounds.minY { result.origin.y = bounds.minY }
        if result.maxY > bounds.maxY { result.origin.y = bounds.maxY - result.height }
        return result
    }

    /// Resizes one edge by keyboard. The opposite edge stays fixed.
    public static func resized(_ rect: CGRect, handle: OverlayHandle, by delta: CGSize,
                               within bounds: CGRect, minimum: CGFloat = OverlayGeometry.minimumSelection) -> CGRect {
        let point: CGPoint
        switch handle {
        case .topLeft: point = CGPoint(x: rect.minX + delta.width, y: rect.maxY + delta.height)
        case .top: point = CGPoint(x: rect.midX, y: rect.maxY + delta.height)
        case .topRight: point = CGPoint(x: rect.maxX + delta.width, y: rect.maxY + delta.height)
        case .right: point = CGPoint(x: rect.maxX + delta.width, y: rect.midY)
        case .bottomRight: point = CGPoint(x: rect.maxX + delta.width, y: rect.minY + delta.height)
        case .bottom: point = CGPoint(x: rect.midX, y: rect.minY + delta.height)
        case .bottomLeft: point = CGPoint(x: rect.minX + delta.width, y: rect.minY + delta.height)
        case .left: point = CGPoint(x: rect.minX + delta.width, y: rect.midY)
        }
        return OverlayGeometry.resize(rect, handle: handle, to: point, within: bounds, minimum: minimum)
    }

    /// The top-centre point for an external control strip, above the region when
    /// there is room and below it otherwise. Used by the long-capture and
    /// recording HUDs so they do not sit over the selected content.
    public static func hudOrigin(region: CGRect, size: CGSize, within bounds: CGRect, gap: CGFloat = 12) -> CGPoint {
        let x = min(max(region.midX - size.width / 2, bounds.minX + 8), bounds.maxX - size.width - 8)
        var y = region.maxY + gap
        if y + size.height > bounds.maxY - 8 { y = region.minY - size.height - gap }
        if y < bounds.minY + 8 { y = min(bounds.maxY - size.height - 8, region.maxY - size.height - gap) }
        return CGPoint(x: x, y: max(bounds.minY + 8, y))
    }
}
