import Foundation
import CoreGraphics

/// Which edge or corner of the selection is being dragged.
public enum OverlayHandle: String, CaseIterable, Sendable {
    case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
    public var isCorner: Bool {
        switch self {
        case .topLeft, .topRight, .bottomRight, .bottomLeft: return true
        default: return false
        }
    }
}

/// Geometry for the QQ-style capture overlay: selection, resizing, and the
/// conversion between the overlay's view points and the captured image's pixels.
///
/// The view uses AppKit coordinates (origin bottom left, y up). A `CGImage` crop
/// rect uses top left origin in pixels, so exactly one flip happens, in
/// `cropRect`. Annotations are stored in view points and converted per point.
public enum OverlayGeometry {
    public static let minimumSelection: CGFloat = 6
    public static let handleTolerance: CGFloat = 8

    /// The selection produced by dragging from `start` to `end`, clamped to the screen.
    public static func rect(from start: CGPoint, to end: CGPoint, within bounds: CGRect) -> CGRect {
        let a = clamp(start, to: bounds), b = clamp(end, to: bounds)
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    /// Which resize handle the pointer is over, if any.
    public static func handle(at point: CGPoint, in selection: CGRect, tolerance: CGFloat = handleTolerance) -> OverlayHandle? {
        guard selection.width > 0, selection.height > 0, selection.insetBy(dx: -tolerance, dy: -tolerance).contains(point) else { return nil }
        let nearLeft = abs(point.x - selection.minX) <= tolerance
        let nearRight = abs(point.x - selection.maxX) <= tolerance
        let nearBottom = abs(point.y - selection.minY) <= tolerance
        let nearTop = abs(point.y - selection.maxY) <= tolerance
        if nearTop && nearLeft { return .topLeft }
        if nearTop && nearRight { return .topRight }
        if nearBottom && nearLeft { return .bottomLeft }
        if nearBottom && nearRight { return .bottomRight }
        if nearTop { return .top }
        if nearBottom { return .bottom }
        if nearLeft { return .left }
        if nearRight { return .right }
        return nil
    }

    /// Drags one edge or corner. The opposite edge stays put and the selection
    /// can never be inverted or collapse below `minimum`.
    public static func resize(_ selection: CGRect, handle: OverlayHandle, to point: CGPoint, within bounds: CGRect, minimum: CGFloat = minimumSelection) -> CGRect {
        var minX = selection.minX, maxX = selection.maxX, minY = selection.minY, maxY = selection.maxY
        let x = clamp(point, to: bounds).x, y = clamp(point, to: bounds).y
        switch handle {
        case .topLeft: minX = x; maxY = y
        case .top: maxY = y
        case .topRight: maxX = x; maxY = y
        case .right: maxX = x
        case .bottomRight: maxX = x; minY = y
        case .bottom: minY = y
        case .bottomLeft: minX = x; minY = y
        case .left: minX = x
        }
        if maxX - minX < minimum {
            if handle == .left || handle == .topLeft || handle == .bottomLeft { minX = maxX - minimum } else { maxX = minX + minimum }
        }
        if maxY - minY < minimum {
            if handle == .bottom || handle == .bottomLeft || handle == .bottomRight { minY = maxY - minimum } else { maxY = minY + minimum }
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// The crop rect in image pixels. This is the one place the y axis flips.
    public static func cropRect(selection: CGRect, viewHeight: CGFloat, scale: CGFloat, imageSize: CGSize) -> CGRect {
        let rect = CGRect(x: selection.minX * scale, y: (viewHeight - selection.maxY) * scale,
                          width: selection.width * scale, height: selection.height * scale).integral
        return rect.intersection(CGRect(origin: .zero, size: imageSize))
    }

    /// Moves an annotation from view points into the cropped image's pixel space.
    public static func markPoint(_ point: CGPoint, selection: CGRect, scale: CGFloat) -> CGPoint {
        CGPoint(x: (point.x - selection.minX) * scale, y: (point.y - selection.minY) * scale)
    }

    /// The area shown in the magnifier, kept inside the screen.
    public static func magnifierSource(around point: CGPoint, span: CGFloat, within bounds: CGRect) -> CGRect {
        var rect = CGRect(x: point.x - span / 2, y: point.y - span / 2, width: span, height: span)
        if rect.minX < bounds.minX { rect.origin.x = bounds.minX }
        if rect.minY < bounds.minY { rect.origin.y = bounds.minY }
        if rect.maxX > bounds.maxX { rect.origin.x = bounds.maxX - span }
        if rect.maxY > bounds.maxY { rect.origin.y = bounds.maxY - span }
        return rect
    }

    /// Where the readout sits: above the selection normally, below it when there
    /// is no room above.
    public static func readoutOrigin(for selection: CGRect, size: CGSize, within bounds: CGRect) -> CGPoint {
        var x = selection.minX
        var y = selection.maxY + 6
        if y + size.height > bounds.maxY { y = selection.minY - size.height - 6 }
        if x + size.width > bounds.maxX { x = bounds.maxX - size.width }
        return CGPoint(x: max(bounds.minX, x), y: max(bounds.minY, y))
    }

    /// Pixel dimensions, which is what the user is actually choosing.
    public static func readout(_ selection: CGRect, scale: CGFloat) -> String {
        let width = Int((selection.width * scale).rounded()), height = Int((selection.height * scale).rounded())
        return "\(width) × \(height)"
    }

    /// Clamps a point so annotations drawn or dragged stay strictly inside `bounds`.
    public static func clampPoint(_ point: CGPoint, to bounds: CGRect) -> CGPoint {
        guard !bounds.isEmpty else { return point }
        return clamp(point, to: bounds)
    }

    /// Clamps a translation delta so moving an annotation keeps its bounding box inside
    /// `container`. If the item is wider/taller than `container`, it still stays overlapping
    /// without snapping outside the container's edges.
    public static func clampedTranslation(for itemBounds: CGRect, delta: CGSize, within container: CGRect) -> CGSize {
        guard !container.isEmpty else { return delta }
        var dx = delta.width
        var dy = delta.height
        if itemBounds.width <= container.width {
            let minDX = container.minX - itemBounds.minX
            let maxDX = container.maxX - itemBounds.maxX
            dx = min(max(dx, minDX), maxDX)
        } else {
            let minDX = container.maxX - itemBounds.maxX
            let maxDX = container.minX - itemBounds.minX
            dx = min(max(dx, minDX), maxDX)
        }
        if itemBounds.height <= container.height {
            let minDY = container.minY - itemBounds.minY
            let maxDY = container.maxY - itemBounds.maxY
            dy = min(max(dy, minDY), maxDY)
        } else {
            let minDY = container.maxY - itemBounds.maxY
            let maxDY = container.minY - itemBounds.minY
            dy = min(max(dy, minDY), maxDY)
        }
        return CGSize(width: dx, height: dy)
    }

    /// Clamps a rectangle (such as an inline text editor) so it fits inside `container`.
    public static func clampedRect(_ rect: CGRect, within container: CGRect, padding: CGFloat = 0) -> CGRect {
        guard !container.isEmpty else { return rect }
        let safe = container.insetBy(dx: min(padding, container.width / 4), dy: min(padding, container.height / 4))
        let width = min(rect.width, max(1, safe.width))
        let height = min(rect.height, max(1, safe.height))
        let x = min(max(rect.minX, safe.minX), max(safe.minX, safe.maxX - width))
        let y = min(max(rect.minY, safe.minY), max(safe.minY, safe.maxY - height))
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// Dim bands around a selection: top, bottom, left, right. A missing or tiny
    /// hole returns one full-screen rect. These are solid rectangles so the mask
    /// can move by changing frames, without rebuilding a full-screen path.
    public static func dimBands(hole: CGRect?, in bounds: CGRect) -> [CGRect] {
        guard bounds.width > 0, bounds.height > 0 else { return [] }
        guard let hole else { return [bounds] }
        let clipped = hole.intersection(bounds)
        guard !clipped.isNull, clipped.width > 1, clipped.height > 1 else { return [bounds] }
        return [
            CGRect(x: bounds.minX, y: clipped.maxY, width: bounds.width, height: max(0, bounds.maxY - clipped.maxY)),
            CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: max(0, clipped.minY - bounds.minY)),
            CGRect(x: bounds.minX, y: clipped.minY, width: max(0, clipped.minX - bounds.minX), height: clipped.height),
            CGRect(x: clipped.maxX, y: clipped.minY, width: max(0, bounds.maxX - clipped.maxX), height: clipped.height)
        ]
    }

    private static func clamp(_ point: CGPoint, to bounds: CGRect) -> CGPoint {
        CGPoint(x: min(max(point.x, bounds.minX), bounds.maxX), y: min(max(point.y, bounds.minY), bounds.maxY))
    }
}
