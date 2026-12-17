import Foundation
import CoreGraphics

/// Windows-style edge snapping, expressed as pure geometry so the rules can be
/// asserted in tests. Finding and moving the window is the app's job.
public enum SnapGeometry {
    /// How close to a screen edge the pointer must be to arm a snap.
    public static let edgeThreshold: CGFloat = 6
    /// How far from a corner along the top or bottom edge still counts as the corner.
    public static let cornerReach: CGFloat = 120

    /// The placement the pointer is asking for, or nil for "leave the window alone".
    /// `visibleFrame` is an AppKit screen frame, origin at the bottom left.
    public static func placement(cursor: CGPoint, in visibleFrame: CGRect) -> WindowPlacement? {
        guard visibleFrame.width > 0, visibleFrame.height > 0 else { return nil }
        let atTop = cursor.y >= visibleFrame.maxY - edgeThreshold
        let atBottom = cursor.y <= visibleFrame.minY + edgeThreshold
        let atLeft = cursor.x <= visibleFrame.minX + edgeThreshold
        let atRight = cursor.x >= visibleFrame.maxX - edgeThreshold
        let nearLeft = cursor.x <= visibleFrame.minX + cornerReach
        let nearRight = cursor.x >= visibleFrame.maxX - cornerReach
        // Corners are checked first: a pointer in a corner is inside both edges.
        if atTop && nearLeft { return .topLeft }
        if atTop && nearRight { return .topRight }
        if atBottom && nearLeft { return .bottomLeft }
        if atBottom && nearRight { return .bottomRight }
        if atTop { return .maximize }
        if atBottom { return .bottom }
        if atLeft { return .left }
        if atRight { return .right }
        return nil
    }

    /// The screen the pointer is on, falling back to the nearest one when the
    /// pointer sits in a gap between displays.
    public static func screen(for cursor: CGPoint, among frames: [CGRect]) -> CGRect? {
        if let hit = frames.first(where: { $0.contains(cursor) }) { return hit }
        return frames.min { squaredDistance(from: cursor, to: $0) < squaredDistance(from: cursor, to: $1) }
    }

    private static func squaredDistance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(max(rect.minX - point.x, 0), point.x - rect.maxX)
        let dy = max(max(rect.minY - point.y, 0), point.y - rect.maxY)
        return dx * dx + dy * dy
    }
}
